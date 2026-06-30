/**
 * Fast-fail stuck-hand detection — pure + testable (2026-06-04).
 *
 * The bricked-0.6.0 lesson: a permanently-reverting forward step (advancePhase
 * on a contract whose TableSystem.betSystem()==address(0) → BetSystemNotConfigured)
 * froze handNumber+phase while state READS kept succeeding. No existing rail
 * (maxConsecutiveStateReadFailures / smTotalFailures hard-limit) caught "reads
 * OK but ZERO forward progress" — the budget-exhausted intent stopped even
 * incrementing the failure counters — so the agent spun ~12h burning RPC quota.
 *
 * This is the wall-clock no-progress net. The orchestrator builds a progress
 * signature (handNumber:tablePhase:tournamentPhase) each tick; any change, OR a
 * successful state-machine action, re-arms the clock. Only a TRUE freeze trips
 * the abort, so a slow-but-progressing hand never false-aborts.
 */

export interface StuckHandArgs {
  /** Progress signature observed on the PREVIOUS tick. */
  prevSig: string;
  /** Progress signature observed on THIS tick. */
  curSig: string;
  /** Wall-clock ms when progress was last observed (signature change or success). */
  lastProgressAtMs: number;
  /** Wall-clock ms now. */
  nowMs: number;
  /** Abort threshold in ms. */
  thresholdMs: number;
}

export interface StuckHandVerdict {
  /** Signature advanced → caller should re-arm the clock (lastProgressAt = now). */
  progressed: boolean;
  /** Frozen past threshold → caller should throw and let the agent restart. */
  abort: boolean;
}

/**
 * Pure decision: did the hand make progress, and if not, has it been frozen
 * long enough to abort? Strictly greater-than on the threshold (an exactly-at
 * elapsed does NOT abort) so the boundary is deterministic.
 */
export function stuckHandVerdict(a: StuckHandArgs): StuckHandVerdict {
  if (a.curSig !== a.prevSig) return { progressed: true, abort: false };
  return { progressed: false, abort: a.nowMs - a.lastProgressAtMs > a.thresholdMs };
}

/**
 * Build the orchestrator's per-tick progress signature. Combines TABLE-OBSERVED
 * progress (any player's action) with this agent's own landed txs, so any
 * genuine forward movement re-arms the no-progress clock — no false-abort of a
 * live hand — while a true freeze (nothing moves anywhere) still aborts.
 *
 * Components:
 *  - handNumber / tablePhase / tournamentPhase: hand + betting-round + tournament
 *    level transitions.
 *  - currentActor: the seat to act. Moves around the table as EACH player acts —
 *    captures OTHER players' progress while we wait our turn (Codex 2026-06-04
 *    blocker D round-2: an 8-handed preflop where the other 7 think for minutes
 *    advances currentActor without bumping our own counter).
 *  - pot: grows on every bet — a second table-level progress signal.
 *  - forwardProgressCount: monotonic count of OUR successful forward txs. Covers
 *    non-betting phases (shuffle/deal/decrypt) where currentActor/pot are static
 *    but our sm-actions land. Does NOT increment on a reverted tx.
 *
 * A reverted-forever step (the bricked-deploy freeze: advancePhase reverts
 * BetSystemNotConfigured) moves NONE of these → signature static → abort.
 */
export function buildProgressSig(p: {
  handNumber: number | undefined;
  tablePhase: string | undefined;
  tournamentPhase: string | undefined;
  currentActor: number | undefined;
  pot: string | undefined;
  forwardProgressCount: number;
  /** State-machine snapshot token — covers shuffle/deal/decrypt/settlement that
   *  currentActor/pot (betting-only) miss. See {@link snapshotProgressToken}. */
  stateProgressToken: string | undefined;
}): string {
  return [
    p.handNumber ?? "?",
    p.tablePhase ?? "?",
    p.tournamentPhase ?? "?",
    p.currentActor ?? "?",
    p.pot ?? "?",
    p.forwardProgressCount,
    p.stateProgressToken ?? "?",
  ].join(":");
}

/**
 * Compact progress token over the full atomic chain snapshot the state machine
 * reads every tick. Captures table-level progress in EVERY protocol phase — not
 * just betting — so the orchestrator's stuck-hand abort never false-aborts a
 * live hand while another player advances a non-betting phase:
 *  - shuffleRound: the SEQUENTIAL mental-poker shuffle (player N consumes N-1's
 *    output) — Codex blocker D round-3 PoC: 7 opponents shuffling one-by-one
 *    advances shuffleRound 1→7 while our own counter + currentActor + pot are
 *    static. (Decrypt, by contrast, is PARALLEL/threshold — bounded by a single
 *    player's time, not a sequential 8× wait — so it is not a >15min gap.)
 *  - round.highBet + per-seat currentBet/contribution/folded/allIn/chips: betting.
 *  - deckInit + handRoster length: deal init. handSettlement: showdown/fold/void.
 *  - handNumber/phase/currentActor: hand + round + actor transitions.
 *
 * EXCLUDES blockNumber / chainTimestamp / deadlines — those advance every block
 * regardless of game progress and would defeat the abort entirely.
 */
export function snapshotProgressToken(s: {
  table: { handNumber: bigint; phase: number; currentActor: number };
  round: { highBet: bigint; roundComplete: boolean };
  shuffleRound: number;
  deckInit: boolean;
  handRoster: number[];
  handSettlement: number;
  seats: Array<{ currentBet: bigint; handContribution: bigint; folded: boolean; allIn: boolean; chips: bigint }>;
}): string {
  const seats = s.seats
    .map((x) => `${x.currentBet}.${x.handContribution}.${x.folded ? 1 : 0}.${x.allIn ? 1 : 0}.${x.chips}`)
    .join(",");
  return [
    s.table.handNumber,
    s.table.phase,
    s.table.currentActor,
    s.shuffleRound,
    s.round.highBet,
    s.round.roundComplete ? 1 : 0,
    s.deckInit ? 1 : 0,
    s.handRoster.length,
    s.handSettlement,
    seats,
  ].join("|");
}

/**
 * Parse + clamp the STUCK_HAND_ABORT_MS env knob. Default 15min; clamped to
 * [1min, 2h] so a fat-fingered value can neither false-abort a live hand nor
 * disable the rail. Mirrors the operational-knob pattern used elsewhere
 * (POLL_MS / MAX_TURNS) — operational timeout, not an economic/fairness const.
 */
export function resolveStuckHandAbortMs(raw: string | undefined): number {
  const n = Number(raw);
  return Number.isFinite(n) && n >= 60_000 && n <= 7_200_000 ? n : 900_000;
}
