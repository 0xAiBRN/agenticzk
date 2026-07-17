// registry-verify.test.ts — pre-mainnet hard audit 2026-05-30, DESIGN 4.
//
// Covers the SHARED circuit-set-hash util (deploy-time == boot-time over the
// same fixture, determinism, hard-fail) and the agent boot verifyAgainstRegistry
// behaviour (orchestrator mismatch, circuitSetHash mismatch, NoActiveRelease,
// happy path) with a mocked registry reader.

import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

import {
  computeCircuitSetHash,
  loadCircuitManifest,
  computeLocalCircuitSetHash,
  readCeremonyMarker,
  resolveCircuitManifestPath,
  type CircuitManifest,
} from "../src/circuit-set-hash.js";
import {
  verifyAgainstRegistry,
  evaluateBootReleasePolicy,
  NO_ACTIVE_RELEASE_HINT,
  type RegistryReader,
} from "../src/registry-verify.js";

// ---------------------------------------------------------------- fixtures

// Mirrors the real circuit-set-manifest.json shape (single-party testnet).
function makeManifest(): CircuitManifest {
  // PER-CIRCUIT ptau (provenance honesty 2026-06-08): the N=52 shuffle uses pot19,
  // elgamal_decrypt uses pot14 — distinct, and each circuit binds its OWN ptau.
  const POT19 = "0x5869c5ea70ef000000000000000000000000000000000000000000000000aaaa";
  const POT14 = "0xfc9285103c0a24e8ce5d8a575c6301c3b27690e687f0b1d3dc07410986868446";
  return {
    circuitSetId: "zk-shuffle-v3-decrypt-v2-n52",
    ptaus: [
      { path: "pot19_final.ptau", sha256: POT19 },
      { path: "pot14_final.ptau", sha256: POT14 },
    ],
    circuits: [
      {
        id: "shuffle_first_n52",
        r1cs: { sha256: "0x96f02bf5051f42be905eb45d28c26185bc80562b465aca99ad06906325d02aa9" },
        wasm: { sha256: "0xe15da64080696f13d5f3ef69554a66293015aeb83ad045e8fb6a91ea2f5dca31" },
        zkey: { sha256: "0x8ae830d9dfe0867d8c04ced136261b4f19e92749dfda14cf99091d1024987456" },
        vk: { sha256: null },
        ptau: { sha256: POT19 },
      },
      {
        id: "elgamal_decrypt",
        r1cs: { sha256: "0x64c390d6b2bbf7b03bdebabdce2851f5b1b2c8c08bd2a62f4a3b31baaaa026d7" },
        wasm: { sha256: "0x4ae3d72b90061b5d9223cb849e353d695428294e9c8b4fe244066f7ca1c6be31" },
        zkey: { sha256: "0xedccaeff3b6af86adc7631e3a2f970a623ce13e872eb4f708e039144c066768d" },
        vk: { sha256: null },
        ptau: { sha256: POT14 },
      },
    ],
    ceremony: {
      transcriptHash: null,
      multiParty: false,
      participantCount: 1,
      note: "single-party testnet ceremony — mainnet requires multi-party",
    },
  };
}

const ORCH = "0xe9abd8678b1de16bba2470bc8f728c06b8f4d35e" as const;

// ---------------------------------------------------------- circuit-set-hash

test("computeCircuitSetHash: 0x + 64 hex, deterministic across runs", () => {
  const cm = makeManifest();
  const h1 = computeCircuitSetHash(cm);
  const h2 = computeCircuitSetHash(makeManifest());
  assert.match(h1, /^0x[0-9a-f]{64}$/i);
  assert.equal(h1, h2, "identical input → identical hash");
});

test("computeCircuitSetHash: reordering circuit OBJECT keys keeps the hash stable", () => {
  const cm = makeManifest();
  // Re-serialise the first circuit with keys in a different order. Array order
  // (the canonical ordering) is unchanged, so the hash must be identical.
  const reordered: CircuitManifest = {
    ...cm,
    circuits: cm.circuits!.map((c) => ({
      zkey: c.zkey,
      vk: c.vk,
      id: c.id,
      ptau: c.ptau,
      wasm: c.wasm,
      r1cs: c.r1cs,
    })),
  };
  assert.equal(computeCircuitSetHash(reordered), computeCircuitSetHash(cm));
});

