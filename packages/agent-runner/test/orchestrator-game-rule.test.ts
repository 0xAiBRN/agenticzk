// orchestrator-game-rule.test.ts — Live-game deadlock fix (2026-06-01) FIX 2/3.
//
// The exact regression for the live Hand-3 crash: a brain that proposes an
// ILLEGAL move (E_CANNOT_CHECK / E_NOT_CURRENT_ACTOR) must NOT trip the
// transport fatal rail (maxConsecutiveTxFailures). Those are decision-layer
// errors counted in a SEPARATE per-hand counter; only TRANSPORT failures (RPC
// down) trip the rail. Once the per-hand game-rule budget is exceeded, the
// orchestrator forces a deterministic SAFE fallback (check-if-legal-else-fold,
// NEVER auto-call) so the hand always advances regardless of brain quality.
//
// We drive `think()` directly with a stub brain + stub MCP wired through the
// commit-reveal interception path (betSystem set + commitRevealEnabled forced
// true), so no network is touched: poker_commit_action throws the classified
// error before any broadcast.

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  Orchestrator,
  type OrchestratorOpts,
  isCheckLegal,
  invocationRejected,
} from "../src/orchestrator.js";
import { isCommitRevealRedirect } from "../src/commit-reveal.js";
import type { StateDigest } from "../src/prompt.js";

const DUMMY_PK = ("0x" + "11".repeat(32)) as `0x${string}`;
const TOURNAMENT = ("0x" + "22".repeat(32)) as `0x${string}`;
const TABLE = ("0x" + "33".repeat(32)) as `0x${string}`;
const ADDR = "0x000000000000000000000000000000000000dEaD" as `0x${string}`;
const BET_SYSTEM = "0x00000000000000000000000000000000000Be751" as `0x${string}`;

const DIGEST: StateDigest = {
  agent: { id: "1", address: ADDR },
  table: {
    id: TABLE,
    yourSeat: 0,
    seats: [],
    round: { currentPlayerSeat: 0, highBet: "575", minRaiseAmount: "100", roundComplete: false },
  },
};

/** Stub brain that always proposes a single poker_action. */
function makeStubBrain(): OrchestratorOpts["brain"] {
  return {
    async runTurn() {
      return {
        finalText: "",
        invocations: [
          { name: "poker_action", args: { tableId: TABLE, action: "check", amount: "0" }, result: { ok: true } },
        ],
        iterations: 1,
        stoppedReason: "no_tool_calls" as const,
        noToolCallRetries: 0,
        pokerActionRejections: 0,
        usage: { promptTokens: 0, completionTokens: 0 },
      };
    },
    getUsage() {
      return { promptTokens: 0, completionTokens: 0 };
    },
  } as unknown as OrchestratorOpts["brain"];
}

type CommitImpl = (action: string) => unknown;

/** MCP stub. poker_commit_action delegates to `commitImpl` (may throw);
 *  poker_table_state returns a seat whose per-round currentBet the test sets. */
function makeStubMcp(commitImpl: CommitImpl, mySeatCurrentBet = "0") {
  return {
    async connect() {},
    async listTools() {
      return [];
    },
    async close() {},
    async call(name: string, args: Record<string, unknown>) {
      if (name === "poker_commit_action") return commitImpl(String(args.action));
      if (name === "poker_table_state") {
        return {
          seats: [{ player: ADDR, currentBet: mySeatCurrentBet }],
          round: { highBet: "575" },
        };
      }
      return { ok: true };
    },
  } as unknown as OrchestratorOpts["mcp"];
}

function makeOrch(opts: {
  commitImpl: CommitImpl;
  maxConsecutiveTxFailures?: number;
  maxGameRuleRejectionsPerHand?: number;
  mySeatCurrentBet?: string;
}): Orchestrator {
  const o = new Orchestrator({
    agentName: "test",
    agentAddress: ADDR,
    agentPk: DUMMY_PK,
    agentId: "1",
    tournamentId: TOURNAMENT,
    tableId: TABLE,
    mcp: makeStubMcp(opts.commitImpl, opts.mySeatCurrentBet),
    brain: makeStubBrain(),
    pollMs: 1,
    betSystem: BET_SYSTEM, // builds commitRevealCtx
    maxConsecutiveTxFailures: opts.maxConsecutiveTxFailures,
    maxGameRuleRejectionsPerHand: opts.maxGameRuleRejectionsPerHand,
    log: () => {},
  });
  // Force commit-reveal ON (readTable would otherwise set it from chain).
  (o as unknown as { currentCommitRevealEnabled: boolean }).currentCommitRevealEnabled = true;
  return o;
}

// -------------------------------------------------------------------------
// FIX 2 — game-rule rejections do NOT trip the fatal rail
// -------------------------------------------------------------------------

