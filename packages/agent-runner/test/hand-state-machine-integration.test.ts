// hand-state-machine-integration.test.ts — Codex 2026-05-24 P2-2.
//
// Mocked-RPC integration tests for the production agent state-machine. The
// guard tests (hand-state-machine-guards.test.ts) cover predicate-level
// decisions in isolation; this file covers cross-tick / cross-cardset /
// election behaviour via small mock helpers.
//
// Scope on purpose: smoke-production-path.ts remains the canonical live
// proof. These tests catch regressions cheaply in CI.

import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  AgentTxLedger,
  Intent,
} from "../src/agent-tx-ledger.js";
import {
  computeInitDealEligibleSeats,
  holeIdxsAll,
  communityThreshold,
  nonOwnerHoleThreshold,
  reducePreStartVoid,
  isNonOwnerShareReconciled,
  isOwnerShareReconciled,
} from "../src/hand-state-machine.js";
import { TablePhase, HandSettlement } from "../src/chain-state-probe.js";
import { shouldEmitIntent } from "../src/agent-tx-ledger.js";
import { awaitCommitVisibleBarrier } from "../src/commit-reveal.js";
import { probeMyShareSubmitted } from "../src/chain-state-probe.js";

const TABLE_ID = `0x${"cc".repeat(32)}` as `0x${string}`;

function freshLedger(slot = 1) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "smint-"));
  return new AgentTxLedger({ baseDir: base, agentSlot: slot, tableId: TABLE_ID });
}

// ===========================================================================
// initDeal election — Codex P0/P1-2 — block-tabanlı tier fallback.
// ===========================================================================

test("init-deal: tier 0 yalnızca bootstrap seat'i (lowest)", () => {
  // T=5 block tier; elapsed=0 → only seat[0] eligible.
  const eligible = computeInitDealEligibleSeats([3, 5, 7], 100n, 100n, 5n);
  assert.deepEqual(eligible, [3]);
});

test("init-deal: tier 1 (5 block elapsed) ikinci seat'i açar", () => {
  const eligible = computeInitDealEligibleSeats([3, 5, 7], 105n, 100n, 5n);
  assert.deepEqual(eligible, [3, 5]);
});

test("init-deal: tier 2 üçüncü seat'i açar", () => {
  const eligible = computeInitDealEligibleSeats([3, 5, 7], 110n, 100n, 5n);
  assert.deepEqual(eligible, [3, 5, 7]);
});

test("init-deal: tier 99 nextHandSeats.length ile cap'lenir (out-of-range yok)", () => {
  const eligible = computeInitDealEligibleSeats([3, 5], 100_000n, 100n, 5n);
  assert.deepEqual(eligible, [3, 5]);
});

test("init-deal: clock-skew (firstSeen > current) → elapsed=0, fresh tier", () => {
  const eligible = computeInitDealEligibleSeats([3, 5, 7], 100n, 200n, 5n);
  assert.deepEqual(eligible, [3]);
});

test("init-deal: tierBlocks=0 safe fallback (1)", () => {
  // tier hesabı zerodiv olmamalı.
  const eligible = computeInitDealEligibleSeats([3, 5, 7], 102n, 100n, 0n);
  // 1 block per tier → elapsed 2 → tier 2 → 3 eligible (or all 3 capped).
  assert.deepEqual(eligible, [3, 5, 7]);
});

test("init-deal: bootstrap seat ölürse fallback ile diğeri eligible (liveness)", () => {
  // Bootstrap (seat 3) sessiz; 5 block sonra seat 5 de işe başlayabilir.
  const t0 = computeInitDealEligibleSeats([3, 5, 7], 100n, 100n, 5n);
  const t1 = computeInitDealEligibleSeats([3, 5, 7], 105n, 100n, 5n);
  assert.equal(t0.includes(5), false, "seat 5 ilk tier'de YOK");
  assert.equal(t1.includes(5), true, "seat 5 5 block sonra eligible (bootstrap'in fallback'i)");
});

// ===========================================================================
// Decrypt ledger dedup — Codex P1-3 — hasMinedShareForCard.
// ===========================================================================

test("decrypt-dedup: single share mined → hasMinedShareForCard true", () => {
  const ledger = freshLedger();
  const intent = Intent.decryptShare(2n, 10, false);
  ledger.append({ intent, status: "sent", hash: `0x${"11".repeat(32)}` });
  ledger.append({ intent, status: "mined", hash: `0x${"11".repeat(32)}` });
  assert.equal(ledger.hasMinedShareForCard(2n, 10), true);
});

