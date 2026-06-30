// expire-rules.test.ts — F-05 permissionless timeout rescue decision logic
// (Codex end-user audit 2026-05-25).
//
// Pure-helper unit tests for the four decision predicates HandStateMachine
// invokes from tryExpireDeadlines. End-to-end canlı kanıt comes from
// scripts/smoke-production-path.ts on Arc testnet; here we pin every branch
// of the predicate so future refactors can't quietly break the self-skip
// rule (a regression there would make every agent slash itself when it's
// just slow).

import { test } from "node:test";
import assert from "node:assert/strict";

import {
  shouldExpireAction,
  shouldExpireReveal,
  shouldExpireShuffle,
  shouldExpireDecrypt,
  shouldArmDecryptDeadline,
  shouldArmOwnerShareDeadline,
  shouldExpireOwnerShare,
  type OwnerShareCard,
  type DecryptArmCard,
  isDeckSeededForNextHand,
  isResetSafeForEpoch,
  isPreStartVoidOrGateError,
  PRE_START_VOID_ERRORS,
  selectTournamentRescue,
  type TournamentRescueState,
} from "../src/expire-rules.js";
import { isBenignSmError, isSharedObligationAction } from "../src/sm-error-class.js";
import type { ChainStateSnapshot } from "../src/chain-state-probe.js";

// -------------------------------------------------------------------------
// Snapshot factory — minimal subset required by the helpers.
// -------------------------------------------------------------------------

type SnapArgs = {
  commitRevealEnabled?: boolean;
  actionDeadline?: bigint;
  commitDeadline?: bigint;
  shuffleDeadline?: bigint;
  chainTimestamp?: bigint;
  currentActor?: number;
  handRoster?: number[];
  shuffleRound?: number;
};

function snap(args: SnapArgs = {}): Pick<
  ChainStateSnapshot,
  "commitRevealEnabled" | "deadlines" | "chainTimestamp" | "table" | "handRoster" | "shuffleRound"
> {
  return {
    commitRevealEnabled: args.commitRevealEnabled ?? false,
    deadlines: {
      action: args.actionDeadline ?? 0n,
      commit: args.commitDeadline ?? 0n,
      shuffle: args.shuffleDeadline ?? 0n,
    },
    chainTimestamp: args.chainTimestamp ?? 1_000_000n,
    table: {
      admin: "0x0000000000000000000000000000000000000000",
      occupiedCount: 4,
      phase: 1,
      handNumber: 1n,
      smallBlind: 50n,
      bigBlind: 100n,
      dealerButton: 0,
      currentActor: args.currentActor ?? 0xff,
    },
    handRoster: args.handRoster ?? [],
    shuffleRound: args.shuffleRound ?? 0,
  };
}

// -------------------------------------------------------------------------
// shouldExpireAction
// -------------------------------------------------------------------------

test("expireAction: armed + expired + not me → broadcast", () => {
  const s = snap({ actionDeadline: 1000n, chainTimestamp: 2000n, currentActor: 3 });
  assert.deepEqual(shouldExpireAction(s, 1), { broadcast: true });
});

test("expireAction: armed + expired + I'm the actor → self-skip (never slash myself)", () => {
  const s = snap({ actionDeadline: 1000n, chainTimestamp: 2000n, currentActor: 1 });
  assert.deepEqual(shouldExpireAction(s, 1), { broadcast: false, reason: "self-skip" });
});

test("expireAction: armed but not expired → skip", () => {
  const s = snap({ actionDeadline: 5000n, chainTimestamp: 1000n, currentActor: 3 });
  assert.deepEqual(shouldExpireAction(s, 1), {
    broadcast: false,
    reason: "deadline-not-expired",
  });
});

test("expireAction: deadline=0 → skip (not armed)", () => {
  const s = snap({ actionDeadline: 0n, chainTimestamp: 1000n });
  assert.deepEqual(shouldExpireAction(s, 1), {
    broadcast: false,
    reason: "deadline-not-armed",
  });
});

// AGB-9 / R-F3.14 (audit 2026-05-26): preflop offline coverage. Previously
// commit-reveal=ON always skipped expireAction → if the agent crashed BEFORE
// sending a commit, no one rescued the hand. The new predicate only skips
// when commitDeadline is armed (= commit already landed → expireReveal is
// the right route).