test("computeCircuitSetHash: reordering the circuits ARRAY changes the hash", () => {
  const cm = makeManifest();
  const swapped: CircuitManifest = { ...cm, circuits: [...cm.circuits!].reverse() };
  assert.notEqual(computeCircuitSetHash(swapped), computeCircuitSetHash(cm));
});

test("computeCircuitSetHash: missing a circuit ptau.sha256 HARD-FAILS (no fallback)", () => {
  // PER-CIRCUIT ptau (provenance honesty 2026-06-08) — a circuit with no recorded
  // ptau cannot bind its provenance, so the hash must HARD-FAIL.
  const cm = makeManifest();
  cm.circuits![0].ptau = { sha256: null };
  assert.throws(() => computeCircuitSetHash(cm), /shuffle_first_n52\.ptau/);
});

test("computeCircuitSetHash: missing a circuit zkey.sha256 HARD-FAILS", () => {
  const cm = makeManifest();
  cm.circuits![0].zkey = { sha256: undefined };
  assert.throws(() => computeCircuitSetHash(cm), /zkey/);
});

test("DEPLOY-TIME hash == BOOT-VERIFY hash over the same fixture file", () => {
  // The deploy script and registry-verify both go through the SAME util. Write
  // the fixture to a temp file and prove both code paths yield the same hash:
  //   deploy path:  loadCircuitManifest -> computeCircuitSetHash
  //   boot path:    computeLocalCircuitSetHash(path)
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "circuit-hash-"));
  const file = path.join(dir, "circuit-set-manifest.json");
  fs.writeFileSync(file, JSON.stringify(makeManifest()));
  try {
    const deployHash = computeCircuitSetHash(loadCircuitManifest(file));
    const bootHash = computeLocalCircuitSetHash(file);
    assert.equal(deployHash, bootHash, "deploy-time and boot-time hash must be byte-identical");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("loadCircuitManifest: absent file HARD-FAILS with an actionable message", () => {
  assert.throws(
    () => loadCircuitManifest("/no/such/circuit-set-manifest.json"),
    /not found/i,
  );
});

test("readCeremonyMarker: surfaces single-party honesty marker", () => {
  const c = readCeremonyMarker(makeManifest());
  assert.equal(c.multiParty, false);
  assert.equal(c.transcriptHash, null);
  assert.equal(c.participantCount, 1);
  assert.match(c.note ?? "", /single-party/);
});

test("resolveCircuitManifestPath: env override wins over the build-dir default", () => {
  const p = resolveCircuitManifestPath(undefined, { CIRCUIT_MANIFEST_PATH: "/x/m.json" });
  assert.equal(p, path.resolve("/x/m.json"));
  const explicit = resolveCircuitManifestPath("/y/m.json", { CIRCUIT_MANIFEST_PATH: "/x/m.json" });
  assert.equal(explicit, path.resolve("/y/m.json"), "explicit arg wins over env");
});

// the committed manifest must hash without throwing (sanity that the real file
// shape matches the util — this is the file both deploy + boot read by default)
test("the committed circuit-set-manifest.json hashes via the shared util", () => {
  const real = resolveCircuitManifestPath();
  if (!fs.existsSync(real)) {
    // build artifacts may not be present in a lint-only checkout; skip cleanly.
    return;
  }
  const h = computeLocalCircuitSetHash(real);
  assert.match(h, /^0x[0-9a-f]{64}$/i);
});

// ------------------------------------------------------- verifyAgainstRegistry

function mockReader(release: any, throwErr?: Error): RegistryReader {
  return {
    async readContract() {
      if (throwErr) throw throwErr;
      return release;
    },
  } as RegistryReader;
}

test("verifyAgainstRegistry: passes when orchestrator + circuitSetHash match", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 1n,
    semver: "0.4.4-testnet",
    circuitSetHash: localHash,
    tournamentOrchestrator: ORCH,
  });
  const res = await verifyAgainstRegistry({
    publicClient: reader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
  });
  assert.equal(res.version, 1n);
});

test("verifyAgainstRegistry: throws naming expected vs got orchestrator", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 2n,
    semver: "v",
    circuitSetHash: localHash,
    tournamentOrchestrator: "0x0000000000000000000000000000000000000001",
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: reader,
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: ORCH,
        localCircuitSetHash: localHash,
      }),
    /orchestrator MISMATCH/i,
  );
});

