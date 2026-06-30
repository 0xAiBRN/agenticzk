// community-boycott-deadlock.test.ts — ROUND-2 shuffle-reset-deadlock fix,
// Codex blocker 5 + finding (e).
//
// THE DEADLOCK: N=4 hand, one roster member dies before submitting a COMMUNITY
// share (N-of-N threshold). The runtime EXPIRES armed decrypt deadlines but
// nothing ARMED them, so every honest survivor waits forever — the hand never
// reaches showdown, the tournament never finalizes, funds lock.
//
// THE FIX (runtime-only, owner decision = VOID via the existing contract path):
//   1. hand-state-machine Section 3.5 ARMS the decrypt deadline once a card has
//      been stuck below threshold for the grace window (poker_arm_decrypt_deadline
//      → DecryptSystem.armDecryptDeadline).
//   2. once the 60s window elapses, Section 4 EXPIRES it (poker_expire_decrypt →
//      DecryptSystem.expireDecrypt → _slashBoycotters → TableSystem.voidHand:
//      refund honest seats, forfeit the boycotter, eliminate after 3 timeouts).
//
// We prove the full runtime decision chain (real probe readers + real predicates
// + real Intent keys + a real ledger) against a mocked multicall that returns the
// boycott state, then the post-arm state. The on-chain void itself is contract-
// owned (Codex independently confirmed expireDecrypt → voidHand exists); this
// file proves the runtime ARMS then EXPIRES, which is the gap Codex flagged.

import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

import { AgentTxLedger, Intent, shouldEmitIntent } from "../src/agent-tx-ledger.js";
import {
  probeCardShares,
  probeCardDeadlines,
  type CardShareStatus,
} from "../src/chain-state-probe.js";
import {
  shouldArmDecryptDeadline,
  shouldExpireDecrypt,
} from "../src/expire-rules.js";
import {
  communityThreshold,
  communityIdxsForPhase,
  resolveArmGraceBlocks,
  DEFAULT_ARM_GRACE_BLOCKS,
  MAX_ARM_GRACE_BLOCKS,
} from "../src/hand-state-machine.js";
import { TablePhase } from "../src/chain-state-probe.js";

const TABLE_ID = `0x${"cc".repeat(32)}` as `0x${string}`;
const DECRYPT_ADDR = `0x${"11".repeat(20)}` as `0x${string}`;

function freshLedger() {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "cboyc-"));
  return new AgentTxLedger({ baseDir: base, agentSlot: 1, tableId: TABLE_ID });
}

// Roles: 0=Unused 1=Hole 2=Burn 3=Community.
type CardSpec = {
  cardIdx: number;
  role: number;
  shareCount: number;
  revealed: boolean;
  decryptDeadline: bigint;
};

/**
 * Mock publicClient.multicall. probeCardShares issues 8 reads per card in this
 * order: cardRoleOf, shareCount, revealed, ownerShareSubmitted, holeOwnerOf,
 * ownerShareDeadline, ownerShareForfeited, decryptDeadline. probeCardDeadlines
 * issues 2 reads per card: decryptDeadline, revealed. We detect which by the
 * contracts-per-card ratio and emit the matching flat array from `byIdx`.
 */
function makeMulticallClient(specs: CardSpec[]) {
  const byIdx = new Map(specs.map((s) => [s.cardIdx, s]));
  return {
    async multicall({ contracts }: { contracts: Array<{ args: readonly unknown[] }> }) {
      // Recover the requested cardIdx order from the args (each read carries
      // [tableId, cardIdx, ...]).
      const idxs: number[] = [];
      for (const c of contracts) {
        const ci = Number(c.args[1]);
        if (idxs[idxs.length - 1] !== ci) idxs.push(ci);
      }
      const readsPerCard = contracts.length / idxs.length;
      const out: unknown[] = [];
      for (const ci of idxs) {
        const s = byIdx.get(ci)!;
        if (readsPerCard === 8) {
          // probeCardShares order
          out.push(
            s.role, // cardRoleOf
            s.shareCount, // shareCount
            s.revealed, // revealed
            false, // ownerShareSubmitted
            `0x${"00".repeat(20)}`, // holeOwnerOf
            0n, // ownerShareDeadline
            false, // ownerShareForfeited
            s.decryptDeadline, // decryptDeadline
          );
        } else if (readsPerCard === 2) {
          // probeCardDeadlines order: decryptDeadline, revealed
          out.push(s.decryptDeadline, s.revealed);
        } else {
          throw new Error(`unexpected readsPerCard=${readsPerCard}`);
        }
      }
      return out;
    },
  } as unknown as Parameters<typeof probeCardShares>[0];
}

