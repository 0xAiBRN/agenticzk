// hand-state-machine.ts — Deterministic "only-me" production agent state-machine.
//
// Codex 2026-05-24 mainnet readiness item 3 B-2.
//
// Felsefe (Codex'in 7 maddesi):
//   1. State-driven precondition (read-first) — revert kaçınma. tx atmadan önce
//      "bunu gerçekten yapmam gerekiyor mu?" diye sor. Revert son savunma, gas
//      yakmama yolu DEĞİL.
//   2. Local tx ledger — broadcast sonrası crash güvenliği. Aynı intent ledger'da
//      `mined` ise tekrar atılmaz. `sent` ama pending ise yeni broadcast yok
//      (next tick'te reconcile karar verir).
//   3. "I CAN AND STATE WANTS IT" — dealer hâli first-choice; ama dealer ölürse
//      FALLBACK_BLOCKS dolduktan sonra herhangi bir seated agent çağırır. Tek
//      noktada hata yok. ShowdownInvoker "Anyone can call" — herkes çağırabilir.
//   4. Minimum atomic snapshot — multicall ile tek block'tan oku. R-F3.12
//      (eventual consistency) defansı kontrat tarafında değil read katmanında.
//   5. Receipt sonra state-driven verify — broadcast yapan tick exit eder,
//      sonraki tick aynı state-driven mantıkla "değişti mi" kontrol eder.
//      Fixed sleep yok (feedback-state-driven-barrier-pattern).
//   6. Timeout/finalize — kontrat tarafında zaten boycott/FALLBACK_BLOCKS gate.
//      State-machine sadece "ben atabiliyorsam ve state istiyorsa" hareket eder.
//   7. Smoke pattern çıkar, kod taşıma — her agent SADECE kendi PK'sıyla,
//      DEPLOYER_PK yok. ShowdownInvoker permissionless olduğu için kontrat
//      redeploy gerekmez (reference_showdown_invoker_any_caller.md).
//
// LLM brain DOKUNULMAZ (HC#4 koruma): brain hâlâ SADECE `poker_action` için.
// State-machine geri kalan her şeyi otomatik yapar. Brain'in dünyası değişmez.

import type { Address } from "viem";
import { encodeFunctionData, numberToHex, parseAbi } from "viem";
import type { McpClient } from "./mcp-client.js";
import {
  probeChainState,
  probeCardShares,
  probeCardDeadlines,
  probeMyShareSubmitted,
  TablePhase,
  HandSettlement,
  type ChainStateSnapshot,
  type ProbeContracts,
} from "./chain-state-probe.js";
import { sendUnsignedTx, makeClients } from "./arc-tx.js";
import { redactSecrets, redactStringInline } from "./redact-secrets.js";
import { snapshotProgressToken } from "./stuck-hand.js";
import { isBenignSmError, isSharedObligationAction } from "./sm-error-class.js";
import {
  AgentTxLedger,
  Intent,
  shouldEmitIntent,
  type LedgerStatus,
} from "./agent-tx-ledger.js";
import {
  randomEip3009Nonce,
  signReceiveWithAuthorization,
} from "./eip3009.js";
import {
  shouldExpireAction,
  shouldExpireReveal,
  shouldExpireShuffle,
  shouldExpireDecrypt,
  shouldArmDecryptDeadline,
  shouldArmOwnerShareDeadline,
  shouldExpireOwnerShare,
  isDeckSeededForNextHand,
  isResetSafeForEpoch,
  selectTournamentRescue,
} from "./expire-rules.js";

type AgentClients = ReturnType<typeof makeClients>;

const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000" as Address;

export type HandStateMachineOpts = {
  agentSlot: number;
  agentAddress: Address;
  agentId: string; // ERC-8004 tokenId (numeric string)
  agentSeed?: string; // session seed for ZK derivation; defaults to MCP env
  tableId: `0x${string}`;
  /** Tournament for the register handler (state-machine owns register since 2026-05-24). */
  tournamentId: `0x${string}`;
  /** USDC token contract (used by EIP-3009 sign + tournament entry). */
  usdcAddress: Address;
  /** Tournament orchestrator (required for register handler). */
  orchestrator: Address;
  /** Entry fee in USDC base units (6 dec). Required for register handler. */
  entryFeeUsdc: bigint;
  /** Chain id for EIP-3009 domain. */
  chainId: number;
  contracts: ProbeContracts & { showdownInvoker: Address };
  mcp: McpClient;
  walletClient: AgentClients["walletClient"];
  publicClient: AgentClients["publicClient"];
  ledger: AgentTxLedger;
  log: (line: string) => void;
  /** Default starting chip stack for joinTable. Required if joinTable can fire. */
  startingChips?: bigint;
  /**
   * D3 round-2 (audit 2026-05-30 V4 shield-gap) — signer-boundary allow-list.
   * Threaded from the boot builder (agent.ts) so EVERY tx this state-machine
   * broadcasts (join/publish/shuffle/deal/decrypt/showdown/expire) is refused
   * at signing time if `to` is not whitelisted — not just the brain-loop's
   * `poker_action`. When undefined (legacy/unit/smoke callers) the gate is a
   * no-op (one-time warn), preserving the 207-test + clone-boot behavior.
   */
  allowedTargets?: ReadonlySet<`0x${string}`>;
  /** D3 — native-value ceiling (wei). Default 0; no legit poker tx sends value. */
  maxTxValueWei?: bigint;
  /** Round-3 (Codex 2026-05-30) — token targets whose calldata selector+recipient
   *  is additionally validated; see `buildTokenTargets`. */
  tokenTargets?: ReadonlySet<`0x${string}`>;
  /** NEW-HIGH-01 (derin-audit 2026-06-10) — per-tx token-amount ceiling; default
   *  0 (production never sends a direct token tx). See `sendUnsignedTx`. */
  maxTokenAmount?: bigint;
};

export type TickOutcome = {
  acted: boolean;
  label?: string;
  txHash?: `0x${string}`;
  /** Set when an aksiyon is the player's brain turn — caller should run think(). */
  brainTurn?: boolean;
  /** Fresh `commitRevealEnabled` flag from the atomic chain snapshot. Caller
   *  MUST use this to gate commit-reveal interception in think() — relying on
   *  a separately-cached value risks a window where the cached flag is stale
   *  (e.g. readTable() failed earlier this tick) and brain's `poker_action`
   *  falls through as a raw `act` tx that reverts CommitRevealRequired. */
  commitRevealEnabled?: boolean;
  /**
   * Discriminates "ran and the tx mined" (true) from "ran and the tx reverted"
   * (false) — only set on failure paths. Undefined means "didn't run a tx
   * this tick". audit 2026-05-24 #9 — orchestrator can count consecutive
   * `success:false` ticks to detect systematic failure instead of being
   * misled by the previous `acted:true` on every revert.
   */
  success?: boolean;
  /**
   * #45 (derin audit 2026-06-04) — set on a `success:false` tick when the
   * revert is a BENIGN multi-agent race / redirect (another agent already did
   * the shared step, the step isn't ready yet, or a commit-reveal redirect).
   * The orchestrator must NOT feed such ticks to the stuck-agent hard rail
   * (`smTotalFailures`) or the transport rail (`consecutiveTxFailures`) — they
   * mean the protocol is advancing, not that THIS agent is stuck. See
   * `sm-error-class.ts`.
   */
  benign?: boolean;
};

type UnsignedTx = {
  to: Address;
  data: `0x${string}`;
  value?: string;
  chainId?: number;
  gas?: string | bigint;
};

type ToolResp = {
  unsignedTx?: UnsignedTx;
  unsignedTxs?: UnsignedTx[];
  error?: { code?: string; message?: string };
};

/**
 * Per-card threshold helpers. DecryptSystem requires:
 *   - Hole cards: N-1 non-owner shares; owner share separately in Showdown.
 *   - Community cards: N shares total.
 */
/**
 * Threshold helpers — exported for integration tests + smoke harnesses.
 * - `communityThreshold` = N: every active seat contributes one share for a
 *   community card.
 * - `nonOwnerHoleThreshold` = N-1: hole owner contributes separately via
 *   `submitOwnerShareForShowdown` (tracked by DecryptSystem.ownerShareSubmitted),
 *   so `shareCount` counts only non-owner contributors.
 */
export function communityThreshold(rosterLen: number): number {
  return rosterLen;
}
export function nonOwnerHoleThreshold(rosterLen: number): number {
  return rosterLen - 1;
}

/**
 * Community-card indexes for a given phase. Convention enforced by
 * DecryptSystem._dealRoleOf:
 *   baseHole = 2N (hole pairs occupy 0..2N-1)
 *   Flop   = base+1, base+2, base+3   (after burn at base+0)
 *   Turn   = base+5                   (after burn at base+4)
 *   River  = base+7                   (after burn at base+6)
 *   Showdown = all five community slots (union of Flop+Turn+River) — only
 *              reached after river bets close, so by definition all 5 are dealt.
 */
export function communityIdxsForPhase(phase: number, rosterLen: number): number[] {
  const base = 2 * rosterLen;
  if (phase === TablePhase.Flop) return [base + 1, base + 2, base + 3];
  if (phase === TablePhase.Turn) return [base + 5];
  if (phase === TablePhase.River) return [base + 7];
  if (phase === TablePhase.Showdown) {
    return [base + 1, base + 2, base + 3, base + 5, base + 7];
  }
  return [];
}

/** Hole card indexes (2 per active seat, in roster order). Exported for tests. */
export function holeIdxsAll(rosterLen: number): number[] {
  const out: number[] = [];
  for (let i = 0; i < rosterLen; i++) {
    out.push(i, i + rosterLen);
  }
  return out;
}

/**
 * agent3-crash fix (hard audit 2026-06-03, smoke finding) — reconcile predicate
 * for a NON-OWNER showdown decrypt-share after a broadcast revert. A card is
 * "already done" if EITHER (a) my share counted (shareCount reached the
 * non-owner threshold), OR (b) the card is already fully revealed on-chain
 * because another agent's shares hit the threshold first. Case (b) is a benign
 * multi-agent race: the contract reverts AlreadyRevealed and my share never
 * lands, so a shareCount-only check returns false and the revert is wrongly
 * counted toward maxConsecutiveTxFailures (agent3 died at 54 such reverts while
 * agents 1+4 happened to win the race). `revealed` is the authoritative
 * "this card's decrypt is done" signal — same class as issue-1 (a benign
 * already-done revert must never be fatal). Exported pure for testing.
 */
export function isNonOwnerShareReconciled(
  c: { revealed?: boolean; shareCount?: number } | undefined,
  nonOwnerThreshold: number,
): boolean {
  if (!c) return false;
  return (c.revealed ?? false) || (c.shareCount ?? 0) >= nonOwnerThreshold;
}

/**
 * Reconcile predicate for an OWNER showdown decrypt-share after a broadcast.
 * Done iff the owner share is actually submitted OR the card's seat was forfeited
 * (expireOwnerShare → folded; owner share no longer needed).
 *
 * 2026-06-04 — MUST NOT use `revealed` here. For a hole card the contract sets
 * `_revealed` at the N-1 NON-owner threshold (DecryptSystem.sol:846), BEFORE and
 * independent of the owner share. The previous `revealed || ownerShareSubmitted`
 * was always-true at the moment this pass runs (revealed⇔eligible), so a
 * receipt-lost owner-share broadcast that NEVER landed would falsely reconcile as
 * "done" and the owner share would silently stay unsubmitted → showdown deadlock.
 * The authoritative signal that the owner share is handled is ownerShareSubmitted
 * (the goal) or ownerShareForfeited (the seat folded). Exported pure for tests.
 */
export function isOwnerShareReconciled(
  c: { ownerShareSubmitted?: boolean; ownerShareForfeited?: boolean } | undefined,
): boolean {
  if (!c) return false;
  return (c.ownerShareSubmitted ?? false) || (c.ownerShareForfeited ?? false);
}

/** Minimal structural view of a probed hole/community card share, used by the
 * pure showdown-priority helpers below (mirrors the ProbeCardShare fields the
 * priority depends on). */
export interface ShowdownCardView {
  cardIdx: number;
  role: number; // 1 = Hole
  holeOwner: string; // lowercased on compare; ZERO_ADDRESS for community
  revealed: boolean; // N-1 NON-owner threshold met — NOT a proxy for owner share
  ownerShareSubmitted: boolean;
  ownerShareForfeited: boolean;
  shareCount: number;
}

/**
 * Self-skip predicate (2026-06-04 owner-share starvation fix) — is this MY OWN
 * hole card? An agent must NEVER arm an owner-share deadline against its own
 * card (it protects the card by submitting in Pass A); arming-then-starving was
 * the perverse self-forfeit in the v2-0.6.1 regression. Shared by the live arm
 * pass and the pure priority selector so the two cannot drift. Guarded by
 * role===1 so community cards (holeOwner=ZERO) never match.
 */
export function isMyHoleCard(c: { role: number; holeOwner: string }, me: string): boolean {
  return c.role === 1 && c.holeOwner.toLowerCase() === me.toLowerCase();
}

/**
 * Max card indices per `poker_decrypt_batch` call. The MCP tool caps the
 * `cardIdxs` array at 5 (Zod `.max(5)` — a gas-safe batch, ~800k gas/share →
 * ≤4M). The hole-decrypt path (card-blindness fix) can owe more than 5 non-owner
 * shares at once: with N players each agent owes (N-1)*2 hole shares — 6 for N=4,
 * up to 14 for N=8. Submitting them all in one batch fails `-32602 too_big`,
 * which is what bricked the 2026-06-12 v5 smoke (all agents hit the 50-error
 * limit at preflop). Cap each call to this many; the state machine re-ticks for
 * the remainder (already-mined shares are filtered out by the ledger next tick).
 */
export const DECRYPT_BATCH_MAX = 5;

/**
 * Pick the cardIdxs to submit THIS tick from the still-owed set, capped at the
 * MCP `poker_decrypt_batch` tool's Zod `.max(5)` limit (hard-audit 2026-06-12 H5).
 * Overflow (N≥6 owes >5 shares) is NOT dropped — it is handled by re-tick: the
 * next tick's `needsMyShare` excludes the now-mined shares (ledger dedup) and the
 * next cap-sized slice comes up, so a cap-sized batch sequence converges over
 * ⌈owed/5⌉ ticks (e.g. N=8 → 14 owed → 5+5+4 in 3 ticks) without ever exceeding
 * the cap. Returning >5 here is exactly the `-32602 too_big` that bricked the
 * 2026-06-12 v5 preflop. Used by BOTH the community and hole decrypt batch sites
 * so they share one provably-capped selector.
 */
export function selectDecryptBatchIdxs(
  needsMyShare: ReadonlyArray<{ cardIdx: number }>,
): number[] {
  return needsMyShare.slice(0, DECRYPT_BATCH_MAX).map((c) => c.cardIdx);
}

/** card-blindness fix (2026-06-11) — the hole cards I owe a NON-owner decryption
 *  share for, during play. PRIVACY-CRITICAL self-skip: my OWN hole cards are
 *  excluded (the contract blocks the owner from submitting their own share —
 *  withholding it is exactly what keeps the card private to me). Also skips
 *  already-revealed and already-complete (shareCount >= N-1) cards. Pure +
 *  exported so the self-skip invariant is unit-tested without chain mocks. */
export function holeCardsNeedingMyNonOwnerShare<
  T extends { role: number; holeOwner: string; revealed: boolean; shareCount: number },
>(statuses: ReadonlyArray<T>, me: string, threshold: number): T[] {
  const meLc = me.toLowerCase();
  return statuses.filter(
    (c) =>
      c.role === 1 /* Hole */ &&
      c.holeOwner.toLowerCase() !== meLc && // self-skip: never publish my own share
      !c.revealed &&
      c.shareCount < threshold,
  );
}

/** Pull the human label (e.g. "As") out of a poker_recover_card result.
 *  cardIdentity 0 means the recovered point matched no canonical card → undefined
 *  (do NOT surface a bogus card). Pure + exported for unit testing. */
export function cardLabelFromRecover(r: unknown): string | undefined {
  const o = r as { card?: { short?: string }; cardIdentity?: number } | undefined;
  return o?.card?.short && o.cardIdentity !== 0 ? o.card.short : undefined;
}

export type ShowdownActionKind = "ownerShare" | "nonOwnerShare" | "armPeer" | "none";

/**
 * Pure SELF-FIRST showdown action priority (2026-06-04 owner-share starvation
 * RCA — workflow wnsig7ljf, 6-lens adversarial confirm). This is the canonical
 * spec of the pass ORDER that `HandStateMachine.tryShowdownReveal` implements;
 * the live method keeps the same order by construction and uses the shared
 * `isMyHoleCard` self-skip. Given the probed hole-card statuses + my address +
 * the non-owner threshold + a per-card `armEligible` predicate (the caller runs
 * the stateful grace/ledger checks and supplies the result), pick the single
 * highest-priority action:
 *   A) submit MY OWN owner share   — self-preservation; MUST beat arming so a
 *      present owner never starves into self-forfeit (gate: non-owner shares
 *      complete, not yet submitted, not forfeited — NOT gated on `revealed`,
 *      which is true at the non-owner threshold yet the owner share is still due).
 *   B) submit a NON-OWNER share I owe for a PEER's card (help reveal).
 *   C) arm a PEER's owner-share deadline (never my own — self-skip) so an
 *      ABSENT owner is force-folded → online-poker liveness preserved.
 * Returns {kind:"none"} when there is nothing to do. Exported pure for testing.
 */
export function selectShowdownAction(
  cards: ShowdownCardView[],
  me: string,
  nonOwnerThreshold: number,
  armEligible: (cardIdx: number) => boolean,
): { kind: ShowdownActionKind; cardIdx: number | null } {
  const meLc = me.toLowerCase();
  // Pass A — my OWN owner shares first. NOTE: NOT gated on `revealed` — a hole
  // card is `revealed` at the N-1 NON-owner threshold (DecryptSystem.sol:846),
  // the same point this pass becomes eligible, but the owner share is still
  // required (submitOwnerShareForShowdown succeeds on a revealed card). "Done" =
  // ownerShareSubmitted or ownerShareForfeited.
  for (const c of cards) {
    if (c.role !== 1) continue;
    if (c.holeOwner.toLowerCase() !== meLc) continue;
    if (c.ownerShareSubmitted) continue;
    if (c.ownerShareForfeited) continue;
    if (c.shareCount < nonOwnerThreshold) continue;
    return { kind: "ownerShare", cardIdx: c.cardIdx };
  }
  // Pass B — non-owner shares I owe for peers. `revealed` skip is correct HERE:
  // once the non-owner threshold is met, a further non-owner share reverts
  // AlreadyRevealed (the legit agent3-crash guard).
  for (const c of cards) {
    if (c.role !== 1) continue;
    if (c.revealed) continue;
    if (c.shareCount >= nonOwnerThreshold) continue;
    if (c.holeOwner.toLowerCase() === meLc) continue;
    return { kind: "nonOwnerShare", cardIdx: c.cardIdx };
  }
  // Pass C — arm a PEER's deadline (self-skip my own cards). Owner-share arming
  // is hole-only (role===1), mirroring the live `osStuck` gate. NOT gated on
  // `revealed`: an absent owner's card is exactly revealed-but-unsubmitted and
  // MUST still be armed so a survivor can expireOwnerShare → fold → finalize.
  for (const c of cards) {
    if (c.role !== 1) continue;
    if (isMyHoleCard(c, meLc)) continue;
    if (!armEligible(c.cardIdx)) continue;
    return { kind: "armPeer", cardIdx: c.cardIdx };
  }
  return { kind: "none", cardIdx: null };
}