test("verifyAgainstRegistry: throws naming expected vs got circuitSetHash", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 3n,
    semver: "v",
    circuitSetHash: "0x" + "ab".repeat(32),
    tournamentOrchestrator: ORCH,
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: reader,
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: ORCH,
        localCircuitSetHash: localHash,
      }),
    /circuitSetHash MISMATCH/i,
  );
});

test("verifyAgainstRegistry: NoActiveRelease revert → actionable 'register a release' error", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader(null, new Error("execution reverted: NoActiveRelease()"));
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: reader,
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: ORCH,
        localCircuitSetHash: localHash,
      }),
    new RegExp(NO_ACTIVE_RELEASE_HINT.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")),
  );
});

// --------------------------------------------- D2 §3 hash cross-check (extras)

// A latest.json fixture whose bytecode/verifier hashes recompute to known values.
function makeLatestJson(): any {
  const KEYS = [
    "TournamentOrchestrator", "TableSystem", "BetSystem", "DealSystem",
    "DecryptSystem", "ShowdownSystem", "ShowdownInvoker", "HandFlowRouter",
    "CardPointLookup", "ShuffleFirst52Verifier", "ShuffleMid52Verifier",
    "ShuffleLast52Verifier", "DeckCommitVerifier", "DecryptVerifier",
    "PointsRegistry", // fun-mode (2026-07-16) — HC#11 bytecode-bound ladder
  ];
  const bytecodeHashes: Record<string, { deployedBytecodeHash: string }> = {};
  KEYS.forEach((name, i) => {
    const byte = (i + 1).toString(16).padStart(2, "0");
    bytecodeHashes[name] = { deployedBytecodeHash: "0x" + byte.repeat(32) };
  });
  return { bytecodeHashes };
}

test("verifyAgainstRegistry: bytecodeManifestHash MISMATCH HARD-FAILS", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 4n,
    semver: "v",
    circuitSetHash: localHash,
    bytecodeManifestHash: "0x" + "cd".repeat(32), // wrong
    tournamentOrchestrator: ORCH,
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: reader,
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: ORCH,
        localCircuitSetHash: localHash,
        committedLatestJson: makeLatestJson(),
      }),
    /bytecodeManifestHash MISMATCH/i,
  );
});

test("verifyAgainstRegistry: verifierSetHash MISMATCH HARD-FAILS", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  // bytecodeManifestHash absent → that assert skips; only verifierSetHash present + wrong.
  const reader = mockReader({
    version: 5n,
    semver: "v",
    circuitSetHash: localHash,
    verifierSetHash: "0x" + "ef".repeat(32), // wrong
    tournamentOrchestrator: ORCH,
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: reader,
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: ORCH,
        localCircuitSetHash: localHash,
        committedLatestJson: makeLatestJson(),
      }),
    /verifierSetHash MISMATCH/i,
  );
});

test("verifyAgainstRegistry: hash extras absent → only orchestrator+circuit asserted (soft)", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 6n,
    semver: "v",
    circuitSetHash: localHash,
    bytecodeManifestHash: "0x" + "cd".repeat(32), // wrong, but no committedLatestJson → skipped
    tournamentOrchestrator: ORCH,
  });
  const res = await verifyAgainstRegistry({
    publicClient: reader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
    // no committedLatestJson / rulesetReader → the 3 extra asserts are skipped
  });
  assert.equal(res.version, 6n);
});

// ---------------------------------------- M4 (hard audit 2026-06-03) systemAddrs
// verify EVERY env-configured system address against the active release, not just
// the orchestrator (stale-.env / rogue-contract defense-in-depth twin of NF-1).

const TABLE_A = "0x00000000000000000000000000000000000000a1";
const DEAL_A = "0x00000000000000000000000000000000000000a2";
const ROGUE = "0x00000000000000000000000000000000000000ff";

test("verifyAgainstRegistry: M4 systemAddrs match (case-insensitive) → passes", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 7n, semver: "v", circuitSetHash: localHash,
    tournamentOrchestrator: ORCH, tableSystem: TABLE_A, dealSystem: DEAL_A,
  });
  const res = await verifyAgainstRegistry({
    publicClient: reader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
    // tableSystem upper-cased to prove case-insensitive compare; betSystem unset → skipped.
    systemAddrs: { tableSystem: TABLE_A.toUpperCase(), dealSystem: DEAL_A, betSystem: undefined },
  });
  assert.equal(res.version, 7n);
});

