// expire-rules.ts — F-05 permissionless timeout rescue (Codex end-user audit
// 2026-05-25).
//
// Pure decision predicates extracted from HandStateMachine.tryExpireDeadlines
// so unit tests can drive every branch without instantiating the full
// state-machine (which needs viem clients, MCP, ledger, signer keys). The
// state-machine imports these helpers — single source of truth, no drift.
//
// Self-skip philosophy (mainnet liveness):
//   - Bet/commit/shuffle: if the boycotter is me I do NOT broadcast my own
//     expire. The contract treats my slowness identically regardless of who
//     broadcasts — another agent will rescue me, just like I rescue them.
//     Broadcasting my own expire would self-fold and slash my own reputation.
//   - Community decrypt: every active seat owes a share, so any agent can
//     legitimately rescue (no self-skip — the contract slashes the same set
//     of offenders regardless of caller).

import type { ChainStateSnapshot } from "./chain-state-probe.js";

export type ExpireOutcome = { broadcast: false; reason: string } | { broadcast: true };

/**
 * Should the agent broadcast BetSystem.expireAction now?
 *
 * Preconditions (all required):
 *   - actionDeadline armed (> 0)
 *   - snapshot's chain timestamp >= deadline
 *   - if commit-reveal mode is ON: commitDeadline must be 0 (no pending
 *     commit). When a commit landed, commitDeadline arms and the contract's
 *     C-03 guard (StaleCommitPresent) rejects expireAction — the correct rescue
 *     route is expireReveal.
 *   - I am not the currentActor (self-skip)
 *
 * AGB-9 / R-F3.14 (audit 2026-05-26): the previous early-return on
 * commitRevealEnabled lost the preflop offline scenario — initRound arms
 * actionDeadline regardless of mode (BetSystem.sol:361-369), so a crashed
 * agent who never even sent a commit froze the hand because shouldExpireAction
 * always returned false. Contract path was already correct (pendingCommit=0
 * skips the C-03 guard); only the runner predicate gated wrongly.
 */
export function shouldExpireAction(
  s: Pick<ChainStateSnapshot, "commitRevealEnabled" | "deadlines" | "chainTimestamp" | "table">,
  mySeat: number | undefined,
): ExpireOutcome {
  if (s.deadlines.action === 0n) return { broadcast: false, reason: "deadline-not-armed" };
  if (s.chainTimestamp < s.deadlines.action) return { broadcast: false, reason: "deadline-not-expired" };
  // Hand transition RPC plane skew defense (smoke v3 2026-05-28 canlı yakaladı):
  // when phase rolls Preflop→Complete and the next hand's initRound has not yet
  // reset actionDeadline on the read plane, table.currentActor reads as
  // type(uint8).max (0xff = "no actor"). BetSystem.expireAction L678 rejects
  // this with NoCurrentActor. Without this guard the runner spins in a
  // broadcast → revert → retry loop until the RPC pool exhausts (Bug B
  // multicall fail downstream).
  if (s.table.currentActor === 0xff) {
    return { broadcast: false, reason: "no-current-actor" };
  }
  if (s.commitRevealEnabled && s.deadlines.commit !== 0n) {
    return { broadcast: false, reason: "commit-pending-use-expireReveal" };
  }
  if (mySeat !== undefined && s.table.currentActor === mySeat) {
    return { broadcast: false, reason: "self-skip" };
  }
  return { broadcast: true };
}

/**
 * Should the agent broadcast BetSystem.expireReveal now?
 *
 * Preconditions:
 *   - commitDeadline armed
 *   - snapshot's chain timestamp >= deadline
 *   - I am not the currentActor (the committer who failed to reveal)
 *
 * Note: commit-reveal mode flag is NOT required here — the contract's
 * CommitRevealNotEnabled check is its own guard. The deadline being > 0 only
 * happens after a commit landed, which can only happen with commit-reveal on.
 */
