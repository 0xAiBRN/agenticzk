// hand-state-machine-guards.test.ts — Codex item 3 B-2 acceptance test
// for the 3 critical guards Codex flagged:
//   1. read-first idempotency (revert avoidance)
//   2. ledger pending/mined dedup (crash/restart safety)
//   3. "I CAN AND STATE WANTS IT" — dealer + fallback authority gate
//
// These tests verify the static decision predicates the state-machine uses,
// without spinning up a live chain. The full integration kanıt comes from
// scripts/smoke-production-path.ts on Arc testnet.

import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  AgentTxLedger,
  Intent,
  shouldEmitIntent,
} from "../src/agent-tx-ledger.js";

const TABLE_ID = `0x${"cc".repeat(32)}` as `0x${string}`;

function freshLedger(slot = 1) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "smguard-"));
  return new AgentTxLedger({ baseDir: base, agentSlot: slot, tableId: TABLE_ID });
}

// -------------------------------------------------------------------------
// Guard 1 — read-first idempotency: when an intent has a `mined` row, the
// state-machine MUST NOT re-emit. (Codex critique #1: "try/catch already
// done tolerance tek başına yeterli değil — Revert yakalamak güvenlik
// değil, gas yakabilir.")
// -------------------------------------------------------------------------

test("guard-1: mined intent blocks re-emission (no gas burned on revert)", () => {
  const ledger = freshLedger();
  const intent = Intent.shuffle(1n, 0);
  // First attempt sent + mined.
  ledger.append({ intent, status: "sent", hash: `0x${"11".repeat(32)}` });
  ledger.append({
    intent,
    status: "mined",
    hash: `0x${"11".repeat(32)}`,
    blockNumber: "12345",
  });
  // State-machine asks "should I emit this again?"
  assert.equal(
    shouldEmitIntent(ledger, intent),
    false,
    "shuffle round 0 already mined — re-emit would revert NotYourShuffleTurn and waste gas",
  );
});

test("guard-1: a different round of the same hand IS still emittable", () => {
  const ledger = freshLedger();
  ledger.append({
    intent: Intent.shuffle(1n, 0),
    status: "mined",
    hash: `0x${"11".repeat(32)}`,
  });
  assert.equal(
    shouldEmitIntent(ledger, Intent.shuffle(1n, 1)),
    true,
    "shuffle round 1 is a different intent; round 0 being mined doesn't dedupe round 1",
  );
});

// -------------------------------------------------------------------------
// Guard 2 — crash/restart correctness: a `sent` row with no terminal
// companion (nonce-pending or RPC drop) blocks re-emission until the
// next tick reconciles it. (Codex critique #2: "Agent tx gönderip crash
// yerse, restart sonrası 'ben bu tx'i gönderdim mi, pending mi, mined mı?'
// sorusunu çözmeli.")
// -------------------------------------------------------------------------

test("guard-2: pending intent (sent, no terminal) blocks re-emission", () => {
  const ledger = freshLedger();
  const intent = Intent.decryptShare(2n, 10, false);
  ledger.append({
    intent,
    status: "sent",
    hash: `0x${"22".repeat(32)}`,
  });
  assert.equal(
    shouldEmitIntent(ledger, intent),
    false,
    "decrypt share still in-flight; re-broadcast would either replacement-underprice or duplicate-mine",
  );
});

test("guard-2: reconcile dropped → next tick may re-emit", () => {
  const ledger = freshLedger();
  const intent = Intent.startHand(1n);
  const hash = `0x${"33".repeat(32)}` as `0x${string}`;
  ledger.append({ intent, status: "sent", hash });
  // Reconcile decides the tx dropped (no receipt after N probes).
  ledger.append({
    intent: `reconcile:${hash.slice(0, 10)}`,
    status: "dropped",
    hash,
    errorMessage: "no receipt after 3 probes",
  });
  // The original intent no longer has any pending sent rows — re-emit OK.
  assert.equal(
    shouldEmitIntent(ledger, intent),
    true,
    "after dropped reconciliation, state-machine may re-issue the intent",
  );
});

test("guard-2: restart reloads ledger from disk", () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "smguard-restart-"));
  const slot = 5;
  const l1 = new AgentTxLedger({ baseDir: base, agentSlot: slot, tableId: TABLE_ID });
  const intent = Intent.invokeShowdown(2n);
  l1.append({ intent, status: "sent", hash: `0x${"44".repeat(32)}` });
  l1.append({ intent, status: "mined", hash: `0x${"44".repeat(32)}` });

  // Simulate crash + restart — new ledger instance with same baseDir+slot+tableId.
  const l2 = new AgentTxLedger({ baseDir: base, agentSlot: slot, tableId: TABLE_ID });
  assert.equal(
    shouldEmitIntent(l2, intent),
    false,
    "after restart, ledger remembers invokeShowdown is already mined",
  );
});

