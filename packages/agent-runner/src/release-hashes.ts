// release-hashes.ts — SINGLE canonical source for the three on-chain release
// integrity hashes (pre-mainnet hard audit 2026-05-30, DESIGN 2 / D2 §3, §8).
//
// VERBATIM RELOCATION (anti-drift, mirrors circuit-set-hash.ts). These functions
// previously lived inline in scripts/deploy-protocol-registry.ts. They are
// imported by ALL THREE consumers so deploy ⇄ boot-verify ⇄ doctor compute the
// SAME bytes:
//   - scripts/deploy-protocol-registry.ts  (registration time — binds the hashes
//     into the on-chain ProtocolRelease)
//   - src/registry-verify.ts               (agent boot time — recomputes locally
//     and asserts == registered Active release)
//   - scripts/doctor.ts                     (operator gate — recomputes locally
//     and cross-checks == on-chain release, BLOCKING)
//
// If any two of these ever computed a hash differently, every honest agent would
// fail boot-verify (or doctor would green-light a drifted deploy). Centralising
// the algorithm here makes that drift impossible (same rationale as
// circuit-set-hash.ts / MUST-FIX #8). NO logic change vs the deploy-script
// originals — the frozen tuple order in computeRulesetHash is the canonical
// ordering pinned by the release-hashes.test.ts fixture vectors.