/**
 * Codex P0/P1-2 — pure init-deal election predicate, exported for testing.
 *
 * Given the lowest-active-first `nextHandSeats` ordering, the snapshot block,
 * the block at which we first observed the "ready to init" state, and a
 * per-tier window in blocks, returns the seat list currently eligible to
 * bootstrap. Behaviour:
 *   - tier 0 (0 .. tierBlocks-1):  [seats[0]]
 *   - tier 1 (tierBlocks .. 2T-1): [seats[0], seats[1]]
 *   - tier k:                      seats[0..k] (capped at seats.length)
 *
 * Failure mode: if firstSeenBlock > currentBlock (clock-skew), elapsed
 * floors to 0 — same as fresh-start. Hand reset semantics live in tryInitDeal.
 */
export function computeInitDealEligibleSeats(
  nextHandSeats: number[],
  currentBlock: bigint,
  firstSeenBlock: bigint,
  tierBlocks: bigint,
): number[] {
  if (nextHandSeats.length === 0) return [];
  const safeTierBlocks = tierBlocks > 0n ? tierBlocks : 1n;
  const elapsed = currentBlock >= firstSeenBlock ? currentBlock - firstSeenBlock : 0n;
  const tier = Number(elapsed / safeTierBlocks);
  const eligibleCount = Math.min(tier + 1, nextHandSeats.length);
  return nextHandSeats.slice(0, eligibleCount);
}

/**
 * HIGH-3 (adversarial verify round-2, 2026-05-30) — pure reducer for the
 * per-hand initDeal attempt counter, exported for unit testing.
 *
 * Fed once per tick with the observed deck state for the deck of `handNumber+1`
 * and the prior reducer state for that same hand. Detects a pre-start
 * shuffle-boycott VOID (Outcome-B) from chain state alone:
 *
 *   deckInit went true -> false WHILE the hand is still in a pre-start window
 *   (phase = WaitingForPlayers or Complete — NOT a live betting phase)
 *   AND TableSystem.handSettlement == Voided.
 *
 * HIGH-A (2026-05-30): the deckInit true->false + phase=Complete signature is
 * NOT sufficient on its own — a NORMAL next-hand reset (`resetDealForNextHand`
 * -> `_clearDeck`) ALSO clears the deck while phase=Complete and handNumber is
 * still unchanged (handNumber advances later, in startHand). Inferring a void
 * purely from deckInit therefore false-fired on EVERY normal hand, spuriously
 * bumping the attempt counter and breaking the "attempt == number of voids"
 * invariant (and masking a real repeated boycott during live-smoke). The fix:
 * gate the increment on `handSettlement == Voided`. A real void marks the hand
 * Voided; a normal completion marks SettledByShowdown / SettledByFold, so the
 * reset->init gap no longer trips the detector.
 *
 * Because the caller keys reducer state by `handNumber+1`, an unchanged
 * handNumber is implicit: a normal next-hand reset advances handNumber (via
 * startHand) and therefore lands under a DIFFERENT key, where `seenInit`
 * starts false and no void is counted. Each distinct void increments `attempt`
 * exactly once; while the deck stays cleared `seenInit=false` suppresses
 * double-counting, and it only re-arms when a fresh deck is observed
 * initialized again (a subsequent boycotted attempt).
 *
 * @returns next reducer state + whether THIS call observed a (new) void.
 */
export function reducePreStartVoid(
  obs: { deckInit: boolean; phase: number; handSettlement: number },
  prev: { attempt: number; seenInit: boolean },
): { attempt: number; seenInit: boolean; voidObserved: boolean } {
  const isPostStartPhase =
    obs.phase !== TablePhase.WaitingForPlayers &&
    obs.phase !== TablePhase.Complete;
  if (obs.deckInit) {
    // Deck (re)initialized for this hand. Remember it ONLY while we are in a
    // pre-start window — a live/post-start phase means the hand actually
    // started, so this deck belongs to an in-progress hand and a later
    // deckInit=false is a normal teardown, not a void.
    return {
      attempt: prev.attempt,
      seenInit: isPostStartPhase ? prev.seenInit : true,
      voidObserved: false,
    };
  }
  // deckInit === false.
  // HIGH-A: a genuine pre-start void marks the hand Voided. A normal next-hand
  // reset clears the deck too (deckInit true->false, phase=Complete, handNumber
  // unchanged) but its settlement is SettledByShowdown / SettledByFold — so
  // WITHOUT this gate the detector false-fired every hand.
  const isVoided = obs.handSettlement === HandSettlement.Voided;
  if (isPostStartPhase || !prev.seenInit || !isVoided) {
    // Not a pre-start window, OR we never saw this deck initialized, OR the
    // hand wasn't Voided (a normal reset->init gap) — no void to count. Carry
    // state forward; `seenInit` stays armed so the cleared deck for THIS hand
    // can still be recognized once settlement flips to Voided on a later tick.
    return { attempt: prev.attempt, seenInit: prev.seenInit, voidObserved: false };
  }
  // true -> false transition inside a pre-start window WITH settlement=Voided:
  // a real boycott void cleared the deck. Bump the attempt and disarm until a
  // fresh deck (so HIGH-3's post-void heads-up re-init stays intact).
  return { attempt: prev.attempt + 1, seenInit: false, voidObserved: true };
}

/** ROUND-3 default arm-grace (~30s on Arc ~2s/block) — shared by the owner-share
 *  and standard-decrypt rails. The grace stacks ON TOP of the on-chain 60s
 *  DECRYPT_TIMEOUT_BASE, giving an honest-but-slow agent ~90s before forfeit. */
export const DEFAULT_ARM_GRACE_BLOCKS = 15;
/** ROUND-4 (round-3 internal-verify LOW) — upper clamp so an operator misconfig
 *  (e.g. POKER_DECRYPT_ARM_GRACE_BLOCKS=1e6) cannot defer the arm past the hand
 *  window and silently re-open the crashed-player lock-forever. ~120s on Arc =
 *  2× the on-chain 60s timeout; beyond this a non-responding seat is genuinely
 *  gone and the hand MUST be allowed to void. */
export const MAX_ARM_GRACE_BLOCKS = 60;
/** Resolve the arm-grace (in blocks) from env, fully misconfig-hardened:
 *  - empty / whitespace string → DEFAULT (NOT 0: Number("") === 0 would silently
 *    disable the grace → over-aggressive false-forfeit of a live-but-slow owner;
 *    `??` only covers undefined/null, not "");
 *  - NaN / negative → DEFAULT;
 *  - fractional (e.g. "15.9") → Math.trunc so BigInt() cannot throw RangeError
 *    every Showdown tick (an uncaught throw here would feed the fatal failure
 *    counter and re-open a leave-Showdown deadlock surface — round-4 verify LOW);
 *  - huge → clamped to MAX_ARM_GRACE_BLOCKS.
 *  Used identically by both arm rails so they stay symmetric. */
export function resolveArmGraceBlocks(
  raw: string | undefined = process.env.POKER_DECRYPT_ARM_GRACE_BLOCKS,
): bigint {
  const trimmed = typeof raw === "string" ? raw.trim() : raw;
  const unset = trimmed === undefined || trimmed === null || trimmed === "";
  const n = Number(unset ? DEFAULT_ARM_GRACE_BLOCKS : trimmed);
  const safe = Number.isFinite(n) && n >= 0 ? n : DEFAULT_ARM_GRACE_BLOCKS;
  return BigInt(Math.min(Math.trunc(safe), MAX_ARM_GRACE_BLOCKS));
}

export class HandStateMachine {
  private opts: HandStateMachineOpts;
  /** Throttle key for tryInvokeShowdown skip log (avoid 1-line-per-tick spam). */
  private lastShowdownSkipLog = -1;
  /** card-blindness fix (2026-06-11) — recovered human card labels this agent
   *  may see, keyed `${handNumber}:${cardIdx}`. Each card recovered once; cleared
   *  implicitly by hand-scoped keys (old hands' entries are simply never read). */
  private recoveredCards = new Map<string, { label: string; role: number; cardIdx: number }>();
  /**
   * Codex 2026-05-24 P0/P1-2 — initDeal block-tabanlı election state.
   *
   * Per-hand "ilk gördüğüm block" — aynı hand için sonraki tick'lerde
   * `s.blockNumber - firstSeen` ile tier hesaplanır. Hand değişince reset.
   * Aynı agent process'i içinde tek state-machine instance'ı yaşadığı için
   * (orchestrator.ts:336) in-memory tutmak yeterli; restart sonrası reconcile
   * yeni firstSeen başlatır → liveness garantili (bekleyen seat hâlâ
   * fallback'e yükselebilir, en kötü ihtimal süre tekrar başlar).
   */
  private initDealFirstSeen: { handNumber: bigint; blockNumber: bigint } | null = null;
  /**
   * FIX 3 (ROUND-2, 2026-06-01 — Codex finding (e)) — per-card "first observed
   * stuck" block for the standard-decrypt arm grace. Keyed `hand:card`. We only
   * ARM a decrypt deadline once a community / non-owner-hole card has been short
   * of its share threshold for `POKER_DECRYPT_ARM_GRACE_BLOCKS` blocks, so a
   * card whose shares are merely in-flight under slow/sequential RPC is not
   * armed prematurely. In-memory like initDealFirstSeen: a restart resets the
   * grace clock (worst case the window simply restarts — still liveness-safe,
   * the contract's 60s timeout is the real backstop). Cleared on hand change.
   */
  private decryptArmFirstSeen = new Map<string, bigint>();
  private decryptArmFirstSeenHand: bigint | null = null;
  /**
   * ROUND-3 (2026-06-01 — Codex round-2 finding B4) — owner-share arm grace,
   * the exact counterpart of `decryptArmFirstSeen` for the owner-share rail.
   * Keyed `hand:card`. We only ARM an owner-share deadline once the card has been
   * unsubmitted for `POKER_DECRYPT_ARM_GRACE_BLOCKS` blocks (shared env), so an
   * honest-but-slow owner whose share is merely in-flight under congested RPC is
   * not force-forfeited inside the bare on-chain 60s. In-memory + cleared on hand
   * change, same liveness-safe semantics (contract 60s timeout is the backstop).
   */
  private ownerShareArmFirstSeen = new Map<string, bigint>();
  private ownerShareArmFirstSeenHand: bigint | null = null;
  /** B#1 grace clock (adversarial-verify 2026-06-08 BLOCKER). The chain ts at
   *  which we FIRST observed a parked finalize with a no-show. seatDeadline
   *  (= tournament start + UNSEATED_GRACE_PERIOD) has NO on-chain getter, so we
   *  cannot read it; instead we withhold the expireUnseated emission until
   *  UNSEATED_GRACE_PERIOD has elapsed since first observing the park. Because a
   *  park always happens AFTER tournament start, parkedSince + grace >= start +
   *  grace == seatDeadline, so the prune is guaranteed past the on-chain
   *  deadline — without this, the SeatDeadlineNotElapsed reverts burn the
   *  ledger's INTENT_FAILED_BUDGET in ~7.5s and the rescue blocks forever. */
  private rescueParkedSince: bigint | null = null;
  /** True only for the ticks where the rescue is deliberately WAITING out the
   *  seat grace (parked finalize + no-show, deadline not yet elapsed). The
   *  orchestrator's stuck-hand abort consults isAwaitingSeatGrace() and counts
   *  this as forward progress, so the legitimate ~5-min wait cannot trip the
   *  freeze abort and re-lock the funds — even when STUCK_HAND_ABORT_MS is
   *  configured below the grace (its clamp min is 1 min). Freeze detection stays
   *  responsive everywhere else (the flag is set ONLY during the rescue wait). */
  private awaitingSeatGrace = false;
  /** B#1 retry attempt counter (adversarial delta-verify 2026-06-08 MEDIUM).
   *  retryTournamentFinalize's outer tx MINES even when its inner callback
   *  reverts (TableSystem catches it), leaving the pointer parked + the ledger
   *  row 'mined'. We bump this each time a mined retry leaves the finalize still
   *  parked so the next retry gets a fresh intent key + budget — without it the
   *  single-survivor FORFEIT park (no prune to shift the key) re-locks forever.
   *  Reset to 0 when the park clears; capped by FINALIZE_RETRY_MAX. */
  private finalizeRetryAttempt = 0;
  /**
   * HIGH-3 fix (adversarial verify round-2, 2026-05-30) — post-void re-init
   * de-collision state.
   *
   * `dealAttempt[handNumber]` = K, the number of pre-start VOIDs observed for
   * the deck of `handNumber+1`. It indexes the initDeal ledger intent
   * (`initDeal:hand=N+1:attempt=K`) so that after an Outcome-B void the
   * re-init becomes a DISTINCT intent — the stale mined/failed rows for the
   * boycotted attempt no longer suppress shouldEmitIntent, so tryInitDeal
   * re-broadcasts a fresh deal. K=0 in the normal (non-void) flow, leaving
   * behavior unchanged.
   *
   * A void is detected from chain STATE alone (no event subscription): a deck
   * that was initialized goes back to deckInit=false WHILE table.handNumber is
   * UNCHANGED and phase=Complete. (A normal next-hand reset also clears the
   * deck, but only AFTER startHand advanced handNumber — so the unchanged-hand
   * signature uniquely identifies a void.) `deckSeenInitForHand` remembers, per
   * handNumber, whether we ever observed deckInit=true for that hand's deck, so
   * the transition can be recognized even across the multi-tick window the deck
   * stays cleared. In-memory per process is sufficient (single state-machine
   * instance; restart re-derives K=0 and the contract epoch guard still holds).
   *
   * ROUND-5 (2026-06-02, issue-2) — K is NOT a convergence cap and deliberately
   * has none. The CONTRACT is the sole convergence authority: every pre-start
   * void increments DealSystem's table-scoped `voidStreak`, which eliminates the
   * blocking seat at SLASH_TIMEOUT_THRESHOLD (3) regardless of WHICH seat
   * rotates into the stall (see ShuffleBoycott.t.sol rotating-offender test).
   * So the runtime can trigger at most ~3 voids per hand before the contract
   * forces progress — K is inherently bounded and needs no runtime cap. This
   * counter only de-collides ledger intents across those few re-deals.
   */
  private dealAttempt = new Map<string, number>();
  /** Per-handNumber: did we ever observe deckInit=true for the deck of this
   *  handNumber+1? Drives the deckInit true->false void transition detector. */
  private deckSeenInitForHand = new Map<string, boolean>();
  /**
   * Claude 2026-05-25 P0 audit — highest handNumber we've ever observed in a
   * snapshot. Used by `tick()` to drop snapshots that go BACKWARDS (stale RPC
   * returning a previous hand's state). Symptom of finalize-v3 run: HAND 3's
   * advancePhase moved phase=4 → showdownReveal step never tripped → invokeShowdown
   * reverted because shareCount=0/3. The triggering condition was suspected
   * to be a stale snapshot writing reveal intents under HAND 2's key (already
   * mined) so the dedupe gate refused to re-emit. Guard: clamp tick to
   * monotonically non-decreasing hands.
   */
  private lastKnownHandNumber: bigint = -1n;
  /** Last observed table.phase from the most recent tick snapshot. Used by
   *  the post-action stale-state guard so `markSelfActionMined()` can stamp
   *  the right (hand, phase) tuple without re-probing. */
  private lastKnownPhase: number = -1;
  /** Fast-fail stuck-hand progress token (2026-06-04, Codex blocker D round-3).
   *  Compact digest of the latest atomic snapshot's progress-bearing fields
   *  (shuffleRound, betting, deal, settlement). The orchestrator folds this into
   *  its no-progress abort signature so a non-betting phase advancing via OTHER
   *  players (e.g. the sequential shuffle) re-arms the clock. Updated every tick
   *  after the snapshot read; "" until the first snapshot. */
  private lastProgressToken = "";
  /** @see lastProgressToken — read by the orchestrator's stuck-hand abort. */
  progressToken(): string {
    return this.lastProgressToken;
  }

  /** B#1 (adversarial-verify 2026-06-08 BLOCKER). True while the rescue is
   *  deliberately waiting out the on-chain seat grace before pruning a no-show.
   *  The orchestrator treats this as forward progress so the legitimate ~5-min
   *  wait cannot trip the stuck-hand abort and re-lock the funds. */
  isAwaitingSeatGrace(): boolean {
    return this.awaitingSeatGrace;
  }
  /**
   * Claude 2026-05-25 — next-tick stale-read defense (REFRAMED by Codex
   * Layer 3 audit, same date).
   *
   * Original framing claimed this addressed the R2 same-turn retry pattern
   * (commit-reveal mined → 41-108 ms later same agent re-fires E_NOT_CURRENT_ACTOR).
   * That was WRONG: those retries happened inside ONE `think()` invocation
   * loop (brain returned multiple `poker_action` calls for the same stale
   * state digest). The actual fix for R2 lives in `orchestrator.ts`
   * (same-turn betting cap + forbidden-transport-tool drop) and `brain.ts`
   * (`poker_action` terminal-tool early-return). See `.audit/codex-layer3-audit-2026-05-25.md`.
   *
   * THIS guard is still valuable as a SECONDARY defense against a real but
   * different class of bug: between a successful commit-reveal and the next
   * `tick()` poll (~4000 ms later via `Orchestrator.pollMs`), Arc/dRPC LB
   * eventual consistency could in principle return a stale snapshot still
   * showing the old `currentActor === mySeat`. The guard skips brainTurn
   * for a small block window after a self-action, bounded by `handNumber`
   * + `phase` so a new hand or new bet round invalidates it cleanly.
   *
   * Kept "in case" — not load-bearing for the R2 fix, but bounded + cheap.
   */
  private lastSelfActionPostBlock: {
    handNumber: bigint;
    phase: number;
    blockNumber: bigint;
  } | null = null;

  constructor(opts: HandStateMachineOpts) {
    this.opts = opts;
  }

  /**
   * D4-D (audit 2026-05-30) — secret-safe stringify for MCP error/response
   * logging. Decrypt/shuffle/showdown tool results (and tool args echoing
   * `seed`) can carry secret-looking keys; redact before they reach the log.
   */
  private redactedJson(v: unknown): string {
    return JSON.stringify(redactSecrets(v));
  }

  /**
   * Public — called by Orchestrator after a successful commit-reveal (or
   * other self-action that mutates `currentActor`). Stamps the post-action
   * guard with the latest known (handNumber, phase) plus the reveal tx's
   * mined block number. The next tick consults this guard before firing
   * brainTurn, suppressing the spurious re-prompt that would otherwise
   * burn through retry budget.
   *
   * P1-5 fix (Claude audit 2026-05-26) — when `revealBlockNumber` is
   * undefined or zero (nonce_only confirmation path: receipt was lost to
   * RPC stale-state but the sender's nonce advanced), arm the guard with
   * the current chain head instead. The window is the same 4-block
   * tolerance, and the guard still self-invalidates on phase / hand
   * change. Without this fix the post-action race re-emerges any time
   * `arc-tx.ts` falls back to nonce_only — the very condition where the
   * race is MORE likely because the RPC plane is already known to be
   * lagging.
   */
  async markSelfActionMined(revealBlockNumber: bigint | undefined): Promise<void> {
    if (this.lastKnownHandNumber <= 0n) return;
    if (this.lastKnownPhase < 0) return;
    let block = revealBlockNumber;
    if (block === undefined || block === 0n) {
      // nonce_only / "reveal mined but block lost" — probe the current
      // head and use it as a conservative lower bound for the 4-block
      // window. Probe failure is non-fatal (skip the guard, fall back to
      // the legacy unguarded behavior for this action only).
      try {
        block = await this.opts.publicClient.getBlockNumber();
      } catch {
        return;
      }
    }
    this.lastSelfActionPostBlock = {
      handNumber: this.lastKnownHandNumber,
      phase: this.lastKnownPhase,
      blockNumber: block,
    };
  }

