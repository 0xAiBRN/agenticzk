// decrypt-batch-convergence.test.ts — H5 (hard-audit 2026-06-12).
//
// The card-blindness hole-decrypt path makes each agent owe (N-1)*2 NON-owner
// hole shares preflop: 6 for N=4, 10 for N=6, 14 for N=8. The MCP
// `poker_decrypt_batch` tool caps `cardIdxs` at Zod `.max(5)`; submitting more in
// one call fails `-32602 too_big`, which BRICKED the 2026-06-12 v5 smoke (all
// agents hit the 50-error preflop limit). The fix slices each batch at
// DECRYPT_BATCH_MAX=5 and relies on re-tick (ledger dedup filters mined shares)
// to cover the remainder. This is the regression guard the audit flagged missing:
// the N>=6 / two-consecutive-batches-of-5 convergence path ran in NO artifact —
// the live smoke only exercised the partial N=4 path.
//
// We drive the PRODUCTION selector (selectDecryptBatchIdxs) through a simulated
// tick loop (each batch "mines" + is removed next tick, mirroring the ledger
// dedup at hand-state-machine.ts:1640-1642) and assert the load-bearing
// invariants: never exceed the cap, always converge, never double-submit, and
// emit a distinct CSV ledger-key per batch (so each re-tick is a fresh intent).

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  DECRYPT_BATCH_MAX,
  selectDecryptBatchIdxs,
} from "../src/hand-state-machine.js";
import { Intent } from "../src/agent-tx-ledger.js";

/** Simulate the multi-tick convergence for `owed` distinct hole-card indices.
 *  Returns the per-tick batches a single agent would submit. Mirrors the real
 *  loop: each tick takes the still-owed set, picks a capped slice, and the picked
 *  shares are mined (removed) before the next tick. Single-card ticks (len 1) go
 *  the decrypt_share path in production but still consume exactly that 1 card —
 *  selectDecryptBatchIdxs returns [it], which models the same convergence. */
function simulateConvergence(owed: number): number[][] {
  // Distinct, non-trivial card indices (hole slots) — order preserved by slice.
  let remaining = Array.from({ length: owed }, (_, i) => 10 + i);
  const batches: number[][] = [];
  // Hard cap on iterations so a non-converging selector can't loop forever.
  for (let guard = 0; guard < owed + 5 && remaining.length > 0; guard++) {
    const batch = selectDecryptBatchIdxs(remaining.map((cardIdx) => ({ cardIdx })));
    if (batch.length === 0) break;
    batches.push(batch);
    remaining = remaining.filter((c) => !batch.includes(c));
  }
  return batches;
}

for (const { players, owed, ticks } of [
  { players: 4, owed: 6, ticks: 2 }, // 5 + 1
  { players: 6, owed: 10, ticks: 2 }, // 5 + 5
  { players: 8, owed: 14, ticks: 3 }, // 5 + 5 + 4  (the path the v5 smoke never ran)
]) {
  test(`decrypt-batch converges for N=${players} (${owed} owed) without exceeding the cap`, () => {
    const batches = simulateConvergence(owed);

    // (1) no batch EVER exceeds the MCP tool cap — the -32602 brick is impossible.
    for (const b of batches) {
      assert.ok(
        b.length <= DECRYPT_BATCH_MAX,
        `batch of ${b.length} exceeds DECRYPT_BATCH_MAX=${DECRYPT_BATCH_MAX} -> would -32602 too_big`,
      );
    }

    // (2) converges in exactly ceil(owed / cap) ticks.
    assert.equal(
      batches.length,
      ticks,
      `expected ${ticks} ticks for ${owed} owed at cap ${DECRYPT_BATCH_MAX}`,
    );

    // (3) every owed share submitted exactly once — no drop, no double-submit.
    const submitted = batches.flat();
    assert.equal(submitted.length, owed, "every owed share submitted (no drop)");
    assert.equal(new Set(submitted).size, owed, "no card submitted twice");
    const expected = new Set(Array.from({ length: owed }, (_, i) => 10 + i));
    assert.deepEqual(new Set(submitted), expected, "exact owed set covered");

    // (4) each tick's ledger intent (CSV cardIdxs) is DISTINCT, so shouldEmitIntent
    // treats every re-tick batch as a fresh intent rather than a dedup'd repeat.
    const keys = batches.map((b) => Intent.decryptBatch(1n, b));
    assert.equal(new Set(keys).size, batches.length, "distinct CSV ledger-key per batch");
  });
}

test("selectDecryptBatchIdxs: empty owed set returns no batch (nothing to submit)", () => {
  assert.deepEqual(selectDecryptBatchIdxs([]), []);
});

test("selectDecryptBatchIdxs: exactly the cap is taken in one batch", () => {
  const owed = Array.from({ length: DECRYPT_BATCH_MAX }, (_, i) => ({ cardIdx: i }));
  const batch = selectDecryptBatchIdxs(owed);
  assert.equal(batch.length, DECRYPT_BATCH_MAX);
  assert.deepEqual(batch, [0, 1, 2, 3, 4]);
});

test("selectDecryptBatchIdxs: one over the cap spills exactly one to the next tick", () => {
  const owed = Array.from({ length: DECRYPT_BATCH_MAX + 1 }, (_, i) => ({ cardIdx: i }));
  const first = selectDecryptBatchIdxs(owed);
  assert.equal(first.length, DECRYPT_BATCH_MAX, "first batch capped");
  const remaining = owed.filter((c) => !first.includes(c.cardIdx));
  const second = selectDecryptBatchIdxs(remaining);
  assert.deepEqual(second, [DECRYPT_BATCH_MAX], "the +1 spills to a single next-tick batch");
});