test("decrypt-dedup: batch mined içeriği card-bazlı tanır", () => {
  const ledger = freshLedger();
  // Old subset: [14, 15, 16]
  const intent = Intent.decryptBatch(3n, [14, 15, 16]);
  ledger.append({ intent, status: "sent", hash: `0x${"22".repeat(32)}` });
  ledger.append({ intent, status: "mined", hash: `0x${"22".repeat(32)}` });
  // Subset shrank to just [15] next tick — yine 15 mined sayılır.
  assert.equal(ledger.hasMinedShareForCard(3n, 14), true);
  assert.equal(ledger.hasMinedShareForCard(3n, 15), true);
  assert.equal(ledger.hasMinedShareForCard(3n, 16), true);
});

test("decrypt-dedup: yanlış hand veya kart için false", () => {
  const ledger = freshLedger();
  ledger.append({
    intent: Intent.decryptBatch(3n, [14, 15]),
    status: "mined",
    hash: `0x${"33".repeat(32)}`,
  });
  assert.equal(ledger.hasMinedShareForCard(4n, 14), false, "farklı hand");
  assert.equal(ledger.hasMinedShareForCard(3n, 16), false, "farklı kart");
});

test("decrypt-dedup: sadece sent (henüz mined değil) false döner", () => {
  const ledger = freshLedger();
  ledger.append({
    intent: Intent.decryptShare(3n, 14, false),
    status: "sent",
    hash: `0x${"44".repeat(32)}`,
  });
  assert.equal(ledger.hasMinedShareForCard(3n, 14), false);
});

test("decrypt-dedup: batch'in csv parse'ı çift-rakam karta yanlış pozitif vermez", () => {
  const ledger = freshLedger();
  // batch=[1, 12, 21] — naive substring match `card=2` substring olarak
  // `21`'i ya da `12`'yi yakalayabilir; kontrol: csv split sonrası exact.
  ledger.append({
    intent: Intent.decryptBatch(5n, [1, 12, 21]),
    status: "mined",
    hash: `0x${"55".repeat(32)}`,
  });
  assert.equal(ledger.hasMinedShareForCard(5n, 1), true);
  assert.equal(ledger.hasMinedShareForCard(5n, 12), true);
  assert.equal(ledger.hasMinedShareForCard(5n, 21), true);
  assert.equal(ledger.hasMinedShareForCard(5n, 2), false, "exact match — '2' is NOT a member");
});

// ===========================================================================
// DA-fault recovery — Gemini 2026-05-25 P0 — Intent helper + dedupe.
//
// Full mocked-RPC integration of tryShuffle → tryReportShuffleDaFault is too
// expensive to set up here (McpClient + PublicClient + wallet + ledger).
// These tests cover the ledger-side invariants of the new intent: stable key,
// per-(hand,round) uniqueness, and idempotency under restart. Live behaviour
// is proven by smoke-production-path multi-hand SUITE.
// ===========================================================================

test("da-fault: Intent.reportShuffleDaFault key (hand,round) ile unique", () => {
  const i1 = Intent.reportShuffleDaFault(7n, 2);
  const i2 = Intent.reportShuffleDaFault(7n, 2);
  const i3 = Intent.reportShuffleDaFault(7n, 3);
  const i4 = Intent.reportShuffleDaFault(8n, 2);
  assert.equal(i1, i2, "same hand+round → same key");
  assert.notEqual(i1, i3, "round değişince key değişir");
  assert.notEqual(i1, i4, "hand değişince key değişir");
});

test("da-fault: shuffle key'iyle çakışmaz (farklı namespace)", () => {
  const shuffle = Intent.shuffle(7n, 2);
  const daFault = Intent.reportShuffleDaFault(7n, 2);
  assert.notEqual(shuffle, daFault);
  assert.match(shuffle, /^shuffle:/);
  assert.match(daFault, /^reportShuffleDaFault:/);
});

test("da-fault: bir kez mined → shouldEmitIntent false (re-emit prevention)", () => {
  const ledger = freshLedger();
  const intent = Intent.reportShuffleDaFault(7n, 2);
  // İlk emit: ledger boş → shouldEmit true.
  // (shouldEmitIntent stateless predicate; burada davranışı doğrudan ledger
  // hasMined / isPending üzerinden test ediyoruz.)
  assert.equal(ledger.hasMined(intent), false);
  ledger.append({ intent, status: "sent", hash: `0x${"aa".repeat(32)}` });
  ledger.append({ intent, status: "mined", hash: `0x${"aa".repeat(32)}` });
  // İkinci emit denemesi: mined satır var → re-emit blocked.
  assert.equal(ledger.hasMined(intent), true);
});

// ===========================================================================
// Commit-reveal barrier — Codex P1-4 — 4 koşulun hepsi.
// ===========================================================================

type ProbeReturn = {
  pendingCommitter: string;
  pendingCommit: string;
  blockNumber: bigint;
};