export function shouldExpireReveal(
  s: Pick<ChainStateSnapshot, "deadlines" | "chainTimestamp" | "table">,
  mySeat: number | undefined,
): ExpireOutcome {
  if (s.deadlines.commit === 0n) return { broadcast: false, reason: "deadline-not-armed" };
  if (s.chainTimestamp < s.deadlines.commit) return { broadcast: false, reason: "deadline-not-expired" };
  // D1-03 Bug A symmetry (pre-mainnet hard audit 2026-05-30) — the same sentinel
  // guard shouldExpireAction carries. When phase rolls forward and the next
  // hand's initRound has not yet reset currentActor on the read plane,
  // table.currentActor reads type(uint8).max (0xff = "no actor"). The contract's
  // expireReveal then reads getSeat(0xff) -> not in hand -> revert
  // NoCurrentActor, the same revert class expireAction guards. Without this the
  // runner spins broadcast -> revert -> retry until the RPC pool exhausts
  // (Bug B multicall fail downstream).
  if (s.table.currentActor === 0xff) {
    return { broadcast: false, reason: "no-current-actor" };
  }
  if (mySeat !== undefined && s.table.currentActor === mySeat) {
    return { broadcast: false, reason: "self-skip" };
  }
  return { broadcast: true };
}

// ----------------------------------------------------------- pre-start void
// C1 + C3 (pre-mainnet hard audit 2026-05-30) — shuffle-boycott terminal path.
//
// PRODUCTION FACT (verified): the shuffle chain runs BEFORE startHand
// (initDeal -> shuffle -> startHandAndInitRound, gated on isReadyToStartHand),
// so a shuffle boycott / DA-fault is ALWAYS pre-start — table phase is
// WaitingForPlayers (hand 1) or Complete (later hands), never a live betting
// phase. DealSystem._slashShuffleOffender now routes the pre-start branch to
// TableSystem.voidPreStartShuffle, which emits PreStartShuffleVoided (NOT
// HandVoided), does NOT call _completeHand, and does NOT increment handsPlayed.
//
// RUNNER CONTRACT — a pre-start void is a hand that DID NOT HAPPEN:
//   - NO handsPlayed accounting: the runner never counts handsPlayed itself; it
//     keys every lifecycle decision on chain STATE (table.handNumber, phase,
//     deckInit, shuffleRound, dealHandNumber) — see chain-state-probe.ts. The
//     void leaves table.handNumber UNCHANGED and clears the deck
//     (deckInit=false, phase=Complete via _clearDeck/DealReset).
//   - tryReset/tryInitDeal decisions key on STATE, NOT on the
//     DealReset/PreStartShuffleVoided EVENT. After a void: deckInit=false so
//     tryReset is skipped (it requires deckInit=true) and tryInitDeal fires
//     (deckInit=false + phase Complete/WaitingForPlayers) — a fresh deal, NOT a
//     resetForNextHand. This is the Outcome-B continuation the C1 spec relies on.
//   - LEDGER DE-COLLISION (HIGH-3, adversarial verify round-2 2026-05-30): the
//     boycotted attempt already MINED initDeal under the SAME handNumber+1, so a
//     handNumber-only ledger key would make shouldEmitIntent refuse to re-emit
//     (hasMined). The state machine therefore observes the void from chain state
//     (deckInit true->false, handNumber unchanged) and bumps a per-hand attempt
//     counter K, keying the re-init as `initDeal:hand=N+1:attempt=K`. Without
//     this, a heads-up table whose only survivor mined the boycotted initDeal
//     would be permanently stuck in phase=Complete (Bug-D-equivalent zombie).
//   - The intent ledger is deadline-keyed, so a consumed shuffleDeadline (=0
//     after the void) yields shouldExpireShuffle => deadline-not-armed, and the
//     runner does not re-broadcast expireShuffle into a revert loop.
//
// The new TableSystem/DealSystem revert selectors a stale-ABI runner could see
// from the void path. Recognised here so log classification names them instead
// of an opaque hex selector; none of them is a transient/retryable condition.
export const PRE_START_VOID_ERRORS = [
  "NotPreStartWindow",        // voidPreStartShuffle called with a hand in progress
  "PreStartEliminateNotSubset", // eliminate list not a subset of offenders
  "NoHonestSurvivor",         // every seated player boycotted (unreachable single-offender)
  "NewGamesDisabled",         // D4 registry gate — release not isReadyForNewGames
] as const;

