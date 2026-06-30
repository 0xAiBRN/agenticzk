// agent-tx-ledger.test.ts — Codex item 3 B-2 minimal ledger correctness.
//
// Covers the contract the state-machine relies on:
//   - intent dedup (mined intent never re-emitted)
//   - pending intent (sent but no terminal) never re-emitted
//   - failed → may re-emit (transient retry budget)
//   - restart reconcile picks up unmined hashes
//   - intent helper string format stable (used for ledger lookups)

import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { AgentTxLedger, Intent, shouldEmitIntent } from "../src/agent-tx-ledger.js";

const TABLE_ID = `0x${"aa".repeat(32)}` as `0x${string}`;

function makeLedger(slot = 1) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "agent-ledger-test-"));
  return {
    base,
    ledger: new AgentTxLedger({ baseDir: base, agentSlot: slot, tableId: TABLE_ID }),
  };
}

test("Intent helpers produce stable strings", () => {
  assert.equal(Intent.join(0), "join:slot=0");
  assert.equal(Intent.publishSessionPk(1n), "publishSessionPk:hand=1");
  assert.equal(Intent.shuffle(5n, 2), "shuffle:hand=5:round=2");
  assert.equal(Intent.startHand(3n), "startHand:hand=3");
  assert.equal(Intent.advancePhase(4n, 2), "advancePhase:hand=4:from=2");
  assert.equal(
    Intent.decryptShare(2n, 17, true),
    "decryptShare:hand=2:card=17:showdown=1",
  );
  assert.equal(
    Intent.decryptBatch(2n, [9, 10, 11]),
    "decryptBatch:hand=2:cards=9,10,11",
  );
  assert.equal(Intent.invokeShowdown(7n), "invokeShowdown:hand=7");
  assert.equal(Intent.resetForNextHand(7n), "resetForNextHand:hand=7");
  // Gemini 2026-05-25 P0 — DA-fault recovery intent.
  assert.equal(
    Intent.reportShuffleDaFault(9n, 3),
    "reportShuffleDaFault:hand=9:round=3",
  );
});

test("shouldEmitIntent: brand-new intent is emittable", () => {
  const { ledger } = makeLedger();
  assert.equal(shouldEmitIntent(ledger, Intent.shuffle(1n, 0)), true);
});

test("shouldEmitIntent: mined intent is NOT emittable (idempotency)", () => {
  const { ledger } = makeLedger();
  const intent = Intent.shuffle(1n, 0);
  ledger.append({ intent, status: "sent", hash: `0x${"11".repeat(32)}` });
  ledger.append({
    intent,
    status: "mined",
    hash: `0x${"11".repeat(32)}`,
    blockNumber: "12345",
  });
  assert.equal(shouldEmitIntent(ledger, intent), false);
});

test("shouldEmitIntent: pending intent (sent, no terminal) is NOT emittable", () => {
  const { ledger } = makeLedger();
  const intent = Intent.decryptShare(2n, 10, false);
  ledger.append({ intent, status: "sent", hash: `0x${"22".repeat(32)}` });
  assert.equal(shouldEmitIntent(ledger, intent), false);
});

test("shouldEmitIntent: failed intent IS emittable (transient retry budget)", () => {
  const { ledger } = makeLedger();
  const intent = Intent.startHand(1n);
  ledger.append({ intent, status: "failed", errorMessage: "RPC timeout" });
  assert.equal(shouldEmitIntent(ledger, intent), true);
});

test("hasMined detects mined regardless of intervening rows", () => {
  const { ledger } = makeLedger();
  const intent = Intent.invokeShowdown(3n);
  ledger.append({ intent, status: "sent", hash: `0x${"33".repeat(32)}` });
  ledger.append({ intent: "other", status: "sent" });
  ledger.append({ intent, status: "mined", hash: `0x${"33".repeat(32)}` });
  assert.equal(ledger.hasMined(intent), true);
});

test("isPending false after later terminal row for same hash", () => {
  const { ledger } = makeLedger();
  const intent = Intent.shuffle(1n, 0);
  const hash = `0x${"44".repeat(32)}` as `0x${string}`;
  ledger.append({ intent, status: "sent", hash });
  ledger.append({ intent: `reconcile:${hash.slice(0, 10)}`, status: "mined", hash });
  assert.equal(ledger.isPending(intent), false);
});

test("Restart: ledger reloads existing JSONL", () => {
  const { base, ledger } = makeLedger(2);
  ledger.append({ intent: "join:slot=1", status: "mined", hash: `0x${"55".repeat(32)}` });
  // Re-open with the same baseDir+slot+tableId
  const reopened = new AgentTxLedger({ baseDir: base, agentSlot: 2, tableId: TABLE_ID });
  assert.equal(reopened.hasMined("join:slot=1"), true);
});