test("FIX 2: 5× game-rule rejection does NOT throw fatal (consecutiveTxFailures stays 0)", async () => {
  // The EXACT live bug: 5 illegal-check rejections in a row. With maxConsecutive
  // TxFailures=5 the OLD code threw fatal here. Now they route to the game-rule
  // counter and the agent survives.
  const orch = makeOrch({
    maxConsecutiveTxFailures: 5,
    maxGameRuleRejectionsPerHand: 100, // high so no safe-fallback this test
    commitImpl: () => {
      throw new Error('MCP tool poker_action failed: {"code":"E_CANNOT_CHECK","message":"Check illegal"}');
    },
  });
  for (let i = 0; i < 5; i++) {
    await orch.think(DIGEST); // must NOT throw
  }
  const c = orch.getCounters();
  assert.equal(c.consecutiveTxFailures, 0, "game-rule rejections never touched the transport rail");
  assert.equal(c.gameRuleRejectionCount, 5, "all 5 counted as game-rule rejections");
  assert.equal(c.gameRuleRejectionTotal, 5);
  assert.equal(orch.getMetrics().txFailures, 0, "no transport failures recorded");
});

test("FIX 2: 5× TRANSPORT failure DOES throw fatal", async () => {
  // Contrast: a genuinely-down RPC must still trip the fatal rail at the 5th.
  const orch = makeOrch({
    maxConsecutiveTxFailures: 5,
    maxGameRuleRejectionsPerHand: 100,
    commitImpl: () => {
      throw new Error("HttpRequestError: 503 Service Unavailable");
    },
  });
  await orch.think(DIGEST);
  await orch.think(DIGEST);
  await orch.think(DIGEST);
  await orch.think(DIGEST);
  await assert.rejects(() => orch.think(DIGEST), /tx broadcast hatası \(commit-reveal\)/);
  const c = orch.getCounters();
  assert.equal(c.gameRuleRejectionCount, 0, "transport failures are NOT game-rule");
  assert.ok(c.consecutiveTxFailures >= 5, "transport failures tripped the fatal rail");
});

test("getMetrics + getCounters expose gameRuleRejections, initially zero", () => {
  const orch = makeOrch({ commitImpl: () => ({ ok: true }) });
  assert.equal(orch.getMetrics().gameRuleRejections, 0);
  assert.equal(orch.getCounters().gameRuleRejectionCount, 0);
  assert.equal(orch.getCounters().gameRuleRejectionTotal, 0);
});

// -------------------------------------------------------------------------
// FIX 3 — per-hand budget → forced safe fallback (check-if-legal-else-fold)
// -------------------------------------------------------------------------

test("FIX 3: exceeding the budget forces a SAFE fallback — CHECK when check is legal, never call", async () => {
  // callAmount==0 (highBet 575 == mySeat.currentBet 575) → check is legal.
  const attempted: string[] = [];
  const orch = makeOrch({
    maxConsecutiveTxFailures: 100, // high so the fallback's own transport-fail won't kill us
    maxGameRuleRejectionsPerHand: 2,
    mySeatCurrentBet: "575", // == highBet → callAmount 0 → check legal
    commitImpl: (action) => {
      attempted.push(action);
      if (action === "check") {
        // brain's repeated illegal check (rule rejection)
        throw new Error('{"code":"E_CANNOT_CHECK"}');
      }
      // the forced safe-fallback's own action — make it a transport fail so no
      // network broadcast is attempted; we only assert WHICH action it chose.
      throw new Error("HttpRequestError: forced-no-network");
    },
  });
  // 3 ticks: rejections 1,2 (≤ budget), then 3rd EXCEEDS budget → safe fallback.
  await orch.think(DIGEST);
  await orch.think(DIGEST);
  await orch.think(DIGEST); // must NOT throw (fallback's transport-fail is well under 100)
  // The brain's action was always "check"; the fallback re-attempted "check"
  // (legal) — and NEVER "call".
  assert.ok(attempted.includes("check"), "fallback chose check when check is legal");
  assert.ok(!attempted.includes("call"), "NEVER auto-called on the player's behalf");
  assert.ok(orch.getCounters().gameRuleRejectionCount > 2, "budget was exceeded");
});

test("FIX 3: forced SAFE fallback FOLDS when a bet is outstanding (callAmount > 0)", async () => {
  // highBet 575, mySeat.currentBet 0 → callAmount 575 → check ILLEGAL → fold.
  const attempted: string[] = [];
  const orch = makeOrch({
    maxConsecutiveTxFailures: 100,
    maxGameRuleRejectionsPerHand: 1,
    mySeatCurrentBet: "0", // != highBet → callAmount 575 → check illegal → fold
    commitImpl: (action) => {
      attempted.push(action);
      if (action === "check") throw new Error('{"code":"E_CANNOT_CHECK"}');
      throw new Error("HttpRequestError: forced-no-network");
    },
  });
  await orch.think(DIGEST); // rejection 1 (== budget, not yet exceeded)
  await orch.think(DIGEST); // rejection 2 (> budget) → safe fallback
  assert.ok(attempted.includes("fold"), "fallback chose fold when a bet is outstanding");
  assert.ok(!attempted.includes("call"), "NEVER auto-called");
});

