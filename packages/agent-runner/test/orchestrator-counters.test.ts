// orchestrator-counters.test.ts — Fix A regression (audit 2026-05-30).
//
// Two bugs shared one field (`smFailedCount`):
//   A1 — `consecutiveTxFailures` built up via the out.success===false path
//        (not the catch path, so smFailedCount stayed 0) was NEVER reset on a
//        hand transition because the old gate keyed only on smFailedCount>0 →
//        the next single revert could trip maxConsecutiveTxFailures spuriously.
//   A2 — the hard "stuck agent" limit compared the per-hand soft counter, which
//        resets every hand → it could never reach 10× → dead code; a genuinely
//        stuck-across-hands agent was never caught.
//
// Fix: split into per-hand SOFT `smFailedCount` (reset on transition) + global
// HARD `smTotalFailures` (never reset, feeds the hard limit). These tests drive
// the real run() loop with a stub MCP + stub state-machine and assert the split
// via getCounters().
import { test } from "node:test";
import assert from "node:assert/strict";
import { Orchestrator, type OrchestratorOpts } from "../src/orchestrator.js";

// A throwaway but VALID secp256k1 key — makeClients() only derives an address
// (no network at construction); the loop is driven entirely by the stub mcp.
const DUMMY_PK = ("0x" + "11".repeat(32)) as `0x${string}`;
const TOURNAMENT = ("0x" + "22".repeat(32)) as `0x${string}`;
const TABLE = ("0x" + "33".repeat(32)) as `0x${string}`;
const ADDR = "0x000000000000000000000000000000000000dEaD" as `0x${string}`;

/** A stub state-machine `tick()` whose behaviour the test controls per call. */
type TickFn = () => Promise<{
  acted: boolean;
  success?: boolean;
  brainTurn?: boolean;
  label?: string;
  commitRevealEnabled?: boolean;
  benign?: boolean;
}>;

/** Build a stub mcp.call that returns a Running tournament + a table whose
 *  handNumber is read live from `handRef` (so the test can bump it). */
function makeStubMcp(handRef: { n: number }) {
  return {
    async connect() {},
    async listTools() {
      return [];
    },
    async close() {},
    async call(name: string) {
      if (name === "poker_tournament_state") {
        return { ok: true, phase: "Running", registered: 1, maxPlayers: 8, roster: [] };
      }
      if (name === "poker_table_state") {
        return {
          seats: [],
          activeSeats: [],
          round: null,
          table: {
            phaseName: "PreFlop",
            handNumber: handRef.n,
            smallBlind: "1",
            bigBlind: "2",
            dealerButton: 0,
            currentActor: 0,
            occupiedCount: 1,
          },
          pot: "0",
          commitRevealEnabled: false,
        };
      }
      return { ok: true };
    },
  } as unknown as OrchestratorOpts["mcp"];
}

function makeOrch(opts: {
  handRef: { n: number };
  tick: TickFn;
  maxTurns: number;
  maxConsecutiveTxFailures?: number;
}): Orchestrator {
  const o = new Orchestrator({
    agentName: "test",
    agentAddress: ADDR,
    agentPk: DUMMY_PK,
    agentId: "1",
    tournamentId: TOURNAMENT,
    tableId: TABLE,
    mcp: makeStubMcp(opts.handRef),
    brain: {} as OrchestratorOpts["brain"],
    pollMs: 1, // tiny — keep the loop fast
    maxTurns: opts.maxTurns,
    maxConsecutiveTxFailures: opts.maxConsecutiveTxFailures,
    log: () => {},
  });
  // Inject a stub state-machine (boot() would normally build the real one only
  // when contract envs are set; here we bypass boot() and set it directly).
  const self = o as unknown as {
    boot: () => Promise<void>;
    stateMachine: { tick: TickFn };
  };
  self.boot = async () => {};
  self.stateMachine = { tick: opts.tick };
  return o;
}

test("Fix A2: smTotalFailures accumulates across hands and trips the hard limit", async () => {
  // maxConsecutiveTxFailures=1 → hardLimit = 1*10 = 10. tick() always throws,
  // and we bump the hand every tick so smFailedCount keeps resetting to 0 — the
  // OLD code would never trip the hard limit. The global counter must.
  const handRef = { n: 1 };
  let calls = 0;
  const orch = makeOrch({
    handRef,
    maxTurns: 100,
    maxConsecutiveTxFailures: 1,
    tick: async () => {
      calls++;
      handRef.n++; // new hand every tick → per-hand counter resets
      throw new Error("synthetic stuck");
    },
  });
  await assert.rejects(() => orch.run(), /agent stuck — \d+ cumulative state-machine errors/);
  const c = orch.getCounters();
  assert.ok(c.smTotalFailures >= 10, `global counter reached hard limit (was ${c.smTotalFailures})`);
  assert.ok(calls >= 10, "tick threw enough times to trip the global rail");
});

test("Fix A1: consecutiveTxFailures (via out.success===false) resets on hand transition", async () => {
  // tick returns acted:true, success:false a few times (bumps consecutiveTx
  // Failures + txFailureCount, NOT smFailedCount), then the hand bumps. With the
  // widened reset gate, consecutiveTxFailures must drop to 0 even though
  // smFailedCount was always 0.
  const handRef = { n: 1 };
  let step = 0;
  const orch = makeOrch({
    handRef,
    maxTurns: 6,
    maxConsecutiveTxFailures: 10, // high so the soft threshold never throws
    tick: async () => {
      step++;
      if (step <= 2) {
        // same hand — accumulate consecutiveTxFailures via success:false
        return { acted: true, success: false, label: "shuffle-FAILED-soft" };
      }
      if (step === 3) {
        handRef.n = 2; // hand transition on the next loop read
      }
      // after transition: a clean declined tick (no failure)
      return { acted: false, brainTurn: false };
    },
  });
  await orch.run();
  const c = orch.getCounters();
  assert.equal(c.consecutiveTxFailures, 0, "per-hand consecutiveTxFailures reset on transition");
  assert.equal(c.smFailedCount, 0, "smFailedCount untouched by the success:false path");
});