test("verifyAgainstRegistry: M4 systemAddr mismatch HARD-FAILS naming the field", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 8n, semver: "v", circuitSetHash: localHash,
    tournamentOrchestrator: ORCH, tableSystem: TABLE_A,
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: reader,
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: ORCH,
        localCircuitSetHash: localHash,
        systemAddrs: { tableSystem: ROGUE }, // stale/rogue .env
      }),
    /tableSystem MISMATCH/i,
  );
});

test("verifyAgainstRegistry: M4 release field absent (partial read) → systemAddr skipped", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  // mock release omits tableSystem entirely → nothing to compare → no throw.
  const reader = mockReader({
    version: 9n, semver: "v", circuitSetHash: localHash,
    tournamentOrchestrator: ORCH,
  });
  const res = await verifyAgainstRegistry({
    publicClient: reader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
    systemAddrs: { tableSystem: ROGUE },
  });
  assert.equal(res.version, 9n);
});

// ---------------------------------------------------- FM-5 bound-version resolver
// (versioning research 2026-06-05 §3.2) — boot must verify against the bound
// orchestrator's OWN version (protocolVersion → getRelease), NOT "whatever is
// active now", so a RETIRED-but-audited version stays bootable for claim/resume.
// Identity is never weakened: getRelease(V).tournamentOrchestrator pins the
// canonical orchestrator for V.

const OLD_ORCH = "0x00000000000000000000000000000000000001a1" as const;
const NEW_ORCH = "0x00000000000000000000000000000000000001b2" as const;

/** Mock arbitrary-ABI client that answers protocolVersion() + getRelease(v). */
function mockVersionClient(opts: {
  protocolVersion: bigint;
  releases?: Record<string, any>;
  getReleaseError?: Error;
  protocolVersionError?: Error;
}): { readContract: (args: any) => Promise<any> } {
  return {
    async readContract(args: any) {
      if (args.functionName === "protocolVersion") {
        if (opts.protocolVersionError) throw opts.protocolVersionError;
        return opts.protocolVersion;
      }
      if (args.functionName === "getRelease") {
        if (opts.getReleaseError) throw opts.getReleaseError;
        const v = String(args.args?.[0]);
        const rel = opts.releases?.[v];
        if (!rel) throw new Error("execution reverted: UnknownVersion()");
        return rel;
      }
      throw new Error(`unexpected functionName ${args.functionName}`);
    },
  };
}

test("FM-5: bound retired version verifies against ITS release, NOT the active one", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  // Active is v2 on a DIFFERENT (new) orchestrator — getActiveRelease must NOT be
  // consulted (if it were, this would hard-fail orchestrator MISMATCH).
  const activeReader = mockReader({
    version: 2n, semver: "0.2.0", circuitSetHash: localHash,
    tournamentOrchestrator: NEW_ORCH, status: 0,
  });
  // Bound orchestrator self-reports v1; getRelease(1) → the old (Deprecated) release.
  const boundVersionClient = mockVersionClient({
    protocolVersion: 1n,
    releases: {
      "1": {
        version: 1n, semver: "0.1.0", circuitSetHash: localHash,
        tournamentOrchestrator: OLD_ORCH, status: 1, // Deprecated
      },
    },
  });
  const res = await verifyAgainstRegistry({
    publicClient: activeReader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: OLD_ORCH, // agent bound to the OLD orchestrator
    localCircuitSetHash: localHash,
    boundVersionClient,
  });
  assert.equal(res.version, 1n, "verified against the bound (old) version");
  assert.equal(res.status, 1, "status=Deprecated surfaced for the caller's banner");
});

test("FM-5: rogue orchestrator claiming a version it does NOT own → orchestrator MISMATCH", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  // A rogue orchestrator (env points at ROGUE) lies that it is protocolVersion 1.
  // getRelease(1) returns the REAL canonical orchestrator for v1 (OLD_ORCH) ≠ ROGUE
  // → identity check still fires. This is the core no-bypass property.
  const boundVersionClient = mockVersionClient({
    protocolVersion: 1n,
    releases: {
      "1": {
        version: 1n, semver: "0.1.0", circuitSetHash: localHash,
        tournamentOrchestrator: OLD_ORCH, status: 1,
      },
    },
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: mockReader({
          version: 2n, semver: "v", circuitSetHash: localHash,
          tournamentOrchestrator: NEW_ORCH, status: 0,
        }),
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: ROGUE, // rogue env orchestrator
        localCircuitSetHash: localHash,
        boundVersionClient,
      }),
    /orchestrator MISMATCH/i,
  );
});