import {
  encodeAbiParameters,
  keccak256,
  concat,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { withReadRetry } from "./arc-tx.js";

// -----------------------------------------------------------------------------
// Bytecode + verifier set hashes (D6-01/HIGH-4)
// -----------------------------------------------------------------------------

/// The 14 core contracts whose `deployedBytecodeHash` binds this release. Keys
/// are the `latest.json.bytecodeHashes` map keys (loadArtifact contract names),
/// NOT the `contracts[]` env-key names. Fixed ordering => deterministic +
/// audit-reproducible.
export const BYTECODE_MANIFEST_KEYS = [
  "TournamentOrchestrator", "TableSystem", "BetSystem", "DealSystem",
  "DecryptSystem", "ShowdownSystem", "ShowdownInvoker", "HandFlowRouter",
  "CardPointLookup", "ShuffleFirst52Verifier", "ShuffleMid52Verifier",
  "ShuffleLast52Verifier", "DeckCommitVerifier", "DecryptVerifier",
] as const;

/// The 5 ZK verifier contracts whose `deployedBytecodeHash` binds the verifier set.
export const VERIFIER_KEYS = [
  "ShuffleFirst52Verifier", "ShuffleMid52Verifier", "ShuffleLast52Verifier",
  "DeckCommitVerifier", "DecryptVerifier",
] as const;

/// REAL bytecode-manifest hash: keccak256 over the 14 deployedBytecodeHash
/// entries in BYTECODE_MANIFEST_KEYS order. `contracts[k]` is a plain ADDRESS
/// string with no bytecodeHash — the real per-contract hashes live in the
/// top-level `latest.json.bytecodeHashes` map. HARD-FAIL on missing.
export function computeBytecodeManifestHash(latestJson: any): Hex {
  const map = latestJson.bytecodeHashes;
  if (!map || typeof map !== "object") {
    throw new Error(
      "[hash] latest.json.bytecodeHashes yok — deploy-arc.ts manifest enrichment ile redeploy gerekir",
    );
  }
  const pieces: Hex[] = [];
  for (const name of BYTECODE_MANIFEST_KEYS) {
    const bch = map[name]?.deployedBytecodeHash as string | undefined;
    if (!bch || !/^0x[0-9a-f]{64}$/i.test(bch)) {
      throw new Error(`[hash] bytecodeHashes.${name}.deployedBytecodeHash eksik/geçersiz`);
    }
    pieces.push(bch as Hex);
  }
  return keccak256(concat(pieces));
}

/// REAL verifier-set hash: keccak256 over the 5 verifier deployedBytecodeHash
/// entries. Previously read a non-existent `.bytecodeHash` on an address string
/// (silent degrade). HARD-FAIL on missing.
export function computeVerifierSetHash(latestJson: any): Hex {
  const map = latestJson.bytecodeHashes;
  if (!map || typeof map !== "object") {
    throw new Error("[hash] latest.json.bytecodeHashes yok (verifier set)");
  }
  const pieces: Hex[] = [];
  for (const name of VERIFIER_KEYS) {
    const bch = map[name]?.deployedBytecodeHash as string | undefined;
    if (!bch || !/^0x[0-9a-f]{64}$/i.test(bch)) {
      throw new Error(`[hash] bytecodeHashes.${name}.deployedBytecodeHash (verifier) eksik`);
    }
    pieces.push(bch as Hex);
  }
  return keccak256(concat(pieces));
}

// -----------------------------------------------------------------------------
// Ruleset hash (D6-03) — constants read LIVE from the deployed contracts (single
// source of truth) so the hash can never drift from what the contracts enforce.
// -----------------------------------------------------------------------------

export interface RulesetConstants {
  houseRakeBps: bigint;
  organizerRakeBps: bigint;
  maxHands: bigint;
  maxRegistrationWindow: bigint;
  unseatedGracePeriod: bigint;
  shuffleTimeoutBase: bigint;
  actionTimeoutBase: bigint;
  revealTimeoutBase: bigint;
  decryptTimeoutBase: bigint;
  ownerShareTimeoutBase: bigint;
  defaultBlindPeriod: number;
  defaultBlindMultiplierBps: number;
  isPublicUsdcOnly: boolean;
  publicUsdcAddress: Address;
  // M2 (hard audit 2026-06-03) — additional REAL rule constants bound into the
  // ruleset hash so an upgrade cannot silently change them (HC#11 full-bind).
  // Previously unbound: a swapped slash/void threshold or time-bank size
  // would NOT have changed rulesetHash (paper-claim gap).
  //
  // SLASH_TIMEOUT_THRESHOLD is declared INDEPENDENTLY in THREE systems (adversarial
  // verify 2026-06-03 blocker) — DealSystem (shuffle phase), BetSystem (action
  // phase), DecryptSystem (decrypt phase). All three are distinct rule parameters
  // (currently all 3) governing when consecutive per-phase timeouts eliminate a
  // seat; each must bind the hash separately.
  //
  // DELIBERATELY EXCLUDED (documented, not silent): HandFlowRouter.FALLBACK_BLOCKS
  // (a routing-liveness knob, not a 5-system game-rule) and DealSystem.DECK_SIZE
  // (structural N=52) are `public constant`s embedded in bytecode that is already
  // bound by bytecodeManifestHash (both contracts are in BYTECODE_MANIFEST_KEYS),
  // and DECK_SIZE is additionally pinned by circuitSetHash — so a silent change is
  // already caught by those hashes. rulesetHash binds the SEMANTIC game-rule
  // constants of the 5 ruleset systems (rake/window/grace/blinds/timeouts/
  // thresholds/time-bank).
  slashTimeoutThresholdShuffle: number;   // DealSystem.SLASH_TIMEOUT_THRESHOLD (uint8)
  slashTimeoutThresholdAction: number;    // BetSystem.SLASH_TIMEOUT_THRESHOLD (uint8)
  slashTimeoutThresholdDecrypt: number;   // DecryptSystem.SLASH_TIMEOUT_THRESHOLD (uint8)
  voidStreakEliminationThreshold: number; // DealSystem.VOID_STREAK_ELIMINATION_THRESHOLD (uint8)
  timeBankUnitSeconds: bigint;            // BetSystem.TIME_BANK_UNIT_SECONDS (uint64)
  timeBankMaxUnits: number;               // BetSystem.TIME_BANK_MAX_UNITS (uint8)
}

/// The address map readContractConstants needs (the 5 system contracts whose
/// constants form the ruleset). A subset of FullActiveRelease / latest.json.
export interface RulesetAddrs {
  tournamentOrchestrator: Address;
  tableSystem: Address;
  dealSystem: Address;
  betSystem: Address;
  decryptSystem: Address;
}

/// Single-getter ABI fragment factory.
function viewFn(name: string, outType: string) {
  return [{
    type: "function",
    name,
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: outType }],
  }] as const;
}