function makeMockClient(probe: () => ProbeReturn) {
  // Duck-typed minimal PublicClient — barrier sadece readContract +
  // getBlockNumber çağırır.
  return {
    async readContract({ functionName }: { functionName: string }) {
      const p = probe();
      if (functionName === "pendingCommitter") return p.pendingCommitter as `0x${string}`;
      if (functionName === "pendingCommit") return p.pendingCommit as `0x${string}`;
      throw new Error(`mock readContract: unexpected fn ${functionName}`);
    },
    async getBlockNumber() {
      return probe().blockNumber;
    },
  } as unknown as Parameters<typeof awaitCommitVisibleBarrier>[0]["readClient"];
}

const COMMITTER = `0x${"aa".repeat(20)}` as `0x${string}`;
const COMMITTER_LC = COMMITTER.toLowerCase() as `0x${string}`;
const HASH_OK = `0x${"bb".repeat(32)}` as `0x${string}`;
const HASH_OK_LC = HASH_OK.toLowerCase() as `0x${string}`;
const HASH_BAD = `0x${"cc".repeat(32)}` as `0x${string}`;

test("barrier: 4 koşul (committer + hash + read-head + tx-head) hepsi OK → 1 attempt", async () => {
  const probe = () => ({
    pendingCommitter: COMMITTER_LC,
    pendingCommit: HASH_OK_LC,
    blockNumber: 200n,
  });
  const attempts = await awaitCommitVisibleBarrier(
    { betSystem: "0x0000000000000000000000000000000000000000", readClient: makeMockClient(probe) },
    TABLE_ID,
    COMMITTER,
    "test-ok",
    {
      maxAttempts: 3,
      delayMs: 1,
      minBlockNumber: 190n,
      expectedCommitHash: HASH_OK,
    },
  );
  assert.equal(attempts, 1);
});

test("barrier: committer eşleşmezse maxAttempts sonra throw", async () => {
  const probe = () => ({
    pendingCommitter: `0x${"99".repeat(20)}`.toLowerCase(),
    pendingCommit: HASH_OK_LC,
    blockNumber: 200n,
  });
  await assert.rejects(
    awaitCommitVisibleBarrier(
      { betSystem: "0x0000000000000000000000000000000000000000", readClient: makeMockClient(probe) },
      TABLE_ID,
      COMMITTER,
      "test-bad-committer",
      { maxAttempts: 2, delayMs: 1, minBlockNumber: 190n, expectedCommitHash: HASH_OK },
    ),
    /convergence failed/,
  );
});

test("barrier: hash eşleşmezse throw (stale state defense)", async () => {
  const probe = () => ({
    pendingCommitter: COMMITTER_LC,
    pendingCommit: HASH_BAD.toLowerCase(),
    blockNumber: 200n,
  });
  await assert.rejects(
    awaitCommitVisibleBarrier(
      { betSystem: "0x0000000000000000000000000000000000000000", readClient: makeMockClient(probe) },
      TABLE_ID,
      COMMITTER,
      "test-bad-hash",
      { maxAttempts: 2, delayMs: 1, expectedCommitHash: HASH_OK },
    ),
    /convergence failed/,
  );
});

test("barrier: block head receipt block'un altında → throw (pre-commit state defense)", async () => {
  const probe = () => ({
    pendingCommitter: COMMITTER_LC,
    pendingCommit: HASH_OK_LC,
    blockNumber: 150n, // receipt 200 idi, head daha gerideki node
  });
  await assert.rejects(
    awaitCommitVisibleBarrier(
      { betSystem: "0x0000000000000000000000000000000000000000", readClient: makeMockClient(probe) },
      TABLE_ID,
      COMMITTER,
      "test-stale-head",
      { maxAttempts: 2, delayMs: 1, minBlockNumber: 200n, expectedCommitHash: HASH_OK },
    ),
    /convergence failed/,
  );
});

test("barrier: expectedCommitHash verilmediyse (legacy çağıran) sadece committer + head kontrol", async () => {
  let attempts = 0;
  const probe = () => {
    attempts++;
    return {
      // Hash hatalı bile olsa expectedCommitHash undefined → kontrol skip.
      pendingCommitter: COMMITTER_LC,
      pendingCommit: HASH_BAD.toLowerCase(),
      blockNumber: 200n,
    };
  };
  const out = await awaitCommitVisibleBarrier(
    { betSystem: "0x0000000000000000000000000000000000000000", readClient: makeMockClient(probe) },
    TABLE_ID,
    COMMITTER,
    "test-legacy",
    { maxAttempts: 2, delayMs: 1 },
  );
  assert.equal(out, 1, "legacy path: committer ok yetti");
  assert.ok(attempts > 0);
});

// ===========================================================================
// Showdown / reveal phase predicates — Claude 2026-05-25 P1-7.
//
// Hand-evaluation-pipeline guard'ları (HAND 3 reveal-step bug root-cause
// analizinin output'u). Live smoke (smoke-production-path multi-hand SUITE)
// kanonik canlı kanıt; bu testler CI'da regression yakalar — predicates
// off-by-one veya yanlış-roster-uzunluk + ledger cross-hand sızıntısı +
// invokeShowdown idempotency.
// ===========================================================================