  /** One state-machine step. Returns whether a tx was emitted. */
  async tick(): Promise<TickOutcome> {
    const { tableId } = this.opts;

    // 0. REGISTER — runs before table-side state probe because the tournament
    //    may still be in Registering (table has no state until tournament.start).
    //    Codex 2026-05-24 verdict (B): register is a protocol obligation owned
    //    by the state-machine, not the LLM. EIP-3009 atomic single tx (USDC
    //    Finding-3 fix 2026-05-21 — depositForDisabledForPublicUsdc).
    {
      const out = await this.tryRegister();
      if (out.acted) return out;
    }

    // 1. Minimum atomic snapshot (Codex madde 4).
    const s = await probeChainState(this.opts.publicClient, this.opts.contracts, tableId);

    // Claude 2026-05-25 P0 audit — stale snapshot guard. A read-plane that
    // hasn't caught up to the latest hand returns the PREVIOUS hand's state.
    // If we ran logic on that snapshot we'd write reveal/decrypt intents
    // under the old handNumber key — and shouldEmitIntent then refuses to
    // re-emit because the OLD hand's intent is already `mined`. Result: the
    // reveal step is silently skipped (finalize-v3 HAND 3 root cause).
    // Drop ticks that go backwards; the next probe will retry with fresh data.
    if (this.lastKnownHandNumber > 0n && s.table.handNumber < this.lastKnownHandNumber) {
      this.opts.log(
        `tick skip: stale snapshot hand=${s.table.handNumber} < known=${this.lastKnownHandNumber}`,
      );
      return { acted: false };
    }
    if (s.table.handNumber > this.lastKnownHandNumber) {
      this.lastKnownHandNumber = s.table.handNumber;
    }
    // Track phase too so markSelfActionMined() can stamp the right tuple
    // (post-action stale-state guard, 2026-05-25 fix).
    this.lastKnownPhase = s.table.phase;
    // Fast-fail stuck-hand progress token (2026-06-04, Codex blocker D round-3) —
    // refresh from this snapshot so the orchestrator's no-progress abort observes
    // table-level progress in EVERY phase (shuffleRound advancing while opponents
    // shuffle, betting, deal, settlement), not just our own landed txs.
    this.lastProgressToken = snapshotProgressToken(s);

    // HIGH-3 (adversarial verify round-2, 2026-05-30) — observe pre-start
    // shuffle-boycott VOIDs from chain state and bump the per-hand initDeal
    // attempt counter so a post-void re-init keys to a DISTINCT ledger intent.
    // Must run BEFORE tryInitDeal so the fresh attempt is in effect this tick.
    this.observePreStartVoid(s);

    const me = this.opts.agentAddress.toLowerCase() as Address;
    const mySeatRow = s.seats.find((seat) => seat.player.toLowerCase() === me);
    const mySeat = mySeatRow?.seatIdx;
    const iAmSeated = mySeatRow !== undefined && mySeatRow.player !== ZERO_ADDRESS;

    // 2. "I CAN AND STATE WANTS IT" priority switch. First match wins.
    //    Each handler:
    //      a. State-driven precondition (Codex madde 1) — already done? skip.
    //      b. Ledger precondition (Codex madde 2) — already in-flight? skip.
    //      c. Authority check (Codex madde 3) — dealer? fallback? permissionless?
    //      d. Build + broadcast.
    //
    //    brainTurn check is AT THE END (after decryptCommunity) so the brain
    //    never bets blind — community card reveal must complete first.
    //    Observed in run #7 hand 1 Flop: brainTurn fired before decryptBatch
    //    completed, brain bet against an unrevealed flop. Misyon ihlali değil
    //    (kontrat kabul ediyor) ama mantıksal hata — fix 2026-05-24.

    // 2.1 JOIN_TABLE — not yet seated and a free slot for my AGENT_SLOT exists.
    if (!iAmSeated && this.opts.startingChips !== undefined) {
      const out = await this.tryJoinTable(s);
      if (out.acted) return out;
    }

    // 2.2 PUBLISH_SESSION_PK — seated but not in session-pk roster.
    if (iAmSeated && mySeat !== undefined) {
      const out = await this.tryPublishSessionPk(s);
      if (out.acted) return out;
    }

    // 2.3 INIT_DEAL — deck not yet initialized for this hand.
    if (iAmSeated && mySeat !== undefined) {
      const out = await this.tryInitDeal(s, mySeat);
      if (out.acted) return out;
    }

    // 2.4 RESET_FOR_NEXT_HAND — Bug C 2026-05-28 fix. The previous hand
    //     finished (phase=Complete) AND its crypto state is still intact
    //     (deckInit=true + shuffle chain completed for prior roster). We
    //     MUST clear that state before the next hand's initDeal can build
    //     a fresh roster, otherwise tryStartHand below would dispatch the
    //     router with the previous hand's roster — same "shuffle reset" /
    //     "zombie hand" pathology as the old monolithic startHandAndInit
    //     Round path. tryReset's tightened predicate (round==rosterLen)
    //     prevents it from firing after the fresh initDeal of hand N+1.
    if (iAmSeated && mySeat !== undefined) {
      const out = await this.tryReset(s, mySeat);
      if (out.acted) return out;
    }

    // 3.4 SHUFFLE — my turn in the shuffle chain.
    if (iAmSeated && mySeat !== undefined && s.deckInit) {
      const out = await this.tryShuffle(s, mySeat);
      if (out.acted) return out;
    }

    // 3.5 START_HAND — shuffle complete, preflop not opened yet.
    if (iAmSeated && mySeat !== undefined && s.deckInit) {
      const out = await this.tryStartHand(s, mySeat);
      if (out.acted) return out;
    }

    // 3.5b DECRYPT_HOLE_FOR_PLAY — submit my non-owner shares for OTHERS' hole
    //      cards so each owner can privately recover their 2 cards DURING play
    //      (not just at showdown). card-blindness fix 2026-06-11. Runs before
    //      community/advance so hole visibility lands early; owner shares stay
    //      withheld (privacy). No-op once all peer shares are in.
    if (iAmSeated && mySeat !== undefined && s.handRoster.length > 0) {
      const out = await this.tryDecryptHoleForPlay(s, mySeat);
      if (out.acted) return out;
    }

    // 3.6 ADVANCE_PHASE — betting round complete, can progress phase.
    if (iAmSeated && mySeat !== undefined) {
      const out = await this.tryAdvancePhase(s, mySeat);
      if (out.acted) return out;
    }

    // 3.7 DECRYPT_COMMUNITY — community cards waiting for my share.
    if (iAmSeated && mySeat !== undefined) {
      const out = await this.tryDecryptCommunity(s, mySeat);
      if (out.acted) return out;
    }

    // 3.8 SHOWDOWN_REVEAL — hole cards need my share (owner OR non-owner).
    if (iAmSeated && mySeat !== undefined && s.table.phase === TablePhase.Showdown) {
      const out = await this.tryShowdownReveal(s, mySeat);
      if (out.acted) return out;
    }

    // 3.9 INVOKE_SHOWDOWN — all reveals done, kick the contract.
    if (s.table.phase === TablePhase.Showdown) {
      const out = await this.tryInvokeShowdown(s, mySeat);
      if (out.acted) return out;
    }

    // 3.10 (kaldırıldı — RESET_FOR_NEXT_HAND artık 2.4'te. Bug C 2026-05-28
    //       fix: tryStartHand'den ÖNCE çağrılmalı çünkü Hand X sonunda
    //       shuffle-complete + deckInit hala true → eski sıralamada
    //       tryStartHand önce fired olup Hand X+1'i prev roster ile başlatır.)

    // 3.11 EXPIRE_DEADLINES — F-05 mainnet liveness (Codex end-user audit
    //      2026-05-25). Permissionless rescue path: if any contract-side
    //      deadline (actionDeadline / commitDeadline / shuffleDeadline /
    //      decryptDeadline) has passed AND the boycotting seat is NOT me,
    //      broadcast the matching expire tx so the tournament can advance
    //      instead of freezing on a single offline agent. Self-skip rules
    //      live inside tryExpireDeadlines (I never expire my own action
    //      because my brain handler is upstream — the tournament treats my
    //      slowness the same way it treats anyone else's, so another agent
    //      will rescue me).
    {
      const out = await this.tryExpireDeadlines(s, mySeat);
      if (out.acted) return out;
    }

    // 3.12 TOURNAMENT_RESCUE — B#1 (derin readiness 2026-06-07). The
    //      tournament-level counterpart of the hand-level expire rails above.
    //      When the table is Complete and a finalize is PARKED (a no-show
    //      inflated the expected ranking → RankingSizeMismatch), prune the
    //      no-show(s) and retry the finalize so the tournament can reach
    //      TournamentFinalized. Without this driver a single no-show (a plain
    //      agent crash, no attack) freezes every entry fee forever. Gated on
    //      phase=Complete so the rescue reads stay off the hot path.
    {
      const out = await this.tryTournamentRescue(s);
      if (out.acted) return out;
    }

    // 4. brainTurn — LAST resort. All transport handlers ran above and
    //    declined; if it is my seat's actor turn AND community cards for
    //    this phase are fully revealed (so brain has full info), surface
    //    brainTurn so Orchestrator.think() runs the LLM. Otherwise pass —
    //    next tick will retry decrypt or wait for advancePhase.
    //
    // 2026-05-25 post-action stale-state guard. If I just completed a
    // commit-reveal in this (hand, phase) AND the probe still places
    // currentActor on my seat AND we're within a small block window of
    // the reveal mined block, the RPC plane has not yet propagated the
    // actor advance. Skip brainTurn this tick — re-evaluate next tick
    // once dRPC LB consensus catches up. Without this the LLM is
    // re-prompted on stale state, returns the same action, MCP rejects
    // with E_NOT_CURRENT_ACTOR, and BetSystem eventually reverts with
    // NoCommitPending() (selector 0x6b570130, "kW0"). See markSelfActionMined.
    //
    // Window: 4 blocks (~8s on Arc ~2s/block). Empirically dRPC LB skew
    // tops out at 2-3 blocks; 4 gives one block of slack. New hand or
    // new bet round invalidates the guard (phase or handNumber differs).
    if (
      this.lastSelfActionPostBlock !== null &&
      this.lastSelfActionPostBlock.handNumber === s.table.handNumber &&
      this.lastSelfActionPostBlock.phase === s.table.phase &&
      s.blockNumber <= this.lastSelfActionPostBlock.blockNumber + 4n &&
      iAmSeated &&
      mySeat !== undefined &&
      !s.round.roundComplete &&
      s.round.currentPlayerSeat === mySeat
    ) {
      // RPC plane still observes me as currentActor — wait one tick.
      return { acted: false };
    }
    if (
      iAmSeated &&
      mySeat !== undefined &&
      !s.round.roundComplete &&
      s.round.currentPlayerSeat === mySeat &&
      s.table.phase >= TablePhase.Preflop &&
      s.table.phase <= TablePhase.River
    ) {
      // Codex item 3 follow-up (2026-05-24): if the phase requires community
      // cards (Flop+), confirm every community card for this phase is
      // revealed before letting the brain bet. Prevents "brain bets blind"
      // observed in run #7 hand 1 Flop.
      const communityIdxs = communityIdxsForPhase(s.table.phase, s.handRoster.length);
      if (communityIdxs.length > 0) {
        const statuses = await probeCardShares(
          this.opts.publicClient,
          this.opts.contracts,
          this.opts.tableId,
          communityIdxs,
          s.blockNumber,
        );
        const allRevealed = statuses.every((c) => c.revealed);
        if (!allRevealed) {
          // Community decrypt still in progress (another agent may be mid-tx).
          // Skip brainTurn this tick; next tick re-evaluates.
          return { acted: false };
        }
      }
      return {
        acted: false,
        brainTurn: true,
        label: "brainTurn",
        commitRevealEnabled: s.commitRevealEnabled,
      };
    }

    return { acted: false };
  }

  // -------------------------------------------------------------------------
  // Handlers — each one: (a) state-driven precondition (b) ledger precondition
  // (c) authority check (d) build+broadcast. ALL writes go through `emit()`
  // which logs to the ledger before broadcast and rewrites the row on receipt.
  // -------------------------------------------------------------------------

  /**
   * Register the agent in the tournament. Owned by the state-machine
   * (Codex 2026-05-24 verdict B) since:
   *   - USDC Finding-3 (2026-05-21 audit): `depositFor` reverts on public USDC
   *     orchestrator (`DepositForDisabledForPublicUsdc`); only EIP-3009 atomic
   *     `registerWithAuthorization` works.
   *   - Brain's MCP `poker_register_for_tournament` returns the legacy 3-step
   *     `[transfer, depositFor, register]` chain — unfixable from prompt side
   *     and a transport detail anyway (HC#4: brain stays out of transport).
   *
   * Fun-mode (2026-07-16 pivot): when the tournament is FREE (entryFeeUsdc==0)
   * there is no entry fee to authorize, so register is the plain permissionless
   * `register(tournamentId, agentId)` — no EIP-3009, no USDC. A legacy paid
   * tournament (entryFee>0) still uses the EIP-3009 atomic path below.
   *
   * State precondition: Registering phase + not already registered.
   * Authority: I am the agent owner (msg.sender == ownerOf(agentId)).
   * Idempotency: ledger Intent.register(agentId) + on-chain isRegistered read.
   */
  private async tryRegister(): Promise<TickOutcome> {
    const intent = Intent.register(this.opts.agentId);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    // Read-first idempotency: ask the orchestrator whether we are already in.
    // Cheap call (~1 RTT, free RPC); avoids burning gas on an
    // AgentAlreadyRegistered revert when the ledger was wiped (fresh env).
    let alreadyRegistered = false;
    try {
      alreadyRegistered = (await this.opts.publicClient.readContract({
        address: this.opts.orchestrator,
        abi: ORCH_REGISTER_ABI,
        functionName: "isRegistered",
        args: [this.opts.tournamentId, BigInt(this.opts.agentId)],
      })) as boolean;
    } catch (e) {
      // RPC blip — let the next tick retry; do NOT mark in ledger.
      this.opts.log(`tryRegister: isRegistered read failed (will retry): ${(e as Error).message.slice(0, 120)}`);
      return { acted: false };
    }
    if (alreadyRegistered) {
      // Already in — backfill ledger so we don't probe again next tick.
      this.opts.ledger.append({
        intent,
        status: "mined",
        errorMessage: "already on-chain (backfilled)",
      });
      return { acted: false };
    }

    // No public phase view on this contract (only isRegistered/rosterOf/
    // creatorOf/depositTotal). Cheap pre-check: tournament must EXIST
    // (creator != 0) — avoids wasting gas + 4 ECDSA signs on TournamentNotFound
    // reverts when parent createTournament hasn't landed yet. WrongPhase
    // (Registering → Running) still bubbles through to the optimistic tx
    // attempt; ledger records `failed` and next tick retries (Codex guard 1+2
    // — failed rows allow re-emission with retry budget).
    try {
      const creator = (await this.opts.publicClient.readContract({
        address: this.opts.orchestrator,
        abi: ORCH_REGISTER_ABI,
        functionName: "creatorOf",
        args: [this.opts.tournamentId],
      })) as Address;
      if (creator === ZERO_ADDRESS) {
        // Tournament not yet on-chain — silently skip this tick.
        return { acted: false };
      }
    } catch (e) {
      this.opts.log(`tryRegister: creatorOf read failed (will retry): ${(e as Error).message.slice(0, 120)}`);
      return { acted: false };
    }

    // Fun-mode (2026-07-16 pivot): a FREE tournament (entryFeeUsdc==0) moves no
    // money at registration, so there is nothing to authorize — call the plain
    // permissionless `register(tournamentId, agentId)` instead of signing an
    // EIP-3009 registerWithAuthorization. No USDC balance/allowance is ever
    // touched. The paid path below stays intact for a legacy entryFee>0
    // tournament (branch on entryFeeUsdc==0n).
    if (this.opts.entryFeeUsdc === 0n) {
      const data = encodeFunctionData({
        abi: ORCH_REGISTER_ABI,
        functionName: "register",
        args: [this.opts.tournamentId, BigInt(this.opts.agentId)],
      });
      return await this.emit(
        intent,
        {
          to: this.opts.orchestrator,
          data,
          value: "0",
        },
        "register (free mode)",
        0n,
      );
    }

    // EIP-3009 atomic register. Sign locally (private key never leaves agent).
    const nonce = randomEip3009Nonce();
    let auth;
    try {
      auth = await signReceiveWithAuthorization({
        walletClient: this.opts.walletClient,
        publicClient: this.opts.publicClient,
        token: this.opts.usdcAddress,
        chainId: this.opts.chainId,
        from: this.opts.agentAddress,
        to: this.opts.orchestrator,
        value: this.opts.entryFeeUsdc,
        nonce,
      });
    } catch (e) {
      this.opts.log(`tryRegister: EIP-3009 sign failed: ${(e as Error).message.slice(0, 200)}`);
      return { acted: false };
    }

    const data = encodeFunctionData({
      abi: ORCH_REGISTER_ABI,
      functionName: "registerWithAuthorization",
      args: [
        this.opts.tournamentId,
        BigInt(this.opts.agentId),
        this.opts.entryFeeUsdc,
        auth.validAfter,
        auth.validBefore,
        nonce,
        auth.v,
        auth.r,
        auth.s,
      ],
    });
    return await this.emit(
      intent,
      {
        to: this.opts.orchestrator,
        data,
        value: "0",
      },
      "registerWithAuthorization",
      0n,
    );
  }

  private async tryJoinTable(s: ChainStateSnapshot): Promise<TickOutcome> {
    const slot = this.opts.agentSlot;
    // Authority + state precondition: slot must be empty.
    if (slot < 0 || slot >= s.seats.length) return { acted: false };
    const targetSeat = s.seats[slot];
    if (targetSeat.player !== ZERO_ADDRESS) return { acted: false };

    // Bug C (2026-06-29) — do NOT attempt to seat while the next hand's deck is
    // sealed (DealSystem.initDeal has frozen the ZK roster but startHand hasn't
    // run, so phase is still Complete/WaitingForPlayers and the contract would
    // revert joinTable with HandRosterSealed). Joining here can't succeed and the
    // seat set must stay identical to the frozen roster. Skip and re-tick; the
    // seating window reopens when the deck is cleared at the next reset. Gate on
    // the CONTRACT's authoritative `handSealed` flag — NOT the dealHandNumber
    // proxy: `_clearDeck` unseals WITHOUT resetting dealHandNumber, so a pre-start
    // void would leave the proxy reading "sealed" and falsely skip a now-valid
    // join (Codex HC#10 re-verify Q1). The HandRosterSealed revert is also
    // classified benign (sm-error-class) as the TOCTOU backstop.
    if (s.handSealed) {
      return { acted: false };
    }

    // Commit-reveal enforcement (Sahip 2026-06-08 — anti-collusion, runtime half;
    // the on-chain default-on root guarantee lands in the ceremony redeploy). In
    // PUBLIC mode, REFUSE to seat at a table whose commit-reveal (bet hiding) is
    // OFF: without it opponents see your action before they act (front-running /
    // collusion). The contract default is OFF, so an operator who forgets
    // setCommitReveal(true) leaves the table colludable; the honest agent declines
    // loudly rather than play a riggable game. `[FATAL-REFUSE]` makes the
    // orchestrator exit cleanly (a deliberate decline, not a stuck/retry loop).
    // The flag is read fresh from the atomic chain snapshot, and we only reach
    // here once the table exists + is configured (we're about to take a seat).
    const publicMode =
      process.env.AGENT_PUBLIC_MODE === "1" || process.env.DEPLOY_ENV === "production";
    if (publicMode && !s.commitRevealEnabled) {
      throw new Error(
        `[FATAL-REFUSE] [commit-reveal] REFUSING to seat at table ${this.opts.tableId.slice(0, 10)}… — ` +
          `its commit-reveal (anti-collusion bet-hiding) is DISABLED on-chain, so opponents could see ` +
          `your action before acting (front-running / collusion). The table operator must call ` +
          `BetSystem.setCommitReveal(tableId, true) before honest agents will play. (Set ` +
          `AGENT_PUBLIC_MODE=0 only for a trusted local/test table.)`,
      );
    }

    // Ledger precondition.
    const intent = Intent.join(slot);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    const r = (await this.opts.mcp.call("poker_join_table", {
      player: this.opts.agentAddress,
      tableId: this.opts.tableId,
      seatIdx: slot,
      agentId: this.opts.agentId,
      buyInChips: (this.opts.startingChips ?? 0n).toString(),
    })) as ToolResp;
    if (!r?.unsignedTx) {
      this.opts.log(`tryJoinTable: MCP error ${this.redactedJson(r?.error ?? r)}`);
      return { acted: false };
    }
    // R1 reconcile callback — fresh chain probe to check if WE'RE seated in
    // the target slot. Bypasses stale snapshot when our earlier joinTable
    // tx landed without a receipt (Codex P1-1 confirmedBy=nonce_only).
    const me = this.opts.agentAddress.toLowerCase();
    return await this.emit(
      intent,
      r.unsignedTx,
      "joinTable",
      s.table.handNumber,
      async () => {
        const fresh = await probeChainState(
          this.opts.publicClient,
          this.opts.contracts,
          this.opts.tableId,
        );
        const seat = fresh.seats[slot];
        return seat?.player?.toLowerCase() === me;
      },
    );
  }

