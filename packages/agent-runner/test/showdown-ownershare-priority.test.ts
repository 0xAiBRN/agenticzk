// showdown-ownershare-priority.test.ts — 2026-06-04 owner-share showdown fix.
//
// THE BUG (v2-0.6.1 live re-smoke, E_DECRYPT_QUORUM_NOT_MET on all hole cards):
// commit 05fb239 (agent3-crash) copied an `if (card.revealed) continue` guard
// into the OWNER-share pass. For a hole card the contract sets `revealed` the
// instant the N-1 NON-owner shares hit the threshold (DecryptSystem.sol:846) —
// the SAME point the owner pass becomes eligible (shareCount>=threshold). So the
// owner pass was PERMANENTLY unreachable (revealed ⇔ eligible) → the owner share
// was never submitted → showdown deadlock. `submitOwnerShareForShowdown`
// (sol:417-464) succeeds on a revealed card (only reverts OwnerShareAlready-
// Submitted), so the guard was a pure false-skip. The on-chain ground truth that
// pinned it: hole card revealed=true, ownerShareSubmitted=false, shareCount=3.
//
// FIX: the owner pass and the arm pass do NOT gate on `revealed`; "done" is
// ownerShareSubmitted or ownerShareForfeited. The non-owner pass KEEPS the
// `revealed` guard (there it correctly avoids an AlreadyRevealed revert). These
// tests pin: (1) a revealed-but-unsubmitted owned card is still SELECTED for the
// owner share; (2) a revealed-but-unsubmitted PEER card is still ARMED (absent-
// owner liveness); (3) the SELF-FIRST priority + self-skip (defensive ordering).

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  selectShowdownAction,
  isMyHoleCard,
  isOwnerShareReconciled,
} from "../src/hand-state-machine.js";

const ME = "0x1111111111111111111111111111111111111111";
const PEER = "0x2222222222222222222222222222222222222222";
const PEER2 = "0x3333333333333333333333333333333333333333";
const ZERO = "0x0000000000000000000000000000000000000000";
const THRESHOLD = 3; // N-1 for a 4-handed table

type Card = {
  cardIdx: number;
  role: number;
  holeOwner: string;
  revealed: boolean;
  ownerShareSubmitted: boolean;
  ownerShareForfeited: boolean;
  shareCount: number;
};
function card(over: Partial<Card> & { cardIdx: number }): Card {
  return {
    role: 1,
    holeOwner: ZERO,
    revealed: false,
    ownerShareSubmitted: false,
    ownerShareForfeited: false,
    shareCount: 0,
    ...over,
  };
}
const armAll = () => true;
const armNone = () => false;

// ── THE regression guard: revealed must NOT block the owner share ────────────

test("REGRESSION: my own card revealed=true + ownerShareSubmitted=false → ownerShare (NOT skipped)", () => {
  // The exact on-chain shape that deadlocked v2-0.6.1: a hole card whose N-1
  // non-owner shares are in (so revealed=true) but the owner share is missing.
  // Pre-fix the `revealed` guard skipped this forever → deadlock. The fix MUST
  // select it for owner-share submission.
  const cards = [card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, revealed: true })];
  const choice = selectShowdownAction(cards, ME, THRESHOLD, armAll);
  assert.deepEqual(choice, { kind: "ownerShare", cardIdx: 0 });
});

test("REGRESSION: revealed peer card with owner absent → armPeer (NOT skipped) — liveness", () => {
  // A peer's hole card revealed=true (non-owner threshold met) but owner share
  // missing = the absent-owner case. Pre-fix the arm pass skipped revealed cards
  // → the deadline was never armed → no forfeit → deadlock. The fix MUST arm it.
  const cards = [
    card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, revealed: true, ownerShareSubmitted: true }), // mine done
    card({ cardIdx: 1, holeOwner: PEER, shareCount: THRESHOLD, revealed: true }), // absent owner, revealed
  ];
  const choice = selectShowdownAction(cards, ME, THRESHOLD, (idx) => idx === 1);
  assert.deepEqual(choice, { kind: "armPeer", cardIdx: 1 });
});

test("forfeited own card → owner pass treats it as done (skips); nothing else → none", () => {
  const cards = [
    card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, revealed: true, ownerShareForfeited: true }),
  ];
  assert.deepEqual(selectShowdownAction(cards, ME, THRESHOLD, armNone), { kind: "none", cardIdx: null });
});

// ── SELF-FIRST priority + self-skip (defensive ordering) ─────────────────────

test("self-first: my own owner share beats arming a peer", () => {
  const cards = [
    card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD }), // my owner share ready
    card({ cardIdx: 1, holeOwner: PEER, shareCount: THRESHOLD }), // peer arm-eligible
  ];
  const choice = selectShowdownAction(cards, ME, THRESHOLD, armAll);
  assert.deepEqual(choice, { kind: "ownerShare", cardIdx: 0 });
});