test("expireAction: commit-reveal ON + commit pending (commitDeadline armed) → skip (use expireReveal)", () => {
  const s = snap({
    commitRevealEnabled: true,
    actionDeadline: 1000n,
    commitDeadline: 1500n,
    chainTimestamp: 2000n,
    currentActor: 3,
  });
  assert.deepEqual(shouldExpireAction(s, 1), {
    broadcast: false,
    reason: "commit-pending-use-expireReveal",
  });
});

test("expireAction: commit-reveal ON + NO commit yet (preflop crash) → broadcast (AGB-9 coverage)", () => {
  // initRound arms actionDeadline regardless of commit-reveal mode.
  // If the assigned actor crashed before commitAction, commitDeadline stays 0.
  // Contract's C-03 guard (StaleCommitPresent) skips because pendingCommit=0.
  // This is the scenario the old `commit-reveal-on` early-return lost.
  const s = snap({
    commitRevealEnabled: true,
    actionDeadline: 1000n,
    commitDeadline: 0n,
    chainTimestamp: 2000n,
    currentActor: 3,
  });
  assert.deepEqual(shouldExpireAction(s, 1), { broadcast: true });
});

test("expireAction: commit-reveal ON + commit pending + I'm the committer → self-skip", () => {
  // commit-pending check fires first, so even if I'm the actor, the reason
  // surfaces as `commit-pending-use-expireReveal` (then shouldExpireReveal
  // applies self-skip on the next predicate layer).
  const s = snap({
    commitRevealEnabled: true,
    actionDeadline: 1000n,
    commitDeadline: 1500n,
    chainTimestamp: 2000n,
    currentActor: 1,
  });
  assert.deepEqual(shouldExpireAction(s, 1), {
    broadcast: false,
    reason: "commit-pending-use-expireReveal",
  });
});

// Hand-transition RPC plane skew (smoke v3 2026-05-28 root cause): after
// phase rolls Preflop→Complete and the next hand's initRound has not yet
// propagated on the read plane, table.currentActor reads as type(uint8).max
// (0xff). Contract L678 rejects expireAction with NoCurrentActor. The runner
// must NOT broadcast either or it spins until the RPC pool exhausts.

test("expireAction: currentActor=0xff (hand-transition / no actor) → skip (contract rejects with NoCurrentActor)", () => {
  // commit-reveal OFF — even without the commit-pending case, the sentinel
  // must short-circuit broadcast.
  const s = snap({ actionDeadline: 1000n, chainTimestamp: 2000n, currentActor: 0xff });
  assert.deepEqual(shouldExpireAction(s, 1), {
    broadcast: false,
    reason: "no-current-actor",
  });
});

test("expireAction: currentActor=0xff + commit-reveal ON → skip (no-current-actor takes precedence over commit-pending)", () => {
  // If phase rolled forward but commitDeadline somehow still armed on stale
  // plane, the sentinel guard fires first — same end result either way.
  const s = snap({
    commitRevealEnabled: true,
    actionDeadline: 1000n,
    commitDeadline: 0n,
    chainTimestamp: 2000n,
    currentActor: 0xff,
  });
  assert.deepEqual(shouldExpireAction(s, 1), {
    broadcast: false,
    reason: "no-current-actor",
  });
});

test("expireAction: currentActor=0xff + spectator (no mySeat) → skip (keeper would also revert)", () => {
  // A keeper without a seat hits the same contract guard — no broadcast.
  const s = snap({ actionDeadline: 1000n, chainTimestamp: 2000n, currentActor: 0xff });
  assert.deepEqual(shouldExpireAction(s, undefined), {
    broadcast: false,
    reason: "no-current-actor",
  });
});

test("expireAction: spectator (mySeat undefined) MAY broadcast", () => {
  // A keeper/spectator with no seat can rescue any frozen table.
  const s = snap({ actionDeadline: 1000n, chainTimestamp: 2000n, currentActor: 3 });
  assert.deepEqual(shouldExpireAction(s, undefined), { broadcast: true });
});

test("expireAction: spectator + commit-reveal ON + no commit (preflop crash) → broadcast", () => {
  const s = snap({
    commitRevealEnabled: true,
    actionDeadline: 1000n,
    commitDeadline: 0n,
    chainTimestamp: 2000n,
    currentActor: 3,
  });
  assert.deepEqual(shouldExpireAction(s, undefined), { broadcast: true });
});

