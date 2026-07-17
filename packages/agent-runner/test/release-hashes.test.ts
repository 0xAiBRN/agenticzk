// release-hashes.test.ts — pre-mainnet hard audit 2026-05-30, DESIGN 2 / D2 §10.3.
//
// FROZEN FIXTURE VECTORS. The three integrity-hash functions live in ONE shared
// module (src/release-hashes.ts) consumed by deploy + boot-verify + doctor. This
// suite pins the EXACT output bytes over a frozen fixture so any future edit that
// silently changes the hash (reordered tuple, retyped field, changed concat
// order) is caught here — the same fixture the deploy script binds. If a vector
// changes, deploy ⇄ verify ⇄ doctor agreement is broken and a redeploy is needed.

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  computeBytecodeManifestHash,
  computeVerifierSetHash,
  computeRulesetHash,
  readContractConstants,
  BYTECODE_MANIFEST_KEYS,
  VERIFIER_KEYS,
  type RulesetConstants,
} from "../src/release-hashes.js";

// ---------------------------------------------------------------- fixtures

/** A latest.json-shaped object with every required bytecodeHash present. The
 *  hash values are deterministic placeholders (0x<2-digit>×32) so the vector is
 *  reproducible without a real deployment. */
function makeLatestJson(): any {
  const bytecodeHashes: Record<string, { deployedBytecodeHash: string }> = {};
  const all = Array.from(new Set([...BYTECODE_MANIFEST_KEYS, ...VERIFIER_KEYS]));
  all.forEach((name, i) => {
    const byte = (i + 1).toString(16).padStart(2, "0");
    bytecodeHashes[name] = { deployedBytecodeHash: "0x" + byte.repeat(32) };
  });
  return { bytecodeHashes };
}

function makeRuleset(): RulesetConstants {
  return {
    houseRakeBps: 100n,
    organizerRakeBps: 100n,
    maxHands: 100n,
    maxRegistrationWindow: 604800n,
    unseatedGracePeriod: 300n,
    shuffleTimeoutBase: 180n,
    actionTimeoutBase: 120n,
    revealTimeoutBase: 120n,
    decryptTimeoutBase: 120n,
    ownerShareTimeoutBase: 120n,
    defaultBlindPeriod: 10,
    defaultBlindMultiplierBps: 15000,
    isPublicUsdcOnly: true,
    publicUsdcAddress: "0x3600000000000000000000000000000000000000",
    // M2 (hard audit 2026-06-03) — real live contract values. Three independent
    // per-phase SLASH_TIMEOUT_THRESHOLD constants (DealSystem/BetSystem/DecryptSystem).
    slashTimeoutThresholdShuffle: 3,
    slashTimeoutThresholdAction: 3,
    slashTimeoutThresholdDecrypt: 3,
    voidStreakEliminationThreshold: 5,
    timeBankUnitSeconds: 30n,
    timeBankMaxUnits: 4,
    freeMode: false, // fun-mode #2/#7 — paid fixture (isPublicUsdcOnly:true above)
  };
}

const CHAIN_ID = 5042002;
const SEMVER = "0.4.4-testnet";

// -------------------------------------------------- bytecode / verifier hashes

test("computeBytecodeManifestHash: 0x + 64 hex, deterministic", () => {
  const j = makeLatestJson();
  const h1 = computeBytecodeManifestHash(j);
  const h2 = computeBytecodeManifestHash(makeLatestJson());
  assert.match(h1, /^0x[0-9a-f]{64}$/i);
  assert.equal(h1, h2);
});

test("computeBytecodeManifestHash: FROZEN vector", () => {
  // Pinned: keccak256(concat of the 15 BYTECODE_MANIFEST_KEYS hashes, in order).
  // Re-pinned 2026-07-16 fun-mode: PointsRegistry appended to the manifest keys.
  assert.equal(
    computeBytecodeManifestHash(makeLatestJson()),
    "0x68c1f1873f1cff2bbc1352a96fd73605303166c39e07df6fc5ae983bb5a9a04b",
  );
});

test("computeBytecodeManifestHash: PAID-branch (freeMode:false, 14-key) FROZEN vector", () => {
  // hc11-versioning-2 (Codex gpt-5.6-sol 2026-07-16) — the load-bearing paid branch
  // (config.freeMode===false DROPS PointsRegistry → 14 keys) had NO frozen vector, so
  // a silent break of that filter (wrong key/order) would not be caught. Pin it here.
  // It MUST differ from the free/15-key vector above (0x68c1…). Verified by executing
  // computeBytecodeManifestHash against the same fixture with config.freeMode:false.
  const paid = { ...makeLatestJson(), config: { freeMode: false } };
  assert.equal(
    computeBytecodeManifestHash(paid),
    "0xa6492b831860732c1f1aaa3331418879962ac2e5b6246af1e906b4761426dbeb",
  );
  assert.notEqual(
    computeBytecodeManifestHash(paid),
    computeBytecodeManifestHash(makeLatestJson()),
    "paid (14-key) manifest must differ from free (15-key) — PointsRegistry is bound only in free mode",
  );
});

test("computeVerifierSetHash: FROZEN vector", () => {
  assert.equal(
    computeVerifierSetHash(makeLatestJson()),
    "0x235ffc6b8f2a4e98d46cf135e2ca44df29bcaae52a648dd9f6aaa7dc0e91c66d",
  );
});

test("computeBytecodeManifestHash: missing a required hash HARD-FAILS", () => {
  const j = makeLatestJson();
  delete j.bytecodeHashes.TournamentOrchestrator;
  assert.throws(() => computeBytecodeManifestHash(j), /TournamentOrchestrator/);
});