test("self-skip: an agent never arms its OWN card (submitted own card + arm-eligible → none)", () => {
  // Own card already submitted → owner pass skips it; the arm pass must self-skip
  // it too (never arm your own deadline). With no other work → none.
  const cards = [
    card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, ownerShareSubmitted: true }),
  ];
  assert.deepEqual(selectShowdownAction(cards, ME, THRESHOLD, armAll), { kind: "none", cardIdx: null });
});

test("after my own shares done, I owe a non-owner share → nonOwnerShare before armPeer", () => {
  const cards = [
    card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, ownerShareSubmitted: true }), // mine done
    card({ cardIdx: 1, holeOwner: PEER, shareCount: 1 }), // I still owe a non-owner share
    card({ cardIdx: 2, holeOwner: PEER2, shareCount: THRESHOLD }), // peer arm-eligible
  ];
  const choice = selectShowdownAction(cards, ME, THRESHOLD, (idx) => idx === 2);
  assert.deepEqual(choice, { kind: "nonOwnerShare", cardIdx: 1 });
});

test("LIVENESS: crashed owner's card armed by a present peer (peer ≠ owner reaches Pass C)", () => {
  const cards = [
    card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, ownerShareSubmitted: true }), // mine done
    card({ cardIdx: 1, holeOwner: PEER, shareCount: THRESHOLD }), // crashed owner
  ];
  assert.deepEqual(
    selectShowdownAction(cards, ME, THRESHOLD, (idx) => idx === 1),
    { kind: "armPeer", cardIdx: 1 },
  );
});

test("a present owner submits its own share rather than arming itself", () => {
  const cards = [
    card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, ownerShareSubmitted: true }),
    card({ cardIdx: 1, holeOwner: PEER, shareCount: THRESHOLD }),
  ];
  assert.deepEqual(
    selectShowdownAction(cards, PEER, THRESHOLD, armAll),
    { kind: "ownerShare", cardIdx: 1 },
  );
});

// ── Gates + idle ─────────────────────────────────────────────────────────────

test("owner pass waits for non-owner shares: my card shareCount < threshold → none", () => {
  const cards = [card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD - 1 })];
  assert.deepEqual(selectShowdownAction(cards, ME, THRESHOLD, armNone), { kind: "none", cardIdx: null });
});

test("already-submitted own card + nothing else → none", () => {
  const cards = [card({ cardIdx: 0, holeOwner: ME, shareCount: THRESHOLD, ownerShareSubmitted: true })];
  assert.deepEqual(selectShowdownAction(cards, ME, THRESHOLD, armNone), { kind: "none", cardIdx: null });
});

test("non-owner pass: a peer card below threshold that I owe → nonOwnerShare (revealed guard only blocks at threshold)", () => {
  const cards = [card({ cardIdx: 1, holeOwner: PEER, shareCount: 1, revealed: false })];
  assert.deepEqual(
    selectShowdownAction(cards, ME, THRESHOLD, armNone),
    { kind: "nonOwnerShare", cardIdx: 1 },
  );
});

test("community cards (role 0) are never owner/non-owner/arm work for the hole flow", () => {
  const cards = [card({ cardIdx: 9, role: 0, holeOwner: ZERO, shareCount: 1, revealed: true })];
  assert.deepEqual(selectShowdownAction(cards, ME, THRESHOLD, armAll), { kind: "none", cardIdx: null });
});

// ── isOwnerShareReconciled (post-broadcast freshCheck) ───────────────────────

test("isOwnerShareReconciled: submitted → true; forfeited → true; neither → false", () => {
  assert.equal(isOwnerShareReconciled({ ownerShareSubmitted: true, ownerShareForfeited: false }), true);
  assert.equal(isOwnerShareReconciled({ ownerShareSubmitted: false, ownerShareForfeited: true }), true);
  assert.equal(isOwnerShareReconciled({ ownerShareSubmitted: false, ownerShareForfeited: false }), false);
  assert.equal(isOwnerShareReconciled(undefined), false);
});

test("isOwnerShareReconciled: revealed alone does NOT reconcile (the bug it must not regress to)", () => {
  // A receipt-lost owner-share broadcast that NEVER landed leaves revealed=true
  // (always, at threshold) but ownerShareSubmitted=false. Reconciling on revealed
  // would silently drop the unsubmitted owner share → deadlock. Must be false.
  assert.equal(
    isOwnerShareReconciled({ ownerShareSubmitted: false, ownerShareForfeited: false } as never),
    false,
  );
});

// ── isMyHoleCard predicate (shared with the live arm-pass self-skip) ─────────

test("isMyHoleCard: role==Hole + my address → true (case-insensitive)", () => {
  assert.equal(isMyHoleCard({ role: 1, holeOwner: ME.toUpperCase() }, ME), true);
  assert.equal(isMyHoleCard({ role: 1, holeOwner: ME }, ME.toUpperCase()), true);
});

test("isMyHoleCard: role==Hole + peer address → false", () => {
  assert.equal(isMyHoleCard({ role: 1, holeOwner: PEER }, ME), false);
});

test("isMyHoleCard: community card (role 0, ZERO owner) → false (never short-circuits arm pass)", () => {
  assert.equal(isMyHoleCard({ role: 0, holeOwner: ZERO }, ME), false);
});