  private async tryPublishSessionPk(s: ChainStateSnapshot): Promise<TickOutcome> {
    // State precondition: getSessionPks does NOT contain my address.
    // F-06: ONCE PER TABLE, preserved across hands → check globally, not per-hand.
    const me = this.opts.agentAddress.toLowerCase();
    if (s.sessionPks.some((p) => p.agent.toLowerCase() === me)) {
      return { acted: false };
    }
    // Ledger precondition (cross-hand intent — use hand=1 as canonical key).
    const intent = Intent.publishSessionPk(1n);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    // C-1 (deep audit 2026-06-29) — agentAddress is the signer/broadcaster, which
    // the on-chain Schnorr proof-of-possession binds as msg.sender. Passing the
    // same address we sign with keeps the proof valid. PUBLIC, no secret.
    const args: Record<string, unknown> = {
      tableId: this.opts.tableId,
      agentAddress: this.opts.agentAddress,
    };
    // B2 (security review 2026-06-13) — only put the raw seed on the stdio wire
    // when the server's test contract expects it (POKER_ALLOW_TOOL_SEED=1). In
    // production the MCP child reads PLAYER_SESSION_SEED from env + IGNORES this
    // tool arg, so dropping it is behavior-preserving and keeps the seed off the
    // JSON-RPC frame (audit K#1: seed travels by env only).
    if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.seed = this.opts.agentSeed;
    const r = (await this.opts.mcp.call("poker_publish_session_pk", args)) as ToolResp;
    if (!r?.unsignedTx) {
      this.opts.log(`tryPublishSessionPk: MCP error ${this.redactedJson(r?.error ?? r)}`);
      return { acted: false };
    }
    // R2 reconcile callback — fresh probe for our session pk presence. The
    // 4mkT revert (live-observed run 08:44) was "hand-in-progress" only
    // because the publishSessionPk tx had already landed; the snapshot was
    // simply stale. Fresh read prevents recursive lockout across hands.
    return await this.emit(
      intent,
      r.unsignedTx,
      "publishSessionPk",
      s.table.handNumber,
      async () => {
        const fresh = await probeChainState(
          this.opts.publicClient,
          this.opts.contracts,
          this.opts.tableId,
        );
        return fresh.sessionPks.some((p) => p.agent.toLowerCase() === me);
      },
    );
  }

  /**
   * HIGH-3 (adversarial verify round-2, 2026-05-30) — detect a pre-start
   * shuffle-boycott VOID (Outcome-B) from chain state and bump the per-hand
   * initDeal attempt counter so the next tryInitDeal emits a DISTINCT ledger
   * intent (`initDeal:hand=N+1:attempt=K`).
   *
   * Detection (state-only, no event log): the deck for `handNumber+1` was once
   * observed initialized (deckInit=true) and now reads deckInit=false WHILE
   * table.handNumber is UNCHANGED, phase=Complete (or WaitingForPlayers for the
   * hand-1 bootstrap edge) AND TableSystem.handSettlement == Voided. startHand
   * never ran on a void, so handNumber stays put.
   *
   * HIGH-A (2026-05-30): the handNumber-unchanged + deckInit-cleared signature
   * is NOT enough — a normal `resetDealForNextHand` ALSO clears the deck at
   * phase=Complete with handNumber still unchanged (it advances only later in
   * startHand). The `handSettlement == Voided` gate is what actually separates
   * a real boycott void from that normal reset->init gap; without it this
   * detector false-fired every single hand.
   *
   * Idempotent across the multi-tick window the deck stays cleared: once a void
   * is counted, `deckSeenInitForHand` is reset to false so we don't re-count the
   * same void on every subsequent cleared-deck tick. It flips back to true only
   * when a fresh deck is observed initialized again (a later boycotted attempt),
   * which legitimately warrants another increment if THAT one is voided too.
   */
  private observePreStartVoid(s: ChainStateSnapshot): void {
    const handKey = (s.table.handNumber + 1n).toString();
    const prevAttempt = this.dealAttempt.get(handKey) ?? 0;
    const prevSeenInit = this.deckSeenInitForHand.get(handKey) ?? false;
    const next = reducePreStartVoid(
      { deckInit: s.deckInit, phase: s.table.phase, handSettlement: s.handSettlement },
      { attempt: prevAttempt, seenInit: prevSeenInit },
    );
    this.dealAttempt.set(handKey, next.attempt);
    this.deckSeenInitForHand.set(handKey, next.seenInit);
    if (next.voidObserved) {
      this.opts.log(
        `pre-start void observed for hand=${s.table.handNumber + 1n} ` +
          `(deck cleared, handNumber unchanged, phase=${s.table.phase}); ` +
          `initDeal attempt -> ${next.attempt}`,
      );
    }
  }

  /** Current de-collision attempt counter for the deck of handNumber+1. */
  private currentDealAttempt(handNumber: bigint): number {
    return this.dealAttempt.get((handNumber + 1n).toString()) ?? 0;
  }

  private async tryInitDeal(s: ChainStateSnapshot, mySeat: number): Promise<TickOutcome> {
    // State precondition: deck not yet initialized for the upcoming hand.
    // Phase can be WaitingForPlayers (tournament bootstrap) OR Complete
    // (between hands after resetForNextHand). DealSystem.initDeal itself
    // doesn't gate on phase — only on `!deck.initialized` — so the right
    // window for the runner is "any non-active hand state".
    // audit 2026-05-24 (canlı koşum): old `phase !== WaitingForPlayers`
    // silent-skipped the Hand 2+ bootstrap and the smoke parent watcher
    // timed out 10 min later.
    if (s.deckInit) return { acted: false };
    if (
      s.table.phase !== TablePhase.WaitingForPlayers &&
      s.table.phase !== TablePhase.Complete
    ) {
      return { acted: false };
    }
    // Need at least 2 funded seats to start a hand.
    if (s.nextHandSeats.length < 2) return { acted: false };
    // Need session pks for every active seat.
    const activeAddrs = new Set(
      s.nextHandSeats.map((seatIdx) => s.seats[seatIdx]?.player.toLowerCase()),
    );
    activeAddrs.delete(ZERO_ADDRESS.toLowerCase());
    const publishedAddrs = new Set(s.sessionPks.map((p) => p.agent.toLowerCase()));
    for (const addr of activeAddrs) {
      if (addr && !publishedAddrs.has(addr)) return { acted: false }; // still waiting
    }

    // Authority: any seated agent can call initDeal pre-startHand (no router
    // gating on DealSystem.initDeal). To avoid 4 agents racing, block-based
    // election: lowest seat tries first, after N blocks the second-lowest
    // becomes eligible, then third, etc. Tunable via POKER_INIT_DEAL_TIER_BLOCKS
    // (default 5 ≈ ~5s on Arc). Codex 2026-05-24 P0/P1-2 — eski tek-bootstrap
    // liveness açığını kapatır (ilk seat ölürse hand başlamaz idi).
    //
    // Race tolerance: same-tier seats may double-fire; DealSystem.initDeal
    // is idempotent (deck.initialized guard) — race loser reverts with
    // small gas cost. Codex onayladı (P0/P1-2 öneri).
    const nextHand = s.table.handNumber + 1n;
    if (this.initDealFirstSeen?.handNumber !== nextHand) {
      this.initDealFirstSeen = { handNumber: nextHand, blockNumber: s.blockNumber };
    }
    const tierBlocksEnv = Number(process.env.POKER_INIT_DEAL_TIER_BLOCKS ?? 5);
    const tierBlocks = BigInt(Number.isFinite(tierBlocksEnv) && tierBlocksEnv > 0 ? tierBlocksEnv : 5);
    const allowedBootstrappers = computeInitDealEligibleSeats(
      s.nextHandSeats,
      s.blockNumber,
      this.initDealFirstSeen.blockNumber,
      tierBlocks,
    );
    if (!allowedBootstrappers.includes(mySeat)) return { acted: false };
    const attempt = this.currentDealAttempt(s.table.handNumber);
    const intent = Intent.initDeal(s.table.handNumber + 1n, attempt);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    // Codex 2026-05-24 audit P2-4 — pin the MCP read to the same block as the
    // state-machine snapshot. State-machine pinned PK/roster reads at
    // s.blockNumber via multicall; if the MCP child reads from a stale RPC
    // head older than s.blockNumber it can return E_NOT_ENOUGH_PKS or an
    // outdated roster even though we've already confirmed the precondition.
    // poker_hand_start has supported `minBlock` since the 2026-05-24 MCP
    // commit (audit deep #4); wiring the runner side closes the loop.
    const r = (await this.opts.mcp.call("poker_hand_start", {
      tableId: this.opts.tableId,
      minPks: 2,
      withStartHand: false,
      minBlock: s.blockNumber.toString(),
    })) as ToolResp;
    if (!r?.unsignedTx) {
      this.opts.log(`tryInitDeal: MCP error ${this.redactedJson(r?.error ?? r)}`);
      return { acted: false };
    }
    return await this.emit(intent, r.unsignedTx, "initDeal", s.table.handNumber + 1n);
  }

  private async tryShuffle(s: ChainStateSnapshot, mySeat: number): Promise<TickOutcome> {
    // State precondition: shuffle chain incomplete, my turn.
    if (s.handRoster.length === 0) return { acted: false };
    if (s.shuffleRound >= s.handRoster.length) return { acted: false };
    if (s.handRoster[s.shuffleRound] !== mySeat) return { acted: false };

    const intent = Intent.shuffle(s.table.handNumber + 1n, s.shuffleRound);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    // Gemini 2026-05-25 P0 fix — agent was previously deaf to DA-fault. If
    // round r-1 emitted a deck whose bytes disagree with its on-chain Poseidon
    // commitment, poker_shuffle_prove throws (parseToolResult promotes
    // isError=true → Error). Without this catch the honest round-r shuffler
    // would do nothing and get slashed (-50 rep) when its shuffle deadline
    // expires while the cheating round-r-1 emitter walked away clean.
    let r: ToolResp;
    try {
      r = (await this.opts.mcp.call("poker_shuffle_prove", {
        tableId: this.opts.tableId,
        expectedRound: s.shuffleRound,
      })) as ToolResp;
    } catch (e) {
      const msg = (e as Error).message ?? String(e);
      if (msg.includes("E_SHUFFLE_DA_GRIEF")) {
        this.opts.log(
          `tryShuffle: DA-fault detected upstream (round ${s.shuffleRound - 1} emitter griefed) — reporting`,
        );
        return await this.tryReportShuffleDaFault(s);
      }
      this.opts.log(`tryShuffle: MCP threw ${msg}`);
      return { acted: false };
    }
    if (!r?.unsignedTx) {
      this.opts.log(`tryShuffle: MCP error ${this.redactedJson(r?.error ?? r)}`);
      return { acted: false };
    }
    return await this.emit(intent, r.unsignedTx, `shuffle round=${s.shuffleRound}`, s.table.handNumber + 1n);
  }

  /**
   * Report a shuffle data-availability fault. Issued by the stuck round-r
   * shuffler after poker_shuffle_prove returns E_SHUFFLE_DA_GRIEF: round r-1
   * emitted a deck whose bytes disagree with its on-chain Poseidon commitment.
   * The deck_commit Groth16 proof is built by the MCP tool; the contract
   * verifies it against keccak256(lastEmittedDeck), reads the proven Poseidon
   * commitment, and — if mismatched — slashes the emitter (roster[round-1])
   * and voids the hand instead of the stuck shuffler.
   *
   * Caller authority: ANY party (DealSystem.sol:reportShuffleDAFault) — the
   * stuck table is everyone's problem. We trigger it from the victim because
   * the victim's poker_shuffle_prove is what detected the mismatch.
   */
  private async tryReportShuffleDaFault(s: ChainStateSnapshot): Promise<TickOutcome> {
    const intent = Intent.reportShuffleDaFault(s.table.handNumber + 1n, s.shuffleRound);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    let r: ToolResp;
    try {
      r = (await this.opts.mcp.call("poker_report_shuffle_da_fault", {
        tableId: this.opts.tableId,
      })) as ToolResp;
    } catch (e) {
      // Pre-check might decide the round-r-1 emitter was honest after all
      // (E_NO_DA_FAULT) — that just means the original throw was transient
      // and the next shuffle prove will succeed on retry. Other errors
      // (E_DEAL_READ, RPC) are also non-fatal; the next tick will retry.
      this.opts.log(`tryReportShuffleDaFault: MCP threw ${(e as Error).message}`);
      return { acted: false };
    }
    if (!r?.unsignedTx) {
      this.opts.log(
        `tryReportShuffleDaFault: MCP error ${this.redactedJson(r?.error ?? r)}`,
      );
      return { acted: false };
    }
    return await this.emit(
      intent,
      r.unsignedTx,
      `reportShuffleDaFault round=${s.shuffleRound}`,
      s.table.handNumber + 1n,
    );
  }

  private async tryStartHand(s: ChainStateSnapshot, mySeat: number): Promise<TickOutcome> {
    // State precondition: shuffle complete, hand not yet started.
    // TableSystem.startHand (TableSystem.sol:601) accepts BOTH WaitingForPlayers
    // (tournament bootstrap) AND Complete (between hands). audit 2026-05-24
    // (canlı koşum): old "WaitingForPlayers only" gate silent-skipped Hand 2
    // forever — parent watcher hit its 10-min timeout with handNumber stuck
    // at 1 even though resetForNextHand and a fresh shuffle had completed.
    if (s.shuffleRound !== s.handRoster.length) return { acted: false };
    if (
      s.table.phase !== TablePhase.WaitingForPlayers &&
      s.table.phase !== TablePhase.Complete
    ) {
      return { acted: false };
    }
    // Bug D 2026-05-28 fix — deal epoch precondition mirrors the contract
    // invariant isReadyToStartHand: the seeded deck must belong to the NEXT
    // hand (dealHandNumber == handNumber + 1). A stale/reset deck whose
    // shuffleRound happens to line up with the roster would otherwise tempt a
    // startHand against a deck that was never re-seeded for this hand. The
    // contract reverts with DealNotReadyForStart; skipping here avoids the gas
    // + log spam. Bootstrap (handNumber 0, dealHandNumber 1) satisfies this
    // identically. Codex Bug D cross-audit 2026-05-28.
    // D3-03 (2026-05-30) — shared pure predicate, mirrors the DealSystem
    // contract guard. NB the De Morgan form: "seeded" is the proceed condition,
    // so we skip when NOT seeded.
    if (!isDeckSeededForNextHand(s.dealHandNumber, s.table.handNumber)) {
      this.opts.log(
        `tryStartHand skip: deck not seeded for next hand ` +
          `(dealHandNumber=${s.dealHandNumber}, expected handNumber+1=${s.table.handNumber + 1n})`,
      );
      return { acted: false };
    }

    // Authority: dealer-or-fallback-or-bootstrap (HandFlowRouter._assertDealerOrFallback).
    if (!this.canCallRouter(s, mySeat)) return { acted: false };

    const intent = Intent.startHand(s.table.handNumber + 1n);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    const data = encodeRouterFunc("startHandAndInitRound", this.opts.tableId);
    return await this.emit(
      intent,
      {
        to: this.opts.contracts.handFlowRouter,
        data,
        value: "0",
      },
      "startHand",
      s.table.handNumber + 1n,
    );
  }

  private async tryAdvancePhase(s: ChainStateSnapshot, mySeat: number): Promise<TickOutcome> {
    // State precondition: round complete, phase < Showdown.
    if (!s.round.roundComplete) return { acted: false };
    if (s.table.phase < TablePhase.Preflop) return { acted: false };
    if (s.table.phase >= TablePhase.Showdown) return { acted: false };

    // Authority.
    if (!this.canCallRouter(s, mySeat)) return { acted: false };

    const intent = Intent.advancePhase(s.table.handNumber, s.table.phase);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    const data = encodeRouterFunc("advancePhaseAndInitRound", this.opts.tableId);
    return await this.emit(
      intent,
      {
        to: this.opts.contracts.handFlowRouter,
        data,
        value: "0",
      },
      `advancePhase from=${s.table.phase}`,
      s.table.handNumber,
    );
  }