/**
 * True if a tx-revert message names one of the new pre-start void / registry
 * gate errors. These are DETERMINISTIC (not transient) — the caller should NOT
 * retry; it should let the next state-driven tick re-evaluate against fresh
 * chain state (the deck is cleared, the hand did not happen). Matches by name
 * because the runner classifies reverts on the human-readable error string.
 */
export function isPreStartVoidOrGateError(message: string): boolean {
  const m = message.toLowerCase();
  return PRE_START_VOID_ERRORS.some((name) => m.includes(name.toLowerCase()));
}

/**
 * Should the agent broadcast DealSystem.expireShuffle now?
 *
 * The boycotter is roster[shuffleRound]. If roster is empty (deal not
 * initialized) the shuffleDeadline cannot have been armed; we still gate
 * for safety. Self-skip: I never expire my own shuffle.
 *
 * NOTE (C1/C3 2026-05-30): a successful expireShuffle resolves on-chain to a
 * PRE-START void (TableSystem.voidPreStartShuffle) — the boycotter is
 * eliminated, the partial deck is cleared, and either the tournament
 * forfeit-finalizes (1 survivor) or the table continues with a fresh deal (2+
 * survivors). The runner takes no special action: the cleared deck + unchanged
 * handNumber drive tryInitDeal on the next tick (NOT tryReset). The hand is NOT
 * counted as played.
 */
export function shouldExpireShuffle(
  s: Pick<ChainStateSnapshot, "deadlines" | "chainTimestamp" | "handRoster" | "shuffleRound">,
  mySeat: number | undefined,
): ExpireOutcome {
  if (s.deadlines.shuffle === 0n) return { broadcast: false, reason: "deadline-not-armed" };
  if (s.chainTimestamp < s.deadlines.shuffle) return { broadcast: false, reason: "deadline-not-expired" };
  const stuck = s.handRoster[s.shuffleRound];
  if (stuck === undefined) return { broadcast: false, reason: "no-stuck-seat" };
  if (mySeat !== undefined && mySeat === stuck) return { broadcast: false, reason: "self-skip" };
  return { broadcast: true };
}

/**
 * Should the agent broadcast DecryptSystem.expireDecrypt for one card?
 *
 * Per-card decision (caller iterates the candidate set). No self-skip — every
 * active seat owes a share, so any agent can rescue. revealed=true means
 * another agent's share threshold-completed first; deadline=0 means the slot
 * already consumed its deadline.
 */
export function shouldExpireDecrypt(card: {
  deadline: bigint;
  revealed: boolean;
}, chainTimestamp: bigint): ExpireOutcome {
  if (card.revealed) return { broadcast: false, reason: "card-already-revealed" };
  if (card.deadline === 0n) return { broadcast: false, reason: "deadline-not-armed" };
  if (chainTimestamp < card.deadline) return { broadcast: false, reason: "deadline-not-expired" };
  return { broadcast: true };
}

// ------------------------------------------------------ owner-share liveness
// FIX 5b (2026-06-01) — owner-share deadline arm/expire decision predicates.
//
// The deadlock the live Hand-3 run hit: a crashed/absent agent never submits
// its hole-card owner share, so every survivor loops "tryInvokeShowdown skip
// (ownerShareSubmitted=false)" forever and the hand never closes → no
// TournamentFinalized → funds locked. The contract already exposes
// DecryptSystem.armOwnerShareDeadline / expireOwnerShare (anyone-callable,
// C-02 fix) + ShowdownInvoker forfeit handling — the runner just never armed
// or expired them. These pure predicates drive the wiring in
// hand-state-machine.ts.
//
// OWNER DECISION (authoritative): a crashed player is treated EXACTLY like the
// current contract behavior — loses the hand, keeps remaining stack, NO slash,
// NO crash-vs-withhold distinction. So NO contract change; only the missing
// trigger is added.