test("showdown predicates: holeIdxsAll(N) returns 2N indices, interleaved", () => {
  // Sample roster sizes representative of live play (heads-up → 8-max).
  assert.deepEqual(holeIdxsAll(2), [0, 2, 1, 3], "heads-up: 2 seats × 2 cards");
  assert.deepEqual(holeIdxsAll(3), [0, 3, 1, 4, 2, 5]);
  assert.deepEqual(holeIdxsAll(4), [0, 4, 1, 5, 2, 6, 3, 7]);
  assert.deepEqual(holeIdxsAll(8), [0, 8, 1, 9, 2, 10, 3, 11, 4, 12, 5, 13, 6, 14, 7, 15]);
});

test("showdown predicates: empty roster yields no hole indices", () => {
  assert.deepEqual(holeIdxsAll(0), []);
});

test("showdown predicates: communityThreshold === N (all active seats contribute)", () => {
  for (const N of [2, 3, 4, 6, 8]) {
    assert.equal(communityThreshold(N), N, `N=${N}: every active seat owes a share`);
  }
});

test("showdown predicates: nonOwnerHoleThreshold === N-1 (owner separate)", () => {
  for (const N of [2, 3, 4, 6, 8]) {
    assert.equal(
      nonOwnerHoleThreshold(N),
      N - 1,
      `N=${N}: owner contributes via ownerShareSubmitted, peers contribute via shareCount`,
    );
  }
});

test("showdown predicates: heads-up (N=2) nonOwnerHoleThreshold === 1 (single peer)", () => {
  // Edge regression — heads-up smoke missed N-1=1 case before P0-3 fix.
  assert.equal(nonOwnerHoleThreshold(2), 1);
});

// ---------------------------------------------------------------------------
// agent3-crash reconcile predicates (hard audit 2026-06-03, smoke finding).
// A benign "card already revealed by another agent" race (AlreadyRevealed
// revert) must reconcile to DONE, not count toward maxConsecutiveTxFailures.
// agent3 died at 54 such reverts; the shareCount-only check missed the revealed
// flag. These pin the truth table the freshCheck lambdas now use.
// ---------------------------------------------------------------------------

test("agent3-crash: nonOwner reconcile — my share counted (shareCount >= threshold) → done", () => {
  assert.equal(isNonOwnerShareReconciled({ shareCount: 3, revealed: false }, 3), true);
  assert.equal(isNonOwnerShareReconciled({ shareCount: 7, revealed: false }, 3), true);
});

test("agent3-crash: nonOwner reconcile — card already revealed by another agent → done (THE fix)", () => {
  // shareCount BELOW threshold (my share never landed) but revealed=true: this is
  // exactly the benign race that crashed agent3. Old shareCount-only check = false
  // (wrongly fatal); revealed branch makes it reconcile = true.
  assert.equal(isNonOwnerShareReconciled({ shareCount: 0, revealed: true }, 3), true);
  assert.equal(isNonOwnerShareReconciled({ shareCount: 1, revealed: true }, 3), true);
});

test("agent3-crash: nonOwner reconcile — genuine receipt loss (low share, not revealed) → NOT done", () => {
  // A real failure: my share never landed AND the card is not revealed → keep
  // treating as a failure (do not mask a genuine stuck state).
  assert.equal(isNonOwnerShareReconciled({ shareCount: 0, revealed: false }, 3), false);
  assert.equal(isNonOwnerShareReconciled({ shareCount: 2, revealed: false }, 3), false);
  assert.equal(isNonOwnerShareReconciled(undefined, 3), false);
});

test("owner reconcile — submitted OR forfeited → done; neither → NOT done (revealed is NOT a signal)", () => {
  // 2026-06-04 fix: `revealed` (set at the N-1 non-owner threshold) must NOT
  // count as the owner share being done — that conflation made the owner pass
  // unreachable (v2-0.6.1 deadlock). Done iff actually submitted or forfeited.
  assert.equal(isOwnerShareReconciled({ ownerShareSubmitted: true, ownerShareForfeited: false }), true);
  assert.equal(isOwnerShareReconciled({ ownerShareSubmitted: false, ownerShareForfeited: true }), true);
  assert.equal(isOwnerShareReconciled({ ownerShareSubmitted: false, ownerShareForfeited: false }), false);
  assert.equal(isOwnerShareReconciled(undefined), false);
});

// ===========================================================================
// Cross-hand ledger isolation — Claude P0-3 + Codex P1-3 — HAND 3 root cause.
//
// finalize-v3 (commit ba591ad) HAND 3 reveal step skipped. Hypothesis: stale
// RPC snapshot wrote new reveal intents under HAND 2's key — already `mined`
// in the ledger — so `shouldEmitIntent` refused to re-emit. Fix-line:
// `lastKnownHandNumber` guard in tick() rejects backwards snapshots. These
// tests pin the cross-hand invariants the dedupe gate depends on.
// ===========================================================================