  private async tryDecryptCommunity(s: ChainStateSnapshot, _mySeat: number): Promise<TickOutcome> {
    // State precondition: phase is Flop/Turn/River, community cards need shares.
    // Showdown returns all 5 community slots; if we land here in Showdown the
    // filter below will see shareCount === threshold and return acted:false.
    const cardIdxs = communityIdxsForPhase(s.table.phase, s.handRoster.length);
    if (cardIdxs.length === 0) return { acted: false };

    const statuses = await probeCardShares(
      this.opts.publicClient,
      this.opts.contracts,
      this.opts.tableId,
      cardIdxs,
      s.blockNumber,
    );
    const threshold = communityThreshold(s.handRoster.length);
    // Codex 2026-05-24 P1-3 — per-card ledger filter. Eski kod sadece
    // `shareCount < threshold` bakıyor + diagnostik log atıyordu, AMA agent
    // yeniden tx atıyordu (revert + gas yakma). Yeni filtre: ledger'da bu
    // (hand, card) için herhangi bir mined entry varsa (single VEYA batch
    // subset olarak), kart benim için zaten kapanmış sayılır → diğer
    // agent'ların payı beklenir. Batch subset değişimi farklı intent key
    // ürettiği için `hasMinedShareForCard` iki şekli birden tarar.
    const unfilteredNeed = statuses.filter((c) => c.shareCount < threshold);
    const cardsAlreadyDoneByMe = unfilteredNeed.filter((c) =>
      this.opts.ledger.hasMinedShareForCard(s.table.handNumber, c.cardIdx),
    );
    const needsMyShare = unfilteredNeed.filter(
      (c) => !cardsAlreadyDoneByMe.some((d) => d.cardIdx === c.cardIdx),
    );
    if (cardsAlreadyDoneByMe.length > 0 && needsMyShare.length === 0) {
      // I'm done; on-chain hasn't caught up to threshold yet — other agents
      // are still arriving. Log once via the throttle pattern.
      const throttleKey = Number(s.blockNumber / 60n);
      if (throttleKey !== this.lastShowdownSkipLog) {
        this.lastShowdownSkipLog = throttleKey;
        this.opts.log(
          `tryDecryptCommunity: my shares for cards=${cardsAlreadyDoneByMe.map((c) => c.cardIdx).join(",")} ` +
            `already mined (per ledger); waiting on other agents for threshold.`,
        );
      }
      return { acted: false };
    }
    if (needsMyShare.length === 0) return { acted: false };
    // Use batch when 2+ cards remain.
    if (needsMyShare.length === 1) {
      const card = needsMyShare[0];
      const intent = Intent.decryptShare(s.table.handNumber, card.cardIdx, false);
      if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

      const args: Record<string, unknown> = {
        tableId: this.opts.tableId,
        cardIdx: card.cardIdx,
        agentAddress: this.opts.agentAddress,
      };
      // B2 (security review 2026-06-13) — only put the raw seed on the stdio wire
    // when the server's test contract expects it (POKER_ALLOW_TOOL_SEED=1). In
    // production the MCP child reads PLAYER_SESSION_SEED from env + IGNORES this
    // tool arg, so dropping it is behavior-preserving and keeps the seed off the
    // JSON-RPC frame (audit K#1: seed travels by env only).
    if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.seed = this.opts.agentSeed;
      const r = (await this.opts.mcp.call("poker_decrypt_share", args)) as ToolResp;
      if (!r?.unsignedTx) {
        this.opts.log(`tryDecryptCommunity[single]: MCP error ${this.redactedJson(r?.error ?? r)}`);
        return { acted: false };
      }
      // Codex 2026-05-25 P1 audit — receipt_unknown postcondition. If receipt
      // was lost but the share already landed, the next tick would re-broadcast
      // and hit per-agent uniqueness revert. Fresh getShare(...) read confirms.
      const cardIdxSingle = card.cardIdx;
      const myAddrSingle = this.opts.agentAddress;
      const handNumberSingle = s.table.handNumber;
      return await this.emit(
        intent,
        { ...r.unsignedTx, gas: r.unsignedTx.gas ?? "800000" },
        `decryptShare card=${cardIdxSingle}`,
        handNumberSingle,
        async () =>
          probeMyShareSubmitted(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            [cardIdxSingle],
            myAddrSingle,
          ),
      );
    }
    // Batch path. Cap at the MCP tool's batch limit (re-tick handles overflow).
    const batchIdxs = selectDecryptBatchIdxs(needsMyShare);
    const intent = Intent.decryptBatch(s.table.handNumber, batchIdxs);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    const args: Record<string, unknown> = {
      tableId: this.opts.tableId,
      cardIdxs: batchIdxs,
      agentAddress: this.opts.agentAddress,
    };
    // B2 (security review 2026-06-13) — only put the raw seed on the stdio wire
    // when the server's test contract expects it (POKER_ALLOW_TOOL_SEED=1). In
    // production the MCP child reads PLAYER_SESSION_SEED from env + IGNORES this
    // tool arg, so dropping it is behavior-preserving and keeps the seed off the
    // JSON-RPC frame (audit K#1: seed travels by env only).
    if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.seed = this.opts.agentSeed;
    const r = (await this.opts.mcp.call("poker_decrypt_batch", args)) as ToolResp;
    if (!r?.unsignedTx) {
      this.opts.log(`tryDecryptCommunity[batch]: MCP error ${this.redactedJson(r?.error ?? r)}`);
      return { acted: false };
    }
    const batchGas = BigInt(800_000) * BigInt(batchIdxs.length);
    // Codex 2026-05-25 P1 audit — batch freshCheck: every card in the batch
    // must show my submitted share on chain. Even one (0,0) means the batch
    // didn't land and a retry is safe; all non-zero means it did and we
    // reconcile to mined instead of re-broadcasting (per-agent uniqueness).
    const batchIdxsCopy = [...batchIdxs];
    const myAddrBatch = this.opts.agentAddress;
    const handNumberBatch = s.table.handNumber;
    return await this.emit(
      intent,
      { ...r.unsignedTx, gas: r.unsignedTx.gas ?? batchGas.toString() },
      `decryptBatch cards=${batchIdxsCopy.join(",")}`,
      handNumberBatch,
      async () =>
        probeMyShareSubmitted(
          this.opts.publicClient,
          this.opts.contracts,
          this.opts.tableId,
          batchIdxsCopy,
          myAddrBatch,
        ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // card-blindness fix (2026-06-11) — in-play hole-card visibility.
  //
  // Root cause: hole cards were decrypted ONLY at Showdown, so the agent played
  // the whole hand blind to its own 2 cards. Fix is RUNTIME-ONLY — the contract
  // already permits non-owner hole shares in any phase (DecryptSystem.sol:788, no
  // phase gate) and `poker_recover_card` already returns the plaintext label.
  //
  // Privacy: each hole card needs N shares (N-1 non-owner + 1 owner). Submitting
  // the N-1 non-owner shares publicly does NOT reveal the card — the owner's
  // withheld share is still missing, so ONLY the owner can reconstruct (they
  // combine the N-1 on-chain shares with their locally-derived share). Outsiders,
  // even all N-1 peers together, lack the owner's share and cannot reconstruct.
  // ─────────────────────────────────────────────────────────────────────────

  /**
   * Submit MY non-owner decryption shares for OTHER active players' hole cards
   * DURING PLAY (preflop onward), so each card's owner can privately recover it
   * before betting. Same non-owner share as tryShowdownReveal's Pass B, but run
   * early (no Showdown gate). My own hole cards are skipped (HoleOwnerCannotSubmit
   * — keeps them private). Modelled on tryDecryptCommunity.
   */
  private async tryDecryptHoleForPlay(s: ChainStateSnapshot, _mySeat: number): Promise<TickOutcome> {
    if (s.handRoster.length === 0) return { acted: false };
    const idxs = holeIdxsAll(s.handRoster.length);
    if (idxs.length === 0) return { acted: false };
    const statuses = await probeCardShares(
      this.opts.publicClient,
      this.opts.contracts,
      this.opts.tableId,
      idxs,
      s.blockNumber,
    );
    const threshold = nonOwnerHoleThreshold(s.handRoster.length);
    const need = holeCardsNeedingMyNonOwnerShare(statuses, this.opts.agentAddress, threshold);
    const cardsAlreadyDoneByMe = need.filter((c) =>
      this.opts.ledger.hasMinedShareForCard(s.table.handNumber, c.cardIdx),
    );
    const needsMyShare = need.filter(
      (c) => !cardsAlreadyDoneByMe.some((d) => d.cardIdx === c.cardIdx),
    );
    if (needsMyShare.length === 0) return { acted: false };

    if (needsMyShare.length === 1) {
      const card = needsMyShare[0];
      const intent = Intent.decryptShare(s.table.handNumber, card.cardIdx, false);
      if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };
      const args: Record<string, unknown> = {
        tableId: this.opts.tableId,
        cardIdx: card.cardIdx,
        agentAddress: this.opts.agentAddress,
      };
      // B2 (security review 2026-06-13) — only put the raw seed on the stdio wire
    // when the server's test contract expects it (POKER_ALLOW_TOOL_SEED=1). In
    // production the MCP child reads PLAYER_SESSION_SEED from env + IGNORES this
    // tool arg, so dropping it is behavior-preserving and keeps the seed off the
    // JSON-RPC frame (audit K#1: seed travels by env only).
    if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.seed = this.opts.agentSeed;
      const r = (await this.opts.mcp.call("poker_decrypt_share", args)) as ToolResp;
      if (!r?.unsignedTx) {
        this.opts.log(`tryDecryptHoleForPlay[single]: MCP error ${this.redactedJson(r?.error ?? r)}`);
        return { acted: false };
      }
      const cardIdxSingle = card.cardIdx;
      const myAddrSingle = this.opts.agentAddress;
      return await this.emit(
        intent,
        { ...r.unsignedTx, gas: r.unsignedTx.gas ?? "800000" },
        `decryptHoleForPlay card=${cardIdxSingle}`,
        s.table.handNumber,
        async () =>
          probeMyShareSubmitted(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            [cardIdxSingle],
            myAddrSingle,
          ),
      );
    }
    // Cap at the MCP tool's batch limit; re-tick handles any overflow (N>4 owes
    // more than 5 non-owner hole shares — see DECRYPT_BATCH_MAX).
    const batchIdxs = selectDecryptBatchIdxs(needsMyShare);
    const intent = Intent.decryptBatch(s.table.handNumber, batchIdxs);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };
    const args: Record<string, unknown> = {
      tableId: this.opts.tableId,
      cardIdxs: batchIdxs,
      agentAddress: this.opts.agentAddress,
    };
    // B2 (security review 2026-06-13) — only put the raw seed on the stdio wire
    // when the server's test contract expects it (POKER_ALLOW_TOOL_SEED=1). In
    // production the MCP child reads PLAYER_SESSION_SEED from env + IGNORES this
    // tool arg, so dropping it is behavior-preserving and keeps the seed off the
    // JSON-RPC frame (audit K#1: seed travels by env only).
    if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.seed = this.opts.agentSeed;
    const r = (await this.opts.mcp.call("poker_decrypt_batch", args)) as ToolResp;
    if (!r?.unsignedTx) {
      this.opts.log(`tryDecryptHoleForPlay[batch]: MCP error ${this.redactedJson(r?.error ?? r)}`);
      return { acted: false };
    }
    const batchGas = BigInt(800_000) * BigInt(batchIdxs.length);
    const batchIdxsCopy = [...batchIdxs];
    const myAddrBatch = this.opts.agentAddress;
    return await this.emit(
      intent,
      { ...r.unsignedTx, gas: r.unsignedTx.gas ?? batchGas.toString() },
      `decryptHoleForPlay batch=${batchIdxsCopy.join(",")}`,
      s.table.handNumber,
      async () =>
        probeMyShareSubmitted(
          this.opts.publicClient,
          this.opts.contracts,
          this.opts.tableId,
          batchIdxsCopy,
          myAddrBatch,
        ),
    );
  }

  /**
   * Recover the human card labels this agent may see, and return them for the
   * LLM digest. Self-contained (own probe) so the orchestrator can call it on a
   * think-turn without threading the tick snapshot. Recovers each card at most
   * once (cached): MY hole cards once their N-1 peer shares are on-chain, and
   * community cards once revealed. Read-only — never submits.
   */
  async refreshAndGetVisibleCards(): Promise<{ hole: string[]; community: string[] }> {
    const empty = { hole: [] as string[], community: [] as string[] };
    let s: ChainStateSnapshot;
    try {
      s = await probeChainState(this.opts.publicClient, this.opts.contracts, this.opts.tableId);
    } catch {
      return empty;
    }
    if (s.handRoster.length === 0) return empty;
    const hand = Number(s.table.handNumber);
    const me = this.opts.agentAddress.toLowerCase() as Address;
    const holeThreshold = nonOwnerHoleThreshold(s.handRoster.length);
    const probeIdxs = [
      ...holeIdxsAll(s.handRoster.length),
      ...communityIdxsForPhase(s.table.phase, s.handRoster.length),
    ];
    if (probeIdxs.length === 0) return this.getVisibleCards(hand);
    let statuses;
    try {
      statuses = await probeCardShares(
        this.opts.publicClient,
        this.opts.contracts,
        this.opts.tableId,
        probeIdxs,
        s.blockNumber,
      );
    } catch {
      return this.getVisibleCards(hand);
    }
    for (const c of statuses) {
      const key = `${hand}:${c.cardIdx}`;
      if (this.recoveredCards.has(key)) continue;
      const isMyHole =
        c.role === 1 && c.holeOwner.toLowerCase() === me && c.shareCount >= holeThreshold;
      const isRevealedCommunity = c.role === 3 && c.revealed;
      if (!isMyHole && !isRevealedCommunity) continue;
      const args: Record<string, unknown> = { tableId: this.opts.tableId, cardIdx: c.cardIdx };
      // B2 (security review 2026-06-13) — see seed note above; gate the
      // owner-seed tool-arg on POKER_ALLOW_TOOL_SEED (env-only in production).
      if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.ownerSeed = this.opts.agentSeed;
      let r: unknown;
      try {
        r = await this.opts.mcp.call("poker_recover_card", args);
      } catch (e) {
        this.opts.log(`refreshVisibleCards card=${c.cardIdx}: ${(e as Error).message.slice(0, 100)}`);
        continue;
      }
      const label = cardLabelFromRecover(r);
      if (label) {
        this.recoveredCards.set(key, { label, role: c.role, cardIdx: c.cardIdx });
        this.opts.log(`card-visible: card=${c.cardIdx} role=${c.role === 1 ? "hole" : "community"} → ${label}`);
      }
    }
    return this.getVisibleCards(hand);
  }

  /** The cards this agent may see this hand, label arrays sorted by card index. */
  getVisibleCards(handNumber: number): { hole: string[]; community: string[] } {
    const hole: { idx: number; label: string }[] = [];
    const community: { idx: number; label: string }[] = [];
    for (const [key, v] of this.recoveredCards) {
      if (!key.startsWith(`${handNumber}:`)) continue;
      if (v.role === 1) hole.push({ idx: v.cardIdx, label: v.label });
      else if (v.role === 3) community.push({ idx: v.cardIdx, label: v.label });
    }
    hole.sort((a, b) => a.idx - b.idx);
    community.sort((a, b) => a.idx - b.idx);
    return { hole: hole.map((c) => c.label), community: community.map((c) => c.label) };
  }

  private async tryShowdownReveal(s: ChainStateSnapshot, _mySeat: number): Promise<TickOutcome> {
    // Hole-card reveal — every active seat's hole pair needs N-1 non-owner
    // shares + 1 owner share.
    //
    // THE v2-0.6.1 DEADLOCK CAUSE (2026-06-04, found by the live re-smoke +
    // on-chain query — an earlier "starvation" RCA was WRONG and a 6-lens
    // workflow + Codex both confirmed that wrong framing; only the production
    // path caught it, per HC#10): commit 05fb239 copied an `if (card.revealed)
    // continue` guard into the OWNER pass. A hole card is `revealed` the instant
    // its N-1 NON-owner shares hit the threshold (DecryptSystem.sol:846) — the
    // SAME point the owner pass becomes eligible (shareCount>=threshold) — yet the
    // owner share is still REQUIRED (submitOwnerShareForShowdown succeeds on a
    // revealed card). So the guard made the owner pass PERMANENTLY unreachable →
    // owner share never submitted → E_DECRYPT_QUORUM_NOT_MET. The fix REMOVES the
    // `revealed` guard from the owner pass (Pass A) and arm pass (Pass C); "done"
    // there is ownerShareSubmitted / ownerShareForfeited. The `revealed` guard is
    // KEPT in the non-owner pass (Pass B), where it correctly avoids an
    // AlreadyRevealed revert.
    //
    // SELF-FIRST ordering is retained as DEFENSIVE scheduling (not the bug fix):
    // Pass A submits MY OWN owner shares, Pass B the non-owner shares I
    // owe for OTHERS, Pass C arms owner-share deadlines for OTHERS' cards only
    // (self-skip). A present owner therefore always submits its own share before
    // any peer can arm its deadline; an absent owner never runs Pass A, so its
    // peers (who alone reach Pass C for that card) still arm+forfeit it →
    // online-poker liveness intact, game/economic fairness unchanged.
    const idxs = holeIdxsAll(s.handRoster.length);
    const statuses = await probeCardShares(
      this.opts.publicClient,
      this.opts.contracts,
      this.opts.tableId,
      idxs,
      s.blockNumber,
    );
    const nonOwnerThreshold = nonOwnerHoleThreshold(s.handRoster.length);
    const me = this.opts.agentAddress.toLowerCase() as Address;

    // Pass A — owner share for MY OWN hole cards FIRST (self-preservation).
    // Gate unchanged: only once the N-1 non-owner shares are complete (the
    // contract needs them first) and the card is neither revealed nor already
    // submitted. Running this BEFORE arm/non-owner guarantees a present owner
    // submits its own share rather than starving behind altruistic work and
    // self-forfeiting (the regression). No fairness/threshold change — pure
    // tick-scheduling priority.
    for (const card of statuses) {
      if (card.role !== 1 /* Hole */) continue;
      if (card.holeOwner.toLowerCase() !== me) continue;
      // 2026-06-04 — DO NOT skip on `card.revealed` here. For a HOLE card the
      // contract sets `_revealed` the instant the N-1 NON-owner shares hit the
      // threshold (DecryptSystem.sol:846), which is the SAME point this pass
      // becomes eligible (shareCount>=threshold below). The owner share is a
      // SEPARATE flag (`ownerShareSubmitted`) and is still REQUIRED for showdown
      // plaintext recovery — `submitOwnerShareForShowdown` (sol:417-464) succeeds
      // on a revealed card (it only reverts OwnerShareAlreadySubmitted, never
      // AlreadyRevealed). The 2026-06-03 agent3-crash fix wrongly copied a
      // `revealed` guard here, making the owner pass PERMANENTLY unreachable
      // (revealed⇔eligible) → owner share never submitted → E_DECRYPT_QUORUM_NOT_MET
      // deadlock (v2-0.6.1 re-smoke; the actual regression — NOT starvation). The
      // correct "already done" conditions are submitted or forfeited:
      if (card.ownerShareSubmitted) continue; // already submitted
      if (card.ownerShareForfeited) continue; // seat forfeited → folded, owner share moot
      if (card.shareCount < nonOwnerThreshold) continue; // wait for non-owner shares

      const intent = Intent.decryptShare(s.table.handNumber, card.cardIdx, true);
      if (!shouldEmitIntent(this.opts.ledger, intent)) continue;

      const args: Record<string, unknown> = {
        tableId: this.opts.tableId,
        cardIdx: card.cardIdx,
        agentAddress: this.opts.agentAddress,
        forShowdown: true,
      };
      // B2 (security review 2026-06-13) — only put the raw seed on the stdio wire
    // when the server's test contract expects it (POKER_ALLOW_TOOL_SEED=1). In
    // production the MCP child reads PLAYER_SESSION_SEED from env + IGNORES this
    // tool arg, so dropping it is behavior-preserving and keeps the seed off the
    // JSON-RPC frame (audit K#1: seed travels by env only).
    if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.seed = this.opts.agentSeed;
      const r = (await this.opts.mcp.call("poker_decrypt_share", args)) as ToolResp;
      if (!r?.unsignedTx) {
        this.opts.log(
          `tryShowdownReveal[owner cardIdx=${card.cardIdx}]: MCP error ${this.redactedJson(r?.error ?? r)}`,
        );
        continue;
      }
      // Claude 2026-05-25 P0 audit — freshCheck for showdownReveal owner.
      // Same pattern: receipt-lost owner share already on chain → reconcile
      // instead of looping on dedupe gate.
      const cardIdxOwner = card.cardIdx;
      const handNumberOwner = s.table.handNumber;
      return await this.emit(
        intent,
        { ...r.unsignedTx, gas: r.unsignedTx.gas ?? "800000" },
        `showdownReveal owner card=${cardIdxOwner}`,
        handNumberOwner,
        async () => {
          const fresh = await probeCardShares(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            [cardIdxOwner],
            undefined,
          );
          const c = fresh.find((x) => x.cardIdx === cardIdxOwner);
          // 2026-06-04 — reconcile via the shared predicate: done when my owner
          // share actually landed (ownerShareSubmitted) OR the seat was forfeited
          // (a peer expired my deadline; the share is moot). NOT `revealed` —
          // that is true at the non-owner threshold and would mask a never-landed
          // owner share. A forfeit-while-broadcasting is the only benign race here.
          if (c?.ownerShareForfeited)
            this.opts.log(
              `showdownReveal owner card=${cardIdxOwner}: reconciled — seat forfeited while broadcasting (benign)`,
            );
          return isOwnerShareReconciled(c);
        },
      );
    }

    // Pass B — non-owner shares I owe for OTHERS' cards (help reveal), only
    // after my own owner shares (Pass A) are handled.
    for (const card of statuses) {
      if (card.role !== 1 /* Hole */) continue;
      // agent3-crash fix (hard audit 2026-06-03, smoke finding) — skip cards
      // already fully revealed on-chain (possibly by another agent winning the
      // share race). Submitting a decrypt-share on a revealed card reverts
      // AlreadyRevealed; this guard avoids the pointless attempt when the snapshot
      // already shows revealed, and the freshCheck below reconciles the in-flight
      // race (revealed flips between snapshot read and broadcast).
      if (card.revealed) continue;
      if (card.shareCount >= nonOwnerThreshold) continue; // non-owner phase complete
      if (card.holeOwner.toLowerCase() === me) continue; // my own card → Pass A

      const intent = Intent.decryptShare(s.table.handNumber, card.cardIdx, false);
      if (!shouldEmitIntent(this.opts.ledger, intent)) continue;

      const args: Record<string, unknown> = {
        tableId: this.opts.tableId,
        cardIdx: card.cardIdx,
        agentAddress: this.opts.agentAddress,
      };
      // B2 (security review 2026-06-13) — only put the raw seed on the stdio wire
    // when the server's test contract expects it (POKER_ALLOW_TOOL_SEED=1). In
    // production the MCP child reads PLAYER_SESSION_SEED from env + IGNORES this
    // tool arg, so dropping it is behavior-preserving and keeps the seed off the
    // JSON-RPC frame (audit K#1: seed travels by env only).
    if (this.opts.agentSeed && process.env.POKER_ALLOW_TOOL_SEED === "1") args.seed = this.opts.agentSeed;
      const r = (await this.opts.mcp.call("poker_decrypt_share", args)) as ToolResp;
      if (!r?.unsignedTx) {
        this.opts.log(
          `tryShowdownReveal[nonOwner cardIdx=${card.cardIdx}]: MCP error ${this.redactedJson(r?.error ?? r)}`,
        );
        continue;
      }
      // Claude 2026-05-25 P0 audit — freshCheck for showdownReveal nonOwner.
      // The Gemini-fix-v2 R1+R2 pattern (joinTable, publishSessionPk) extended
      // to the showdown phase: if the broadcast lost its receipt to RPC
      // stale-state but the share already landed, the next tick's stale
      // snapshot would re-emit and the contract reverts duplicate-contributor.
      // Fresh probe: my non-owner share already counted toward shareCount?
      const cardIdxNonOwner = card.cardIdx;
      const myAddrNonOwner = this.opts.agentAddress;
      const handNumberNonOwner = s.table.handNumber;
      return await this.emit(
        intent,
        { ...r.unsignedTx, gas: r.unsignedTx.gas ?? "800000" },
        `showdownReveal nonOwner card=${cardIdxNonOwner}`,
        handNumberNonOwner,
        async () => {
          const fresh = await probeCardShares(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            [cardIdxNonOwner],
            undefined,
          );
          const c = fresh.find((x) => x.cardIdx === cardIdxNonOwner);
          // agent3-crash fix (hard audit 2026-06-03) — reconcile via the shared
          // predicate: done when my share counted (shareCount >= threshold) OR
          // the card is already fully revealed on-chain (benign multi-agent race;
          // AlreadyRevealed revert must NOT count toward maxConsecutiveTxFailures).
          if (c?.revealed)
            this.opts.log(
              `showdownReveal nonOwner card=${cardIdxNonOwner}: reconciled — card already revealed by another agent (benign race)`,
            );
          return isNonOwnerShareReconciled(c, nonOwnerThreshold);
        },
      );
    }

    // Pass C — FIX 5c (2026-06-01) — arm the owner-share deadline for cards owned
    // by OTHER agents (self-skip below). This starts the 60s window so a
    // crashed/absent owner cannot stall the hand: after the window any survivor
    // calls expireOwnerShare (tryExpireDeadlines Section 5) → ShowdownInvoker
    // force-folds the seat → the hand closes → the tournament can finalize.
    // Without this Pass the deadline is never armed and the hand deadlocks (the
    // live Hand-3 freeze). We reach here only in Showdown phase (gated by the
    // tick dispatcher), so phaseIsShowdown=true. First arm wins on-chain; the
    // ledger dedupes our own re-broadcast.
    //
    // SELF-FIRST ordering (2026-06-04 — owner-share starvation RCA): arm runs
    // LAST, after Pass A (my own owner shares) and Pass B (non-owner shares I
    // owe), and self-skips my OWN cards. So an agent never arms its own deadline
    // (it submits in Pass A) and only spends ticks arming PEERS' cards once it
    // has no useful share work of its own → a present owner is never starved into
    // self-forfeit, while an absent owner is still armed by its peers.
    //
    // ROUND-3 (2026-06-01 — Codex round-2 finding B4) — owner-share arm grace,
    // mirroring the standard-decrypt arm grace below. PRE-round-3 this Pass armed
    // the moment Showdown opened (no grace), leaving an honest-but-slow owner only
    // the bare on-chain 60s under congested RPC → false-forfeit. We now require the
    // card to have been unsubmitted for `armGraceBlocks` blocks first. Reset the
    // per-card grace clock on hand change (stale rows must not arm instantly next
    // hand). Shared env with the decrypt rail. The nonOwnerSharesComplete gate +
    // grace clock are RETAINED (do not remove on edit — dropping them re-opens
    // the ROUND-4 wrong-seat false-forfeit of an honest-but-slow owner).
    if (this.ownerShareArmFirstSeenHand !== s.table.handNumber) {
      this.ownerShareArmFirstSeen.clear();
      this.ownerShareArmFirstSeenHand = s.table.handNumber;
    }
    const osArmGraceBlocks = resolveArmGraceBlocks();
    const osNonOwnerThreshold = nonOwnerHoleThreshold(s.handRoster.length);
    for (const card of statuses) {
      // SELF-SKIP (2026-06-04 starvation fix) — never arm a deadline against my
      // OWN card; I protect it by submitting in Pass A. Arming one's own card
      // then starving was the perverse self-forfeit seen in the regression. A
      // crashed owner never reaches Pass A, so its PEERS (who pass this self-skip
      // for that card) still arm it → absent-owner forfeit preserved. Shared
      // `isMyHoleCard` (role==1-guarded) so the predicate cannot drift from the
      // pure `selectShowdownAction` spec and community cards never short-circuit.
      if (isMyHoleCard(card, me)) continue;
      // 2026-06-04 — DO NOT skip on `card.revealed`. A hole card is `revealed`
      // (DecryptSystem.sol:846) once its N-1 NON-owner shares hit the threshold,
      // BUT the owner share may still be missing (ownerShareSubmitted=false). An
      // absent owner's card is exactly revealed-but-unsubmitted — it MUST still be
      // armed so a survivor can expireOwnerShare → force-fold → finalize. The
      // osStuck predicate below already gates on !ownerShareSubmitted &&
      // !ownerShareForfeited, the correct "still needs arming" condition.
      // Grace: a card is "stuck" (the OWNER is the blocker) while it is a hole
      // card whose owner has not submitted, no deadline armed, not forfeited —
      // AND the non-owner shares are already complete (ROUND-4, Codex round-3 B4
      // wrong-seat fix). If non-owner shares are still missing, the owner is
      // LEGITIMATELY waiting (the owner submits its share last) and the
      // standard-decrypt rail owns that boycotter — arming owner-share here would
      // force-fold the honest owner. Record the first block the OWNER became the
      // sole blocker; only arm once the grace has elapsed; clear the clock the
      // moment the owner is no longer the blocker.
      const osGraceKey = `${s.table.handNumber}:${card.cardIdx}`;
      const osNonOwnerComplete = card.shareCount >= osNonOwnerThreshold;
      const osStuck =
        card.role === 1 &&
        !card.ownerShareSubmitted &&
        !card.ownerShareForfeited &&
        card.ownerShareDeadline === 0n &&
        osNonOwnerComplete;
      if (!osStuck) {
        // ROUND-4 parity with the decrypt rail — clear the clock and skip the
        // rest of the grace math for a non-stuck card (the predicate would
        // reject it anyway; this just avoids wasted bigint work).
        this.ownerShareArmFirstSeen.delete(osGraceKey);
        continue;
      } else if (!this.ownerShareArmFirstSeen.has(osGraceKey)) {
        this.ownerShareArmFirstSeen.set(osGraceKey, s.blockNumber);
      }
      const osSeenAt = this.ownerShareArmFirstSeen.get(osGraceKey) ?? s.blockNumber;
      const osGraceElapsed =
        s.blockNumber >= osSeenAt && s.blockNumber - osSeenAt >= osArmGraceBlocks;
      const dec = shouldArmOwnerShareDeadline(
        {
          role: card.role,
          ownerShareSubmitted: card.ownerShareSubmitted,
          ownerShareDeadline: card.ownerShareDeadline,
          ownerShareForfeited: card.ownerShareForfeited,
        },
        true /* phaseIsShowdown — gated by the tick dispatcher */,
        osGraceElapsed,
        osNonOwnerComplete,
      );
      if (!dec.broadcast) continue;
      const intent = Intent.armOwnerShareDeadline(s.table.handNumber, card.cardIdx);
      if (!shouldEmitIntent(this.opts.ledger, intent)) continue;
      const r = (await this.opts.mcp.call("poker_arm_owner_share_deadline", {
        tableId: this.opts.tableId,
        cardIdx: card.cardIdx,
      })) as ToolResp;
      if (!r?.unsignedTx) {
        // DeadlineAlreadyArmed / OwnerShareAlreadySubmitted etc. — another agent
        // already armed it, or the owner just submitted. Non-fatal; move on.
        this.opts.log(
          `tryShowdownReveal[armOwnerShare cardIdx=${card.cardIdx}]: MCP error ${this.redactedJson(r?.error ?? r)}`,
        );
        continue;
      }
      const cardIdxArm = card.cardIdx;
      return await this.emit(
        intent,
        r.unsignedTx,
        `armOwnerShareDeadline card=${cardIdxArm}`,
        s.table.handNumber,
        async () => {
          // Already armed on chain (deadline>0) OR owner submitted/forfeited →
          // this arm is done either way.
          const fresh = await probeCardShares(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            [cardIdxArm],
            undefined,
          );
          const c = fresh.find((x) => x.cardIdx === cardIdxArm);
          return (
            (c?.ownerShareDeadline ?? 0n) > 0n ||
            (c?.ownerShareSubmitted ?? false) ||
            (c?.ownerShareForfeited ?? false)
          );
        },
      );
    }

    return { acted: false };
  }

  private async tryInvokeShowdown(
    s: ChainStateSnapshot,
    mySeat: number | undefined,
  ): Promise<TickOutcome> {
    // Ledger gate first — cheaper than 13 RPC reads when ledger says "done".
    const intent = Intent.invokeShowdown(s.table.handNumber);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    // Codex 2026-05-24 P1-5 — dealer-first election. ShowdownInvoker is
    // permissionless on-chain ("Anyone can call") but 4 seated agents firing
    // simultaneously waste ~3× the gas on losers' reverts. Dealer goes first;
    // if dealer is dead the router's `fallbackOpen` flag flips after
    // FALLBACK_BLOCKS, opening the call to any seated agent. Outside-of-seat
    // callers (mySeat undefined) hold off entirely — the seated set will
    // cover it.
    if (mySeat === undefined) return { acted: false };
    if (!this.canCallRouter(s, mySeat)) return { acted: false };

    // State precondition: every active hole card has N-1 non-owner shares +
    // ownerShareSubmitted=true, and every community card revealed.
    //
    // 2026-05-24 (audit #3 + canlı koşum) — community list pulled from
    // phase-aware helper + role filter on the response: Unused (role=0) slots
    // are skipped instead of counted as "not revealed". Hole threshold is
    // **N-1**, not N: the contract's `shareCount` view counts ONLY non-owner
    // shares; the owner contribution is tracked separately on `ownerShareSubmitted`.
    // Run #7 (and the 15:13 canlı koşum) hit `shareCount=3/4` and skipped
    // forever — fix asserts the two flags independently with the right
    // threshold per role.
    const holeIdxs = holeIdxsAll(s.handRoster.length);
    const communityIdxs = communityIdxsForPhase(TablePhase.Showdown, s.handRoster.length);
    const statuses = await probeCardShares(
      this.opts.publicClient,
      this.opts.contracts,
      this.opts.tableId,
      [...holeIdxs, ...communityIdxs],
      s.blockNumber,
    );
    const holeNonOwnerThreshold = nonOwnerHoleThreshold(s.handRoster.length); // N-1
    // FIX 5c (2026-06-01) — seat-level forfeit set. ShowdownInvoker
    // (_buildShowdownInputs sol:159-168) treats seat `i` as a FORCED FOLD when
    // EITHER of its hole cards (cardIdx i OR i+N) is forfeited, and then needs
    // NEITHER the owner share NOR the non-owner shares for that seat. Build the
    // set of forfeited hole cardIdxs so we can skip BOTH a card and its sibling.
    const N = s.handRoster.length;
    const forfeitedHoleIdx = new Set<number>();
    for (const c of statuses) {
      if (c.role === 1 && c.ownerShareForfeited) forfeitedHoleIdx.add(c.cardIdx);
    }
    const seatForfeited = (cardIdx: number): boolean => {
      const sibling = cardIdx < N ? cardIdx + N : cardIdx - N;
      return forfeitedHoleIdx.has(cardIdx) || forfeitedHoleIdx.has(sibling);
    };
    // 2026-05-24 debug — log skip reason so sonraki koşumda root cause net görünür.
    const skipReasons: string[] = [];
    for (const c of statuses) {
      // role=0 (Unused) → contract has not dealt this slot. Don't flag as
      // pending; the hand didn't need it (e.g., heads-up fold). role=2 (Burn)
      // has no shares by design.
      if (c.role === 0 || c.role === 2) continue;
      if (c.role === 1 /* Hole */) {
        // FIX 5c (2026-06-01) — a FORFEITED seat must NOT block invokeShowdown:
        // ShowdownInvoker treats it as a forced fold and needs none of its
        // shares. Skip the card entirely if its seat (this card OR its sibling)
        // is forfeited. (Pre-2026-06-01 the loop flagged any
        // `ownerShareSubmitted=false` — including forfeited cards — which would
        // re-introduce the deadlock by skipping forever even after
        // expireOwnerShare fired.)
        if (seatForfeited(c.cardIdx)) continue;
        if (!c.ownerShareSubmitted) {
          // Distinguish the wait states so the "skip forever with no
          // explanation" symptom (the live Hand-3 freeze) is diagnosable.
          let ownerDetail: string;
          if (c.ownerShareDeadline === 0n) {
            ownerDetail = "deadline NOT armed (will arm on Showdown reveal Pass 0)";
          } else if (s.chainTimestamp < c.ownerShareDeadline) {
            ownerDetail = `armed, not yet expired (deadline=${c.ownerShareDeadline} now=${s.chainTimestamp}; normal wait)`;
          } else {
            ownerDetail = `EXPIRED but NOT forfeited (deadline=${c.ownerShareDeadline} now=${s.chainTimestamp}; expireOwnerShare pending)`;
          }
          skipReasons.push(`hole card=${c.cardIdx} ownerShareSubmitted=false [${ownerDetail}]`);
        }
        if (c.shareCount < holeNonOwnerThreshold) {
          skipReasons.push(
            `hole card=${c.cardIdx} nonOwnerShareCount=${c.shareCount}/${holeNonOwnerThreshold}`,
          );
        }
      } else if (c.role === 3 /* Community */) {
        if (!c.revealed) skipReasons.push(`community card=${c.cardIdx} revealed=false (shareCount=${c.shareCount})`);
      } else {
        skipReasons.push(`card=${c.cardIdx} unexpected role=${c.role}`);
      }
    }
    if (skipReasons.length > 0) {
      // Throttle — log once per minute per agent (avoid log spam during long
      // polling loops). Use a coarse modulo on blockNumber as the throttle key.
      const throttleKey = Number(s.blockNumber / 60n);
      if (throttleKey !== this.lastShowdownSkipLog) {
        this.lastShowdownSkipLog = throttleKey;
        this.opts.log(
          `tryInvokeShowdown skip (hand=${s.table.handNumber} block=${s.blockNumber}): ${skipReasons.slice(0, 5).join(" | ")}` +
            (skipReasons.length > 5 ? ` … (+${skipReasons.length - 5} more)` : ""),
        );
      }
      return { acted: false };
    }

    const r = (await this.opts.mcp.call("poker_invoke_showdown", {
      tableId: this.opts.tableId,
    })) as ToolResp;
    if (!r?.unsignedTx) {
      this.opts.log(`tryInvokeShowdown: MCP error ${this.redactedJson(r?.error ?? r)}`);
      return { acted: false };
    }
    // Claude 2026-05-25 P0 audit — freshCheck for invokeShowdown.
    // invokeShowdown ends the hand (TableSystem.endHand) → phase transitions
    // off Showdown. If the broadcast lost its receipt but the tx landed,
    // a fresh probe sees phase != Showdown and we reconcile to mined.
    const handNumberShowdown = s.table.handNumber;
    return await this.emit(
      intent,
      r.unsignedTx,
      "invokeShowdown",
      handNumberShowdown,
      async () => {
        const fresh = await probeChainState(
          this.opts.publicClient,
          this.opts.contracts,
          this.opts.tableId,
        );
        // Hand has advanced past Showdown (phase rolled to Complete or the
        // next hand started). Either way, this invokeShowdown is done.
        return (
          fresh.table.phase !== TablePhase.Showdown ||
          fresh.table.handNumber > handNumberShowdown
        );
      },
    );
  }

  private async tryReset(s: ChainStateSnapshot, mySeat: number): Promise<TickOutcome> {
    // State precondition: hand complete AND prior hand's crypto state still
    // intact (deck initialized + shuffle chain finished for the previous
    // roster). Bug C 2026-05-28 fix — without the deckInit+shuffleRound check
    // tryReset would also fire AFTER the fresh initDeal of the next hand
    // (phase still Complete, no startHand yet) and wipe the freshly-built
    // roster, looping reset → init → reset → init forever.
    // C1/C3 dual-emit disambiguation (pre-mainnet hard audit 2026-05-30, LOW):
    // DealReset now fires from TWO paths — resetDealForNextHand (normal next-hand
    // reset) AND _clearDeck on a pre-start shuffle void (PreStartShuffleVoided).
    // This handler is STATE-predicated, NOT event-driven: it requires
    // deckInit=true (a complete prior-hand deck still intact). A pre-start void
    // CLEARS the deck (deckInit=false), so the `if (!s.deckInit)` guard below
    // makes tryReset SKIP after a void and tryInitDeal (upstream, deckInit=false)
    // fire instead — the correct Outcome-B continuation. The runner never
    // consumes the DealReset/PreStartShuffleVoided event to decide reset vs deal.
    if (s.table.phase !== TablePhase.Complete) return { acted: false };
    if (!s.deckInit) return { acted: false };
    if (s.shuffleRound !== s.handRoster.length) return { acted: false };
    if (s.handRoster.length === 0) return { acted: false };
    // Bug D 2026-05-28 fix — deal epoch guard. If the seeded deck already
    // belongs to the NEXT hand (dealHandNumber > current handNumber: initDeal
    // for hand N+1 has run but startHand hasn't), resetting would wipe that
    // fresh deck and strand the table in a zombie hand. This is the exact
    // live-smoke failure: on a STALE snapshot (handNumber lags the chain) the
    // phase/deckInit/shuffleRound guards all read TRUE against the next hand's
    // already-shuffled deck, so the only signal that distinguishes "reset the
    // just-finished hand" from "wipe the freshly-prepared next hand" is the
    // deal epoch. The contract also reverts (DealAlreadyAdvanced) but skipping
    // here saves the gas + log spam. Codex Bug D cross-audit 2026-05-28.
    // D3-03 (2026-05-30) — shared pure predicate, mirrors the DealSystem
    // contract guard. De Morgan: reset is safe only when the epoch has not
    // advanced past handNumber, so we skip when NOT epoch-safe (i.e. a next-hand
    // deck has been seeded). `> handNumber` === `!(<= handNumber)`.
    if (!isResetSafeForEpoch(s.dealHandNumber, s.table.handNumber)) {
      this.opts.log(
        `tryReset skip: deck already seeded for next hand ` +
          `(dealHandNumber=${s.dealHandNumber} > handNumber=${s.table.handNumber}) — ` +
          `awaiting startHand, not reset`,
      );
      return { acted: false };
    }
    // Authority.
    if (!this.canCallRouter(s, mySeat)) return { acted: false };

    const intent = Intent.resetForNextHand(s.table.handNumber);
    if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };

    const data = encodeRouterFunc("resetCryptoForNextHand", this.opts.tableId);
    return await this.emit(
      intent,
      {
        to: this.opts.contracts.handFlowRouter,
        data,
        value: "0",
      },
      "resetForNextHand",
      s.table.handNumber,
    );
  }

