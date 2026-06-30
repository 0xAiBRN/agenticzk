// legal-moves.ts — #3 (2026-06-04, MCP tool-surface design §2c). A PURE,
// contract-faithful derivation of "what may this seat do right now", surfaced in
// the state digest as a game FACT (like the cards or the pot) — NOT strategy.
// This is the affordance/legal-move layer of the tool-surface redesign: instead
// of making the LLM re-derive legality from raw highBet/contribution (which it
// gets wrong — E_CANNOT_CHECK ~12-13/run, and the prompt's manual formula even
// mixes per-street highBet with hand-level contribution), we hand it the exact,
// already-validated action set. The LLM still chooses WHICH legal action to take.
//
// Contract source of truth (BetSystem.sol, verified 2026-06-04):
//   * call: amount the contract takes = min(toCall, chips); all-in is implicit.
//   * raise: `act(Raise, totalBet)` requires totalBet > highBet; a non-all-in
//     raise needs (totalBet - highBet) >= minRaise (RaiseTooSmall otherwise); an
//     all-in for less than a full increment is allowed (short all-in, _applyRaise
//     `isShortAllIn`) and just doesn't reopen action. So:
//       - a raise is possible iff chips > toCall (you can put in more than a call)
//       - max legal total = myCurrentBet + chips (all-in)
//       - min legal total = highBet + minRaise when you can afford it, else the
//         all-in total (your only — short — raise).
//
// KNOWN SIMPLIFICATION: this does NOT model the TDA Rule-44 actedBitmap
// reopen-lock (an already-acted player facing a short all-in cannot RE-raise).
// `actedBitmap` IS available on-chain (state probe + `poker_table_state` now
// returns it); `deriveLegalMoves` simply does not consume it yet (deferred
// refinement, not an MCP gap). The effect of omitting it is only
// that `raise` may occasionally be offered when Rule 44 would lock it — the
// contract remains the final arbiter and rejects it (then the in-turn feedback
// loop corrects the brain). Conservative + safe; never offers an UNDER-set.

export type LegalMoves = {
  /** Folding is always permitted for the current actor. */
  fold: boolean;
  /** Checking is legal iff you owe nothing (toCall == 0 ⟺ myCurrentBet == highBet). */
  check: boolean;
  /** Present iff you owe chips. `amount` = the exact chips the contract takes =
   *  min(toCall, chips) (a call larger than your stack is an implicit all-in). */
  call?: { amount: string };
  /** Present iff you can put in more than a call. `min`/`max` are ABSOLUTE
   *  round-level high-bet totals (the `amount` poker_action expects for a raise). */
  raise?: { min: string; max: string };
};

export type LegalMovesInput = {
  /** Seat.chips — remaining stack (per-seat, on-chain). */
  myChips: bigint;
  /** Seat.currentBet — THIS seat's bet on the CURRENT street (not hand total). */
  myCurrentBet: bigint;
  /** RoundState.currentBet — the high bet to match this street. */
  highBet: bigint;
  /** RoundState.minRaise — the minimum legal raise increment (DYNAMIC). */
  minRaise: bigint;
};

/**
 * Derive the legal action set for the current actor from on-chain state.
 * Pure + deterministic: same state in → same actions out (so the digest stays
 * reproducible and the result is independent of the LLM).
 */
export function deriveLegalMoves(i: LegalMovesInput): LegalMoves {
  const toCall = i.highBet > i.myCurrentBet ? i.highBet - i.myCurrentBet : 0n;

  const moves: LegalMoves = {
    fold: true, // the actor may always fold
    check: toCall === 0n, // legal only when nothing is owed
  };

  if (toCall > 0n) {
    // The contract takes min(toCall, chips); a call beyond the stack is an
    // implicit all-in for the whole stack.
    const callAmount = toCall < i.myChips ? toCall : i.myChips;
    moves.call = { amount: callAmount.toString() };
  }

  // A raise is only possible when you can put in strictly more than the call —
  // i.e. you have chips beyond what a call would cost.
  if (i.myChips > toCall) {
    const maxTotal = i.myCurrentBet + i.myChips; // all-in total bet
    const fullMinTotal = i.highBet + i.minRaise; // smallest non-all-in (full) raise
    // If you can't afford a full min-raise, your only raise is the all-in (short).
    const minTotal = maxTotal >= fullMinTotal ? fullMinTotal : maxTotal;
    moves.raise = { min: minTotal.toString(), max: maxTotal.toString() };
  }

  return moves;
}