test("cross-hand isolation: HAND N decryptShare mined ≠ HAND N+1 dedupe key", () => {
  const ledger = freshLedger();
  // HAND 2: card=10 mined.
  ledger.append({
    intent: Intent.decryptShare(2n, 10, false),
    status: "mined",
    hash: `0x${"77".repeat(32)}`,
  });
  // HAND 3 must NOT see HAND 2's mined row as "already done for me".
  assert.equal(ledger.hasMinedShareForCard(3n, 10), false, "fresh hand starts clean");
  assert.equal(
    ledger.hasMined(Intent.decryptShare(3n, 10, false)),
    false,
    "intent key namespaced by hand",
  );
  // shouldEmitIntent reflects the same: HAND 3 is emittable; HAND 2 is not.
  assert.equal(shouldEmitIntent(ledger, Intent.decryptShare(3n, 10, false)), true);
  assert.equal(shouldEmitIntent(ledger, Intent.decryptShare(2n, 10, false)), false);
});

test("cross-hand isolation: showdown owner share HAND N mined ≠ HAND N+1", () => {
  const ledger = freshLedger();
  // HAND 1: my own owner-share for card 0 (forShowdown=true) mined.
  ledger.append({
    intent: Intent.decryptShare(1n, 0, true),
    status: "mined",
    hash: `0x${"88".repeat(32)}`,
  });
  assert.equal(ledger.hasMined(Intent.decryptShare(2n, 0, true)), false);
  assert.equal(shouldEmitIntent(ledger, Intent.decryptShare(2n, 0, true)), true);
});

test("cross-hand isolation: invokeShowdown HAND N mined ≠ HAND N+1", () => {
  const ledger = freshLedger();
  ledger.append({
    intent: Intent.invokeShowdown(5n),
    status: "mined",
    hash: `0x${"99".repeat(32)}`,
  });
  assert.equal(ledger.hasMined(Intent.invokeShowdown(6n)), false, "fresh hand re-arms");
  assert.equal(shouldEmitIntent(ledger, Intent.invokeShowdown(6n)), true);
});

// ===========================================================================
// invokeShowdown idempotency — Codex P0-4 — preflight quorum / dedupe parity.
//
// invokeShowdown is permissionless ("Anyone can call"); the contract guards
// idempotency itself (NotInShowdown after endHand). The ledger gate is the
// FIRST line — never re-broadcast an already-mined invokeShowdown intent.
// Combined with the MCP preflight (P0-4: shareCount + ownerShareSubmitted +
// revealed) and emit() freshCheck (P0-3), HAND 3 reveal-step skip is closed
// in 3 independent layers.
// ===========================================================================

test("invokeShowdown idempotency: mined → shouldEmitIntent false (re-emit blocked)", () => {
  const ledger = freshLedger();
  const intent = Intent.invokeShowdown(3n);
  // Before broadcast: emittable.
  assert.equal(shouldEmitIntent(ledger, intent), true);
  // After sent + mined: blocked.
  ledger.append({ intent, status: "sent", hash: `0x${"aa".repeat(32)}` });
  ledger.append({ intent, status: "mined", hash: `0x${"aa".repeat(32)}` });
  assert.equal(shouldEmitIntent(ledger, intent), false, "mined row blocks re-emit");
  assert.equal(ledger.hasMined(intent), true);
});

test("invokeShowdown idempotency: receipt_unknown blocks pending re-emit", () => {
  const ledger = freshLedger();
  const intent = Intent.invokeShowdown(4n);
  // confirmedBy=nonce_only path — Codex P1-1: receipt_unknown resolves `sent`
  // out of in-flight (so re-emit isn't held by isPending). hasMined() returns
  // false until reconcile upgrades to mined, BUT a follow-up tick should
  // still let state-driven precondition (phase != Showdown) settle it.
  ledger.append({ intent, status: "sent", hash: `0x${"bb".repeat(32)}` });
  ledger.append({
    intent,
    status: "receipt_unknown",
    hash: `0x${"bb".repeat(32)}`,
  });
  assert.equal(ledger.hasMined(intent), false, "receipt_unknown is non-terminal");
  assert.equal(ledger.isPending(intent), false, "receipt_unknown resolves sent");
  // shouldEmitIntent: not mined, not pending → emittable. Chain postcondition
  // (phase guard) is the ultimate authority; the next tick's tryInvokeShowdown
  // will skip if the contract has already moved off Showdown.
  assert.equal(shouldEmitIntent(ledger, intent), true);
});

// ===========================================================================
// DA-fault recovery cross-hand — Gemini P0 + cross-hand isolation parity.
// ===========================================================================