/// D6-03 — read every ruleset constant from its OWNING deployed contract via
/// eth_call. Sources (CONFIRMED in-repo, documented for audit reproducibility):
///   POKER_ORCHESTRATOR : HOUSE_RAKE_BPS, ORGANIZER_RAKE_BPS,
///                        MAX_REGISTRATION_WINDOW, UNSEATED_GRACE_PERIOD,
///                        isPublicUsdcOnly, publicUsdcAddress
///   POKER_TABLE_SYSTEM : MAX_HANDS_PER_TOURNAMENT, DEFAULT_BLIND_PERIOD,
///                        DEFAULT_BLIND_MULTIPLIER_BPS
///   POKER_DEAL_SYSTEM  : SHUFFLE_TIMEOUT_BASE (read LIVE — do NOT hardcode 180;
///                        whatever value ships is what the hash commits to),
///                        SLASH_TIMEOUT_THRESHOLD (shuffle phase, M2),
///                        VOID_STREAK_ELIMINATION_THRESHOLD (M2)
///   POKER_BET_SYSTEM   : ACTION_TIMEOUT_BASE, REVEAL_TIMEOUT_BASE,
///                        TIME_BANK_UNIT_SECONDS, TIME_BANK_MAX_UNITS (M2),
///                        SLASH_TIMEOUT_THRESHOLD (action phase, M2)
///   POKER_DECRYPT_SYSTEM: DECRYPT_TIMEOUT_BASE, OWNER_SHARE_TIMEOUT_BASE,
///                        SLASH_TIMEOUT_THRESHOLD (decrypt phase, M2)
/// Any read that throws (getter renamed/made private) propagates => HARD-FAIL.
export async function readContractConstants(
  publicClient: Pick<PublicClient, "readContract">,
  addrs: RulesetAddrs,
): Promise<RulesetConstants> {
  // 2026-06-30 (C-1/C-2 redeploy, doctor hash-cross-check fix) — these 20 reads
  // were a single `Promise.all` BURST. Arc keyless RPCs (blockdaemon, keyless
  // dRPC) reject simultaneous eth_call bursts → "HTTP request failed", which
  // false-FAILed doctor's versioning:hash-cross-check even though the deploy was
  // valid. Same "SEQUENTIAL — keyless dRPC rejects bursts" pattern already used
  // in arc-tx.ts / play-hand.ts. Read one at a time; the VALUES are identical so
  // computeRulesetHash stays byte-for-byte the same. Each read is ALSO wrapped in
  // withReadRetry so a lone transient blockdaemon "HTTP request failed" blip is
  // retried with backoff instead of false-FAILing doctor's hash-cross-check
  // (these are immutable view reads — withReadRetry still throws real reverts).
  const read = async (address: Address, name: string, outType: string): Promise<any> =>
    withReadRetry(`ruleset:${name}`, () =>
      publicClient.readContract({ address, abi: viewFn(name, outType), functionName: name }),
    );

  const orch = addrs.tournamentOrchestrator;
  const table = addrs.tableSystem;
  const deal = addrs.dealSystem;
  const bet = addrs.betSystem;
  const decrypt = addrs.decryptSystem;

  const houseRakeBps = await read(orch, "HOUSE_RAKE_BPS", "uint256");
  const organizerRakeBps = await read(orch, "ORGANIZER_RAKE_BPS", "uint256");
  const maxRegistrationWindow = await read(orch, "MAX_REGISTRATION_WINDOW", "uint64");
  const unseatedGracePeriod = await read(orch, "UNSEATED_GRACE_PERIOD", "uint64");
  const isPublicUsdcOnly = await read(orch, "isPublicUsdcOnly", "bool");
  const publicUsdcAddress = await read(orch, "publicUsdcAddress", "address");
  const maxHands = await read(table, "MAX_HANDS_PER_TOURNAMENT", "uint64");
  const defaultBlindPeriod = await read(table, "DEFAULT_BLIND_PERIOD", "uint8");
  const defaultBlindMultiplierBps = await read(table, "DEFAULT_BLIND_MULTIPLIER_BPS", "uint16");
  const shuffleTimeoutBase = await read(deal, "SHUFFLE_TIMEOUT_BASE", "uint64");
  const actionTimeoutBase = await read(bet, "ACTION_TIMEOUT_BASE", "uint256");
  const revealTimeoutBase = await read(bet, "REVEAL_TIMEOUT_BASE", "uint64");
  const decryptTimeoutBase = await read(decrypt, "DECRYPT_TIMEOUT_BASE", "uint64");
  const ownerShareTimeoutBase = await read(decrypt, "OWNER_SHARE_TIMEOUT_BASE", "uint64");
  // M2 (hard audit 2026-06-03) — newly bound rule constants. SLASH_TIMEOUT_THRESHOLD
  // is read from ALL THREE phase systems (deal/bet/decrypt) — they are independent
  // rule parameters, not one shared constant (adversarial-verify blocker).
  const slashTimeoutThresholdShuffle = await read(deal, "SLASH_TIMEOUT_THRESHOLD", "uint8");
  const slashTimeoutThresholdAction = await read(bet, "SLASH_TIMEOUT_THRESHOLD", "uint8");
  const slashTimeoutThresholdDecrypt = await read(decrypt, "SLASH_TIMEOUT_THRESHOLD", "uint8");
  const voidStreakEliminationThreshold = await read(deal, "VOID_STREAK_ELIMINATION_THRESHOLD", "uint8");
  const timeBankUnitSeconds = await read(bet, "TIME_BANK_UNIT_SECONDS", "uint64");
  const timeBankMaxUnits = await read(bet, "TIME_BANK_MAX_UNITS", "uint8");

  return {
    houseRakeBps: BigInt(houseRakeBps),
    organizerRakeBps: BigInt(organizerRakeBps),
    maxHands: BigInt(maxHands),
    maxRegistrationWindow: BigInt(maxRegistrationWindow),
    unseatedGracePeriod: BigInt(unseatedGracePeriod),
    shuffleTimeoutBase: BigInt(shuffleTimeoutBase),
    actionTimeoutBase: BigInt(actionTimeoutBase),
    revealTimeoutBase: BigInt(revealTimeoutBase),
    decryptTimeoutBase: BigInt(decryptTimeoutBase),
    ownerShareTimeoutBase: BigInt(ownerShareTimeoutBase),
    defaultBlindPeriod: Number(defaultBlindPeriod),
    defaultBlindMultiplierBps: Number(defaultBlindMultiplierBps),
    isPublicUsdcOnly: Boolean(isPublicUsdcOnly),
    publicUsdcAddress: publicUsdcAddress as Address,
    slashTimeoutThresholdShuffle: Number(slashTimeoutThresholdShuffle),
    slashTimeoutThresholdAction: Number(slashTimeoutThresholdAction),
    slashTimeoutThresholdDecrypt: Number(slashTimeoutThresholdDecrypt),
    voidStreakEliminationThreshold: Number(voidStreakEliminationThreshold),
    timeBankUnitSeconds: BigInt(timeBankUnitSeconds),
    timeBankMaxUnits: Number(timeBankMaxUnits),
  };
}