// N=4: baseHole = 8. Flop community slots = 9, 10, 11.
const N = 4;
const FLOP_IDXS = communityIdxsForPhase(TablePhase.Flop, N); // [9, 10, 11]

test("blocker 5: setup sanity — N=4 flop community indexes are 9,10,11", () => {
  assert.deepEqual(FLOP_IDXS, [9, 10, 11]);
  assert.equal(communityThreshold(N), 4, "community threshold is N");
});

test("blocker 5: community card stuck at N-1 → ARM decision fires (grace elapsed)", async () => {
  // Card 9 has 3/4 shares: A1,A2,A3 submitted, A4 died. deadline not yet armed.
  const client = makeMulticallClient([
    { cardIdx: 9, role: 3, shareCount: 3, revealed: false, decryptDeadline: 0n },
    { cardIdx: 10, role: 3, shareCount: 4, revealed: true, decryptDeadline: 0n },
    { cardIdx: 11, role: 3, shareCount: 4, revealed: true, decryptDeadline: 0n },
  ]);
  const statuses = await probeCardShares(client, { decryptSystem: DECRYPT_ADDR }, TABLE_ID, FLOP_IDXS);

  const stuck = statuses.find((c) => c.cardIdx === 9)!;
  const armDec = shouldArmDecryptDeadline(
    {
      role: stuck.role,
      shareCount: stuck.shareCount,
      revealed: stuck.revealed,
      decryptDeadline: stuck.decryptDeadline,
    },
    communityThreshold(N),
    /* graceElapsed */ true,
  );
  assert.deepEqual(armDec, { broadcast: true }, "stuck community card → arm");

  // The two completed cards must NOT arm.
  for (const ci of [10, 11]) {
    const c = statuses.find((x) => x.cardIdx === ci)!;
    const d = shouldArmDecryptDeadline(
      { role: c.role, shareCount: c.shareCount, revealed: c.revealed, decryptDeadline: c.decryptDeadline },
      communityThreshold(N),
      true,
    );
    assert.equal(d.broadcast, false, `completed card ${ci} must not arm`);
  }
});

test("blocker 5: grace gate holds back the arm until enough blocks elapse", () => {
  // Mirror the state-machine grace bookkeeping: first-seen block + grace blocks.
  const card = { role: 3, shareCount: 3, revealed: false, decryptDeadline: 0n };
  const threshold = communityThreshold(N);
  const firstSeenBlock = 100n;
  const graceBlocks = 5n;

  // tick at block 102 → only 2 blocks elapsed → grace NOT met → no arm.
  const earlyGrace = 102n - firstSeenBlock >= graceBlocks;
  assert.deepEqual(shouldArmDecryptDeadline(card, threshold, earlyGrace), {
    broadcast: false,
    reason: "grace-not-elapsed",
  });

  // tick at block 105 → 5 blocks elapsed → grace met → arm.
  const lateGrace = 105n - firstSeenBlock >= graceBlocks;
  assert.deepEqual(shouldArmDecryptDeadline(card, threshold, lateGrace), { broadcast: true });
});

test("blocker 5: ARM intent passes a fresh ledger, then dedupes its own re-broadcast", () => {
  const ledger = freshLedger();
  const handNumber = 7n;
  const armIntent = Intent.armDecryptDeadline(handNumber, 9);
  assert.equal(shouldEmitIntent(ledger, armIntent), true, "first arm emits");

  // Record the arm as sent; a re-tick in the same hand must NOT re-broadcast.
  ledger.append({ intent: armIntent, status: "sent", hash: `0x${"ab".repeat(32)}` });
  assert.equal(shouldEmitIntent(ledger, armIntent), false, "ledger dedupes our own arm re-broadcast");
  ledger.close();
});