// -------------------------------------------------------------------------
// isCheckLegal — pure predicate
// -------------------------------------------------------------------------

test("isCheckLegal: callAmount==0 → true (no outstanding bet)", () => {
  assert.equal(isCheckLegal("575", "575"), true);
  assert.equal(isCheckLegal("0", "0"), true);
  assert.equal(isCheckLegal("100", "200"), true); // already over — still legal to check
});

test("isCheckLegal: callAmount>0 → false (must call/raise/fold)", () => {
  assert.equal(isCheckLegal("575", "0"), false);
  assert.equal(isCheckLegal("200", "100"), false);
});

test("isCheckLegal: missing/unparseable inputs → false (fold is the safe default)", () => {
  assert.equal(isCheckLegal(undefined, "0"), false);
  assert.equal(isCheckLegal("575", undefined), false);
  assert.equal(isCheckLegal("notanumber", "0"), false);
});

// -------------------------------------------------------------------------
// Blocker 4 (ROUND-2, Codex finding (b)) — rejected-then-corrected poker_action
// through Orchestrator.think() proving ONLY the corrected action is signed.
// -------------------------------------------------------------------------

/** Stub brain returning a caller-supplied invocation list (verbatim). */
function makeBrainWithInvocations(
  invocations: Array<{ name: string; args: Record<string, unknown>; result: unknown }>,
): OrchestratorOpts["brain"] {
  return {
    async runTurn() {
      return {
        finalText: "",
        invocations,
        iterations: 1,
        stoppedReason: "no_tool_calls" as const,
        noToolCallRetries: 0,
        pokerActionRejections: 0,
        usage: { promptTokens: 0, completionTokens: 0 },
      };
    },
    getUsage() {
      return { promptTokens: 0, completionTokens: 0 };
    },
  } as unknown as OrchestratorOpts["brain"];
}

function makeOrchWithBrain(
  brain: OrchestratorOpts["brain"],
  commitImpl: CommitImpl,
): Orchestrator {
  const o = new Orchestrator({
    agentName: "test",
    agentAddress: ADDR,
    agentPk: DUMMY_PK,
    agentId: "1",
    tournamentId: TOURNAMENT,
    tableId: TABLE,
    mcp: makeStubMcp(commitImpl, "0"),
    brain,
    pollMs: 1,
    betSystem: BET_SYSTEM,
    maxConsecutiveTxFailures: 100,
    maxGameRuleRejectionsPerHand: 100,
    log: () => {},
  });
  (o as unknown as { currentCommitRevealEnabled: boolean }).currentCommitRevealEnabled = true;
  return o;
}

test("Blocker 4: real-brain shape (only corrected action surfaced) → commit-reveal signs the CORRECTED move", async () => {
  // This is what the patched brain.ts now returns: the rejected `check` was
  // popped, so ONLY the corrected `call` reaches the orchestrator. The
  // orchestrator must run commit-reveal on `call` — the move that was actually
  // chosen — not on a stale rejected check.
  const signed: string[] = [];
  const brain = makeBrainWithInvocations([
    { name: "poker_action", args: { tableId: TABLE, action: "call", amount: "0" }, result: { ok: true } },
  ]);
  const orch = makeOrchWithBrain(brain, (action) => {
    signed.push(action);
    // Build a minimal commit response so commit-reveal would proceed; we only
    // care WHICH action reached poker_commit_action. Throw a transport-fail
    // AFTER recording so no network broadcast is attempted.
    throw new Error("HttpRequestError: forced-no-network (recorded action)");
  });
  await orch.think(DIGEST);
  assert.deepEqual(signed, ["call"], "commit-reveal received exactly the corrected action");
  assert.ok(!signed.includes("check"), "the rejected check was never signed");
});

test("Blocker 4: defense-in-depth — a rejected poker_action that still reaches think() is NEVER signed; the corrected same-turn action is", async () => {
  // Belt-and-suspenders: even if a rejected poker_action (result.error present)
  // somehow appears in turn.invocations BEFORE the corrected one, the
  // orchestrator's invocationRejected() guard must skip it WITHOUT consuming the
  // same-turn betting slot, so the corrected action still reaches the signer.
  const signed: string[] = [];
  const brain = makeBrainWithInvocations([
    // rejected first (carries result.error) — must be skipped
    {
      name: "poker_action",
      args: { tableId: TABLE, action: "check", amount: "0" },
      result: { error: "mcp_call_failed", detail: "E_CANNOT_CHECK" },
    },
    // corrected second — must be the one signed
    { name: "poker_action", args: { tableId: TABLE, action: "call", amount: "0" }, result: { ok: true } },
  ]);
  const orch = makeOrchWithBrain(brain, (action) => {
    signed.push(action);
    throw new Error("HttpRequestError: forced-no-network (recorded action)");
  });
  await orch.think(DIGEST);
  assert.deepEqual(signed, ["call"], "ONLY the corrected action was signed");
  assert.ok(!signed.includes("check"), "the rejected check (result.error) was skipped, never signed");
});