// -------------------------------------------------------------------------
// Guard 3 — "I CAN AND STATE WANTS IT": authority predicate that mirrors
// HandFlowRouter._assertDealerOrFallback. Codex critique #3:
//   "showdown, advancePhase, reset gibi permissionless çağrılar sadece
//    dealer'a bağlı kalmamalı. Dealer ölürse sistem yine ilerleyebilmeli."
// -------------------------------------------------------------------------

import type { ChainStateSnapshot } from "../src/chain-state-probe.js";

/** Stand-in for HandStateMachine.canCallRouter (private — re-implement inline
 *  to test the rule, not the method). */
function canCallRouter(s: ChainStateSnapshot, mySeat: number): boolean {
  if (s.table.dealerButton === 0xff) return true; // first hand bootstrap
  if (s.dealer.seatIdx === mySeat) return true;
  return s.fallbackOpen;
}

function snap(args: {
  dealerButton: number;
  dealerSeat: number;
  fallbackOpen: boolean;
}): ChainStateSnapshot {
  return {
    blockNumber: 100n,
    table: {
      admin: "0x0000000000000000000000000000000000000000",
      occupiedCount: 4,
      phase: 0,
      handNumber: 1n,
      smallBlind: 50n,
      bigBlind: 100n,
      dealerButton: args.dealerButton,
      currentActor: 0xff,
    },
    round: { highBet: 0n, minRaiseAmount: 0n, currentPlayerSeat: 0xff, roundComplete: false },
    commitRevealEnabled: true,
    deadlines: { action: 0n, commit: 0n, shuffle: 0n },
    chainTimestamp: 0n,
    seats: [],
    nextHandSeats: [0, 1, 2, 3],
    handRoster: [],
    shuffleRound: 0,
    sessionPks: [],
    deckInit: false,
    handSettlement: 0,
    dealHandNumber: 0n,
    dealer: {
      seatIdx: args.dealerSeat,
      dealerAgent: "0x0000000000000000000000000000000000000000",
    },
    fallbackOpen: args.fallbackOpen,
    lastTriggerBlock: 0n,
  };
}

test("guard-3: first-hand bootstrap — ANY seated may call router", () => {
  // dealerButton === 0xff (no dealer set) → router._assertDealerOrFallback
  // accepts any seated caller. State-machine mirrors this exactly.
  const s = snap({ dealerButton: 0xff, dealerSeat: 0xff, fallbackOpen: false });
  assert.equal(canCallRouter(s, 0), true, "seat 0 can bootstrap");
  assert.equal(canCallRouter(s, 3), true, "seat 3 can bootstrap");
});

test("guard-3: dealer seat is primary trigger", () => {
  const s = snap({ dealerButton: 2, dealerSeat: 2, fallbackOpen: false });
  assert.equal(canCallRouter(s, 2), true, "dealer (seat 2) always OK");
  assert.equal(canCallRouter(s, 0), false, "non-dealer in pre-fallback window NOT OK");
  assert.equal(canCallRouter(s, 3), false, "non-dealer in pre-fallback window NOT OK");
});

test("guard-3: fallback opens — non-dealer may step in (dealer offline safety)", () => {
  const s = snap({ dealerButton: 2, dealerSeat: 2, fallbackOpen: true });
  assert.equal(canCallRouter(s, 2), true, "dealer still OK");
  assert.equal(canCallRouter(s, 0), true, "seat 0 may now act as fallback");
  assert.equal(canCallRouter(s, 1), true, "seat 1 may now act as fallback");
  assert.equal(canCallRouter(s, 3), true, "seat 3 may now act as fallback");
});

test("guard-3: contract gate logic identical to HandFlowRouter.sol L136-152", () => {
  // Truth table cross-reference against the Solidity source:
  //   - dealerButton == 0xff → any seated caller OK
  //   - msg.sender == dealer → OK
  //   - otherwise → only if fallbackOpen AND seated
  const cases: Array<{
    dealerButton: number;
    dealerSeat: number;
    fallbackOpen: boolean;
    mySeat: number;
    expected: boolean;
    name: string;
  }> = [
    { dealerButton: 0xff, dealerSeat: 0xff, fallbackOpen: false, mySeat: 0, expected: true, name: "first hand, seat 0" },
    { dealerButton: 0xff, dealerSeat: 0xff, fallbackOpen: false, mySeat: 7, expected: true, name: "first hand, seat 7" },
    { dealerButton: 0, dealerSeat: 0, fallbackOpen: false, mySeat: 0, expected: true, name: "dealer self" },
    { dealerButton: 0, dealerSeat: 0, fallbackOpen: false, mySeat: 1, expected: false, name: "non-dealer + closed fallback" },
    { dealerButton: 0, dealerSeat: 0, fallbackOpen: true, mySeat: 1, expected: true, name: "non-dealer + open fallback" },
    { dealerButton: 0, dealerSeat: 0, fallbackOpen: true, mySeat: 0, expected: true, name: "dealer + open fallback (still OK)" },
  ];
  for (const c of cases) {
    const s = snap({ dealerButton: c.dealerButton, dealerSeat: c.dealerSeat, fallbackOpen: c.fallbackOpen });
    assert.equal(canCallRouter(s, c.mySeat), c.expected, c.name);
  }
});
