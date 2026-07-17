// registry-verify.ts — agent boot-verify against the on-chain ProtocolRegistry
// (pre-mainnet hard audit 2026-05-30, DESIGN 4 / D6-02 agent side).
//
// HC#11 versioning integrity, HC#10 clone-and-play SAFE DEFAULT:
//   The agent recomputes its LOCAL circuit-set hash from the committed
//   circuit-set-manifest.json (via the SHARED circuit-set-hash util — same
//   algorithm + same manifest source the deploy script registers with). If a
//   ProtocolRegistry is configured AND an Active release is readable, it asserts
//   the registered circuitSetHash + tournamentOrchestrator address match local
//   and FAILS LOUD on mismatch (so a clone cannot silently play against
//   artifacts that do not match the audited on-chain release). If no registry
//   is configured or no Active release exists, it LOGS and continues — it must
//   NEVER brick a local/testnet clone whose deploy is unregistered.
//
// The on-chain read is wrapped by the caller in withReadRetry (Arc RPC
// eventual-consistency); this module stays pure-ish (takes an injected
// publicClient) so it is unit-testable with a mock client.

import { type Address, type Hex } from "viem";
import { computeLocalCircuitSetHash } from "./circuit-set-hash.js";
import {
  computeBytecodeManifestHash,
  computeVerifierSetHash,
  readContractConstants,
  computeRulesetHash,
  type RulesetAddrs,
} from "./release-hashes.js";

export { computeLocalCircuitSetHash };

/** The full ProtocolRelease tuple components — shared by getActiveRelease AND
 *  getRelease(version) so both reads decode to the identical struct shape (FM-5
 *  resolves the BOUND version's release via getRelease, not just the active one). */
const RELEASE_TUPLE_COMPONENTS = [
  { name: "version", type: "uint64" },
  { name: "semver", type: "string" },
  { name: "registeredAt", type: "uint64" },
  { name: "rulesetHash", type: "bytes32" },
  { name: "circuitSetHash", type: "bytes32" },
  { name: "verifierSetHash", type: "bytes32" },
  { name: "bytecodeManifestHash", type: "bytes32" },
  { name: "ceremonyTranscriptHash", type: "bytes32" },
  { name: "tournamentOrchestrator", type: "address" },
  { name: "tableSystem", type: "address" },
  { name: "betSystem", type: "address" },
  { name: "dealSystem", type: "address" },
  { name: "decryptSystem", type: "address" },
  { name: "showdownSystem", type: "address" },
  { name: "showdownInvoker", type: "address" },
  { name: "handFlowRouter", type: "address" },
  { name: "cardPointLookup", type: "address" },
  { name: "shuffleFirstVerifier", type: "address" },
  { name: "shuffleMidVerifier", type: "address" },
  { name: "shuffleLastVerifier", type: "address" },
  { name: "deckCommitVerifier", type: "address" },
  { name: "decryptVerifier", type: "address" },
  { name: "feePolicy", type: "address" },
  { name: "rulesetRegistry", type: "address" },
  { name: "status", type: "uint8" },
] as const;

/** Minimal ABI fragment for the registry reads the boot-verify needs. */
export const REGISTRY_VERIFY_ABI = [
  {
    type: "function",
    name: "getActiveRelease",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "tuple", components: RELEASE_TUPLE_COMPONENTS }],
  },
] as const;

/**
 * FM-5 (versioning research 2026-06-05 §3.2) — per-version release lookup. After
 * a version upgrade the previous orchestrator is auto-flipped Active→Deprecated,
 * so getActiveRelease() points at the NEW orchestrator. An agent legitimately
 * bound to the OLD orchestrator (claim/resume) must verify against ITS OWN
 * version's release, fetched here by version, instead of being hard-failed for
 * "mismatching active". UnknownVersion reverts for an unregistered version.
 */
export const REGISTRY_RELEASE_ABI = [
  {
    type: "function",
    name: "getRelease",
    stateMutability: "view",
    inputs: [{ name: "version", type: "uint64" }],
    outputs: [{ type: "tuple", components: RELEASE_TUPLE_COMPONENTS }],
  },
] as const;

/** FM-5 — the orchestrator self-reports its immutable protocolVersion. Used to
 *  resolve WHICH release to verify against. A rogue orchestrator can lie here,
 *  but getRelease(version).tournamentOrchestrator pins the CANONICAL orchestrator
 *  for that version, so the orchestrator-match assert below still catches it. */
