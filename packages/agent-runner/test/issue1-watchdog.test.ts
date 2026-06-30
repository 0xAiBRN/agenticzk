// issue1-watchdog.test.ts — ISSUE-1 (2026-06-02 round-4 re-smoke agent freeze).
// The freeze cause: mcp.call (read tools during think) had no per-call timeout
// and think() had no per-turn watchdog, so a stalled Arc RPC plane froze agent3
// ~10 min. Fix: env-tunable timeouts + a per-think AbortController watchdog +
// cooperative cancel inside brain.runTurn. These unit tests pin the config layer
// + the cooperative-exit; the abort INTEGRATION is exercised by the live re-smoke.

import { test } from "node:test";
import assert from "node:assert/strict";

import { Orchestrator, resolveThinkTimeoutMs, type OrchestratorOpts } from "../src/orchestrator.js";
import {
  resolveMcpCallTimeoutMs,
  MCP_PROOF_TOOLS,
  DEFAULT_MCP_CALL_TIMEOUT_MS,
  DEFAULT_MCP_PROOF_TIMEOUT_MS,
} from "../src/mcp-client.js";
import type { StateDigest } from "../src/prompt.js";

function withEnv(key: string, val: string | undefined, fn: () => void) {
  const prev = process.env[key];
  if (val === undefined) delete process.env[key];
  else process.env[key] = val;
  try {
    fn();
  } finally {
    if (prev === undefined) delete process.env[key];
    else process.env[key] = prev;
  }
}

test("resolveThinkTimeoutMs: default 60s when unset", () => {
  withEnv("THINK_TIMEOUT_MS", undefined, () => {
    assert.equal(resolveThinkTimeoutMs(), 60_000);
  });
});

test("resolveThinkTimeoutMs: honours a positive env override", () => {
  withEnv("THINK_TIMEOUT_MS", "45000", () => {
    assert.equal(resolveThinkTimeoutMs(), 45_000);
  });
});

test("resolveThinkTimeoutMs: NaN / zero / negative → default (never disables the watchdog)", () => {
  withEnv("THINK_TIMEOUT_MS", "nope", () => assert.equal(resolveThinkTimeoutMs(), 60_000));
  withEnv("THINK_TIMEOUT_MS", "0", () => assert.equal(resolveThinkTimeoutMs(), 60_000));
  withEnv("THINK_TIMEOUT_MS", "-5", () => assert.equal(resolveThinkTimeoutMs(), 60_000));
});

test("resolveMcpCallTimeoutMs: default 15s when unset (well under the 60s SDK default)", () => {
  withEnv("MCP_CALL_TIMEOUT_MS", undefined, () => {
    assert.equal(resolveMcpCallTimeoutMs(), 15_000);
  });
});

test("resolveMcpCallTimeoutMs: positive override + NaN/zero/negative → default", () => {
  withEnv("MCP_CALL_TIMEOUT_MS", "8000", () => assert.equal(resolveMcpCallTimeoutMs(), 8_000));
  withEnv("MCP_CALL_TIMEOUT_MS", "", () => assert.equal(resolveMcpCallTimeoutMs(), 15_000));
  withEnv("MCP_CALL_TIMEOUT_MS", "0", () => assert.equal(resolveMcpCallTimeoutMs(), 15_000));
  withEnv("MCP_CALL_TIMEOUT_MS", "-1", () => assert.equal(resolveMcpCallTimeoutMs(), 15_000));
});

// ---- ROUND-5 B1 (Codex): tool-aware timeout — proof tools must NOT inherit the
//      short read ceiling, or a legitimate ~20s snarkjs proof is false-aborted
//      and the shuffle void/deadlock path re-opens. (Uses the env param so the
//      cases are hermetic — no process.env mutation.)

test("B1: a proof tool gets the LONG budget even with MCP_CALL_TIMEOUT_MS unset (the regression)", () => {
  // The exact round-5 failure config: read ceiling unset → would have been 15s
  // globally; a proof tool must still get 120s, never 15s.
  assert.equal(
    resolveMcpCallTimeoutMs("poker_shuffle_prove", {} as NodeJS.ProcessEnv),
    DEFAULT_MCP_PROOF_TIMEOUT_MS,
  );
  assert.notEqual(
    resolveMcpCallTimeoutMs("poker_shuffle_prove", {} as NodeJS.ProcessEnv),
    DEFAULT_MCP_CALL_TIMEOUT_MS,
  );
});

test("B1: EVERY proof tool gets the long budget; a read tool gets the short one", () => {
  for (const t of MCP_PROOF_TOOLS) {
    assert.equal(
      resolveMcpCallTimeoutMs(t, {} as NodeJS.ProcessEnv),
      DEFAULT_MCP_PROOF_TIMEOUT_MS,
      `${t} must use the proof budget`,
    );
  }
  // a read/decision tool + the no-arg legacy call both stay on the short ceiling
  assert.equal(resolveMcpCallTimeoutMs("poker_table_state", {} as NodeJS.ProcessEnv), 15_000);
  assert.equal(resolveMcpCallTimeoutMs(undefined, {} as NodeJS.ProcessEnv), 15_000);
});