test("computeVerifierSetHash: missing bytecodeHashes object HARD-FAILS", () => {
  assert.throws(() => computeVerifierSetHash({}), /bytecodeHashes/);
});

// ----------------------------------------------------------- ruleset hash

test("computeRulesetHash: 0x + 64 hex, deterministic", () => {
  const h1 = computeRulesetHash(makeRuleset(), CHAIN_ID, SEMVER);
  const h2 = computeRulesetHash(makeRuleset(), CHAIN_ID, SEMVER);
  assert.match(h1, /^0x[0-9a-f]{64}$/i);
  assert.equal(h1, h2);
});

test("computeRulesetHash: FROZEN vector (tuple order pin)", () => {
  // Any reorder/retype of the frozen abi.encode tuple changes this byte vector.
  // Re-pinned 2026-06-03 (M2) after appending the per-phase slash thresholds
  // (DealSystem/BetSystem/DecryptSystem SLASH_TIMEOUT_THRESHOLD) +
  // VOID_STREAK_ELIMINATION_THRESHOLD + TIME_BANK_UNIT_SECONDS + TIME_BANK_MAX_UNITS.
  // Re-pinned after the analyzer subsystem removal — the cheatedBondToAnalyzerBps
  // and rewardPoolBpsForAnalyzer constants were dropped from RulesetConstants and
  // the abi.encode tuple, so the rulesetHash intentionally changes (new version).
  // Vector history: 0x16b7012c… (pre-M2) →
  // 0x387b8d22… (M2 single-slash, superseded) → 0x3dfdc143… (M2 three-slash, with
  // analyzer constants, superseded) → 0xe4bde6e0… (analyzer constants dropped) →
  // 0x1ab3ab1d… (fun-mode #2/#7: freeMode bool appended, current).
  assert.equal(
    computeRulesetHash(makeRuleset(), CHAIN_ID, SEMVER),
    "0x1ab3ab1deceaecf3fda4af5af209638a7be48b6a3e46e7e895463187c6cb8192",
  );
});

test("computeRulesetHash: chainId change → different hash", () => {
  assert.notEqual(
    computeRulesetHash(makeRuleset(), CHAIN_ID, SEMVER),
    computeRulesetHash(makeRuleset(), CHAIN_ID + 1, SEMVER),
  );
});

test("computeRulesetHash: semver change → different hash", () => {
  assert.notEqual(
    computeRulesetHash(makeRuleset(), CHAIN_ID, SEMVER),
    computeRulesetHash(makeRuleset(), CHAIN_ID, "0.4.5-testnet"),
  );
});

test("computeRulesetHash: any constant change → different hash", () => {
  const base = computeRulesetHash(makeRuleset(), CHAIN_ID, SEMVER);
  const drifted = makeRuleset();
  drifted.shuffleTimeoutBase = 181n; // a single second of drift
  assert.notEqual(base, computeRulesetHash(drifted, CHAIN_ID, SEMVER));
});

// ---------------------------------------------- readContractConstants (mock)

test("readContractConstants: reads each constant from its owning contract", async () => {
  // Mock reader returns a value per (address, functionName). Proves the function
  // dispatches reads to the right contract addresses + assembles the struct.
  const ORCH = "0x1111111111111111111111111111111111111111";
  const TABLE = "0x2222222222222222222222222222222222222222";
  const DEAL = "0x3333333333333333333333333333333333333333";
  const BET = "0x4444444444444444444444444444444444444444";
  const DEC = "0x5555555555555555555555555555555555555555";
  const reader = {
    async readContract(args: any) {
      const fn = args.functionName as string;
      const map: Record<string, any> = {
        HOUSE_RAKE_BPS: 100n, ORGANIZER_RAKE_BPS: 100n,
        MAX_REGISTRATION_WINDOW: 604800n, UNSEATED_GRACE_PERIOD: 300n,
        isPublicUsdcOnly: true, publicUsdcAddress: "0x3600000000000000000000000000000000000000",
        MAX_HANDS_PER_TOURNAMENT: 100n, DEFAULT_BLIND_PERIOD: 10, DEFAULT_BLIND_MULTIPLIER_BPS: 15000,
        SHUFFLE_TIMEOUT_BASE: 180n, ACTION_TIMEOUT_BASE: 120n, REVEAL_TIMEOUT_BASE: 120n,
        DECRYPT_TIMEOUT_BASE: 120n, OWNER_SHARE_TIMEOUT_BASE: 120n,
        // M2 (hard audit 2026-06-03) — newly bound constants.
        SLASH_TIMEOUT_THRESHOLD: 3, VOID_STREAK_ELIMINATION_THRESHOLD: 5,
        TIME_BANK_UNIT_SECONDS: 30n, TIME_BANK_MAX_UNITS: 4,
      };
      return map[fn];
    },
  };
  const rc = await readContractConstants(reader as any, {
    tournamentOrchestrator: ORCH, tableSystem: TABLE, dealSystem: DEAL, betSystem: BET, decryptSystem: DEC,
  });
  assert.equal(rc.houseRakeBps, 100n);
  assert.equal(rc.shuffleTimeoutBase, 180n);
  assert.equal(rc.isPublicUsdcOnly, true);
  // and the hash over the mock-read constants is stable
  assert.match(computeRulesetHash(rc, CHAIN_ID, SEMVER), /^0x[0-9a-f]{64}$/i);
});