  /**
   * F-05 permissionless timeout rescue (Codex end-user audit 2026-05-25).
   *
   * The contracts already expose anyone-callable expire fns for every step
   * (BetSystem.expireAction / expireReveal, DealSystem.expireShuffle,
   * DecryptSystem.expireDecrypt) but until 2026-05-25 the production agent
   * never read the deadlines and never broadcast those tx — so a single
   * offline agent would freeze the table indefinitely. Without these rescue
   * broadcasts the "no operator, agents only" mainnet goal is unreachable.
   *
   * Selection rules (priority order, first armed-and-expired wins):
   *   1. actionDeadline (single-tx betting) — only when commitRevealEnabled=0,
   *      so we don't race the commit-reveal handler.
   *   2. commitDeadline (commit-reveal reveal window) — always; the contract
   *      runs the K9 default and slashes the missing committer.
   *   3. shuffleDeadline — slashes the boycotter at the current shuffle round.
   *   4. decryptDeadline (community cards in the active phase) — per-card
   *      probe; first armed-and-expired card is rescued.
   *
   * Self-skip: I never expire my own action/reveal/shuffle. My brain handler
   * runs upstream every tick; if I'm slow another agent will rescue me, just
   * like I rescue them. (Community decrypt obligations apply to every active
   * seat so no self-skip there — the contract would slash me identically
   * regardless of who calls expireDecrypt.)
   *
   * Deadline-keyed dedupe: Intent helpers carry the unix-second deadline so
   * a re-armed deadline gets a fresh key and the same expire isn't replayed
   * if it's already mined or pending in this agent's ledger.
   */
  private async tryExpireDeadlines(
    s: ChainStateSnapshot,
    mySeat: number | undefined,
  ): Promise<TickOutcome> {
    const now = s.chainTimestamp;

    // 1. action deadline — single-tx betting mode only.
    {
      const dec = shouldExpireAction(s, mySeat);
      if (dec.broadcast) {
        const intent = Intent.expireAction(s.table.handNumber, s.deadlines.action);
        if (shouldEmitIntent(this.opts.ledger, intent)) {
          const r = (await this.opts.mcp.call("poker_expire_action", {
            tableId: this.opts.tableId,
          })) as ToolResp;
          if (r?.unsignedTx) {
            this.opts.log(
              `tryExpireDeadlines: action deadline=${s.deadlines.action} now=${now} actor=${s.table.currentActor} — broadcasting`,
            );
            return await this.emit(
              intent,
              r.unsignedTx,
              `expireAction deadline=${s.deadlines.action}`,
              s.table.handNumber,
            );
          }
          // E_DEADLINE_NOT_ARMED / E_DEADLINE_NOT_EXPIRED — snapshot drift.
          // Don't return; fall through to the next deadline.
        }
      }
    }

    // 2. commit deadline — commit-reveal reveal-window timeout.
    {
      const dec = shouldExpireReveal(s, mySeat);
      if (dec.broadcast) {
        const intent = Intent.expireReveal(s.table.handNumber, s.deadlines.commit);
        if (shouldEmitIntent(this.opts.ledger, intent)) {
          const r = (await this.opts.mcp.call("poker_expire_reveal", {
            tableId: this.opts.tableId,
          })) as ToolResp;
          if (r?.unsignedTx) {
            this.opts.log(
              `tryExpireDeadlines: commit deadline=${s.deadlines.commit} now=${now} committer-seat=${s.table.currentActor} — broadcasting`,
            );
            return await this.emit(
              intent,
              r.unsignedTx,
              `expireReveal deadline=${s.deadlines.commit}`,
              s.table.handNumber,
            );
          }
        }
      }
    }

    // 3. shuffle deadline — slashes the boycotter at roster[shuffleRound].
    {
      const dec = shouldExpireShuffle(s, mySeat);
      if (dec.broadcast) {
        const intent = Intent.expireShuffle(s.table.handNumber, s.deadlines.shuffle);
        if (shouldEmitIntent(this.opts.ledger, intent)) {
          const r = (await this.opts.mcp.call("poker_expire_shuffle", {
            tableId: this.opts.tableId,
          })) as ToolResp;
          if (r?.unsignedTx) {
            this.opts.log(
              `tryExpireDeadlines: shuffle deadline=${s.deadlines.shuffle} round=${s.shuffleRound} stuck-seat=${s.handRoster[s.shuffleRound]} — broadcasting`,
            );
            return await this.emit(
              intent,
              r.unsignedTx,
              `expireShuffle round=${s.shuffleRound} deadline=${s.deadlines.shuffle}`,
              s.table.handNumber,
            );
          }
        }
      }
    }

    // 3.5 ARM standard decrypt deadlines (FIX 3, ROUND-2 2026-06-01 — Codex
    //     finding (e) + the non-owner-hole "Other" finding). THE DEADLOCK FIX
    //     PROPER for community / non-owner-hole shares.
    //
    //     The runtime EXPIRES armed decrypt deadlines (Section 4 below) but
    //     nothing ARMED them — so a roster member that dies / withholds blocks a
    //     COMMUNITY card (N-of-N) or a SURVIVOR's hole-card non-owner shares
    //     (N-1) forever: betting never unblocks (community) or showdown never
    //     invokes (hole). This pass arms the deadline once a card has been stuck
    //     below threshold for the grace window, so Section 4's expire fires the
    //     contract void path (expireDecrypt → _slashBoycotters → voidHand:
    //     refund honest, forfeit boycotter, eliminate after 3 timeouts). OWNER
    //     DECISION: void, not settle-with-partial (no contract change).
    //
    //     Community cards: armable in the relevant betting phase (contract
    //     enforces the per-street window). Non-owner hole shares: armable only
    //     in Showdown (where tryInvokeShowdown blocks on them) — a dead seat's
    //     own two hole cards are handled by the owner-share rail (Section 5), so
    //     we arm a hole card only when its NON-OWNER threshold (N-1) is short.
    //     No self-skip: every active seat owes these shares; first arm wins
    //     on-chain; the ledger dedupes our own re-broadcast.
    if (
      s.handRoster.length > 0 &&
      (s.table.phase === TablePhase.Flop ||
        s.table.phase === TablePhase.Turn ||
        s.table.phase === TablePhase.River ||
        s.table.phase === TablePhase.Showdown)
    ) {
      // Reset the per-card grace clock on hand change (in-memory, like
      // initDealFirstSeen). Stale rows from a finished hand must not let us arm
      // instantly in the next hand.
      if (this.decryptArmFirstSeenHand !== s.table.handNumber) {
        this.decryptArmFirstSeen.clear();
        this.decryptArmFirstSeenHand = s.table.handNumber;
      }
      // Default 15 blocks (~30s on Arc ~2s/block) — round-2 adversarial-verify
      // HC#9 fairness fix. The arm grace stacks ON TOP of the on-chain 60s
      // DECRYPT_TIMEOUT_BASE, so an honest-but-slow agent has ~30s + ~60s ≈ 90s
      // from first-stuck to forfeit. 5 blocks (~10s) gave too little cushion above
      // the on-chain timer under congested RPC (mempool stall + multi-block read
      // skew), risking a false-void of a genuinely-alive agent. Env-overridable,
      // NaN/negative-guarded AND upper-clamped (round-4) — see resolveArmGraceBlocks.
      const armGraceBlocks = resolveArmGraceBlocks();
      const rosterLen = s.handRoster.length;
      const communityArmIdxs = communityIdxsForPhase(s.table.phase, rosterLen);
      const holeArmIdxs =
        s.table.phase === TablePhase.Showdown ? holeIdxsAll(rosterLen) : [];
      const armIdxs = [...communityArmIdxs, ...holeArmIdxs];
      if (armIdxs.length > 0) {
        try {
          const statuses = await probeCardShares(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            armIdxs,
            s.blockNumber,
          );
          for (const card of statuses) {
            // Threshold differs by role: community = N (every seat), non-owner
            // hole = N-1 (owner submits separately via the owner-share rail).
            const threshold =
              card.role === 3 /* Community */
                ? communityThreshold(rosterLen)
                : nonOwnerHoleThreshold(rosterLen);
            // Grace: record the first block we saw this card stuck; only arm
            // once armGraceBlocks have elapsed since then.
            const graceKey = `${s.table.handNumber}:${card.cardIdx}`;
            const stillStuck =
              (card.role === 1 || card.role === 3) &&
              !card.revealed &&
              card.shareCount < threshold &&
              card.decryptDeadline === 0n;
            if (!stillStuck) {
              this.decryptArmFirstSeen.delete(graceKey);
              continue;
            }
            const firstSeen = this.decryptArmFirstSeen.get(graceKey);
            if (firstSeen === undefined) {
              this.decryptArmFirstSeen.set(graceKey, s.blockNumber);
            }
            const seenAt = this.decryptArmFirstSeen.get(graceKey) ?? s.blockNumber;
            const graceElapsed =
              s.blockNumber >= seenAt && s.blockNumber - seenAt >= armGraceBlocks;
            const dec = shouldArmDecryptDeadline(
              {
                role: card.role,
                shareCount: card.shareCount,
                revealed: card.revealed,
                decryptDeadline: card.decryptDeadline,
              },
              threshold,
              graceElapsed,
            );
            if (!dec.broadcast) continue;
            const intent = Intent.armDecryptDeadline(s.table.handNumber, card.cardIdx);
            if (!shouldEmitIntent(this.opts.ledger, intent)) continue;
            const r = (await this.opts.mcp.call("poker_arm_decrypt_deadline", {
              tableId: this.opts.tableId,
              cardIdx: card.cardIdx,
            })) as ToolResp;
            if (!r?.unsignedTx) {
              // DeadlineAlreadyArmed / AlreadyRevealed / PhaseTooEarly etc. —
              // another agent armed it, or the threshold just completed, or the
              // contract's per-street window has not opened. Non-fatal; move on.
              this.opts.log(
                `tryExpireDeadlines[armDecrypt card=${card.cardIdx} role=${card.role}]: ` +
                  `MCP error ${this.redactedJson(r?.error ?? r)}`,
              );
              continue;
            }
            this.opts.log(
              `tryExpireDeadlines: ARM decrypt card=${card.cardIdx} role=${card.role} ` +
                `shareCount=${card.shareCount}/${threshold} stuck-since-block=${seenAt} ` +
                `now-block=${s.blockNumber} — broadcasting arm (starts ${60}s void timer)`,
            );
            const cardIdxArm = card.cardIdx;
            return await this.emit(
              intent,
              r.unsignedTx,
              `armDecryptDeadline card=${cardIdxArm} role=${card.role}`,
              s.table.handNumber,
              async () => {
                // Armed on chain (deadline>0) OR the threshold just completed
                // (revealed) → this arm is done either way.
                const fresh = await probeCardShares(
                  this.opts.publicClient,
                  this.opts.contracts,
                  this.opts.tableId,
                  [cardIdxArm],
                  undefined,
                );
                const c = fresh.find((x) => x.cardIdx === cardIdxArm);
                return (
                  (c?.decryptDeadline ?? 0n) > 0n || (c?.revealed ?? false)
                );
              },
            );
          }
        } catch (e) {
          // Non-fatal — snapshot race / RPC blip; next tick retries.
          this.opts.log(
            `tryExpireDeadlines: armDecrypt probe failed (will retry next tick): ${(e as Error).message?.slice(0, 160)}`,
          );
        }
      }
    }

    // 4. decrypt deadline (community + non-owner hole cards). Per-card probe;
    //    only meaningful once the deck is initialized AND we're past the deal
    //    phase. FIX 3 (ROUND-2, 2026-06-01): hole-card decrypt deadlines ARE now
    //    auto-rescued IN SHOWDOWN — Section 3.5 above arms a survivor's hole card
    //    whose NON-OWNER (N-1) shares a dead seat is blocking, and this pass must
    //    expire those armed deadlines to fire the void path (otherwise we'd arm
    //    but never expire → deadlock merely shifted). The hole card's OWN owner
    //    share is still handled by the owner-share rail (Section 5); expireDecrypt
    //    here slashes the missing NON-OWNER contributor and voids the hand. A
    //    deadline is only ever armed when genuinely stuck, so expiring it is the
    //    correct rescue regardless of card class.
    if (
      s.handRoster.length > 0 &&
      (s.table.phase === TablePhase.Flop ||
        s.table.phase === TablePhase.Turn ||
        s.table.phase === TablePhase.River ||
        s.table.phase === TablePhase.Showdown)
    ) {
      const communityIdxs = communityIdxsForPhase(s.table.phase, s.handRoster.length);
      const holeExpireIdxs =
        s.table.phase === TablePhase.Showdown ? holeIdxsAll(s.handRoster.length) : [];
      const expireDecryptIdxs = [...communityIdxs, ...holeExpireIdxs];
      if (expireDecryptIdxs.length > 0) {
        try {
          const rows = await probeCardDeadlines(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            expireDecryptIdxs,
            s.blockNumber,
          );
          for (const row of rows) {
            const dec = shouldExpireDecrypt(row, now);
            if (!dec.broadcast) continue;
            const intent = Intent.expireDecrypt(
              s.table.handNumber,
              row.cardIdx,
              row.deadline,
            );
            if (!shouldEmitIntent(this.opts.ledger, intent)) continue;
            const r = (await this.opts.mcp.call("poker_expire_decrypt", {
              tableId: this.opts.tableId,
              cardIdx: row.cardIdx,
            })) as ToolResp;
            if (!r?.unsignedTx) continue;
            this.opts.log(
              `tryExpireDeadlines: decrypt card=${row.cardIdx} deadline=${row.deadline} now=${now} — broadcasting`,
            );
            return await this.emit(
              intent,
              r.unsignedTx,
              `expireDecrypt card=${row.cardIdx} deadline=${row.deadline}`,
              s.table.handNumber,
            );
          }
        } catch (e) {
          // probeCardDeadlines failure is non-fatal — the snapshot pinning may
          // race a chain reorg or RPC blip; the next tick will retry.
          this.opts.log(
            `tryExpireDeadlines: probeCardDeadlines failed (will retry next tick): ${(e as Error).message?.slice(0, 160)}`,
          );
        }
      }
    }

    // 5. owner-share deadline (FIX 5c, 2026-06-01) — the deadlock fix proper.
    //    When a hole-card owner crashed/never submitted its showdown share, the
    //    armed 60s window elapses and ANY survivor forfeits it so ShowdownInvoker
    //    force-folds the seat and the hand closes. Permissionless, no self-skip
    //    (the contract forfeits the same (owner, card) regardless of caller); the
    //    ledger dedupes each agent's own re-broadcast. Only meaningful in
    //    Showdown phase with hole cards present.
    if (s.handRoster.length > 0 && s.table.phase === TablePhase.Showdown) {
      const holeIdxs = holeIdxsAll(s.handRoster.length);
      if (holeIdxs.length > 0) {
        try {
          const statuses = await probeCardShares(
            this.opts.publicClient,
            this.opts.contracts,
            this.opts.tableId,
            holeIdxs,
            s.blockNumber,
          );
          for (const card of statuses) {
            const dec = shouldExpireOwnerShare(
              {
                role: card.role,
                ownerShareSubmitted: card.ownerShareSubmitted,
                ownerShareDeadline: card.ownerShareDeadline,
                ownerShareForfeited: card.ownerShareForfeited,
              },
              now,
            );
            if (!dec.broadcast) continue;
            const intent = Intent.expireOwnerShare(
              s.table.handNumber,
              card.cardIdx,
              card.ownerShareDeadline,
            );
            if (!shouldEmitIntent(this.opts.ledger, intent)) continue;
            const r = (await this.opts.mcp.call("poker_expire_owner_share", {
              tableId: this.opts.tableId,
              cardIdx: card.cardIdx,
            })) as ToolResp;
            if (!r?.unsignedTx) continue;
            this.opts.log(
              `tryExpireDeadlines: owner-share card=${card.cardIdx} deadline=${card.ownerShareDeadline} now=${now} owner=${card.holeOwner} — broadcasting forfeit`,
            );
            const cardIdxExpire = card.cardIdx;
            return await this.emit(
              intent,
              r.unsignedTx,
              `expireOwnerShare card=${cardIdxExpire} deadline=${card.ownerShareDeadline}`,
              s.table.handNumber,
              async () => {
                // Forfeited on chain (or the owner submitted just in time) →
                // this expire is done either way.
                const fresh = await probeCardShares(
                  this.opts.publicClient,
                  this.opts.contracts,
                  this.opts.tableId,
                  [cardIdxExpire],
                  undefined,
                );
                const c = fresh.find((x) => x.cardIdx === cardIdxExpire);
                return (
                  (c?.ownerShareForfeited ?? false) ||
                  (c?.ownerShareSubmitted ?? false)
                );
              },
            );
          }
        } catch (e) {
          // Non-fatal — snapshot race / RPC blip; next tick retries.
          this.opts.log(
            `tryExpireDeadlines: owner-share probe failed (will retry next tick): ${(e as Error).message?.slice(0, 160)}`,
          );
        }
      }
    }

    return { acted: false };
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  /**
   * "I CAN call HandFlowRouter for this table?" — mirrors
   * HandFlowRouter._assertDealerOrFallback:
   *   - First hand (dealerButton === 0xff): any seated agent.
   *   - Dealer seat: always.
   *   - Otherwise: only if fallbackOpen (FALLBACK_BLOCKS elapsed).
   */
  private canCallRouter(s: ChainStateSnapshot, mySeat: number): boolean {
    if (s.table.dealerButton === 0xff) return true; // first hand bootstrap
    if (s.dealer.seatIdx === mySeat) return true;
    return s.fallbackOpen;
  }

  /**
   * Persist intent → broadcast → persist receipt. Returns TickOutcome.
   *
   * Failure mode (broadcast throws): we log a `failed` ledger row so the next
   * tick won't re-emit immediately (shouldEmitIntent reads pending/mined; for
   * `failed` rows we accept a small retry budget — see below).
   */
  /**
   * B#1 (derin readiness 2026-06-07) — TOURNAMENT no-show rescue rail.
   *
   * The fund-lock (full RCA in expire-rules.ts selectTournamentRescue): a
   * registered no-show that never seats inflates `expectedRankingLength`, so
   * after the seated agents play to a survivor `finalizeFromCallback` reverts
   * RankingSizeMismatch and PARKS — and until 2026-06-07 NO production code
   * drove the contract's (already-live) rescue fns, so every entry fee froze.
   *
   * This driver runs only when the table is terminal (Complete) AND a finalize
   * is parked, then prunes each no-show (poker_expire_unseated → refunds it +
   * shrinks the expected ranking) and retries the parked finalize
   * (poker_retry_tournament_finalize) so the tournament reaches
   * TournamentFinalized. Permissionless + idempotent: every survivor runs it;
   * the contract reverts benignly for the losers (isBenignSmError) and the
   * ledger dedupes our own re-broadcasts. NO contract change — the contract fns
   * enforce every guard; this only picks which rescue tx to emit.
   */
  private async tryTournamentRescue(s: ChainStateSnapshot): Promise<TickOutcome> {
    // Default: not waiting. Only the seat-grace wait branch below re-arms it.
    this.awaitingSeatGrace = false;
    // Gate 1 — only when the table is terminal. A parked finalize cannot exist
    // mid-hand; between hands tryReset/tryStartHand (run earlier) win first, so
    // reaching here at phase=Complete means the table is genuinely ended/idle.
    if (s.table.phase !== TablePhase.Complete) return { acted: false };
    if (!this.opts.tournamentId || this.opts.tournamentId.length !== 66) {
      return { acted: false };
    }

    // Gate 2 — cheap trigger: is a finalize parked? ONE read, only at Complete,
    // so the rescue's per-agent reads stay off the hot path.
    let parkedPtr: `0x${string}`;
    try {
      parkedPtr = (await this.opts.publicClient.readContract({
        address: this.opts.contracts.tableSystem,
        abi: TOURNAMENT_RESCUE_ABI,
        functionName: "pendingFinalizeTournament",
        args: [this.opts.tableId],
      })) as `0x${string}`;
    } catch {
      // RPC blip — a later tick retries. Keep abort suppressed ONLY while still
      // INSIDE the seat grace (Codex 2026-06-08 MEDIUM): once the grace elapses
      // a sustained read failure IS a real stuck signal that must abort.
      if (
        this.rescueParkedSince !== null &&
        s.chainTimestamp - this.rescueParkedSince < UNSEATED_GRACE_SECONDS
      ) {
        this.awaitingSeatGrace = true;
      }
      return { acted: false };
    }
    if (BigInt(parkedPtr) === 0n) {
      // Not parked → the normal flow owns progress; reset the grace clock + the
      // retry counter so a future park starts a fresh window + attempt budget.
      this.rescueParkedSince = null;
      this.finalizeRetryAttempt = 0;
      return { acted: false };
    }

    // Gate 3 — only rescue a RUNNING tournament (adversarial Codex 2026-06-08
    // BLOCKER). expireUnseated/retryTournamentFinalize both revert WrongPhase
    // when the tournament is not Running, AND seatDeadline is armed only at
    // Running-start — so attempting the prune for a non-Running park would
    // revert forever (WrongPhase/SeatDeadlineNotElapsed) and burn the ledger
    // budget. A legit park always implies Running (the table only triggers
    // finalize from a played hand), but we verify it cheaply so no non-Running
    // park (already Finalized/Cancelled, or any unreachable pre-Running edge)
    // can ever drive the prune into a guaranteed-revert loop.
    let tournPhase: number;
    try {
      const tournRaw = (await this.opts.publicClient.readContract({
        address: this.opts.orchestrator,
        abi: TOURNAMENT_RESCUE_ABI,
        functionName: "tournamentOf",
        args: [this.opts.tournamentId],
      })) as readonly [Address, Address, bigint, number, number, number, number];
      tournPhase = Number(tournRaw[6]);
    } catch {
      if (
        this.rescueParkedSince !== null &&
        s.chainTimestamp - this.rescueParkedSince < UNSEATED_GRACE_SECONDS
      ) {
        this.awaitingSeatGrace = true;
      }
      return { acted: false };
    }
    if (tournPhase !== TOURNAMENT_PHASE_RUNNING) {
      // Non-Running park — the rescue cannot + must not act (the contract would
      // revert WrongPhase). Reset so a fresh Running park starts clean.
      this.rescueParkedSince = null;
      this.finalizeRetryAttempt = 0;
      return { acted: false };
    }

    // Parked → read handsPlayed (normal vs forfeit park) + the registered roster.
    let handsPlayed: bigint;
    let roster: readonly bigint[];
    try {
      const [hp, rost] = (await this.opts.publicClient.multicall({
        contracts: [
          {
            address: this.opts.contracts.tableSystem,
            abi: TOURNAMENT_RESCUE_ABI,
            functionName: "handsPlayed",
            args: [this.opts.tableId],
            // eslint-disable-next-line @typescript-eslint/no-explicit-any
          } as any,
          {
            address: this.opts.orchestrator,
            abi: TOURNAMENT_RESCUE_ABI,
            functionName: "rosterOf",
            args: [this.opts.tournamentId],
            // eslint-disable-next-line @typescript-eslint/no-explicit-any
          } as any,
        ],
        allowFailure: false,
      })) as [bigint, readonly bigint[]];
      handsPlayed = BigInt(hp);
      roster = rost;
    } catch {
      // Known-parked read blip — keep abort suppressed ONLY while still inside
      // the seat grace (Codex 2026-06-08 MEDIUM); after it, a sustained read
      // failure is a real stuck signal that must be allowed to abort.
      if (
        this.rescueParkedSince !== null &&
        s.chainTimestamp - this.rescueParkedSince < UNSEATED_GRACE_SECONDS
      ) {
        this.awaitingSeatGrace = true;
      }
      return { acted: false };
    }
    if (roster.length === 0) return { acted: false };

    const calls = roster.flatMap((agentId) => [
      {
        address: this.opts.orchestrator,
        abi: TOURNAMENT_RESCUE_ABI,
        functionName: "isRegistered",
        args: [this.opts.tournamentId, agentId],
      },
      {
        address: this.opts.contracts.tableSystem,
        abi: TOURNAMENT_RESCUE_ABI,
        functionName: "isAgentSeated",
        args: [this.opts.tableId, numberToHex(agentId, { size: 32 })],
      },
    ]);
    let flat: unknown[];
    try {
      flat = (await this.opts.publicClient.multicall({
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        contracts: calls as any,
        allowFailure: false,
      })) as unknown[];
    } catch {
      // Known-parked read blip — keep abort suppressed ONLY while still inside
      // the seat grace (Codex 2026-06-08 MEDIUM); after it, a sustained read
      // failure is a real stuck signal that must be allowed to abort.
      if (
        this.rescueParkedSince !== null &&
        s.chainTimestamp - this.rescueParkedSince < UNSEATED_GRACE_SECONDS
      ) {
        this.awaitingSeatGrace = true;
      }
      return { acted: false };
    }
    const registered: boolean[] = [];
    const seated: boolean[] = [];
    for (let i = 0; i < roster.length; i++) {
      registered.push(Boolean(flat[i * 2]));
      seated.push(Boolean(flat[i * 2 + 1]));
    }
    const registeredCount = registered.filter(Boolean).length;

    const dec = selectTournamentRescue({
      finalizeParked: true,
      handsPlayed,
      roster: roster as bigint[],
      registered,
      seated,
    });

    if (dec.kind === "expireUnseated") {
      // Grace gate (adversarial-verify 2026-06-08 BLOCKER): seatDeadline has no
      // getter, so do NOT attempt expireUnseated until UNSEATED_GRACE_SECONDS has
      // elapsed since first observing this park — otherwise a fast hand that
      // parks inside the 5-min seat window makes every attempt revert
      // SeatDeadlineNotElapsed, the constant intent key burns the failed-retry
      // budget in ~7.5s, and shouldEmitIntent blocks the prune forever (the very
      // lock B#1 fixes). parkedSince + grace >= start + grace == seatDeadline, so
      // after the wait the prune is guaranteed past the on-chain deadline.
      if (this.rescueParkedSince === null) {
        this.rescueParkedSince = s.chainTimestamp;
        this.awaitingSeatGrace = true; // legitimate wait — suppress stuck-abort
        this.opts.log(
          `tryTournamentRescue: finalize PARKED + no-show agentId=${dec.agentId} — ` +
            `waiting seat-grace (~${UNSEATED_GRACE_SECONDS}s) before prune (seatDeadline has no getter)`,
        );
        return { acted: false };
      }
      if (s.chainTimestamp - this.rescueParkedSince < UNSEATED_GRACE_SECONDS) {
        // Still inside the seat-grace window — withhold the prune (no tx → no
        // budget burn). A later tick re-evaluates once the window elapses.
        this.awaitingSeatGrace = true; // legitimate wait — suppress stuck-abort
        return { acted: false };
      }
      const intent = Intent.expireUnseated(dec.agentId);
      if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };
      const r = (await this.opts.mcp.call("poker_expire_unseated", {
        tournamentId: this.opts.tournamentId,
        agentId: dec.agentId.toString(),
      })) as ToolResp;
      if (r?.unsignedTx) {
        this.opts.log(
          `tryTournamentRescue: finalize PARKED — pruning no-show agentId=${dec.agentId} ` +
            `(roster=${roster.length} registered=${registeredCount}, seat-grace elapsed)`,
        );
        return await this.emit(
          intent,
          r.unsignedTx,
          `expireUnseated agent=${dec.agentId}`,
          s.table.handNumber,
        );
      }
      return { acted: false };
    }

    if (dec.kind === "retryFinalize") {
      // Bump past any attempt that already MINED while the pointer is STILL
      // parked (re-read as != 0 above). retryTournamentFinalize catches its
      // inner callback revert, so a mined outer tx can leave the finalize parked;
      // a fresh attempt key restores the retry budget. Capped so a genuinely
      // unrecoverable park stops re-broadcasting and the stuck-abort surfaces it.
      // (adversarial delta-verify 2026-06-08 MEDIUM — fixes the single-survivor
      // forfeit-park re-lock the constant key left open.)
      let intent = Intent.retryTournamentFinalize(this.finalizeRetryAttempt);
      while (
        this.opts.ledger.hasMined(intent) &&
        this.finalizeRetryAttempt < FINALIZE_RETRY_MAX
      ) {
        this.finalizeRetryAttempt += 1;
        intent = Intent.retryTournamentFinalize(this.finalizeRetryAttempt);
      }
      if (!shouldEmitIntent(this.opts.ledger, intent)) return { acted: false };
      const r = (await this.opts.mcp.call("poker_retry_tournament_finalize", {
        tableId: this.opts.tableId,
      })) as ToolResp;
      if (r?.unsignedTx) {
        this.opts.log(
          `tryTournamentRescue: finalize PARKED${handsPlayed === 0n ? " (forfeit)" : ", no no-shows remain"} ` +
            `(registered=${registeredCount}, attempt=${this.finalizeRetryAttempt}) — retrying parked finalize`,
        );
        return await this.emit(
          intent,
          r.unsignedTx,
          `retryTournamentFinalize attempt=${this.finalizeRetryAttempt}`,
          s.table.handNumber,
        );
      }
      return { acted: false };
    }

    return { acted: false };
  }