test("getCounters exposes both per-hand and global fields, initially zero", () => {
  const orch = makeOrch({ handRef: { n: 1 }, maxTurns: 1, tick: async () => ({ acted: false }) });
  const c = orch.getCounters();
  assert.equal(c.smFailedCount, 0);
  assert.equal(c.smTotalFailures, 0);
  assert.equal(c.smBenignCount, 0);
  assert.equal(c.consecutiveTxFailures, 0);
  assert.equal(c.gameRuleRejectionCount, 0);
  assert.equal(c.gameRuleRejectionTotal, 0);
});

// -------------------------------------------------------------------------
// #45 (derin audit 2026-06-04) — BENIGN multi-agent races (emit() tags
// out.benign) must stay OFF both fatal rails. Production agent2 died after 55
// CUMULATIVE benign ticks (ShareThresholdNotMet / Already* / redirects) that
// were counted as genuine stuck failures. These tests pin that a benign storm
// never trips the stuck rail or the transport rail.
// -------------------------------------------------------------------------

test("#45: a benign-race storm NEVER feeds smTotalFailures (the stuck rail)", async () => {
  // 40 benign success:false ticks in the SAME hand. hardLimit = 1*10 = 10.
  // Pre-fix every one bumped smTotalFailures → fatal at 10. Post-fix they go to
  // smBenignCount and the agent survives all 40.
  const handRef = { n: 1 };
  let calls = 0;
  const orch = makeOrch({
    handRef,
    maxTurns: 40,
    maxConsecutiveTxFailures: 1, // hardLimit 10, transport threshold 1
    tick: async () => {
      calls++;
      // emit() would tag this benign (e.g. ShareThresholdNotMet race).
      return { acted: true, success: false, label: "decryptCommunity-FAILED", benign: true };
    },
  });
  await orch.run(); // must NOT reject
  const c = orch.getCounters();
  assert.equal(c.smTotalFailures, 0, "benign races never reach the stuck rail");
  assert.equal(c.consecutiveTxFailures, 0, "benign races never reach the transport rail");
  assert.ok(c.smBenignCount >= 40, `benign telemetry counted them (was ${c.smBenignCount})`);
  assert.ok(calls >= 40, "the agent survived the full benign storm");
});

test("#45: a GENUINE (non-benign) revert storm STILL trips the stuck rail", async () => {
  // Same shape but benign:false → the rail must remain live (we only excluded
  // the KNOWN benign set; genuine stuck failures still kill the agent).
  const handRef = { n: 1 };
  const orch = makeOrch({
    handRef,
    maxTurns: 100,
    maxConsecutiveTxFailures: 1,
    tick: async () => {
      handRef.n++; // bump hand so only the GLOBAL rail can catch it
      return { acted: true, success: false, label: "initDeal-FAILED", benign: false };
    },
  });
  await assert.rejects(() => orch.run(), /cumulative state-machine errors|state-machine revert/);
  assert.equal(orch.getCounters().smBenignCount, 0, "no benign ticks in a genuine storm");
});

test("#45: a THROWN benign error (catch path) also stays off the stuck rail", async () => {
  // The rarer thrown path: tick() throws with a benign message → isBenignSmError
  // keeps it off smTotalFailures. A thrown GENUINE message would still count.
  const handRef = { n: 1 };
  let calls = 0;
  const orch = makeOrch({
    handRef,
    maxTurns: 40,
    maxConsecutiveTxFailures: 1,
    tick: async () => {
      calls++;
      throw new Error("execution reverted: ShareThresholdNotMet(3, 1, 3)");
    },
  });
  await orch.run(); // must NOT reject — benign thrown errors are survived
  const c = orch.getCounters();
  assert.equal(c.smTotalFailures, 0, "thrown benign races stay off the stuck rail");
  assert.ok(c.smBenignCount >= 40, "thrown benign counted in telemetry");
  assert.ok(calls >= 40, "agent survived the thrown benign storm");
});

test("FIX 2/3: gameRuleRejectionCount resets on hand transition; total is preserved", async () => {
  // Seed the per-hand game-rule counter (as if the brain proposed illegal moves
  // in hand 1), then bump the hand and confirm the per-hand counter resets to 0
  // while the cumulative total survives (mirrors the smFailedCount/total split).
  const handRef = { n: 1 };
  let step = 0;
  const orch = makeOrch({
    handRef,
    maxTurns: 6,
    maxConsecutiveTxFailures: 10,
    tick: async () => {
      step++;
      if (step === 1) {
        // simulate game-rule rejections accumulated this hand
        const self = orch as unknown as {
          gameRuleRejectionCount: number;
          gameRuleRejectionTotal: number;
        };
        self.gameRuleRejectionCount = 7;
        self.gameRuleRejectionTotal = 7;
      }
      if (step === 2) handRef.n = 2; // hand transition on next read
      return { acted: false, brainTurn: false };
    },
  });
  await orch.run();
  const c = orch.getCounters();
  assert.equal(c.gameRuleRejectionCount, 0, "per-hand game-rule counter reset on transition");
  assert.equal(c.gameRuleRejectionTotal, 7, "cumulative total preserved across hands");
});