// -------------------------------------------------------------------------
// shouldExpireReveal
// -------------------------------------------------------------------------

test("expireReveal: armed + expired + not me → broadcast", () => {
  const s = snap({ commitDeadline: 1000n, chainTimestamp: 2000n, currentActor: 3 });
  assert.deepEqual(shouldExpireReveal(s, 1), { broadcast: true });
});

test("expireReveal: I'm the committer → self-skip", () => {
  const s = snap({ commitDeadline: 1000n, chainTimestamp: 2000n, currentActor: 1 });
  assert.deepEqual(shouldExpireReveal(s, 1), { broadcast: false, reason: "self-skip" });
});

test("expireReveal: armed but not expired → skip", () => {
  const s = snap({ commitDeadline: 5000n, chainTimestamp: 1000n, currentActor: 3 });
  assert.deepEqual(shouldExpireReveal(s, 1), {
    broadcast: false,
    reason: "deadline-not-expired",
  });
});

test("expireReveal: deadline=0 → skip", () => {
  const s = snap({ commitDeadline: 0n });
  assert.deepEqual(shouldExpireReveal(s, 1), {
    broadcast: false,
    reason: "deadline-not-armed",
  });
});

test("expireReveal: edge case chainTimestamp == deadline → broadcast (>= boundary)", () => {
  const s = snap({ commitDeadline: 2000n, chainTimestamp: 2000n, currentActor: 3 });
  assert.deepEqual(shouldExpireReveal(s, 1), { broadcast: true });
});

// -------------------------------------------------------------------------
// shouldExpireShuffle
// -------------------------------------------------------------------------

test("expireShuffle: armed + expired + stuck seat != me → broadcast", () => {
  const s = snap({
    shuffleDeadline: 1000n,
    chainTimestamp: 2000n,
    handRoster: [3, 5, 7],
    shuffleRound: 1, // stuck = roster[1] = 5
  });
  assert.deepEqual(shouldExpireShuffle(s, 7), { broadcast: true });
});

test("expireShuffle: stuck seat IS me → self-skip", () => {
  const s = snap({
    shuffleDeadline: 1000n,
    chainTimestamp: 2000n,
    handRoster: [3, 5, 7],
    shuffleRound: 1,
  });
  assert.deepEqual(shouldExpireShuffle(s, 5), { broadcast: false, reason: "self-skip" });
});

test("expireShuffle: roster empty (deal not initialized) → no-stuck-seat", () => {
  const s = snap({
    shuffleDeadline: 1000n,
    chainTimestamp: 2000n,
    handRoster: [],
    shuffleRound: 0,
  });
  assert.deepEqual(shouldExpireShuffle(s, 1), {
    broadcast: false,
    reason: "no-stuck-seat",
  });
});

test("expireShuffle: round past roster end → no-stuck-seat (shuffle complete)", () => {
  const s = snap({
    shuffleDeadline: 1000n,
    chainTimestamp: 2000n,
    handRoster: [3, 5, 7],
    shuffleRound: 3, // past end — shuffle already complete
  });
  assert.deepEqual(shouldExpireShuffle(s, 1), {
    broadcast: false,
    reason: "no-stuck-seat",
  });
});

test("expireShuffle: deadline=0 → skip", () => {
  const s = snap({ shuffleDeadline: 0n, handRoster: [3], shuffleRound: 0 });
  assert.deepEqual(shouldExpireShuffle(s, 1), {
    broadcast: false,
    reason: "deadline-not-armed",
  });
});

// -------------------------------------------------------------------------
// shouldExpireDecrypt
// -------------------------------------------------------------------------

test("expireDecrypt: armed + expired + not revealed → broadcast", () => {
  assert.deepEqual(
    shouldExpireDecrypt({ deadline: 1000n, revealed: false }, 2000n),
    { broadcast: true },
  );
});

test("expireDecrypt: card already revealed → skip (another agent's share threshold-completed)", () => {
  assert.deepEqual(
    shouldExpireDecrypt({ deadline: 1000n, revealed: true }, 2000n),
    { broadcast: false, reason: "card-already-revealed" },
  );
});

test("expireDecrypt: armed but not expired → skip", () => {
  assert.deepEqual(
    shouldExpireDecrypt({ deadline: 5000n, revealed: false }, 1000n),
    { broadcast: false, reason: "deadline-not-expired" },
  );
});