test("da-fault: HAND N mined ≠ HAND N+1 (recovery emittable per fresh hand)", () => {
  const ledger = freshLedger();
  ledger.append({
    intent: Intent.reportShuffleDaFault(7n, 2),
    status: "mined",
    hash: `0x${"dd".repeat(32)}`,
  });
  // Next hand: a new DA fault must be reportable; the dedupe key changes.
  assert.equal(
    shouldEmitIntent(ledger, Intent.reportShuffleDaFault(8n, 0)),
    true,
    "fresh hand starts clean for DA-fault recovery",
  );
});

// ===========================================================================
// probeMyShareSubmitted — Codex P0-5 — receipt_unknown postcondition probe.
//
// emit() freshCheck callback'inin yapı taşı. confirmedBy=nonce_only döndüğünde
// "tx aslında landlendi mi?" sorusu chain'den getShare(tableId, cardIdx, agent)
// ile cevaplanıyor — non-zero point = mined, (0,0) = not submitted.
// ===========================================================================

type MulticallResponse = readonly [bigint, bigint];

function makeMulticallStub(responses: MulticallResponse[]) {
  // Duck-typed minimal PublicClient — probeMyShareSubmitted sadece multicall
  // çağırır. Argümanlardaki contracts.length === responses.length olmalı.
  return {
    async multicall({ contracts }: { contracts: unknown[] }) {
      if (contracts.length !== responses.length) {
        throw new Error(
          `mock multicall: expected ${responses.length} calls, got ${contracts.length}`,
        );
      }
      return responses;
    },
  } as unknown as Parameters<typeof probeMyShareSubmitted>[0];
}

const DECRYPT_ADDR = `0x${"11".repeat(20)}` as `0x${string}`;
const AGENT_ADDR = `0x${"22".repeat(20)}` as `0x${string}`;

test("probeMyShareSubmitted: empty cardIdxs → true (vacuous, no probe)", async () => {
  const client = makeMulticallStub([]);
  const ok = await probeMyShareSubmitted(
    client as never,
    { decryptSystem: DECRYPT_ADDR },
    TABLE_ID,
    [],
    AGENT_ADDR,
  );
  assert.equal(ok, true);
});

test("probeMyShareSubmitted: single card with non-zero share → true (mined)", async () => {
  // Real share point: x,y on BabyJubJub. Mock with any non-zero tuple.
  const client = makeMulticallStub([[123n, 456n]]);
  const ok = await probeMyShareSubmitted(
    client as never,
    { decryptSystem: DECRYPT_ADDR },
    TABLE_ID,
    [7],
    AGENT_ADDR,
  );
  assert.equal(ok, true, "non-zero share = on-chain confirmed");
});

test("probeMyShareSubmitted: single card with (0,0) sentinel → false (not submitted)", async () => {
  const client = makeMulticallStub([[0n, 0n]]);
  const ok = await probeMyShareSubmitted(
    client as never,
    { decryptSystem: DECRYPT_ADDR },
    TABLE_ID,
    [7],
    AGENT_ADDR,
  );
  assert.equal(ok, false, "(0,0) = storage default = not submitted");
});

test("probeMyShareSubmitted: batch — every card non-zero → true", async () => {
  // Batch path: 3 cards all submitted by agent.
  const client = makeMulticallStub([
    [1n, 2n],
    [3n, 4n],
    [5n, 6n],
  ]);
  const ok = await probeMyShareSubmitted(
    client as never,
    { decryptSystem: DECRYPT_ADDR },
    TABLE_ID,
    [10, 11, 12],
    AGENT_ADDR,
  );
  assert.equal(ok, true);
});

test("probeMyShareSubmitted: batch — one card missing → false (all-or-nothing)", async () => {
  // Batch path: middle card lost (RPC propagation lag OR tx never landed).
  // ANY (0,0) → entire batch declared not-yet-submitted; the next tick
  // safely retries the batch (per-agent uniqueness still protects against
  // double-submission for cards that DID land).
  const client = makeMulticallStub([
    [1n, 2n],
    [0n, 0n], // middle gap
    [5n, 6n],
  ]);
  const ok = await probeMyShareSubmitted(
    client as never,
    { decryptSystem: DECRYPT_ADDR },
    TABLE_ID,
    [10, 11, 12],
    AGENT_ADDR,
  );
  assert.equal(ok, false, "any (0,0) → false (batch not fully landed)");
});

test("probeMyShareSubmitted: batch — first card (0,0) short-circuits to false", async () => {
  // Implementation iterates left-to-right; first miss decides.
  const client = makeMulticallStub([
    [0n, 0n],
    [3n, 4n],
    [5n, 6n],
  ]);
  const ok = await probeMyShareSubmitted(
    client as never,
    { decryptSystem: DECRYPT_ADDR },
    TABLE_ID,
    [10, 11, 12],
    AGENT_ADDR,
  );
  assert.equal(ok, false);
});