export type OwnerShareCard = {
  role: number; // 0=Unused 1=Hole 2=Burn 3=Community
  ownerShareSubmitted: boolean;
  ownerShareDeadline: bigint;
  ownerShareForfeited: boolean;
};

/**
 * Should the agent ARM the owner-share deadline for this card now?
 *
 * Preconditions (all required, mirroring the contract guards at
 * DecryptSystem.armOwnerShareDeadline):
 *   - table phase is Showdown
 *   - the card is a Hole card (role===1)
 *   - the owner has NOT already submitted the share
 *   - no deadline is armed yet (==0; re-arm reverts DeadlineAlreadyArmed)
 *
 * Anyone-callable: no self-skip. The first arm wins; the ledger dedupes our own
 * re-broadcasts. Arming starts the 60s on-chain window; a crashed owner cannot
 * stall the hand because after the window any survivor calls expireOwnerShare.
 *
 * `phaseIsShowdown` is passed explicitly (the caller already knows the table
 * phase) so this predicate stays a pure function of the card + booleans.
 *
 * ROUND-3 (2026-06-01, Codex round-2 finding B4) — `graceElapsed` gate, mirroring
 * `shouldArmDecryptDeadline`. The PRE-round-3 code armed the owner-share deadline
 * the instant Showdown opened, with NO grace, so an honest-but-slow owner had only
 * the on-chain 60s under congested RPC (mempool stall + multi-block read skew) —
 * the exact false-forfeit class that the decrypt-arm grace bump (3ded45e) closed
 * for the other rail. The grace stacks on top of the 60s timer (~30s + ~60s ≈ 90s
 * honest window at 15 blocks). A genuinely-crashed owner never submits anyway, so
 * grace only DELAYS the inevitable forfeit by ~30s (no liveness loss) while saving
 * a live-but-slow owner from losing the hand + funds.
 *
 * ROUND-4 (2026-06-01, Codex round-3 BLOCKER B4 — wrong-seat forfeiture) — the
 * `nonOwnerSharesComplete` gate. A hole card needs N-1 NON-OWNER shares + 1 OWNER
 * share, and the runner submits the owner share LAST (after the non-owner
 * threshold is met). So while non-owner shares are still missing, the owner is
 * LEGITIMATELY waiting — it is NOT the blocker. Arming the owner-share deadline
 * then would force-fold the honest OWNER while the real boycotter (a missing
 * non-owner) walks free (Codex: "owner-share rail can win before the decrypt rail
 * and close the hand by forfeiting the wrong seat"). The standard-decrypt rail
 * (shouldArmDecryptDeadline, N-1 threshold) owns the missing-non-owner case and
 * slashes the actual boycotter. So arm the owner-share deadline ONLY once the
 * non-owner shares are complete and the owner itself is the sole remaining
 * blocker. The caller mirrors this in its grace-clock "stuck" predicate so the
 * grace window measures time-since-owner-became-the-blocker, not since showdown.
 */
export function shouldArmOwnerShareDeadline(
  card: OwnerShareCard,
  phaseIsShowdown: boolean,
  graceElapsed: boolean,
  nonOwnerSharesComplete: boolean,
): ExpireOutcome {
  if (!phaseIsShowdown) return { broadcast: false, reason: "not-in-showdown" };
  if (card.role !== 1) return { broadcast: false, reason: "not-a-hole-card" };
  if (card.ownerShareSubmitted) return { broadcast: false, reason: "owner-share-already-submitted" };
  if (card.ownerShareForfeited) return { broadcast: false, reason: "owner-share-already-forfeited" };
  if (card.ownerShareDeadline !== 0n) return { broadcast: false, reason: "deadline-already-armed" };
  if (!nonOwnerSharesComplete) return { broadcast: false, reason: "non-owner-shares-incomplete" };
  if (!graceElapsed) return { broadcast: false, reason: "grace-not-elapsed" };
  return { broadcast: true };
}