export const ORCH_VERSION_ABI = [
  {
    type: "function",
    name: "protocolVersion",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "uint64" }],
  },
] as const;

export interface ActiveRelease {
  version: bigint;
  semver: string;
  circuitSetHash: Hex;
  tournamentOrchestrator: Hex;
}

/**
 * D3 (audit 2026-05-30) — the full address projection of the active release.
 * The getActiveRelease ABI tuple already decodes every contract address; the
 * tx-whitelist builder folds all non-zero fields into the signer allow-list so
 * the canonical, audited on-chain release is the source of truth (HC#11). Every
 * field is optional because the read shape is permissive for mock test readers.
 */
export interface FullActiveRelease extends ActiveRelease {
  // D2 §3 — the three additional integrity hashes (recomputed + asserted at boot
  // when the hash-verify extras are provided).
  rulesetHash?: Hex;
  verifierSetHash?: Hex;
  bytecodeManifestHash?: Hex;
  tableSystem?: Hex;
  betSystem?: Hex;
  dealSystem?: Hex;
  decryptSystem?: Hex;
  showdownSystem?: Hex;
  showdownInvoker?: Hex;
  handFlowRouter?: Hex;
  cardPointLookup?: Hex;
  shuffleFirstVerifier?: Hex;
  shuffleMidVerifier?: Hex;
  shuffleLastVerifier?: Hex;
  deckCommitVerifier?: Hex;
  decryptVerifier?: Hex;
  feePolicy?: Hex;
  rulesetRegistry?: Hex;
  /** FM-5 — lifecycle status (0=Active, 1=Deprecated, 2=ClaimsOnly, 3=Frozen).
   *  Undefined when read from a partial/mock release that omits the field. The
   *  caller uses this to surface a LOUD "bound to a RETIRED version" banner
   *  (claim/resume only) without bricking boot — escrow is never stranded. */
  status?: number;
  /** Codex conditional-GO #4 — true ONLY when the LIVE rulesetHash recompute
   *  actually ran AND matched this boot (all of rulesetHash + rulesetReader +
   *  rulesetAddrs + chainId + semver were supplied). The fee-disclosure preflight
   *  reads this so it never claims "bound via rulesetHash (verified at boot)" when
   *  the check was skipped (non-public, missing inputs) — HC#9 no-paper-claims. */
  rulesetHashVerified?: boolean;
}

/**
 * Minimal contract-read surface so this module is testable with a mock. A real
 * viem PublicClient satisfies this shape via `readContract`. The address fields
 * beyond the original four are optional so a mock that returns only the core
 * four (registry-verify.test.ts) still type-checks.
 */
export interface RegistryReader {
  readContract(args: {
    address: Hex;
    abi: typeof REGISTRY_VERIFY_ABI;
    functionName: "getActiveRelease";
  }): Promise<{
    version: bigint;
    semver: string;
    circuitSetHash: Hex;
    rulesetHash?: Hex;
    verifierSetHash?: Hex;
    bytecodeManifestHash?: Hex;
    tournamentOrchestrator: Hex;
    tableSystem?: Hex;
    betSystem?: Hex;
    dealSystem?: Hex;
    decryptSystem?: Hex;
    showdownSystem?: Hex;
    showdownInvoker?: Hex;
    handFlowRouter?: Hex;
    cardPointLookup?: Hex;
    shuffleFirstVerifier?: Hex;
    shuffleMidVerifier?: Hex;
    shuffleLastVerifier?: Hex;
    deckCommitVerifier?: Hex;
    decryptVerifier?: Hex;
    feePolicy?: Hex;
    rulesetRegistry?: Hex;
    status?: number;
  }>;
}

/**
 * D2 §3 — extra inputs for the THREE additional hash asserts (rulesetHash +
 * verifierSetHash + bytecodeManifestHash). All optional so the mock-reader unit
 * tests (which exercise only orchestrator + circuitSetHash) keep type-checking.
 * When `committedLatestJson` is supplied, bytecode/verifier hashes are recomputed
 * from the clone's committed manifest and HARD-asserted. When `rulesetAddrs` +
 * `rulesetReader` are supplied, the rulesetHash is recomputed from LIVE on-chain
 * constant reads (the strongest D1↔D2 cross-check: proves the contracts the agent
 * will transact against enforce the registered rules).
 */
