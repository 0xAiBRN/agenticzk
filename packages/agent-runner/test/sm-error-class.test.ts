// sm-error-class.test.ts — #45 (derin audit 2026-06-04). Pin the benign /
// genuine boundary so a future edit can't silently widen it (which would let a
// real stuck agent loop forever) or narrow it (re-opening the agent2 death).

import { test } from "node:test";
import assert from "node:assert/strict";
import { isBenignSmError, isSharedObligationAction } from "../src/sm-error-class.js";

test("benign: every 'Already*' idempotency race", () => {
  for (const m of [
    "execution reverted: AlreadyRevealed()",
    "custom error OwnerShareAlreadySubmitted()",
    "DealAlreadyAdvanced()",
    "RoundAlreadyComplete()",
    "ShuffleAlreadyComplete()",
    "HandAlreadyInProgress()",
    "DeadlineAlreadyArmed()",
    "AlreadyForfeited()",
    "SessionPkAlreadyPublished()",
    'MCP {"code":"E_ALREADY_REVEALED"}',
  ]) {
    assert.equal(isBenignSmError(m), true, m);
  }
});

test("benign: not-ready-yet timing races (the agent2 killers)", () => {
  for (const m of [
    "execution reverted: ShareThresholdNotMet(3, 1, 3)", // 11× in agent2's death
    'MCP {"code":"E_NOT_ENOUGH_SHARES"}',
    "PhaseTooEarly()",
    'MCP {"code":"E_PHASE_INVALID"}',
    "NotEnoughPlayersToStart()",
    'MCP {"code":"E_NON_DECRYPTABLE"}', // recover_card on a non-decryptable card
  ]) {
    assert.equal(isBenignSmError(m), true, m);
  }
});

test("benign: commit-reveal redirect (not a rejection)", () => {
  assert.equal(isBenignSmError("execution reverted: CommitRevealRequired()"), true);
  assert.equal(isBenignSmError('MCP {"code":"E_COMMIT_REVEAL_REQUIRED"}'), true);
});

test("GENUINE (NOT benign): real stuck / transport / unknown reverts keep feeding the rail", () => {
  for (const m of [
    "BetSystemNotConfigured()", // the v3 brick — a real wiring fault, must stay fatal
    "execution reverted: RaiseTooSmall()", // a game-rule reject, not a benign race
    "HttpRequestError: 503 Service Unavailable",
    "fetch failed",
    "execution reverted: SomeUnknownError()",
    "nonce too low",
  ]) {
    assert.equal(isBenignSmError(m), false, m);
  }
});

test("non-string / empty → not benign (conservative)", () => {
  assert.equal(isBenignSmError(undefined), false);
  assert.equal(isBenignSmError(""), false);
});

// -------------------------------------------------------------------------
// isSharedObligationAction — #45 live-smoke 2026-06-05. A MINED-then-reverted
// shared-obligation tx surfaces as a bare undecodable "tx … reverted", so the
// name-based classifier can't see it. The action LABEL is the signal. These are
// the EXACT labels that killed agent2 (62) + agent4 (53) in proof-1 while the
// tournament still finalized.
// -------------------------------------------------------------------------

test("shared-obligation: the live proof-1 killer labels are benign-by-action", () => {
  for (const label of [
    "showdownReveal nonOwner card=2", // 27× in proof-1
    "showdownReveal owner card=0",
    "decryptShare card=5", // 30× in proof-1
    "decryptBatch", // 14×
    "advancePhase", // 27×
    "startHand", // 10×
    "startHandAndInitRound",
    "resetForNextHand", // 9×
    "initDeal", // 6×
    "shuffle round=1",
    "invokeShowdown", // 1×
    "armOwnerShare card=3",
    "expireDecrypt card=1",
  ]) {
    assert.equal(isSharedObligationAction(label), true, label);
  }
});

test("shared-obligation: PER-AGENT actions are NOT shared (a genuine revert must surface)", () => {
  // register / join / publishSessionPk are each agent's OWN obligation — not a
  // redundant race — so a revert there is genuine and must keep feeding the rail.
  for (const label of [
    "register",
    "joinTable",
    "publishSessionPk",
    "registerWithAuthorization",
    "depositFor",
    undefined,
    "",
  ]) {
    assert.equal(isSharedObligationAction(label as string | undefined), false, String(label));
  }
});

test("#45 live: a bare 'tx reverted' on a shared action is benign ONLY via the label", () => {
  // The production shape: undecodable mined-revert. The NAME classifier misses
  // it (correct — no name), but the LABEL classifier catches it. emit() ORs the
  // two, so the agent survives. This is the exact gap proof-1 exposed.
  const bareRevert = "showdownReveal nonOwner card=2 → tx 0xabc… reverted";
  assert.equal(isBenignSmError(bareRevert), false, "name classifier can't see a reasonless revert");
  assert.equal(isSharedObligationAction("showdownReveal nonOwner card=2"), true, "label classifier catches it");
});

// -------------------------------------------------------------------------
// DB-1 (confidence-verify 2026-06-12) — the card-blindness hole-decrypt path is
// a SHARED obligation (every non-owner agent submits the same hole shares; only
// one wins per share). It was added AFTER the regex, so a hole-share race revert
// was misclassified as genuine → fatal rail → agent could die preflop before the
// 14 shares converged → TournamentFinalized never comes (HC#10). These two
// classifications close that wedge; pin them so the fix can't be silently undone.
// -------------------------------------------------------------------------

test("DB-1: card-blindness hole-decrypt labels are benign-by-action (like community decrypt)", () => {
  for (const label of [
    "decryptHoleForPlay batch=10,11,12,13,14",
    "decryptHoleForPlay card=10",
  ]) {
    assert.equal(isSharedObligationAction(label), true, label);
  }
});

test("DB-1: DuplicateContributor (my already-landed share, re-sent under RPC lag) is benign", () => {
  for (const m of [
    "execution reverted: DuplicateContributor()",
    "custom error DuplicateContributor()",
  ]) {
    assert.equal(isBenignSmError(m), true, m);
  }
});

test("Bug C: HandRosterSealed (late join while deck sealed) is benign — name + raw selector", () => {
  // A late-booting agent that tries to seat after a peer already sealed the deck
  // (DealSystem.initDeal → startHand window) must NOT feed the fatal rail. Both the
  // decoded name and the raw selector (Arc surfaces undecoded custom errors as the
  // 4-byte selector) classify benign. Codex HC#10 item-8 (MEDIUM).
  for (const m of [
    "execution reverted: HandRosterSealed()",
    "tx 0xabc reverted [mined-revert] custom error HandRosterSealed()",
    "execution reverted, data: 0xb89bd5bf",
  ]) {
    assert.equal(isBenignSmError(m), true, m);
  }
  // Negative control — a different sealed-looking name must still feed the rail.
  assert.equal(isBenignSmError("execution reverted: TableFullSealedXYZ()"), false);
});

test("DB-1: a bare reasonless revert on the hole path survives ONLY via the label", () => {
  // Mirrors the #45 community-path shape: a mined-then-reverted hole-share tx is
  // undecodable, so the NAME classifier can't see it but the LABEL classifier does.
  assert.equal(
    isBenignSmError("decryptHoleForPlay batch=10,11 → tx 0xabc… reverted"),
    false,
    "name classifier can't see a reasonless revert",
  );
  assert.equal(
    isSharedObligationAction("decryptHoleForPlay batch=10,11"),
    true,
    "label classifier catches the hole-decrypt race",
  );
});