test("blocker 5: after ARM lands, the deadline is read armed and EXPIRE fires once elapsed", async () => {
  // Post-arm chain state: card 9 now has decryptDeadline=1000 (armed), still 3/4.
  const client = makeMulticallClient([
    { cardIdx: 9, role: 3, shareCount: 3, revealed: false, decryptDeadline: 1000n },
    { cardIdx: 10, role: 3, shareCount: 4, revealed: true, decryptDeadline: 0n },
    { cardIdx: 11, role: 3, shareCount: 4, revealed: true, decryptDeadline: 0n },
  ]);
  const rows = await probeCardDeadlines(client, { decryptSystem: DECRYPT_ADDR }, TABLE_ID, FLOP_IDXS);
  const stuck = rows.find((r) => r.cardIdx === 9)!;
  assert.equal(stuck.deadline, 1000n, "deadline read back armed");

  // Before the window elapses (now=500 < 1000) → no expire.
  assert.deepEqual(shouldExpireDecrypt(stuck, 500n), {
    broadcast: false,
    reason: "deadline-not-expired",
  });

  // After the window (now=2000 >= 1000) → EXPIRE (drives expireDecrypt → void).
  assert.deepEqual(shouldExpireDecrypt(stuck, 2000n), { broadcast: true });
});

test("blocker 5: EXPIRE intent is deadline-keyed (re-arm in a later hand emits fresh)", () => {
  const ledger = freshLedger();
  const expireIntent = Intent.expireDecrypt(7n, 9, 1000n);
  assert.equal(shouldEmitIntent(ledger, expireIntent), true, "first expire emits");
  ledger.append({ intent: expireIntent, status: "mined", hash: `0x${"cd".repeat(32)}` });
  assert.equal(shouldEmitIntent(ledger, expireIntent), false, "same deadline does not replay");

  // A different hand / re-armed deadline gets a distinct key → emits again.
  assert.equal(
    shouldEmitIntent(ledger, Intent.expireDecrypt(8n, 9, 5000n)),
    true,
    "fresh hand + fresh deadline re-arms cleanly",
  );
  ledger.close();
});

test("blocker 5: full arm→expire SEQUENCE resolves the boycott (no infinite wait)", async () => {
  // Drive the two passes in order against evolving chain state, proving the
  // table is rescued: ARM emitted (tick 1), then EXPIRE emitted (tick 2). The
  // expireDecrypt tx is the one that voids the hand on-chain.
  const ledger = freshLedger();
  const handNumber = 7n;
  const threshold = communityThreshold(N);

  // --- TICK 1: card stuck, no deadline, grace elapsed → ARM ---
  const armClient = makeMulticallClient([
    { cardIdx: 9, role: 3, shareCount: 3, revealed: false, decryptDeadline: 0n },
  ]);
  const armStatuses = await probeCardShares(armClient, { decryptSystem: DECRYPT_ADDR }, TABLE_ID, [9]);
  const c1 = armStatuses[0];
  const armDec = shouldArmDecryptDeadline(
    { role: c1.role, shareCount: c1.shareCount, revealed: c1.revealed, decryptDeadline: c1.decryptDeadline },
    threshold,
    true,
  );
  assert.equal(armDec.broadcast, true, "tick 1 arms the stuck card");
  const armIntent = Intent.armDecryptDeadline(handNumber, 9);
  assert.equal(shouldEmitIntent(ledger, armIntent), true);
  ledger.append({ intent: armIntent, status: "mined", hash: `0x${"a1".repeat(32)}` });

  // --- TICK 2: deadline now armed + elapsed → EXPIRE (void path) ---
  const expClient = makeMulticallClient([
    { cardIdx: 9, role: 3, shareCount: 3, revealed: false, decryptDeadline: 1000n },
  ]);
  const expRows = await probeCardDeadlines(expClient, { decryptSystem: DECRYPT_ADDR }, TABLE_ID, [9]);
  const r1 = expRows[0];
  const expDec = shouldExpireDecrypt(r1, 2000n);
  assert.equal(expDec.broadcast, true, "tick 2 expires the armed-and-elapsed deadline");
  const expireIntent = Intent.expireDecrypt(handNumber, 9, r1.deadline);
  assert.equal(shouldEmitIntent(ledger, expireIntent), true, "expire emits (distinct from arm)");

  // Sequence sanity: the arm intent and the expire intent are DISTINCT keys, so
  // both fire in their respective ticks (no collision suppressing the rescue).
  assert.notEqual(armIntent, expireIntent);
  ledger.close();
});