export interface HashVerifyExtras {
  /** Parsed committed latest.json (carries `bytecodeHashes`). */
  committedLatestJson?: any;
  /** The 5 system addresses for the live ruleset constant reads. */
  rulesetAddrs?: RulesetAddrs;
  /** Full viem PublicClient (arbitrary-ABI readContract) for the live reads. */
  rulesetReader?: { readContract: (args: any) => Promise<any> };
  /** Chain id + semver the rulesetHash binds (must match the deploy script). */
  chainId?: number;
  semver?: string;
}

/** M4 (hard audit 2026-06-03) — the 13 non-orchestrator system contract fields
 *  the agent may have in its .env. Keyed by the release-struct field name so a
 *  provided entry is compared 1:1 against the active release. */
export type SystemAddrField =
  | "tableSystem" | "betSystem" | "dealSystem" | "decryptSystem"
  | "showdownSystem" | "showdownInvoker" | "handFlowRouter" | "cardPointLookup"
  | "shuffleFirstVerifier" | "shuffleMidVerifier" | "shuffleLastVerifier"
  | "deckCommitVerifier" | "decryptVerifier";

export interface VerifyArgs extends HashVerifyExtras {
  publicClient: RegistryReader;
  registryAddress: Hex;
  orchestratorAddress: Hex;
  localCircuitSetHash: Hex;
  /**
   * M4 (hard audit 2026-06-03) — the env-configured system contract addresses
   * (keyed by release-struct field) the agent will transact with / whitelist.
   * When provided, EACH set entry is HARD-asserted == the active release's same
   * field, so a stale .env pointing at a rogue system contract is caught at boot
   * (runtime defense-in-depth twin of the on-chain NF-1 canonical-table gate).
   * Orchestrator is verified separately via `orchestratorAddress`. Unset / empty
   * entries are skipped (no env => no conflict).
   */
  systemAddrs?: Partial<Record<SystemAddrField, string | undefined>>;
  /**
   * FM-5 (versioning research 2026-06-05 §3.2) — OPTIONAL arbitrary-ABI client to
   * resolve the bound orchestrator's OWN protocol version (`protocolVersion()`)
   * and that version's release (`getRelease(version)`), so a RETIRED but audited
   * release is verified against ITS release rather than the active one. This is
   * what lets an agent boot to CLAIM/RESUME from a version that was deprecated by
   * a later upgrade — without it, getActiveRelease() would hard-fail the
   * orchestrator-match and brick the exit (stranded funds at the runtime layer).
   * When omitted (legacy callers / unit mocks) OR the orchestrator is not
   * registry-bound (protocolVersion 0) OR its version is unknown to this registry,
   * verification falls back to getActiveRelease (identity is never weakened — the
   * active path still HARD-asserts orchestrator == active.orchestrator).
   */
  boundVersionClient?: { readContract: (args: any) => Promise<any> };
  /** Optional logger; defaults to no-op. */
  log?: (line: string) => void;
}

/** Error message fragment used by the test + by humans to recognise the cause. */
export const NO_ACTIVE_RELEASE_HINT =
  "no Active release registered — run deploy-protocol-registry.ts";

/**
 * Read the Active release and assert local artifacts match it. Throws an
 * actionable Error on mismatch (artifact/orchestrator) or when no Active
 * release is registered. Returns the matched release on success.
 */