test("File path layout: per-agent subdir + per-table file", () => {
  const { base, ledger } = makeLedger(3);
  assert.match(ledger.path, /\/agent3\/table-aaaaaaaaaaaa\.jsonl$/);
  assert.equal(fs.existsSync(path.dirname(ledger.path)), true);
});

// Codex 2026-05-24 audit P1-1 — receipt_unknown semantics.
//
// `receipt_unknown` marks a tx whose nonce has provably advanced (so it WAS
// included in some block) but whose receipt could not be fetched within the
// broadcast window. Success vs revert is unknown. Three properties matter:
//   (a) `hasMined` must NOT count it (caller would skip re-emit thinking the
//       intent succeeded — that's exactly the regression we're fixing).
//   (b) `shouldEmitIntent` must allow re-emit (state-driven precondition on
//       the next tick decides whether to actually broadcast).
//   (c) `reconcile()` must re-probe `receipt_unknown` rows on restart so they
//       upgrade to `mined`/`failed` when the read plane catches up.

test("receipt_unknown: hasMined returns false (NOT a success signal)", () => {
  const { ledger } = makeLedger();
  const intent = Intent.invokeShowdown(1n);
  ledger.append({
    intent,
    status: "sent",
    hash: `0x${"77".repeat(32)}`,
  });
  ledger.append({
    intent,
    status: "receipt_unknown",
    hash: `0x${"77".repeat(32)}`,
  });
  assert.equal(ledger.hasMined(intent), false);
});

test("receipt_unknown: shouldEmitIntent allows re-emit (chain postcondition is the authority)", () => {
  const { ledger } = makeLedger();
  const intent = Intent.shuffle(2n, 1);
  ledger.append({
    intent,
    status: "receipt_unknown",
    hash: `0x${"88".repeat(32)}`,
  });
  assert.equal(
    shouldEmitIntent(ledger, intent),
    true,
    "receipt_unknown must not block re-emit — state-driven precondition on the next tick decides",
  );
});

test("receipt_unknown: sent → receipt_unknown sequence clears isPending (re-emit unblocked)", () => {
  // Regression for a subtle bug in the initial P1-1 patch — `isPending` only
  // looked for hard-terminal rows (mined/dropped/failed); a sent → receipt_
  // unknown sequence still appeared pending, blocking re-emit. The state-
  // driven precondition is supposed to be the authority on whether to retry;
  // the ledger must not silently veto it.
  const { ledger } = makeLedger();
  const intent = Intent.invokeShowdown(5n);
  const hash = `0x${"bc".repeat(32)}` as `0x${string}`;
  ledger.append({ intent, status: "sent", hash, nonce: 7 });
  ledger.append({ intent, status: "receipt_unknown", hash });
  assert.equal(ledger.isPending(intent), false);
  assert.equal(shouldEmitIntent(ledger, intent), true);
});

test("receipt_unknown: reconcile upgrades to mined when probe returns receipt", async () => {
  const { ledger } = makeLedger();
  const intent = Intent.publishSessionPk(1n);
  const hash = `0x${"99".repeat(32)}` as `0x${string}`;
  ledger.append({ intent, status: "sent", hash, nonce: 4 });
  ledger.append({ intent, status: "receipt_unknown", hash });

  // Stub PublicClient — returns a success receipt.
  const stub = {
    async getTransactionReceipt(args: { hash: `0x${string}` }) {
      assert.equal(args.hash, hash);
      return {
        status: "success" as const,
        blockNumber: 12345n,
        gasUsed: 100_000n,
      };
    },
  } as unknown as Parameters<AgentTxLedger["reconcile"]>[0];

  const summary = await ledger.reconcile(stub, { maxNullChecks: 1 });
  assert.equal(summary.checked, 1);
  assert.equal(summary.mined, 1);
  assert.equal(ledger.hasMined(intent), true);
});

test("receipt_unknown: reconcile marks failed when probe returns revert", async () => {
  const { ledger } = makeLedger();
  const intent = Intent.startHand(3n);
  const hash = `0x${"ab".repeat(32)}` as `0x${string}`;
  ledger.append({ intent, status: "receipt_unknown", hash });

  const stub = {
    async getTransactionReceipt(args: { hash: `0x${string}` }) {
      assert.equal(args.hash, hash);
      return {
        status: "reverted" as const,
        blockNumber: 67890n,
        gasUsed: 25_000n,
      };
    },
  } as unknown as Parameters<AgentTxLedger["reconcile"]>[0];

  const summary = await ledger.reconcile(stub, { maxNullChecks: 1 });
  assert.equal(summary.checked, 1);
  assert.equal(summary.mined, 0);
  assert.equal(summary.dropped, 1);
  assert.equal(ledger.hasMined(intent), false);
  // Caller can re-emit because receipt_unknown + failed both leave hasMined false.
  assert.equal(shouldEmitIntent(ledger, intent), true);
});