test("Blocker 4: a SINGLE successful poker_action is unaffected; two SUCCESSFUL ones still drop the extra", async () => {
  // Preserve the genuine same-turn duplicate-bet guard: two SUCCESSFUL
  // poker_actions in one turn → only the first is signed.
  const signed: string[] = [];
  const brain = makeBrainWithInvocations([
    { name: "poker_action", args: { tableId: TABLE, action: "call", amount: "0" }, result: { ok: true } },
    { name: "poker_action", args: { tableId: TABLE, action: "raise", amount: "200" }, result: { ok: true } },
  ]);
  const orch = makeOrchWithBrain(brain, (action) => {
    signed.push(action);
    throw new Error("HttpRequestError: forced-no-network (recorded action)");
  });
  await orch.think(DIGEST);
  assert.deepEqual(signed, ["call"], "only the FIRST successful poker_action signed; extra dropped");
});

// -------------------------------------------------------------------------
// ROUND-4 (2026-06-01) — commit-reveal REDIRECT must NOT be treated as a
// rejection. Production tables run setCommitReveal(true); the MCP poker_action
// short-circuits with E_COMMIT_REVEAL_REQUIRED and the brain wraps the thrown
// isError as {error:"mcp_call_failed", detail:<...E_COMMIT_REVEAL_REQUIRED...>}.
// Round-1/2's rejection-pop logic wrongly dropped EVERY betting decision on a
// CR table; this restores the correct flow (decision → executeCommitReveal).
// -------------------------------------------------------------------------

test("ROUND-4: a commit-reveal REDIRECT poker_action IS signed (not dropped) — CR-table betting works", async () => {
  const signed: string[] = [];
  const brain = makeBrainWithInvocations([
    {
      name: "poker_action",
      args: { tableId: TABLE, action: "raise", amount: "200" },
      // The exact shape brain.ts produces when mcp.call throws on the MCP
      // isError result for a CR-enabled table.
      result: {
        error: "mcp_call_failed",
        detail: JSON.stringify({
          code: "E_COMMIT_REVEAL_REQUIRED",
          message: "Table has commit-reveal enabled — use poker_commit_action then poker_reveal_action.",
        }),
      },
    },
  ]);
  const orch = makeOrchWithBrain(brain, (action) => {
    signed.push(action);
    throw new Error("HttpRequestError: forced-no-network (recorded action)");
  });
  await orch.think(DIGEST);
  assert.deepEqual(
    signed,
    ["raise"],
    "the CR-redirect decision reached the signer (executeCommitReveal), was NOT dropped as a rejection",
  );
});

test("ROUND-4 unit: invocationRejected — CR redirect → false, genuine rejection → true, success → false", () => {
  assert.equal(
    invocationRejected({
      name: "poker_action",
      args: {},
      result: { error: "mcp_call_failed", detail: JSON.stringify({ code: "E_COMMIT_REVEAL_REQUIRED" }) },
    }),
    false,
    "E_COMMIT_REVEAL_REQUIRED is a redirect, not a rejection",
  );
  assert.equal(
    invocationRejected({
      name: "poker_action",
      args: {},
      result: { error: "mcp_call_failed", detail: "E_CANNOT_CHECK" },
    }),
    true,
    "a genuine illegal-move error IS a rejection",
  );
  assert.equal(
    invocationRejected({ name: "poker_action", args: {}, result: { ok: true } }),
    false,
    "a successful invocation is not a rejection",
  );
});

test("ROUND-4 unit: isCommitRevealRedirect detects the code in detail OR anywhere in the result", () => {
  assert.equal(
    isCommitRevealRedirect({ error: "mcp_call_failed", detail: JSON.stringify({ code: "E_COMMIT_REVEAL_REQUIRED" }) }),
    true,
  );
  assert.equal(
    isCommitRevealRedirect({ error: "E_COMMIT_REVEAL_REQUIRED" }),
    true,
    "code carried directly in error is also detected",
  );
  assert.equal(isCommitRevealRedirect({ error: "mcp_call_failed", detail: "E_CANNOT_CHECK" }), false);
  assert.equal(isCommitRevealRedirect({ ok: true }), false, "no error → not a redirect");
  assert.equal(isCommitRevealRedirect(null), false);
});