test("blocker 5: a healthy community card (all N shares) never arms or expires", async () => {
  const client = makeMulticallClient([
    { cardIdx: 9, role: 3, shareCount: 4, revealed: true, decryptDeadline: 0n },
  ]);
  const statuses = await probeCardShares(client, { decryptSystem: DECRYPT_ADDR }, TABLE_ID, [9]);
  const c = statuses[0] as CardShareStatus;
  assert.deepEqual(
    shouldArmDecryptDeadline(
      { role: c.role, shareCount: c.shareCount, revealed: c.revealed, decryptDeadline: c.decryptDeadline },
      communityThreshold(N),
      true,
    ),
    { broadcast: false, reason: "card-already-revealed" },
    "completed card is never armed (no false void)",
  );
});

// -------------------------------------------------------------------------
// ROUND-4 (2026-06-01, round-3 internal-verify LOW) — resolveArmGraceBlocks:
// shared, NaN/negative-guarded, AND upper-clamped so an operator misconfig
// cannot defer the arm past the hand window (crashed-player lock-forever).
// -------------------------------------------------------------------------

test("resolveArmGraceBlocks: default when env unset", () => {
  assert.equal(resolveArmGraceBlocks(undefined), BigInt(DEFAULT_ARM_GRACE_BLOCKS));
});

test("resolveArmGraceBlocks: honours a sane in-range value", () => {
  assert.equal(resolveArmGraceBlocks("25"), 25n);
});

test("resolveArmGraceBlocks: clamps a huge misconfig to MAX (no lock-forever)", () => {
  assert.equal(resolveArmGraceBlocks("1000000"), BigInt(MAX_ARM_GRACE_BLOCKS));
  assert.equal(resolveArmGraceBlocks(String(MAX_ARM_GRACE_BLOCKS + 1)), BigInt(MAX_ARM_GRACE_BLOCKS));
});

test("resolveArmGraceBlocks: NaN / negative → safe default", () => {
  assert.equal(resolveArmGraceBlocks("not-a-number"), BigInt(DEFAULT_ARM_GRACE_BLOCKS));
  assert.equal(resolveArmGraceBlocks("-5"), BigInt(DEFAULT_ARM_GRACE_BLOCKS));
});

test("resolveArmGraceBlocks: zero is allowed (arm immediately, opt-out of grace)", () => {
  assert.equal(resolveArmGraceBlocks("0"), 0n);
});

test("resolveArmGraceBlocks: fractional env truncates (no BigInt RangeError every tick)", () => {
  // BigInt(15.9) throws RangeError — would propagate to the fatal failure counter
  // on every Showdown tick. Math.trunc makes it safe.
  assert.equal(resolveArmGraceBlocks("15.9"), 15n);
  assert.equal(resolveArmGraceBlocks("30.5"), 30n);
  assert.equal(resolveArmGraceBlocks("0.2"), 0n);
  assert.equal(resolveArmGraceBlocks("61.5"), BigInt(MAX_ARM_GRACE_BLOCKS));
});

test("resolveArmGraceBlocks: empty / whitespace env → default (NOT 0)", () => {
  // Number("")===0 would silently disable the grace → over-aggressive forfeit.
  assert.equal(resolveArmGraceBlocks(""), BigInt(DEFAULT_ARM_GRACE_BLOCKS));
  assert.equal(resolveArmGraceBlocks("   "), BigInt(DEFAULT_ARM_GRACE_BLOCKS));
});