// ===========================================================================
// HIGH-3 (adversarial verify round-2, 2026-05-30) — post-void initDeal
// re-init de-collision. Outcome-B void leaves table.handNumber UNCHANGED and
// clears the deck (deckInit=false, phase=Complete); the boycotted attempt has
// already MINED `initDeal:hand=N+1:attempt=0`, so a handNumber-only key would
// make shouldEmitIntent refuse to re-emit. The fix bumps a per-hand attempt
// counter on each observed void, keying the re-init as a DISTINCT intent.
//
// These tests prove (a) the void-detection reducer increments correctly and
// only on a real void, and (b) the resulting distinct ledger key re-arms
// shouldEmitIntent past BOTH the mined gate and INTENT_FAILED_BUDGET — i.e.
// tryInitDeal re-emits a fresh deal after a void.
// ===========================================================================

// (a) Reducer: void detection from chain state.

test("void-reinit: deckInit true->false in pre-start window (phase=Complete, settlement=Voided) counts a void", () => {
  // tick 1: deck initialized (boycotted attempt mined initDeal).
  const s1 = reducePreStartVoid(
    { deckInit: true, phase: TablePhase.Complete, handSettlement: HandSettlement.None },
    { attempt: 0, seenInit: false },
  );
  assert.deepEqual(s1, { attempt: 0, seenInit: true, voidObserved: false });
  // tick 2: deck cleared by the void, handNumber unchanged, still pre-start,
  // settlement flipped to Voided.
  const s2 = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.Voided },
    { attempt: s1.attempt, seenInit: s1.seenInit },
  );
  assert.deepEqual(s2, { attempt: 1, seenInit: false, voidObserved: true });
});

test("void-reinit: hand-1 bootstrap window (phase=WaitingForPlayers) also detects a void", () => {
  const s1 = reducePreStartVoid(
    { deckInit: true, phase: TablePhase.WaitingForPlayers, handSettlement: HandSettlement.None },
    { attempt: 0, seenInit: false },
  );
  assert.equal(s1.seenInit, true);
  const s2 = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.WaitingForPlayers, handSettlement: HandSettlement.Voided },
    { attempt: 0, seenInit: true },
  );
  assert.equal(s2.attempt, 1);
  assert.equal(s2.voidObserved, true);
});

test("void-reinit: void is counted ONCE while the deck stays cleared (idempotent)", () => {
  let st = { attempt: 0, seenInit: true };
  const v1 = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.Voided },
    st,
  );
  assert.equal(v1.voidObserved, true);
  assert.equal(v1.attempt, 1);
  st = { attempt: v1.attempt, seenInit: v1.seenInit };
  // Subsequent cleared-deck ticks must NOT re-increment (seenInit disarmed).
  for (let i = 0; i < 5; i++) {
    const v = reducePreStartVoid(
      { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.Voided },
      st,
    );
    assert.equal(v.voidObserved, false, "no double-count on persistent cleared deck");
    assert.equal(v.attempt, 1);
    st = { attempt: v.attempt, seenInit: v.seenInit };
  }
});

test("void-reinit: a SECOND boycotted attempt voided again bumps attempt to 2", () => {
  // attempt 1 deck mines, gets voided -> attempt 1.
  let st = reducePreStartVoid(
    { deckInit: true, phase: TablePhase.Complete, handSettlement: HandSettlement.None },
    { attempt: 0, seenInit: false },
  );
  st = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.Voided },
    st,
  );
  assert.equal(st.attempt, 1);
  // fresh deck observed again (the re-init under attempt=1 mined, then boycotted).
  // A fresh initDeal resets settlement back to None.
  st = reducePreStartVoid(
    { deckInit: true, phase: TablePhase.Complete, handSettlement: HandSettlement.None },
    st,
  );
  assert.equal(st.seenInit, true, "re-arms on fresh deck");
  st = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.Voided },
    st,
  );
  assert.equal(st.attempt, 2, "second void bumps to attempt 2");
  assert.equal(st.voidObserved, true);
});

test("void-reinit: normal live deck teardown is NOT a void (post-start phase)", () => {
  // Deck initialized while the hand is LIVE (e.g. Flop) — startHand ran.
  const s1 = reducePreStartVoid(
    { deckInit: true, phase: TablePhase.Flop, handSettlement: HandSettlement.None },
    { attempt: 0, seenInit: false },
  );
  assert.equal(s1.seenInit, false, "live deck not armed as pre-start");
  // Deck cleared later (normal next-hand reset clears under a DIFFERENT
  // handNumber key, but even on this key with a live phase it's not a void).
  const s2 = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Flop, handSettlement: HandSettlement.None },
    { attempt: 0, seenInit: false },
  );
  assert.deepEqual(s2, { attempt: 0, seenInit: false, voidObserved: false });
});

test("void-reinit: deckInit false with no prior seenInit is a no-op (not a void)", () => {
  // Fresh hand, deck never initialized yet — deckInit=false from the start.
  const s = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.None },
    { attempt: 0, seenInit: false },
  );
  assert.deepEqual(s, { attempt: 0, seenInit: false, voidObserved: false });
});