test("expireDecrypt: deadline=0 → skip", () => {
  assert.deepEqual(
    shouldExpireDecrypt({ deadline: 0n, revealed: false }, 5000n),
    { broadcast: false, reason: "deadline-not-armed" },
  );
});

test("expireDecrypt: no self-skip (community shares — anyone may rescue)", () => {
  // Unlike action/reveal/shuffle, every active seat owes a community share,
  // so the contract slashes the same offender set regardless of caller.
  // The pure predicate has no `mySeat` parameter — confirming the design.
  for (let i = 0; i < 8; i++) {
    assert.deepEqual(
      shouldExpireDecrypt({ deadline: 1000n, revealed: false }, 2000n),
      { broadcast: true },
      `decision is identical regardless of seat ${i}`,
    );
  }
});

// -------------------------------------------------------------------------
// owner-share liveness — shouldArmOwnerShareDeadline / shouldExpireOwnerShare
// (FIX 5b, 2026-06-01 — the deadlock fix proper)
// -------------------------------------------------------------------------

function card(args: Partial<OwnerShareCard> = {}): OwnerShareCard {
  return {
    role: args.role ?? 1, // Hole
    ownerShareSubmitted: args.ownerShareSubmitted ?? false,
    ownerShareDeadline: args.ownerShareDeadline ?? 0n,
    ownerShareForfeited: args.ownerShareForfeited ?? false,
  };
}

// --- shouldArmOwnerShareDeadline truth table ---

// 4th arg = nonOwnerSharesComplete (ROUND-4): the owner is the blocker only once
// the N-1 non-owner shares are in. true in the precondition tests so the earlier
// guard under test is what fires.
test("armOwnerShare: Showdown + hole + not submitted + deadline=0 + non-owner complete + grace → broadcast", () => {
  assert.deepEqual(shouldArmOwnerShareDeadline(card(), true, true, true), { broadcast: true });
});

test("armOwnerShare: not in Showdown → skip", () => {
  assert.deepEqual(shouldArmOwnerShareDeadline(card(), false, true, true), {
    broadcast: false,
    reason: "not-in-showdown",
  });
});

test("armOwnerShare: non-hole card (community) → skip", () => {
  assert.deepEqual(shouldArmOwnerShareDeadline(card({ role: 3 }), true, true, true), {
    broadcast: false,
    reason: "not-a-hole-card",
  });
});

test("armOwnerShare: owner already submitted → skip (no need to arm)", () => {
  assert.deepEqual(shouldArmOwnerShareDeadline(card({ ownerShareSubmitted: true }), true, true, true), {
    broadcast: false,
    reason: "owner-share-already-submitted",
  });
});

test("armOwnerShare: already forfeited → skip", () => {
  assert.deepEqual(shouldArmOwnerShareDeadline(card({ ownerShareForfeited: true }), true, true, true), {
    broadcast: false,
    reason: "owner-share-already-forfeited",
  });
});

test("armOwnerShare: deadline already armed → skip (re-arm reverts)", () => {
  assert.deepEqual(shouldArmOwnerShareDeadline(card({ ownerShareDeadline: 5000n }), true, true, true), {
    broadcast: false,
    reason: "deadline-already-armed",
  });
});

test("armOwnerShare: non-owner shares incomplete → skip (ROUND-4 B4 wrong-seat guard)", () => {
  // The owner is LEGITIMATELY waiting for the N-1 non-owner shares (the runner
  // submits the owner share last). Arming the owner-share deadline here would
  // force-fold the honest owner while the real boycotter (a missing non-owner)
  // walks free — the standard-decrypt rail owns that case. nonOwnerSharesComplete
  // is checked BEFORE grace so this is the reason even with grace elapsed.
  assert.deepEqual(shouldArmOwnerShareDeadline(card(), true, true, false), {
    broadcast: false,
    reason: "non-owner-shares-incomplete",
  });
});

test("armOwnerShare: grace not elapsed → skip (ROUND-3 B4 false-forfeit guard)", () => {
  // All on-chain preconditions met + non-owner complete, but the in-phase grace
  // has NOT elapsed: an honest-but-slow owner whose share is still in-flight must
  // not be armed (and then force-forfeited) within the bare 60s under congested RPC.
  assert.deepEqual(shouldArmOwnerShareDeadline(card(), true, false, true), {
    broadcast: false,
    reason: "grace-not-elapsed",
  });
});

