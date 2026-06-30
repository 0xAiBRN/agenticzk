// legal-moves.test.ts — #3 (2026-06-04). Pins the contract-faithful legal-action
// derivation against the BetSystem.sol rules (verified 2026-06-04): call =
// min(toCall, chips); raise possible iff chips > toCall; raise.max = myCurrentBet
// + chips (all-in); raise.min = highBet + minRaise when affordable, else the
// all-in total (short raise). check legal iff toCall == 0.

import { test } from "node:test";
import assert from "node:assert/strict";

import { deriveLegalMoves } from "../src/legal-moves.js";

const SB = 10n;
const BB = 20n;

test("preflop BB option: facing no raise, BB owes nothing → check or raise, no call", () => {
  // BB posted 20; highBet 20; minRaise = BB (20). BB has 980 left.
  const m = deriveLegalMoves({ myChips: 980n, myCurrentBet: BB, highBet: BB, minRaise: BB });
  assert.equal(m.fold, true);
  assert.equal(m.check, true, "owes nothing → may check (the BB option)");
  assert.equal(m.call, undefined, "nothing to call");
  // raise total: min = highBet+minRaise = 40; max = myCurrentBet+chips = 1000 (all-in)
  assert.deepEqual(m.raise, { min: "40", max: "1000" });
});

test("preflop SB facing BB: owes a call (toCall = 10), can call or raise", () => {
  // SB posted 10; highBet 20; SB has 990. toCall = 10. minRaise = 20.
  const m = deriveLegalMoves({ myChips: 990n, myCurrentBet: SB, highBet: BB, minRaise: BB });
  assert.equal(m.check, false, "owes 10 → cannot check");
  assert.deepEqual(m.call, { amount: "10" }, "call = min(toCall=10, chips=990)");
  // raise: max = 10 + 990 = 1000; min = highBet(20)+minRaise(20) = 40
  assert.deepEqual(m.raise, { min: "40", max: "1000" });
});

test("postflop first action: highBet 0 → check or bet, no call", () => {
  // New street: highBet 0, myCurrentBet 0, minRaise = BB (reset to BB on street open).
  const m = deriveLegalMoves({ myChips: 500n, myCurrentBet: 0n, highBet: 0n, minRaise: BB });
  assert.equal(m.check, true);
  assert.equal(m.call, undefined);
  // a "bet" is modelled as a raise from 0: min = 0+20 = 20; max = 0+500 = 500
  assert.deepEqual(m.raise, { min: "20", max: "500" });
});

test("call clamps to stack: toCall exceeds chips → call = all-in stack, no raise", () => {
  // Facing a big bet: highBet 500, myCurrentBet 0, only 120 chips. toCall 500 > 120.
  const m = deriveLegalMoves({ myChips: 120n, myCurrentBet: 0n, highBet: 500n, minRaise: BB });
  assert.equal(m.check, false);
  assert.deepEqual(m.call, { amount: "120" }, "call clamps to the whole stack (implicit all-in)");
  assert.equal(m.raise, undefined, "chips (120) <= toCall (500) → cannot raise");
});

test("call exactly equals stack: no raise (can only call all-in)", () => {
  // toCall == chips exactly.
  const m = deriveLegalMoves({ myChips: 200n, myCurrentBet: 0n, highBet: 200n, minRaise: BB });
  assert.deepEqual(m.call, { amount: "200" });
  assert.equal(m.raise, undefined, "chips (200) == toCall (200), not > → no raise");
});

test("short all-in raise: can exceed the call but not a full min-raise → only all-in offered", () => {
  // highBet 100, myCurrentBet 20, chips 50. toCall = 80. chips(50) < toCall(80)?
  // No: chips 50 < toCall 80 → cannot even call fully. Adjust: chips 130.
  // highBet 100, myCurrentBet 20, chips 130 → toCall 80, can put in 130 > 80 → raise.
  // max = 20 + 130 = 150. fullMin = highBet(100)+minRaise(40) = 140. 150 >= 140 → min 140.
  const full = deriveLegalMoves({ myChips: 130n, myCurrentBet: 20n, highBet: 100n, minRaise: 40n });
  assert.deepEqual(full.raise, { min: "140", max: "150" }, "can afford a full min-raise");

  // Now a stack that exceeds the call but NOT a full min-raise:
  // highBet 100, myCurrentBet 20, chips 90 → toCall 80, can put in 90 > 80 → raise,
  // but max = 20+90 = 110 < fullMin 140 → only the all-in (short) raise: min == max == 110.
  const short = deriveLegalMoves({ myChips: 90n, myCurrentBet: 20n, highBet: 100n, minRaise: 40n });
  assert.deepEqual(short.raise, { min: "110", max: "110" }, "only a short all-in raise is possible");
  assert.deepEqual(short.call, { amount: "80" }, "call still available at toCall=80");
});

test("fold is always offered to the actor", () => {
  for (const i of [
    { myChips: 1000n, myCurrentBet: 0n, highBet: 0n, minRaise: BB },
    { myChips: 5n, myCurrentBet: 0n, highBet: 500n, minRaise: BB },
    { myChips: 990n, myCurrentBet: SB, highBet: BB, minRaise: BB },
  ]) {
    assert.equal(deriveLegalMoves(i).fold, true);
  }
});

test("determinism: same input → identical output (digest reproducibility)", () => {
  const i = { myChips: 777n, myCurrentBet: 20n, highBet: 60n, minRaise: 40n };
  assert.deepEqual(deriveLegalMoves(i), deriveLegalMoves(i));
});