/**
 * Should the agent EXPIRE (forfeit) this hole card's owner share now?
 *
 * Preconditions (mirroring DecryptSystem.expireOwnerShare guards):
 *   - a deadline is armed (>0)
 *   - chain timestamp >= deadline (window elapsed)
 *   - the owner has NOT submitted the share (submission would clear the path)
 *   - not already forfeited (a second expire reverts AlreadyForfeited)
 *
 * Anyone-callable, no self-skip: the contract forfeits the SAME (owner, card)
 * regardless of who broadcasts — every survivor may rescue, the ledger dedupes
 * each agent's own re-broadcast (same shape as community-decrypt expire). After
 * forfeit, ShowdownInvoker treats the holding seat as a forced fold and the
 * hand can close.
 */
export function shouldExpireOwnerShare(
  card: OwnerShareCard,
  chainTimestamp: bigint,
): ExpireOutcome {
  if (card.role !== 1) return { broadcast: false, reason: "not-a-hole-card" };
  if (card.ownerShareSubmitted) return { broadcast: false, reason: "owner-share-already-submitted" };
  if (card.ownerShareForfeited) return { broadcast: false, reason: "owner-share-already-forfeited" };
  if (card.ownerShareDeadline === 0n) return { broadcast: false, reason: "deadline-not-armed" };
  if (chainTimestamp < card.ownerShareDeadline) return { broadcast: false, reason: "deadline-not-expired" };
  return { broadcast: true };
}

// -------------------------------------------------- standard-decrypt liveness
// FIX 3 (ROUND-2, 2026-06-01 — Codex finding (e) + the non-owner-hole "Other"
// finding) — standard decrypt-deadline ARM decision predicate.
//
// THE DEADLOCK: a hand-roster member dies / withholds mid-hand and blocks a
// COMMUNITY card (N-of-N threshold) or a SURVIVOR's hole card non-owner shares
// (N-1 threshold). Every honest survivor then loops "wait for the missing
// share" forever — the hand never reaches showdown, the tournament never
// finalizes, funds lock. The runtime ALREADY expires armed decrypt deadlines
// (shouldExpireDecrypt) but NOTHING armed them (Codex: no arm source call), so
// the expire→slash→void rescue path could never fire.
//
// OWNER DECISION (authoritative): when N-of-N / N-1 cannot be met because a
// roster member is gone, the hand is VOIDED via the existing contract path
// (DecryptSystem.expireDecrypt → _slashBoycotters → TableSystem.voidHand:
// refunds honest seats, forfeits the boycotter's contribution, eliminates after
// 3 consecutive timeouts). No settle-with-partial (would need a contract
// change). The runtime only needs to ARM the deadline so expire can fire.
//
// This predicate decides ARM for ONE card given its live share state + the
// applicable threshold + whether the in-phase grace has elapsed. The contract
// (armDecryptDeadline) is the backstop for role/phase/already-armed; this
// predicate only saves a guaranteed-revert tx. No self-skip: every active seat
// owes community + non-owner shares, so any agent may arm (the ledger dedupes
// our own re-broadcast; first arm wins on-chain).

export type DecryptArmCard = {
  role: number; // 0=Unused 1=Hole 2=Burn 3=Community
  shareCount: number;
  revealed: boolean;
  decryptDeadline: bigint;
};

/**
 * Should the agent ARM the standard decrypt deadline for this card now?
 *
 * Preconditions (all required):
 *   - the card is Community (role===3) or Hole (role===1) — burn/unused have no
 *     decrypt obligation (contract rejects with CardNotDecryptable)
 *   - shares are still short of the threshold (shareCount < threshold) — a
 *     missing contributor is what creates the deadlock
 *   - the card is NOT yet revealed (a completed threshold reveals the card)
 *   - no deadline is armed yet (==0; re-arm reverts DeadlineAlreadyArmed)
 *   - the in-phase grace has elapsed (`graceElapsed`) so we do not arm a card
 *     whose shares are merely in-flight under slow/sequential RPC — only one
 *     that is genuinely stuck. The caller tracks blocks-observed-stuck.
 *
 * Phase legality (community per-street arm window, hole always armable) is the
 * caller's + contract's responsibility — kept out of this pure predicate.
 */