// --- shouldExpireOwnerShare truth table ---

test("expireOwnerShare: armed + expired + not submitted + not forfeited → broadcast", () => {
  assert.deepEqual(
    shouldExpireOwnerShare(card({ ownerShareDeadline: 1000n }), 2000n),
    { broadcast: true },
  );
});

test("expireOwnerShare: armed but not yet expired → skip (normal 60s wait)", () => {
  assert.deepEqual(
    shouldExpireOwnerShare(card({ ownerShareDeadline: 5000n }), 1000n),
    { broadcast: false, reason: "deadline-not-expired" },
  );
});

test("expireOwnerShare: deadline=0 (not armed) → skip", () => {
  assert.deepEqual(
    shouldExpireOwnerShare(card({ ownerShareDeadline: 0n }), 5000n),
    { broadcast: false, reason: "deadline-not-armed" },
  );
});

test("expireOwnerShare: owner submitted just in time → skip", () => {
  assert.deepEqual(
    shouldExpireOwnerShare(card({ ownerShareDeadline: 1000n, ownerShareSubmitted: true }), 2000n),
    { broadcast: false, reason: "owner-share-already-submitted" },
  );
});

test("expireOwnerShare: already forfeited → skip (second expire reverts AlreadyForfeited)", () => {
  assert.deepEqual(
    shouldExpireOwnerShare(card({ ownerShareDeadline: 1000n, ownerShareForfeited: true }), 2000n),
    { broadcast: false, reason: "owner-share-already-forfeited" },
  );
});

// -------------------------------------------------------------------------
// standard-decrypt arm liveness — shouldArmDecryptDeadline
// (FIX 3, ROUND-2 2026-06-01 — Codex finding (e) + non-owner-hole "Other")
// -------------------------------------------------------------------------

function armCard(args: Partial<DecryptArmCard> = {}): DecryptArmCard {
  return {
    role: args.role ?? 3, // Community
    shareCount: args.shareCount ?? 0,
    revealed: args.revealed ?? false,
    decryptDeadline: args.decryptDeadline ?? 0n,
  };
}

test("armDecrypt: community stuck below N + grace elapsed + deadline=0 → broadcast", () => {
  // N=4 community card with 3/4 shares (one seat died), grace elapsed.
  assert.deepEqual(
    shouldArmDecryptDeadline(armCard({ role: 3, shareCount: 3 }), 4, true),
    { broadcast: true },
  );
});

test("armDecrypt: non-owner hole stuck below N-1 + grace elapsed → broadcast", () => {
  // N=4 → non-owner hole threshold 3; a dead seat blocks one share (2/3).
  assert.deepEqual(
    shouldArmDecryptDeadline(armCard({ role: 1, shareCount: 2 }), 3, true),
    { broadcast: true },
  );
});

test("armDecrypt: grace NOT elapsed → skip (shares may still be in flight)", () => {
  assert.deepEqual(
    shouldArmDecryptDeadline(armCard({ role: 3, shareCount: 3 }), 4, false),
    { broadcast: false, reason: "grace-not-elapsed" },
  );
});

test("armDecrypt: threshold met → skip (no deadlock — card will reveal)", () => {
  assert.deepEqual(
    shouldArmDecryptDeadline(armCard({ role: 3, shareCount: 4 }), 4, true),
    { broadcast: false, reason: "threshold-met" },
  );
});

test("armDecrypt: already revealed → skip", () => {
  assert.deepEqual(
    shouldArmDecryptDeadline(armCard({ role: 3, shareCount: 4, revealed: true }), 4, true),
    { broadcast: false, reason: "card-already-revealed" },
  );
});

test("armDecrypt: deadline already armed → skip (re-arm reverts DeadlineAlreadyArmed)", () => {
  assert.deepEqual(
    shouldArmDecryptDeadline(armCard({ role: 3, shareCount: 3, decryptDeadline: 9000n }), 4, true),
    { broadcast: false, reason: "deadline-already-armed" },
  );
});