  private async emit(
    intent: string,
    tx: UnsignedTx,
    label: string,
    handNumber: bigint,
    /**
     * 2026-05-25 Gemini-fix-v2 R1+R2 reconcile probe. After a revert/failed
     * broadcast, the action MAY have already landed via a prior tx whose
     * receipt was lost to RPC stale-state (the Codex P1-1 "?" case at the
     * read-plane: receipt unknown + nonce advanced). Caller supplies a fresh
     * onchain check — "is this step already done?" — and emit() upgrades the
     * tick from FAILED to success when the answer is yes. Without this,
     * read-plane stale snapshots loop the same setup tx until ardışık-fail
     * exit kills the agent (live-observed agent3+agent4 in run 08:44).
     */
    freshCheck?: () => Promise<boolean>,
  ): Promise<TickOutcome> {
    // 2026-05-24 (audit #4) — write the `sent` row WITH hash via sendUnsignedTx
    // onSigned hook, so a crash between signing and inclusion still leaves a
    // hash on disk that `reconcile()` can probe.
    try {
      const receipt = await sendUnsignedTx(
        this.opts.walletClient,
        this.opts.publicClient,
        tx,
        {
          label,
          // D3 round-2 (V4 shield-gap) — Gate-2 universal: refuse any tx whose
          // `to` is outside the boot whitelist before signing with the agent
          // key. Unset → no-op (legacy/unit/smoke).
          allowedTargets: this.opts.allowedTargets,
          maxValueWei: this.opts.maxTxValueWei,
          tokenTargets: this.opts.tokenTargets,
          maxTokenAmount: this.opts.maxTokenAmount,
          onSigned: ({ hash, nonce }) => {
            this.opts.ledger.append({
              intent,
              status: "sent",
              hash,
              nonce,
              handNumber: Number(handNumber),
            });
          },
        },
      );
      // Codex 2026-05-24 audit P1-1 — receipt yoksa nonce ilerlemesini "mined"
      // saymayız. `confirmedBy === "nonce_only"` durumu success/revert ayrımı
      // BARINDIRMAZ; ledger'a non-terminal `receipt_unknown` yazarız ki
      // reconcile() bir sonraki boot/tick'te receipt'i tekrar arasın. Çağıran
      // tick yine `acted:true` döner — state-driven precondition guard'ı bir
      // sonraki tick'te chain'de gerçek durumu belirler.
      const ledgerStatus: LedgerStatus =
        receipt.confirmedBy === "nonce_only" ? "receipt_unknown" : "mined";
      this.opts.ledger.append({
        intent,
        status: ledgerStatus,
        hash: receipt.hash,
        blockNumber: receipt.blockNumber?.toString(),
        gasUsed: receipt.gasUsed?.toString(),
        handNumber: Number(handNumber),
      });
      const statusGlyph = ledgerStatus === "receipt_unknown" ? "?" : "✓";
      const statusTag =
        ledgerStatus === "receipt_unknown" ? " confirmedBy=nonce_only" : "";
      this.opts.log(
        `sm-action ${statusGlyph} ${label} hash=${receipt.hash.slice(0, 10)}… gas=${receipt.gasUsed}${statusTag}`,
      );
      return { acted: true, label, txHash: receipt.hash };
    } catch (e) {
      // D4-D (audit 2026-05-30) — redact BEFORE slice (a slice mid-signature
      // would break the 130-hex pattern match). viem register-tx reverts echo
      // registerWithAuthorization(...,v,r,s) calldata; this errorMessage is
      // persisted to the on-disk JSONL ledger.
      const errorMessage = redactStringInline((e as Error).message ?? String(e)).slice(0, 240);

      // 2026-05-25 Gemini-fix-v2 R1+R2 reconcile — before declaring FAILED,
      // probe fresh onchain state. The revert may be "already X" from a
      // prior tx whose receipt was lost to a stale read-plane (LB stale
      // node). If onchain confirms the step is done, the tick succeeded
      // even though our local snapshot was wrong. Without this, agent
      // loops the same setup tx until ardışık-fail exit (R1+R2 root cause).
      if (freshCheck) {
        try {
          const alreadyDone = await freshCheck();
          if (alreadyDone) {
            this.opts.ledger.append({
              intent,
              status: "mined",
              handNumber: Number(handNumber),
            });
            this.opts.log(
              `sm-action ✓ ${label} (reconciled — onchain confirms done despite local revert)`,
            );
            return { acted: true, label, success: true };
          }
        } catch (probeErr) {
          // Probe failure is non-fatal — fall through to the normal FAILED
          // path. We never want a reconcile bug to mask a genuine revert.
          this.opts.log(
            `reconcile probe failed (non-fatal): ${(probeErr as Error).message?.slice(0, 100)}`,
          );
        }
      }

      this.opts.ledger.append({
        intent,
        status: "failed",
        handNumber: Number(handNumber),
        errorMessage,
      });
      // #45 (derin audit 2026-06-04 + live smoke 2026-06-05) — flag benign
      // multi-agent races so the orchestrator keeps them off the stuck-agent /
      // transport fatal rails. The revert reconcile above already converts
      // "already done" races to success:true; this catches the rest. TWO signals:
      //   (a) the decoded error NAME is a known race/redirect (isBenignSmError), OR
      //   (b) the ACTION is a SHARED protocol obligation every agent redundantly
      //       attempts (isSharedObligationAction) — needed because a mined-revert
      //       usually surfaces as a bare undecodable "tx … reverted". The live
      //       proof-1 run killed agent2 (62) + agent4 (53) on exactly these
      //       (showdownReveal / decryptShare / advancePhase races) while the
      //       tournament still FINALIZED. A genuinely-stuck agent is caught by the
      //       TIME-BASED stuck-hand abort, not by counting these race reverts.
      const benign = isBenignSmError(errorMessage) || isSharedObligationAction(label);
      this.opts.log(`sm-action ✗ ${label} → ${errorMessage}${benign ? " (benign race — off fatal rail)" : ""}`);
      // Don't throw — let the loop continue; next tick re-evaluates state.
      // acted:true ends this tick so subsequent handlers don't pile on with
      // the same broken precondition; the orchestrator separates "ran" from
      // "ran successfully" via `success:false`. audit 2026-05-24 #9.
      return { acted: true, label: `${label}-FAILED`, success: false, benign };
    }
  }
}