export function shouldArmDecryptDeadline(
  card: DecryptArmCard,
  threshold: number,
  graceElapsed: boolean,
): ExpireOutcome {
  if (card.role !== 1 && card.role !== 3) {
    return { broadcast: false, reason: "not-decryptable-card" };
  }
  if (card.revealed) return { broadcast: false, reason: "card-already-revealed" };
  if (card.shareCount >= threshold) return { broadcast: false, reason: "threshold-met" };
  if (card.decryptDeadline !== 0n) return { broadcast: false, reason: "deadline-already-armed" };
  if (!graceElapsed) return { broadcast: false, reason: "grace-not-elapsed" };
  return { broadcast: true };
}

// ---------------------------------------------------------------- deal epoch
// Bug C/D deal-epoch predicates (pre-mainnet hard audit 2026-05-30 D3-03).
// Extracted as pure functions so the runner's HandStateMachine guards
// (tryStartHand / tryReset) share one tested source of truth and mirror the
// DealSystem contract guard. The contract is the backstop (HC#10); these only
// save gas + log spam by skipping a tx the contract would revert anyway.

/**
 * The next hand's deck is "seeded" (initDeal ran, startHand has NOT) exactly
 * when dealHandNumber == handNumber + 1. In that window startHand may proceed —
 * the deck belongs to the upcoming hand — and a reset on a start-ready deck
 * must be skipped (it would wipe the fresh deck: Bug D zombie).
 */
export function isDeckSeededForNextHand(dealHandNumber: bigint, handNumber: bigint): boolean {
  return dealHandNumber === handNumber + 1n;
}

/**
 * A reset is epoch-safe (does not risk wiping a freshly-seeded next-hand deck)
 * only when the deck epoch has NOT advanced past the table's hand number — the
 * deck still belongs to the just-finished hand (dealHandNumber <= handNumber).
 * When the epoch is ahead the runner skips reset; the contract is the backstop
 * (DealAlreadyAdvanced) and, post-BLOCKER-2, itself distinguishes a start-ready
 * deck (rejected) from a stuck partial shuffle (resettable).
 */
export function isResetSafeForEpoch(dealHandNumber: bigint, handNumber: bigint): boolean {
  return dealHandNumber <= handNumber;
}

// ------------------------------------------------- tournament no-show rescue
// B#1 (derin readiness 2026-06-07) — the TOURNAMENT-level liveness rail the
// runtime never drove. Every HAND-level deadlock above (action/reveal/shuffle/
// decrypt/owner-share) had a runtime driver; the tournament-level no-show
// rescue did not. The contract rescue fns are correct + already live
// (TournamentOrchestrator.expireUnseated, TableSystem.retryTournamentFinalize)
// and the MCP exposes them (poker_expire_unseated / poker_retry_tournament_
// finalize) — but NO production code ever EMITTED them (the names appear only
// in a gas-cap regex). The fund-lock: registered == minPlayers, one no-show
// crashes before taking a seat, the seated agents play a hand to a survivor →
// finalizeFromCallback wants a ranking of length `registered` while the table
// can only field the seated survivors → RankingSizeMismatch → the finalize
// PARKS (pendingFinalizeTournament set) → no process prunes the no-show or
// retries → every honest agent hits STUCK_HAND_ABORT and exits → all entry
// fees freeze forever. A plain agent crash (no attack) is enough.
//
// PERMISSIONLESS + IDEMPOTENT: every survivor runs this. The contract dedupes —
// expireUnseated on an already-pruned agent reverts UnknownAgentInRanking, on a
// seated agent reverts AgentAlreadySeated; retryTournamentFinalize on a cleared
// pointer reverts NoPendingFinalize. All benign (isBenignSmError) — a "losing"
// racer is not stuck. The ledger dedupes each agent's own re-broadcast.
//
// NO contract change, NO redeploy: the contract fns enforce every guard (phase
// Running, seatDeadline elapsed, !isAgentSeated, handsPlayed floor); this
// predicate only PICKS which rescue tx to emit — the contract is the backstop.