export async function verifyAgainstRegistry(args: VerifyArgs): Promise<FullActiveRelease> {
  const { publicClient, registryAddress, orchestratorAddress, localCircuitSetHash } = args;
  const log = args.log ?? (() => {});

  // D3 — project the FULL address struct (the ABI already decoded it) so the
  // boot whitelist builder can reuse this single read instead of a 2nd RPC.
  const projectRelease = (r: any): FullActiveRelease => ({
    version: r.version,
    semver: r.semver,
    circuitSetHash: r.circuitSetHash,
    rulesetHash: r.rulesetHash,
    verifierSetHash: r.verifierSetHash,
    bytecodeManifestHash: r.bytecodeManifestHash,
    tournamentOrchestrator: r.tournamentOrchestrator,
    tableSystem: r.tableSystem,
    betSystem: r.betSystem,
    dealSystem: r.dealSystem,
    decryptSystem: r.decryptSystem,
    showdownSystem: r.showdownSystem,
    showdownInvoker: r.showdownInvoker,
    handFlowRouter: r.handFlowRouter,
    cardPointLookup: r.cardPointLookup,
    shuffleFirstVerifier: r.shuffleFirstVerifier,
    shuffleMidVerifier: r.shuffleMidVerifier,
    shuffleLastVerifier: r.shuffleLastVerifier,
    deckCommitVerifier: r.deckCommitVerifier,
    decryptVerifier: r.decryptVerifier,
    feePolicy: r.feePolicy,
    rulesetRegistry: r.rulesetRegistry,
    status:
      typeof r.status === "number"
        ? r.status
        : typeof r.status === "bigint"
          ? Number(r.status)
          : undefined,
  });

  let release: FullActiveRelease | undefined;
  // FM-5 — a getRelease(V) whose decoded .version != V signals a buggy/rogue
  // registry; we must NOT silently verify against an inconsistent release, and we
  // must NOT swallow it into the active-release fallback (which could mask the
  // inconsistency). Captured here, thrown HARD after the resolve block.
  let boundVersionInconsistency: string | undefined;

  // FM-5 (versioning research 2026-06-05 §3.2) — resolve the release for the
  // orchestrator's OWN protocol version, NOT "whatever is active now". Registering
  // vN+1 auto-flips vN Active→Deprecated, so getActiveRelease() then points at the
  // NEW orchestrator and would HARD-fail any agent legitimately bound to the old
  // one — bricking claim/resume on a retired version (stranded funds at the runtime
  // layer). Verifying against the bound version's release closes that gap WITHOUT
  // weakening identity: getRelease(V) returns the registry's CANONICAL orchestrator
  // for V, so a rogue orchestrator that merely *claims* protocolVersion=V still
  // fails the orchestrator-match assert below. New-game ENTRY stays gated on-chain
  // (createTournament → isReadyForNewGamesFor reverts on non-Active), so allowing a
  // retired version to BOOT never lets it open new escrow.
  if (args.boundVersionClient) {
    try {
      const verRaw = await args.boundVersionClient.readContract({
        address: orchestratorAddress,
        abi: ORCH_VERSION_ABI,
        functionName: "protocolVersion",
      });
      const ver = typeof verRaw === "bigint" ? verRaw : BigInt(verRaw ?? 0);
      if (ver > 0n) {
        const r = await args.boundVersionClient.readContract({
          address: registryAddress,
          abi: REGISTRY_RELEASE_ABI,
          functionName: "getRelease",
          args: [ver],
        });
        const projected = projectRelease(r);
        // Defense-in-depth: the real registry guarantees getRelease(V).version == V
        // (or reverts UnknownVersion). A mismatch means an inconsistent/rogue
        // registry — fail HARD rather than verify against the wrong release.
        if (projected.version !== undefined && BigInt(projected.version) !== ver) {
          boundVersionInconsistency =
            `getRelease(${ver}) returned version ${projected.version} — inconsistent registry; ` +
            `refusing to verify against a release that does not match the requested version.`;
        } else {
          release = projected;
          log(
            `bound-version resolve OK — orchestrator self-reports protocol v${ver}; ` +
              `verifying against its release (status=${release.status ?? "?"})`,
          );
        }
      }
    } catch (e) {
      // protocolVersion unreadable (legacy/unbound orchestrator) OR getRelease
      // reverts UnknownVersion (orchestrator's version not in THIS registry). Fall
      // through to the active-release path — which still HARD-asserts orchestrator
      // == active.orchestrator, so identity is never weakened.
      log(
        `bound-version resolve skipped (${((e as Error)?.message ?? String(e)).split("\n")[0]}); ` +
          `falling back to getActiveRelease`,
      );
    }
  }

  if (boundVersionInconsistency) {
    throw new Error(`[registry-verify] ${boundVersionInconsistency}`);
  }

  if (!release) {
    try {
      const r = await publicClient.readContract({
        address: registryAddress,
        abi: REGISTRY_VERIFY_ABI,
        functionName: "getActiveRelease",
      });
      release = projectRelease(r);
    } catch (e) {
      const msg = (e as Error)?.message ?? String(e);
      // ProtocolRegistry reverts NoActiveRelease() when latestVersion==0 or the
      // latest release is not Active. Surface an actionable message instead of an
      // opaque revert.
      if (/noactiverelease/i.test(msg) || /no active release/i.test(msg)) {
        throw new Error(
          `[registry-verify] ${NO_ACTIVE_RELEASE_HINT} ` +
            `(registry ${registryAddress} has no Active release). Original: ${msg}`,
        );
      }
      throw new Error(`[registry-verify] getActiveRelease read failed: ${msg}`);
    }
  }

  // Both resolution paths either assigned `release` or threw; this guard narrows
  // the type and is unreachable in practice.
  if (!release) throw new Error("[registry-verify] internal: release unresolved");

  const gotOrch = release.tournamentOrchestrator.toLowerCase();
  const wantOrch = orchestratorAddress.toLowerCase();
  if (gotOrch !== wantOrch) {
    throw new Error(
      `[registry-verify] orchestrator MISMATCH vs release ` +
        `v${release.version} (${release.semver}):\n` +
        `  registered: ${release.tournamentOrchestrator}\n` +
        `  local POKER_ORCHESTRATOR: ${orchestratorAddress}\n` +
        `Fix: update POKER_ORCHESTRATOR to the registered address, or fetch the ` +
        `deployment matching the release.`,
    );
  }

  // M4 (hard audit 2026-06-03) — verify EVERY env-configured system address
  // against the active release, not just the orchestrator. A stale .env pointing
  // at a rogue table/deal/decrypt/verifier contract would otherwise pass boot and
  // the agent would whitelist + transact with it. This is the runtime
  // defense-in-depth twin of the on-chain NF-1 canonical-table gate. A MISMATCH
  // is never legitimate (we only reach here when a registry + Active release is
  // configured), so it is ALWAYS a HARD fail. Unset env entries are skipped (no
  // env => no conflict); a release field absent from a partial/mock read is also
  // skipped (nothing to compare).
  if (args.systemAddrs) {
    for (const [field, envAddr] of Object.entries(args.systemAddrs)) {
      if (!envAddr) continue;
      const registered = (release as unknown as Record<string, unknown>)[field] as string | undefined;
      if (!registered) continue;
      if (envAddr.toLowerCase() !== registered.toLowerCase()) {
        throw new Error(
          `[registry-verify] ${field} MISMATCH vs active release ` +
            `v${release.version} (${release.semver}):\n` +
            `  registered: ${registered}\n` +
            `  local env:  ${envAddr}\n` +
            `Your .env points at a system contract that is NOT in the active release. ` +
            `Update the system address env to the registered value, or fetch the ` +
            `deployment matching the active release. Refusing to transact against a ` +
            `non-canonical contract set.`,
        );
      }
    }
  }

  const gotHash = release.circuitSetHash.toLowerCase();
  const wantHash = localCircuitSetHash.toLowerCase();
  if (gotHash !== wantHash) {
    throw new Error(
      `[registry-verify] circuitSetHash MISMATCH vs active release ` +
        `v${release.version} (${release.semver}):\n` +
        `  registered: ${release.circuitSetHash}\n` +
        `  local:      ${localCircuitSetHash}\n` +
        `Your local ZK circuits do not match the active on-chain release. The verifying\n` +
        `artifacts are ceremony-bound — a local recompile will NOT reproduce the on-chain\n` +
        `verifier key. Obtain the artifact bundle for release v${release.version} (release\n` +
        `assets / docs/DEPLOYMENT.md), point ZK_ARTIFACTS_DIR / CIRCUIT_MANIFEST_PATH at it, ` +
        `or use the committed manifest that matches the active release.`,
    );
  }

  // D2 §3 — THREE additional integrity asserts. Each runs only when its inputs
  // are supplied (so the mock-reader unit tests stay green). Every recompute uses
  // the SHARED src/release-hashes.ts so deploy ⇄ boot ⇄ doctor never drift.
  if (args.committedLatestJson) {
    // bytecodeManifestHash — recomputed from the clone's committed latest.json.
    if (release.bytecodeManifestHash) {
      const localBytecode = computeBytecodeManifestHash(args.committedLatestJson);
      if (localBytecode.toLowerCase() !== release.bytecodeManifestHash.toLowerCase()) {
        throw new Error(
          `[registry-verify] bytecodeManifestHash MISMATCH vs active release ` +
            `v${release.version} (${release.semver}):\n` +
            `  registered: ${release.bytecodeManifestHash}\n` +
            `  local:      ${localBytecode}\n` +
            `Your committed latest.json bytecode-hash manifest does not match the on-chain ` +
            `release. Fetch the deployment matching the active release.`,
        );
      }
    }
    // verifierSetHash — recomputed from the same committed manifest.
    if (release.verifierSetHash) {
      const localVerifier = computeVerifierSetHash(args.committedLatestJson);
      if (localVerifier.toLowerCase() !== release.verifierSetHash.toLowerCase()) {
        throw new Error(
          `[registry-verify] verifierSetHash MISMATCH vs active release ` +
            `v${release.version} (${release.semver}):\n` +
            `  registered: ${release.verifierSetHash}\n` +
            `  local:      ${localVerifier}\n` +
            `Your committed ZK verifier bytecode hashes do not match the on-chain release.`,
        );
      }
    }
  }
  // rulesetHash — recomputed from LIVE on-chain constant reads (proves the
  // contracts the agent will transact against enforce the registered rules).
  if (
    release.rulesetHash &&
    args.rulesetReader &&
    args.rulesetAddrs &&
    typeof args.chainId === "number" &&
    typeof args.semver === "string"
  ) {
    const rc = await readContractConstants(args.rulesetReader as any, args.rulesetAddrs);
    const localRuleset = computeRulesetHash(rc, args.chainId, args.semver);
    if (localRuleset.toLowerCase() !== release.rulesetHash.toLowerCase()) {
      throw new Error(
        `[registry-verify] rulesetHash MISMATCH vs active release ` +
          `v${release.version} (${release.semver}):\n` +
          `  registered: ${release.rulesetHash}\n` +
          `  local (live constants): ${localRuleset}\n` +
          `The contracts the agent will transact against enforce a ruleset that does NOT ` +
          `match the registered hash (wrong/old contract addresses in env, or a drifted ` +
          `constant). Refusing to play against an unverified ruleset.`,
      );
    }
    // B1 (Codex gpt-5.6-sol 2026-07-16) — freeMode COHERENCE. The bytecodeManifestHash
    // key set (whether PointsRegistry is bound) is chosen from the committed
    // latest.json.config.freeMode, whereas rulesetHash binds the LIVE
    // orchestrator.freeMode (rc.freeMode, just read above). A mismatch means the
    // manifest's membership is decoupled from the deployed contract (a free-mode
    // orchestrator shipping a paid-shaped manifest that OMITS the PointsRegistry, so a
    // swapped ladder would be unbound). Refuse to boot against it. (doctor additionally
    // verifies orchestrator.pointsRegistry() identity — the operator gate.)
    if (args.committedLatestJson) {
      const liveFree = (rc as { freeMode?: boolean }).freeMode;
      const cfg = (args.committedLatestJson as { config?: { freeMode?: boolean } })?.config;
      const localFree = cfg?.freeMode !== false; // absent/true ⇒ free
      if (liveFree !== undefined && liveFree !== localFree) {
        throw new Error(
          `[registry-verify] freeMode COHERENCE MISMATCH: live orchestrator.freeMode=${liveFree} ` +
            `≠ committed latest.json.config.freeMode=${cfg?.freeMode}. The bytecode manifest's ` +
            `membership is decoupled from the deployed contract (B1). Refusing to play.`,
        );
      }
      // B1 round-2 (Codex gpt-5.6-sol 2026-07-17) — the agent ALSO verifies the live
      // PointsRegistry identity + version binding at boot (must not trust that the
      // operator ran doctor). Runs only in free mode with a manifest ladder address
      // present (skips generic/non-free fixtures). A ladder bound to the wrong
      // (registry, version) passes bytecode checks yet rejects every award → silent zero.
      const manPR = (args.committedLatestJson as { contracts?: { POKER_POINTS_REGISTRY?: string } })?.contracts?.POKER_POINTS_REGISTRY;
      if (liveFree && manPR && /^0x[a-fA-F0-9]{40}$/.test(manPR) && args.rulesetReader && args.rulesetAddrs) {
        const reader = args.rulesetReader as { readContract: (a: unknown) => Promise<unknown> };
        const orch = args.rulesetAddrs.tournamentOrchestrator;
        const IMM = [
          { type: "function", name: "pointsRegistry", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
          { type: "function", name: "protocolVersion", stateMutability: "view", inputs: [], outputs: [{ type: "uint64" }] },
        ];
        const livePR = (await reader.readContract({ address: orch, abi: IMM, functionName: "pointsRegistry" })) as string;
        if (livePR.toLowerCase() !== manPR.toLowerCase()) {
          throw new Error(
            `[registry-verify] pointsRegistry IDENTITY MISMATCH: live orchestrator.pointsRegistry()=${livePR} ` +
              `≠ committed POKER_POINTS_REGISTRY=${manPR} (B1). Refusing to play.`,
          );
        }
        const [prVer, orchVer] = await Promise.all([
          reader.readContract({ address: livePR as `0x${string}`, abi: IMM, functionName: "protocolVersion" }) as Promise<bigint>,
          reader.readContract({ address: orch, abi: IMM, functionName: "protocolVersion" }) as Promise<bigint>,
        ]);
        if (prVer !== orchVer) {
          throw new Error(
            `[registry-verify] PointsRegistry bound to the WRONG version (${prVer} != orchestrator ${orchVer}) — ` +
              `every fun-mode award would revert at the canonical-writer gate → silent zero (B1). Refusing to play.`,
          );
        }
      }
    }
    // Codex conditional-GO #4 (HC#9 no-paper-claims) — record that the rulesetHash
    // was ACTUALLY recomputed + matched this boot. The fee-disclosure preflight must
    // only claim "bound via rulesetHash (verified at boot)" when this ran; in
    // non-public mode some inputs may be absent and the check above is skipped, in
    // which case `activeRelease !== undefined` alone would OVERSTATE verification.
    release.rulesetHashVerified = true;
  }

  const STATUS_NAMES = ["Active", "Deprecated", "ClaimsOnly", "Frozen"];
  const statusLabel =
    typeof release.status === "number"
      ? STATUS_NAMES[release.status] ?? `status${release.status}`
      : "Active?";
  log(
    `registry verify OK — local circuitSet + orchestrator + system addrs match ` +
      `release v${release.version} (${release.semver}) status=${statusLabel}`,
  );
  return release;
}

/** FM-5 — the boot decision for a verified release's lifecycle STATUS. */
export type BootReleaseAction =
  | { action: "proceed" }
  | { action: "warn"; message: string }
  | { action: "fail"; message: string };

/**
 * FM-5 (versioning research 2026-06-05 §3.2) — RETIRED-version boot policy, pure +
 * unit-tested (the adversarial review flagged the previously-inline agent.ts logic
 * as untested + too soft in non-public mode).
 *
 * The integrity verification (verifyAgainstRegistry) already ran against the BOUND
 * orchestrator's OWN version, so a Deprecated/ClaimsOnly/Frozen but audited release
 * verifies clean and `status` tells us it is retired. New-game ENTRY is gated
 * on-chain (createTournament → isReadyForNewGamesFor reverts on non-Active), so a
 * retired version can never open NEW escrow — and claim/refund/resume read NO
 * registry status (proven by VersioningExitInvariant.t.sol). Therefore:
 *
 *   • status Active (0) or unknown/absent (mock/partial read) → proceed silently.
 *   • status retired (any non-zero, incl. out-of-range) → require an EXPLICIT
 *     AGENT_ALLOW_RETIRED acknowledgement. With it: LOUD banner + proceed (a
 *     deliberate CLAIM/RESUME). Without it: HARD fail with an actionable message.
 *
 * This makes a stale-env PLAY mistake a HARD stop in BOTH public and non-public
 * mode (a retired bound-version is never a legitimate play state — entry is
 * on-chain-blocked regardless), while a deliberate exit is one documented opt-in —
 * never a silent value-play on a retired version (HC#9), never a stranded-funds
 * brick (FM-5). It deliberately does NOT depend on AGENT_PUBLIC_MODE.
 */
export function evaluateBootReleasePolicy(args: {
  status: number | undefined;
  version?: bigint | number;
  semver?: string;
  allowRetired: boolean;
}): BootReleaseAction {
  const { status } = args;
  if (typeof status !== "number" || status === 0) return { action: "proceed" };
  const STATUS_NAMES = ["Active", "Deprecated", "ClaimsOnly", "Frozen"];
  const sName = STATUS_NAMES[status] ?? `status${status}`;
  const banner =
    `bound to RETIRED protocol v${args.version ?? "?"} (${args.semver ?? "?"}) status=${sName}: ` +
    `new tournaments are DISABLED on-chain for this version (claim/refund/resume/finish-in-progress only). ` +
    `If you meant to PLAY for value, your env is STALE — switch to the active release. ` +
    `If you are CLAIMING/RESUMING from this version, set AGENT_ALLOW_RETIRED=1 to proceed.`;
  if (args.allowRetired) {
    return { action: "warn", message: `${banner} (AGENT_ALLOW_RETIRED=1 — proceeding.)` };
  }
  return { action: "fail", message: banner };
}
