// card-blindness.test.ts — pure-function guards for the in-play hole-card
// visibility fix (2026-06-11). The integration (submit peer shares → recover →
// digest) is proven by the production-path smoke (HC#10); these tests pin the
// two security-critical pure helpers without chain mocks.
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  holeCardsNeedingMyNonOwnerShare,
  cardLabelFromRecover,
} from "../src/hand-state-machine.js";

const ME = "0x00000000000000000000000000000000000000Me".toLowerCase();
const OTHER = "0x00000000000000000000000000000000000000a1";
const ZERO = "0x0000000000000000000000000000000000000000";

type S = { cardIdx: number; role: number; holeOwner: string; revealed: boolean; shareCount: number };
const card = (p: Partial<S> & { cardIdx: number }): S => ({
  role: 1,
  holeOwner: OTHER,
  revealed: false,
  shareCount: 0,
  ...p,
});

test("PRIVACY: my own hole card is NEVER selected for a non-owner share", () => {
  const statuses = [
    card({ cardIdx: 0, holeOwner: ME }), // MINE — must be skipped (owner-withholds)
    card({ cardIdx: 1, holeOwner: ME.toUpperCase() }), // mine, mixed-case → still skipped
    card({ cardIdx: 2, holeOwner: OTHER }), // peer → selected
  ];
  const need = holeCardsNeedingMyNonOwnerShare(statuses, ME, /*threshold*/ 3);
  const idxs = need.map((c) => c.cardIdx);
  assert.ok(!idxs.includes(0), "must NOT submit a share for my own hole card");
  assert.ok(!idxs.includes(1), "case-insensitive self-skip");
  assert.deepEqual(idxs, [2], "only the peer's hole card needs my share");
});

test("selects peers' hole cards below threshold; skips revealed / complete / non-hole", () => {
  const statuses = [
    card({ cardIdx: 2, holeOwner: OTHER, shareCount: 1 }), // below N-1 → select
    card({ cardIdx: 3, holeOwner: OTHER, shareCount: 3 }), // == threshold → skip (complete)
    card({ cardIdx: 4, holeOwner: OTHER, revealed: true }), // revealed → skip
    card({ cardIdx: 5, holeOwner: OTHER, shareCount: 4 }), // > threshold → skip
    { cardIdx: 17, role: 3, holeOwner: ZERO, revealed: false, shareCount: 0 }, // community → skip
    { cardIdx: 16, role: 2, holeOwner: ZERO, revealed: false, shareCount: 0 }, // burn → skip
  ];
  const need = holeCardsNeedingMyNonOwnerShare(statuses, ME, 3);
  assert.deepEqual(need.map((c) => c.cardIdx), [2]);
});

test("cardLabelFromRecover extracts the human label, rejects identity-0 mismatch", () => {
  assert.equal(cardLabelFromRecover({ card: { short: "As" }, cardIdentity: 1 }), "As");
  assert.equal(cardLabelFromRecover({ card: { short: "Kh" }, cardIdentity: 52 }), "Kh");
  // identity 0 = recovered point matched no canonical card → do not surface a bogus card
  assert.equal(cardLabelFromRecover({ card: { short: "??" }, cardIdentity: 0 }), undefined);
  assert.equal(cardLabelFromRecover({ cardIdentity: 1 }), undefined); // no card field
  assert.equal(cardLabelFromRecover(undefined), undefined);
  assert.equal(cardLabelFromRecover({ error: "x" }), undefined);
});
