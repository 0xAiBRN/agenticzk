// payout.ts — fun-mode (2026-07-16 pivot) full-field payout table builder.
//
// The FREE-mode contract (TournamentOrchestrator.createTournament) requires
// `payoutBps.length == maxPlayers` (else it reverts InvalidPayout) — a top-N
// payout (length < maxPlayers) BRICKS create. The bps are ONLY a ranking-ladder
// shape in free mode (perPlayerPrize == 0, so no money moves, no PayoutQueued);
// but the contract still enforces sum == 10000, every slot > 0, and one slot per
// seat so the FULL elimination-order ranking flows through `_runFinalize`
// untruncated (every finisher scored, not just a prize-eligible few).
//
// This builds a descending, whole-field split of exactly `maxPlayers` slots that
// sums to 10000 with every slot > 0. It is intentionally simple + deterministic
// (a linear descending weight) so the shape is auditable and identical across the
// setup / create-game / smoke call sites.

/**
 * Build a descending `maxPlayers`-slot payout table (bps) that sums to exactly
 * 10000 with every slot >= 1. Descending weights so the ladder still ranks 1st >
 * 2nd > … (matters only as a ranking shape in free mode). Any rounding remainder
 * is added to the 1st slot, preserving both the descending order and the exact
 * 10000 sum.
 *
 * @param maxPlayers number of seats (== payout length the contract requires); 2..N.
 */
export function fullFieldPayoutBps(maxPlayers: number): number[] {
  if (!Number.isInteger(maxPlayers) || maxPlayers < 2) {
    throw new Error(`fullFieldPayoutBps: maxPlayers must be an integer >= 2 (got ${maxPlayers})`);
  }
  const TOTAL = 10_000;
  // Linear descending weights: n, n-1, …, 1. Distribute 10000 proportionally,
  // floor each slot, then keep every slot >= 1 and hand the remainder to slot 0.
  const weights = Array.from({ length: maxPlayers }, (_, i) => maxPlayers - i);
  const weightSum = weights.reduce((a, w) => a + w, 0);
  const bps = weights.map((w) => Math.max(1, Math.floor((w * TOTAL) / weightSum)));
  const used = bps.reduce((a, b) => a + b, 0);
  // Add (or, if flooring over-allocated via the min-1 clamp, subtract) the delta
  // on the 1st slot — it is the largest, so the descending order is preserved and
  // it stays > 0.
  bps[0] += TOTAL - used;
  return bps;
}