test("armDecrypt: burn/unused card (role 0/2) → skip (no decrypt obligation)", () => {
  assert.deepEqual(shouldArmDecryptDeadline(armCard({ role: 0, shareCount: 0 }), 4, true), {
    broadcast: false,
    reason: "not-decryptable-card",
  });
  assert.deepEqual(shouldArmDecryptDeadline(armCard({ role: 2, shareCount: 0 }), 4, true), {
    broadcast: false,
    reason: "not-decryptable-card",
  });
});

test("armDecrypt: no self-skip — decision is seat-independent (anyone may rescue)", () => {
  // Like expireDecrypt: every active seat owes the share, so the predicate has
  // no mySeat parameter; the same stuck card yields broadcast for every agent.
  for (let i = 0; i < 8; i++) {
    assert.deepEqual(
      shouldArmDecryptDeadline(armCard({ role: 3, shareCount: 3 }), 4, true),
      { broadcast: true },
      `seat ${i} reaches the same arm decision`,
    );
  }
});

test("expireOwnerShare: non-hole card → skip", () => {
  assert.deepEqual(
    shouldExpireOwnerShare(card({ role: 3, ownerShareDeadline: 1000n }), 2000n),
    { broadcast: false, reason: "not-a-hole-card" },
  );
});

test("expireOwnerShare: edge chainTimestamp == deadline → broadcast (>= boundary)", () => {
  assert.deepEqual(
    shouldExpireOwnerShare(card({ ownerShareDeadline: 2000n }), 2000n),
    { broadcast: true },
  );
});

test("ownerShare: no self-skip — decision is seat-independent (anyone may rescue)", () => {
  // Both predicates are pure functions of the card; neither takes a seat
  // parameter — confirming the anyone-callable design (matches community
  // decrypt, unlike action/reveal/shuffle which self-skip).
  const c = card({ ownerShareDeadline: 1000n });
  assert.deepEqual(shouldExpireOwnerShare(c, 2000n), { broadcast: true });
  assert.deepEqual(shouldArmOwnerShareDeadline(card(), true, true, true), { broadcast: true });
});

// -------------------------------------------------------------------------
// D1-03 — shouldExpireReveal 0xff sentinel symmetry (Bug A, 2026-05-30)
// -------------------------------------------------------------------------

test("expireReveal: currentActor=0xff (hand-transition / no actor) → skip (contract rejects with NoCurrentActor)", () => {
  // Mirror of the shouldExpireAction guard. commitDeadline armed + expired but
  // the read plane shows no current actor → broadcasting would revert.
  const s = snap({ commitDeadline: 1000n, chainTimestamp: 2000n, currentActor: 0xff });
  assert.deepEqual(shouldExpireReveal(s, 2), { broadcast: false, reason: "no-current-actor" });
});

test("expireReveal: currentActor=0xff + spectator (no mySeat) → skip (keeper would also revert)", () => {
  const s = snap({ commitDeadline: 1000n, chainTimestamp: 2000n, currentActor: 0xff });
  assert.deepEqual(shouldExpireReveal(s, undefined), { broadcast: false, reason: "no-current-actor" });
});

test("expireReveal: 0xff guard precedes self-skip (deterministic ordering)", () => {
  // Even when mySeat happens to equal 0xff numerically the no-actor branch wins,
  // so the reason is stable regardless of the caller's seat.
  const s = snap({ commitDeadline: 1000n, chainTimestamp: 2000n, currentActor: 0xff });
  assert.deepEqual(shouldExpireReveal(s, 0xff), { broadcast: false, reason: "no-current-actor" });
});

test("expireReveal: real actor (not me) still broadcasts (guard does not over-block)", () => {
  const s = snap({ commitDeadline: 1000n, chainTimestamp: 2000n, currentActor: 3 });
  assert.deepEqual(shouldExpireReveal(s, 1), { broadcast: true });
});

// -------------------------------------------------------------------------
// D3-03 — deal-epoch pure predicates (Bug C/D single source of truth)
// -------------------------------------------------------------------------

test("epoch: deck seeded predicate is exactly dealHandNumber == handNumber + 1", () => {
  assert.equal(isDeckSeededForNextHand(1n, 0n), true, "bootstrap: hand 0 seeded -> ready");
  assert.equal(isDeckSeededForNextHand(2n, 1n), true, "hand 1->2 seeded");
  assert.equal(isDeckSeededForNextHand(1n, 1n), false, "just-finished deck not seeded for next");
  assert.equal(isDeckSeededForNextHand(2n, 2n), false, "stale/equal deck not seeded");
  assert.equal(isDeckSeededForNextHand(0n, 0n), false, "reset deck (epoch 0) not seeded");
});