test("FM-5: unknown bound version (getRelease reverts) → falls back to getActiveRelease", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  // Orchestrator reports v999 which is not registered → getRelease reverts → the
  // active-release path runs and still asserts orchestrator == active.orchestrator.
  const activeReader = mockReader({
    version: 2n, semver: "0.2.0", circuitSetHash: localHash,
    tournamentOrchestrator: ORCH, status: 0,
  });
  const boundVersionClient = mockVersionClient({
    protocolVersion: 999n,
    releases: {}, // getRelease(999) → UnknownVersion revert
  });
  const res = await verifyAgainstRegistry({
    publicClient: activeReader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
    boundVersionClient,
  });
  assert.equal(res.version, 2n, "fell back to the active release");
});

test("FM-5: unbound orchestrator (protocolVersion 0) → falls back to getActiveRelease", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const activeReader = mockReader({
    version: 5n, semver: "0.5.0", circuitSetHash: localHash,
    tournamentOrchestrator: ORCH, status: 0,
  });
  const boundVersionClient = mockVersionClient({ protocolVersion: 0n });
  const res = await verifyAgainstRegistry({
    publicClient: activeReader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
    boundVersionClient,
  });
  assert.equal(res.version, 5n);
});

test("FM-5: systemAddrs are verified against the BOUND (retired) version's release", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  // Bound v1 release names tableSystem=TABLE_A; a stale/rogue env tableSystem must
  // still hard-fail — the M4 defense applies to the bound version, not just active.
  const boundVersionClient = mockVersionClient({
    protocolVersion: 1n,
    releases: {
      "1": {
        version: 1n, semver: "0.1.0", circuitSetHash: localHash,
        tournamentOrchestrator: OLD_ORCH, tableSystem: TABLE_A, status: 2, // ClaimsOnly
      },
    },
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: mockReader({ version: 2n, semver: "v", circuitSetHash: localHash, tournamentOrchestrator: NEW_ORCH }),
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: OLD_ORCH,
        localCircuitSetHash: localHash,
        boundVersionClient,
        systemAddrs: { tableSystem: ROGUE },
      }),
    /tableSystem MISMATCH/i,
  );
});

test("FM-5: protocolVersion read failure → graceful fallback to getActiveRelease", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const activeReader = mockReader({
    version: 3n, semver: "0.3.0", circuitSetHash: localHash,
    tournamentOrchestrator: ORCH, status: 0,
  });
  const boundVersionClient = mockVersionClient({
    protocolVersion: 0n,
    protocolVersionError: new Error("execution reverted (no protocolVersion getter)"),
  });
  const res = await verifyAgainstRegistry({
    publicClient: activeReader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
    boundVersionClient,
  });
  assert.equal(res.version, 3n, "unreadable protocolVersion → active fallback, not a brick");
});

test("FM-5: status projected from bigint (Frozen=3n) → number 3", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const boundVersionClient = mockVersionClient({
    protocolVersion: 1n,
    releases: {
      "1": {
        version: 1n, semver: "0.1.0", circuitSetHash: localHash,
        tournamentOrchestrator: OLD_ORCH, status: 3n, // Frozen, as bigint
      },
    },
  });
  const res = await verifyAgainstRegistry({
    publicClient: mockReader({ version: 2n, semver: "v", circuitSetHash: localHash, tournamentOrchestrator: NEW_ORCH }),
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: OLD_ORCH,
    localCircuitSetHash: localHash,
    boundVersionClient,
  });
  assert.equal(res.status, 3, "bigint status normalized to number");
});

test("FM-5: getRelease returns version != requested → HARD-FAIL (inconsistent registry)", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  // Orchestrator says v1, but getRelease(1) returns a release tagged version 2 —
  // a buggy/rogue registry. Must hard-fail, NOT silently verify the wrong release
  // and NOT fall back to active (which could mask the inconsistency).
  const boundVersionClient = mockVersionClient({
    protocolVersion: 1n,
    releases: {
      "1": {
        version: 2n, semver: "0.2.0", circuitSetHash: localHash,
        tournamentOrchestrator: OLD_ORCH, status: 1,
      },
    },
  });
  await assert.rejects(
    () =>
      verifyAgainstRegistry({
        publicClient: mockReader({ version: 9n, semver: "v", circuitSetHash: localHash, tournamentOrchestrator: OLD_ORCH }),
        registryAddress: "0xreg" as `0x${string}`,
        orchestratorAddress: OLD_ORCH,
        localCircuitSetHash: localHash,
        boundVersionClient,
      }),
    /returned version 2 — inconsistent registry/i,
  );
});