test("B1: proof tools honour MCP_PROOF_CALL_TIMEOUT_MS, NOT MCP_CALL_TIMEOUT_MS", () => {
  // MCP_CALL_TIMEOUT_MS tightens reads but must NOT shorten a proof tool.
  assert.equal(
    resolveMcpCallTimeoutMs("poker_decrypt_share", { MCP_CALL_TIMEOUT_MS: "5000" } as NodeJS.ProcessEnv),
    DEFAULT_MCP_PROOF_TIMEOUT_MS,
    "tightening the read ceiling must not touch the proof budget",
  );
  // the dedicated proof env override DOES apply
  assert.equal(
    resolveMcpCallTimeoutMs("poker_decrypt_share", { MCP_PROOF_CALL_TIMEOUT_MS: "90000" } as NodeJS.ProcessEnv),
    90_000,
  );
  // proof override NaN/empty/zero → proof default (never disabled)
  assert.equal(
    resolveMcpCallTimeoutMs("poker_shuffle_prove", { MCP_PROOF_CALL_TIMEOUT_MS: "" } as NodeJS.ProcessEnv),
    DEFAULT_MCP_PROOF_TIMEOUT_MS,
  );
});

// ---- ROUND-5 (both reviews): the actual think() watchdog RACE behaviour. The
//      config resolvers above are necessary but not the load-bearing fix; this
//      drives a slow brain.runTurn against a tiny THINK_TIMEOUT and asserts the
//      watchdog wins → invocations=[] + counter bumped + agent NOT killed.

const DUMMY_PK = ("0x" + "11".repeat(32)) as `0x${string}`;
const ADDR = "0x000000000000000000000000000000000000dEaD" as `0x${string}`;

/** Orchestrator with a brain whose runTurn hangs (resolves only on abort, via an
 *  unref'd timer so it can never wedge the test). think() is called directly. */
function makeWatchdogOrch(): Orchestrator {
  const brain = {
    // A genuinely stuck turn: resolves only via an unref'd long timer so it can
    // never wedge the test. It deliberately does NOT resolve synchronously on
    // abort — the real brain's cooperative exit is ASYNC (the in-flight LLM/MCP
    // call rejects on a later microtask), so the watchdog's synchronous
    // resolve(THINK_WATCHDOG) is what actually wins the race in production.
    runTurn: () =>
      new Promise((resolve) => {
        const t = setTimeout(
          () => resolve({ finalText: "late", invocations: [], iterations: 1, noToolCallRetries: 0, stoppedReason: "no_tool_calls", pokerActionRejections: 0, usage: {} }),
          5_000,
        );
        if (typeof (t as { unref?: () => void }).unref === "function") (t as { unref: () => void }).unref();
      }),
  } as unknown as OrchestratorOpts["brain"];

  return new Orchestrator({
    agentName: "watchdog-test",
    agentAddress: ADDR,
    agentPk: DUMMY_PK,
    agentId: "1",
    tournamentId: ("0x" + "22".repeat(32)) as `0x${string}`,
    tableId: ("0x" + "33".repeat(32)) as `0x${string}`,
    mcp: {} as OrchestratorOpts["mcp"],
    brain,
    pollMs: 1,
    maxTurns: 1,
    log: () => {},
  });
}

test("ISSUE-1 watchdog RACE: a hung brain turn is abandoned → [] + counter bumped, agent survives", async () => {
  const prev = process.env.THINK_TIMEOUT_MS;
  process.env.THINK_TIMEOUT_MS = "50"; // tiny ceiling so the watchdog wins fast
  try {
    const orch = makeWatchdogOrch();
    const digest: StateDigest = { agent: { id: "1", address: ADDR } };
    const t0 = Date.now();
    const result = await orch.think(digest);
    const elapsed = Date.now() - t0;

    assert.deepEqual(result, [], "watchdog fired → no invocations (next tick re-reads state)");
    assert.ok(elapsed < 2_000, `think returned at the watchdog, not the 5s brain (was ${elapsed}ms)`);
    // The freeze guard fired and is observable (round-5 should-fix).
    assert.equal(orch.getMetrics().thinkWatchdogFires, 1, "watchdog fire surfaced in getMetrics");
    // Agent is NOT killed: the watchdog path does not touch phantom/failure rails.
    assert.equal(orch.getMetrics().phantomMoves, 0, "watchdog is not a phantom move");
    assert.equal(orch.getCounters().smTotalFailures, 0, "watchdog does not count as a fatal failure");
  } finally {
    if (prev === undefined) delete process.env.THINK_TIMEOUT_MS;
    else process.env.THINK_TIMEOUT_MS = prev;
  }
});