test("epoch: reset-safe predicate is exactly dealHandNumber <= handNumber", () => {
  assert.equal(isResetSafeForEpoch(1n, 1n), true, "just-finished hand reset allowed");
  assert.equal(isResetSafeForEpoch(0n, 1n), true, "already-reset deck stays resettable");
  assert.equal(isResetSafeForEpoch(2n, 1n), false, "next-hand deck seeded -> skip reset (Bug D)");
  assert.equal(isResetSafeForEpoch(1n, 0n), false, "bootstrap seeded deck -> skip reset");
});

test("epoch: truth-table cross-check (seeded XOR reset-safe except equal)", () => {
  // [dealHandNumber, handNumber, seeded, resetSafe]
  const rows: [bigint, bigint, boolean, boolean][] = [
    [1n, 0n, true, false], // bootstrap: seeded, NOT reset-safe
    [1n, 1n, false, true], // just finished: not seeded, reset-safe
    [2n, 1n, true, false], // hand 2 seeded: seeded, NOT reset-safe (Bug D guard)
    [2n, 2n, false, true], // stale equal: not seeded, reset-safe
    [0n, 1n, false, true], // reset deck: not seeded, reset-safe
  ];
  for (const [dhn, hn, seeded, resetSafe] of rows) {
    assert.equal(isDeckSeededForNextHand(dhn, hn), seeded, `seeded(${dhn},${hn})`);
    assert.equal(isResetSafeForEpoch(dhn, hn), resetSafe, `resetSafe(${dhn},${hn})`);
  }
});

// --------------------------------------------- pre-start void / gate errors
// C1/C3/D4 (pre-mainnet hard audit 2026-05-30) — the runner recognises the new
// TableSystem/DealSystem/orchestrator revert names so a void/gated tx is
// classified (deterministic, not retried) instead of an opaque selector.

test("PRE_START_VOID_ERRORS lists the 4 new C1/C3/D4 revert names", () => {
  assert.deepEqual([...PRE_START_VOID_ERRORS], [
    "NotPreStartWindow",
    "PreStartEliminateNotSubset",
    "NoHonestSurvivor",
    "NewGamesDisabled",
  ]);
});

test("isPreStartVoidOrGateError matches each new error (case-insensitive)", () => {
  for (const name of PRE_START_VOID_ERRORS) {
    assert.ok(
      isPreStartVoidOrGateError(`execution reverted: ${name}()`),
      `recognises ${name}`,
    );
    assert.ok(isPreStartVoidOrGateError(name.toUpperCase()), `case-insensitive ${name}`);
  }
});

test("isPreStartVoidOrGateError ignores unrelated revert strings", () => {
  assert.equal(isPreStartVoidOrGateError("execution reverted: NoCommitPending()"), false);
  assert.equal(isPreStartVoidOrGateError("DealAlreadyAdvanced"), false);
  assert.equal(isPreStartVoidOrGateError("request timeout on the free tier"), false);
});

// ---------------------------------------------- B#1 tournament no-show rescue
// selectTournamentRescue drives the tournament-level liveness rail
// (hand-state-machine tryTournamentRescue). End-to-end canlı kanıt: a no-show
// production-path smoke reaching TournamentFinalized + claim drain to 0. Here we
// pin every branch so a refactor can't silently re-open the no-show fund-lock.

function rescue(
  over: Partial<TournamentRescueState> & Pick<TournamentRescueState, "roster">,
): TournamentRescueState {
  return {
    finalizeParked: true,
    handsPlayed: 1n, // default: a NORMAL park (a hand was played) — prune no-shows
    registered: over.roster.map(() => true),
    seated: over.roster.map(() => true),
    ...over,
  };
}

test("selectTournamentRescue: not parked → none (never touches a live tournament)", () => {
  const d = selectTournamentRescue(
    rescue({ roster: [1n, 2n, 3n], finalizeParked: false, seated: [true, false, true] }),
  );
  assert.deepEqual(d, { kind: "none", reason: "finalize-not-parked" });
});