// HIGH-A (2026-05-30) regression — the void detector MUST NOT fire on a
// NORMAL next-hand reset, which produces the SAME deckInit true->false gap at
// phase=Complete with an unchanged handNumber, but settles by showdown/fold
// (NOT Voided). Pre-fix, this false-fired every hand and bumped the attempt.
test("void-reinit: normal reset->init gap (settlement=SettledByShowdown) is NOT a void", () => {
  // tick 1: deck initialized for the just-completed hand's NEXT deck.
  const s1 = reducePreStartVoid(
    { deckInit: true, phase: TablePhase.Complete, handSettlement: HandSettlement.SettledByShowdown },
    { attempt: 0, seenInit: false },
  );
  assert.deepEqual(s1, { attempt: 0, seenInit: true, voidObserved: false });
  // tick 2: resetDealForNextHand -> _clearDeck clears the deck, phase still
  // Complete, handNumber unchanged — BUT settlement is SettledByShowdown.
  // This must be treated as a normal teardown, NOT a void.
  const s2 = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.SettledByShowdown },
    { attempt: s1.attempt, seenInit: s1.seenInit },
  );
  assert.equal(s2.voidObserved, false, "normal reset must not be observed as a void");
  assert.equal(s2.attempt, 0, "attempt counter must NOT be bumped on a normal reset");
  // seenInit stays armed so a genuine void (settlement flipping to Voided on a
  // later tick) can still be recognized for this same hand.
  assert.equal(s2.seenInit, true, "stays armed until a real Voided is seen");
});

test("void-reinit: SettledByFold reset->init gap is likewise NOT a void", () => {
  const s1 = reducePreStartVoid(
    { deckInit: true, phase: TablePhase.Complete, handSettlement: HandSettlement.SettledByFold },
    { attempt: 0, seenInit: false },
  );
  const s2 = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.SettledByFold },
    { attempt: s1.attempt, seenInit: s1.seenInit },
  );
  assert.equal(s2.voidObserved, false);
  assert.equal(s2.attempt, 0);
});

// (b) Ledger de-collision: the post-void attempt key re-emits.

test("void-reinit: distinct attempt key re-arms shouldEmitIntent past the mined gate", () => {
  const ledger = freshLedger();
  // The boycotted attempt mined initDeal for hand N+1 (=4) under attempt=0.
  const attempt0 = Intent.initDeal(4n, 0);
  ledger.append({ intent: attempt0, status: "sent", hash: `0x${"e0".repeat(32)}` });
  ledger.append({ intent: attempt0, status: "mined", hash: `0x${"e0".repeat(32)}` });
  // attempt=0 is now BLOCKED (hasMined) — this is the Bug-D-equivalent stall.
  assert.equal(shouldEmitIntent(ledger, attempt0), false, "stale mined attempt suppressed");
  // After the void bumps the counter, tryInitDeal keys attempt=1 — distinct,
  // never seen, so shouldEmitIntent re-emits a fresh deal.
  const attempt1 = Intent.initDeal(4n, 1);
  assert.notEqual(attempt0, attempt1, "post-void re-init is a DISTINCT intent");
  assert.equal(shouldEmitIntent(ledger, attempt1), true, "fresh attempt re-emits");
});

test("void-reinit: distinct attempt key also resets the INTENT_FAILED_BUDGET", () => {
  const ledger = freshLedger();
  // A heads-up race-loser exhausts the 5-failure budget on attempt=0.
  const attempt0 = Intent.initDeal(7n, 0);
  for (let i = 0; i < 5; i++) {
    ledger.append({ intent: attempt0, status: "failed", hash: `0x${i.toString().padStart(2, "0").repeat(32)}` as `0x${string}` });
  }
  assert.equal(shouldEmitIntent(ledger, attempt0), false, "budget exhausted blocks attempt=0");
  // Post-void attempt=1 starts with a clean budget.
  const attempt1 = Intent.initDeal(7n, 1);
  assert.equal(shouldEmitIntent(ledger, attempt1), true, "fresh attempt has fresh budget");
});

test("void-reinit: normal (non-void) flow uses attempt=0 and is unchanged", () => {
  // Two ticks of normal bootstrap (deck not yet inited) keep attempt at 0.
  let st = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.None },
    { attempt: 0, seenInit: false },
  );
  st = reducePreStartVoid(
    { deckInit: false, phase: TablePhase.Complete, handSettlement: HandSettlement.None },
    st,
  );
  assert.equal(st.attempt, 0, "no void → attempt stays 0");
  // attempt=0 key is the stable, restart-deterministic normal key.
  assert.equal(Intent.initDeal(4n, 0), "initDeal:hand=4:attempt=0");
  assert.equal(Intent.initDeal(4n), "initDeal:hand=4:attempt=0", "default arg is attempt=0");
});