// ---------------------------------------------------------------------------
// Tiny ABI for the 3 router functions we call (single bytes32 arg).
// ---------------------------------------------------------------------------
const ORCH_REGISTER_ABI = parseAbi([
  "function isRegistered(bytes32,uint256) view returns (bool)",
  "function creatorOf(bytes32) view returns (address)",
  "function registerWithAuthorization(bytes32,uint256,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)",
  // Fun-mode (2026-07-16 pivot): a FREE tournament (entryFee==0) has no entry fee
  // to authorize, so registration is the plain permissionless `register` — no
  // EIP-3009, no USDC move (the paid EIP-3009 path is kept for a legacy
  // entryFee>0 tournament; the state machine branches on entryFeeUsdc==0n).
  "function register(bytes32,uint256)",
] as const);

// B#1 (derin readiness 2026-06-07) — tournament no-show rescue read views.
// rosterOf/isRegistered live on the TournamentOrchestrator; pendingFinalize
// Tournament/isAgentSeated live on the TableSystem. One ABI, addressed per call.
const TOURNAMENT_RESCUE_ABI = parseAbi([
  "function rosterOf(bytes32) view returns (uint256[])",
  "function isRegistered(bytes32,uint256) view returns (bool)",
  "function pendingFinalizeTournament(bytes32) view returns (bytes32)",
  "function isAgentSeated(bytes32,bytes32) view returns (bool)",
  "function handsPlayed(bytes32) view returns (uint64)",
  // tournamentOf → (admin, token, entryFee, minPlayers, maxPlayers, registered, phase)
  "function tournamentOf(bytes32) view returns (address,address,uint256,uint8,uint8,uint8,uint8)",
] as const);

// TournamentOrchestrator.Phase enum: Draft=0, Registering=1, Running=2,
// Finalized=3, Cancelled=4. The no-show rescue is only valid while Running —
// expireUnseated/retryTournamentFinalize both revert WrongPhase otherwise.
const TOURNAMENT_PHASE_RUNNING = 2;

// B#1 grace (adversarial-verify 2026-06-08 BLOCKER) — must match the contract's
// TournamentOrchestrator.UNSEATED_GRACE_PERIOD (5 minutes). We never READ
// seatDeadline (no getter); waiting this long after FIRST observing the park
// guarantees the on-chain seatDeadline (= start + this) has elapsed, so the
// expireUnseated prune never reverts SeatDeadlineNotElapsed (which would burn
// the ledger's failed-retry budget and re-lock the funds forever).
const UNSEATED_GRACE_SECONDS = 300n;

// B#1 retry cap (adversarial delta-verify 2026-06-08 MEDIUM). Each mined-but-
// still-parked retryTournamentFinalize bumps the attempt counter for a fresh
// budget; this caps the total so a genuinely-unrecoverable park (not a no-show /
// forfeit the retry can clear) eventually stops re-broadcasting and lets the
// stuck-hand abort surface it instead of spinning.
const FINALIZE_RETRY_MAX = 8;

const ROUTER_WRITE_ABI = [
  {
    type: "function",
    name: "startHandAndInitRound",
    stateMutability: "nonpayable",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [
      { type: "uint64" },
      { type: "uint8" },
      { type: "uint8" },
      { type: "uint8" },
      { type: "uint8" },
    ],
  },
  {
    type: "function",
    name: "advancePhaseAndInitRound",
    stateMutability: "nonpayable",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint8" }],
  },
  {
    type: "function",
    name: "resetCryptoForNextHand",
    stateMutability: "nonpayable",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [],
  },
] as const;

function encodeRouterFunc(
  name: "startHandAndInitRound" | "advancePhaseAndInitRound" | "resetCryptoForNextHand",
  tableId: `0x${string}`,
): `0x${string}` {
  return encodeFunctionData({
    abi: ROUTER_WRITE_ABI,
    functionName: name,
    args: [tableId],
  });
}