test("FM-5: boundVersionClient ABSENT → uses getActiveRelease (legacy path, explicit)", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const res = await verifyAgainstRegistry({
    publicClient: mockReader({
      version: 4n, semver: "0.4.0", circuitSetHash: localHash,
      tournamentOrchestrator: ORCH, status: 0,
    }),
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
    // boundVersionClient intentionally omitted
  });
  assert.equal(res.version, 4n);
});

// ----------------------------------------- FM-5 retired-version boot policy (pure)
// The adversarial review flagged the previously-inline agent.ts policy as untested.
// evaluateBootReleasePolicy is mode-agnostic: a retired bound-version (any non-zero
// status) requires explicit AGENT_ALLOW_RETIRED, else HARD fail; Active/unknown
// proceeds. New-game entry is on-chain-blocked regardless, so this never bricks the
// exit — it forces an explicit acknowledgement for claim/resume.

test("policy: Active (status 0) → proceed, regardless of allowRetired", () => {
  assert.equal(evaluateBootReleasePolicy({ status: 0, allowRetired: false }).action, "proceed");
  assert.equal(evaluateBootReleasePolicy({ status: 0, allowRetired: true }).action, "proceed");
});

test("policy: status undefined/absent (mock/partial read) → proceed (no banner)", () => {
  assert.equal(evaluateBootReleasePolicy({ status: undefined, allowRetired: false }).action, "proceed");
});

test("policy: retired (Deprecated/ClaimsOnly/Frozen) + no AGENT_ALLOW_RETIRED → FAIL", () => {
  for (const status of [1, 2, 3]) {
    const r = evaluateBootReleasePolicy({ status, version: 1n, semver: "0.1.0", allowRetired: false });
    assert.equal(r.action, "fail", `status ${status} must hard-fail without the flag`);
    assert.match((r as any).message, /RETIRED/);
    assert.match((r as any).message, /AGENT_ALLOW_RETIRED=1/);
  }
});

test("policy: retired + AGENT_ALLOW_RETIRED=1 → warn + proceed (deliberate claim/resume)", () => {
  for (const status of [1, 2, 3]) {
    const r = evaluateBootReleasePolicy({ status, version: 1n, semver: "0.1.0", allowRetired: true });
    assert.equal(r.action, "warn", `status ${status} with the flag must proceed with a warning`);
    assert.match((r as any).message, /proceeding/i);
  }
});

test("policy: unknown out-of-range status (e.g. 5) treated as retired → FAIL without flag", () => {
  const r = evaluateBootReleasePolicy({ status: 5, version: 7n, semver: "x", allowRetired: false });
  assert.equal(r.action, "fail", "an unknown non-zero status must be treated conservatively as retired");
  assert.match((r as any).message, /status5/);
});

// ----------------------------------- Codex conditional-GO #4: rulesetHashVerified
// The fee-disclosure preflight must NOT claim "bound via rulesetHash (verified at
// boot)" when the live ruleset recompute was skipped (non-public, missing inputs).
// verifyAgainstRegistry only sets rulesetHashVerified=true when the check ACTUALLY
// ran + matched. This guards the accuracy-critical direction (no overstatement).

test("rulesetHashVerified: NOT set when ruleset inputs are absent (no overstatement)", async () => {
  const localHash = computeCircuitSetHash(makeManifest());
  const reader = mockReader({
    version: 10n, semver: "v", circuitSetHash: localHash,
    rulesetHash: "0x" + "ab".repeat(32), // present on the release...
    tournamentOrchestrator: ORCH, status: 0,
  });
  // ...but NO rulesetReader / rulesetAddrs / semver supplied → the live recompute is
  // skipped, so the flag must stay falsy (fee disclosure will say "NOT verified").
  const res = await verifyAgainstRegistry({
    publicClient: reader,
    registryAddress: "0xreg" as `0x${string}`,
    orchestratorAddress: ORCH,
    localCircuitSetHash: localHash,
  });
  assert.notEqual(res.rulesetHashVerified, true, "must not claim verified when the check was skipped");
});