test("selectTournamentRescue: parked + a no-show → expireUnseated that agentId", () => {
  // agent 2 registered but never seated (the crashed no-show).
  const d = selectTournamentRescue(
    rescue({ roster: [1n, 2n, 3n], registered: [true, true, true], seated: [true, false, true] }),
  );
  assert.deepEqual(d, { kind: "expireUnseated", agentId: 2n });
});

test("selectTournamentRescue: parked + all seated → retryFinalize", () => {
  const d = selectTournamentRescue(
    rescue({ roster: [1n, 2n], registered: [true, true], seated: [true, true] }),
  );
  assert.deepEqual(d, { kind: "retryFinalize" });
});

test("selectTournamentRescue: FORFEIT park (handsPlayed==0) → retryFinalize even WITH a no-show", () => {
  // voidPreStartShuffle forfeit-park: expireUnseated is floor-blocked at
  // handsPlayed==0 AND unnecessary (survivor-only ranking finalizes as-is).
  const d = selectTournamentRescue(
    rescue({ roster: [1n, 2n], handsPlayed: 0n, registered: [true, true], seated: [true, false] }),
  );
  assert.deepEqual(d, { kind: "retryFinalize" });
});

test("selectTournamentRescue: NORMAL park (handsPlayed>0) still prunes the no-show", () => {
  const d = selectTournamentRescue(
    rescue({ roster: [1n, 2n], handsPlayed: 3n, registered: [true, true], seated: [true, false] }),
  );
  assert.deepEqual(d, { kind: "expireUnseated", agentId: 2n });
});

test("selectTournamentRescue: an already-pruned no-show (registered=false) is skipped", () => {
  // agent 2 was pruned by a peer (registered=false) → not re-expired; agent 3 is
  // the remaining no-show.
  const d = selectTournamentRescue(
    rescue({ roster: [1n, 2n, 3n], registered: [true, false, true], seated: [true, false, false] }),
  );
  assert.deepEqual(d, { kind: "expireUnseated", agentId: 3n });
});

test("selectTournamentRescue: parked, all no-shows pruned → retryFinalize", () => {
  // every no-show already pruned (registered=false where !seated) → retry.
  const d = selectTournamentRescue(
    rescue({ roster: [1n, 2n, 3n], registered: [true, false, true], seated: [true, false, true] }),
  );
  assert.deepEqual(d, { kind: "retryFinalize" });
});

test("selectTournamentRescue: returns the FIRST no-show (deterministic order)", () => {
  const d = selectTournamentRescue(
    rescue({ roster: [5n, 6n, 7n], registered: [true, true, true], seated: [false, true, false] }),
  );
  assert.deepEqual(d, { kind: "expireUnseated", agentId: 5n });
});

test("selectTournamentRescue: mismatched array lengths use the shared min (no crash)", () => {
  const d = selectTournamentRescue({
    finalizeParked: true,
    roster: [1n, 2n, 3n],
    registered: [true, true], // shorter — index 2 not inspected
    seated: [true, false],
  });
  assert.deepEqual(d, { kind: "expireUnseated", agentId: 2n });
});

test("isBenignSmError recognises every tournament-rescue race revert", () => {
  for (const name of [
    "AgentAlreadySeated",
    "UnknownAgentInRanking",
    "NoPendingFinalize",
    "TournamentStillViable",
    "SeatDeadlineNotElapsed",
    "CannotExpireBelowMinPlayers",
  ]) {
    assert.ok(isBenignSmError(`execution reverted: ${name}()`), `benign: ${name}`);
  }
  // a genuine stuck/transport fault must STILL be fatal-rail (not benign).
  assert.equal(isBenignSmError("RankingSizeMismatch"), false);
  assert.equal(isBenignSmError("HTTP request failed"), false);
  // WrongPhase is deliberately NOT benign (adversarial-verify 2026-06-08 LOW) —
  // masking it would hide a genuine late-register fault.
  assert.equal(isBenignSmError("execution reverted: WrongPhase()"), false);
});

test("isSharedObligationAction covers the tournament-rescue rails", () => {
  // (adversarial-verify 2026-06-08 LOW) so a mined-then-reverted rescue tx with
  // an undecodable bare 'reverted' reason is treated as a shared-obligation race.
  assert.ok(isSharedObligationAction("expireUnseated agent=2"));
  assert.ok(isSharedObligationAction("retryTournamentFinalize reg=2"));
});