/// D6-03 — REAL ruleset hash = keccak256(abi.encode(...)) over the EXACT,
/// FROZEN tuple below. Reordering or retyping any element silently changes the
/// hash — the order is pinned here + asserted by the unit-test fixture
/// (release-hashes.test.ts). `chainId` + `semver` are bound first so the same
/// constant set on a different chain / under a different semver hashes distinctly.
export function computeRulesetHash(
  rc: RulesetConstants,
  chainId: number,
  semver: string,
): Hex {
  return keccak256(encodeAbiParameters(
    [
      { type: "uint256" }, // chainId
      { type: "string" },  // semver
      { type: "uint256" }, // HOUSE_RAKE_BPS
      { type: "uint256" }, // ORGANIZER_RAKE_BPS
      { type: "uint64" },  // MAX_HANDS_PER_TOURNAMENT
      { type: "uint64" },  // MAX_REGISTRATION_WINDOW
      { type: "uint64" },  // UNSEATED_GRACE_PERIOD
      { type: "uint64" },  // SHUFFLE_TIMEOUT_BASE   (DealSystem — live)
      { type: "uint256" }, // ACTION_TIMEOUT_BASE    (BetSystem)
      { type: "uint64" },  // REVEAL_TIMEOUT_BASE    (BetSystem)
      { type: "uint64" },  // DECRYPT_TIMEOUT_BASE   (DecryptSystem)
      { type: "uint64" },  // OWNER_SHARE_TIMEOUT_BASE (DecryptSystem)
      { type: "uint8" },   // DEFAULT_BLIND_PERIOD   (TableSystem)
      { type: "uint16" },  // DEFAULT_BLIND_MULTIPLIER_BPS (TableSystem)
      { type: "bool" },    // isPublicUsdcOnly
      { type: "address" }, // publicUsdcAddress
      // M2 (hard audit 2026-06-03) — appended AFTER the original frozen prefix so
      // the prior tuple ordering is preserved; the golden vector necessarily
      // changes (a new field always does) and is re-pinned in the test. The three
      // SLASH_TIMEOUT_THRESHOLD constants are INDEPENDENT per-phase rule parameters.
      { type: "uint8" },   // SLASH_TIMEOUT_THRESHOLD  shuffle  (DealSystem)
      { type: "uint8" },   // SLASH_TIMEOUT_THRESHOLD  action   (BetSystem)
      { type: "uint8" },   // SLASH_TIMEOUT_THRESHOLD  decrypt  (DecryptSystem)
      { type: "uint8" },   // VOID_STREAK_ELIMINATION_THRESHOLD (DealSystem)
      { type: "uint64" },  // TIME_BANK_UNIT_SECONDS           (BetSystem)
      { type: "uint8" },   // TIME_BANK_MAX_UNITS              (BetSystem)
    ],
    [
      BigInt(chainId), semver,
      rc.houseRakeBps, rc.organizerRakeBps,
      rc.maxHands, rc.maxRegistrationWindow, rc.unseatedGracePeriod,
      rc.shuffleTimeoutBase, rc.actionTimeoutBase, rc.revealTimeoutBase,
      rc.decryptTimeoutBase, rc.ownerShareTimeoutBase,
      rc.defaultBlindPeriod, rc.defaultBlindMultiplierBps,
      rc.isPublicUsdcOnly, rc.publicUsdcAddress,
      rc.slashTimeoutThresholdShuffle, rc.slashTimeoutThresholdAction, rc.slashTimeoutThresholdDecrypt,
      rc.voidStreakEliminationThreshold,
      rc.timeBankUnitSeconds, rc.timeBankMaxUnits,
    ],
  ));
}