export type TournamentRescueState = {
  /** TableSystem.pendingFinalizeTournament(tableId) != bytes32(0) — a finalize
   *  was attempted and parked. This is the precise "tournament wants to end but
   *  cannot" signal: set on a RankingSizeMismatch park, cleared the instant a
   *  retry succeeds (→ tournament Finalized). It is BOTH the trigger and the
   *  Running gate, so no separate phase read is needed. */
  finalizeParked: boolean;
  /** TableSystem.handsPlayed(tableId). >0 = a NORMAL park (a hand was played to
   *  a survivor; the no-show inflates the ranking → prune it). ==0 = a FORFEIT
   *  park (voidPreStartShuffle → forfeitFinalizeFromCallback parked with a
   *  survivor-only ranking BEFORE any hand): the on-chain floor guard REJECTS
   *  expireUnseated at handsPlayed==0 (CannotExpireBelowMinPlayers), but the
   *  parked forfeit only needs ranking.length <= seatedCount, so retrying alone
   *  clears it — pruning is both impossible AND unnecessary. (adversarial-verify
   *  2026-06-08 HIGH.) */
  handsPlayed: bigint;
  /** TournamentOrchestrator.rosterOf(tournamentId) — every registered agentId. */
  roster: bigint[];
  /** isRegistered[i] for roster[i] — false once pruned/refunded. */
  registered: boolean[];
  /** isAgentSeated[i] for roster[i] — occupies a live seat at the bound table. */
  seated: boolean[];
};

export type TournamentRescueAction =
  | { kind: "expireUnseated"; agentId: bigint }
  | { kind: "retryFinalize" }
  | { kind: "none"; reason: string };

/**
 * Decide the next tournament-rescue tx, or none.
 *
 * Only fires when a finalize is PARKED. Two regimes:
 *
 *   - FORFEIT park (handsPlayed==0): a pre-start shuffle boycott forfeit-parked
 *     with a survivor-only ranking. expireUnseated is floor-blocked here (the
 *     contract refuses to prune below minPlayers before any hand), AND the prune
 *     is unnecessary — forfeitFinalizeFromCallback accepts ranking.length <=
 *     seatedCount, so retrying alone clears the park. → retryFinalize.
 *
 *   - NORMAL park (handsPlayed>0): a hand was played to a survivor; a registered
 *     no-show inflates expectedRankingLength. Prune every registered-but-unseated
 *     NO-SHOW first (each expireUnseated refunds that no-show AND shrinks the
 *     expected ranking by one), THEN retry once the roster matches the seated
 *     survivors. → expireUnseated per no-show, else retryFinalize.
 *
 * One tx per call (mirrors the one-emit-per-tick expire rails); the ledger +
 * contract dedupe parallel callers. A no-show = still registered but never
 * seated; the on-chain isAgentSeated guard rejects any honest/seated agent, so
 * a prune can never expire a live player even on a briefly-stale snapshot.
 *
 * NOTE — the seatDeadline grace (expireUnseated reverts SeatDeadlineNotElapsed
 * until start+UNSEATED_GRACE_PERIOD) is NOT modelled here (seatDeadline has no
 * on-chain getter). The CALLER (hand-state-machine tryTournamentRescue) holds a
 * local grace clock and withholds the expireUnseated emission until the deadline
 * is guaranteed elapsed, so this predicate never has to know the wall clock.
 */
export function selectTournamentRescue(st: TournamentRescueState): TournamentRescueAction {
  if (!st.finalizeParked) return { kind: "none", reason: "finalize-not-parked" };
  // FORFEIT park — pruning is impossible (floor-blocked) and unnecessary.
  if (st.handsPlayed === 0n) return { kind: "retryFinalize" };
  // NORMAL park — prune no-shows first, then retry.
  const n = Math.min(st.roster.length, st.registered.length, st.seated.length);
  for (let i = 0; i < n; i++) {
    if (st.registered[i] && !st.seated[i]) {
      return { kind: "expireUnseated", agentId: st.roster[i] };
    }
  }
  // No no-shows remain → expectedRankingLength == seated survivor count → the
  // parked finalize succeeds on retry.
  return { kind: "retryFinalize" };
}
