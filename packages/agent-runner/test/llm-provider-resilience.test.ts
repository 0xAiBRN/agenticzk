// llm-provider-resilience.test.ts — #1 fix (2026-06-04, MEMORY open-item #1).
// A TRANSIENT LLM-provider error (OpenRouter `400 Provider returned error`, a
// 5xx, a timeout) must SKIP the decision turn, not kill the agent process. The
// live regression: smoke-v3-allinfix run-2 agent1 died on a transient 400 at
// think turn=447 (the tournament only finalized by luck — 3 survivors + the
// liveness rail). These tests pin (A) the pure classifier and (B) think()'s
// skip-vs-fatal behaviour, mirroring issue1-watchdog.test.ts's direct-think()
// harness. No RPC / network — fully hermetic.

import { test } from "node:test";
import assert from "node:assert/strict";

import { Orchestrator, type OrchestratorOpts } from "../src/orchestrator.js";
import { isTransientLlmProviderError } from "../src/llm-transient.js";
import type { StateDigest } from "../src/prompt.js";
import type { BrainTurnResult } from "../src/brain.js";

const DUMMY_PK = ("0x" + "11".repeat(32)) as `0x${string}`;
const ADDR = "0x000000000000000000000000000000000000dEaD" as `0x${string}`;
const DIGEST: StateDigest = { agent: { id: "1", address: ADDR } };

function err400Provider(): Error {
  // The exact shape the OpenAI SDK throws for an OpenRouter upstream failure:
  // status 400, message begins "400 Provider returned error".
  return Object.assign(new Error("400 Provider returned error"), { status: 400 });
}

function okTurn(): BrainTurnResult {
  // A clean, side-effect-free successful turn (no tool calls, non-phantom
  // stoppedReason so it doesn't trip the phantom-move rail).
  return {
    finalText: "ok",
    invocations: [],
    iterations: 1,
    noToolCallRetries: 0,
    stoppedReason: "completed",
    pokerActionRejections: 0,
    usage: {},
  } as unknown as BrainTurnResult;
}

/** Orchestrator with a brain whose runTurn behaviour is supplied per-call.
 *  think() is invoked directly (no run loop). Mirrors issue1-watchdog.test.ts. */
function makeOrch(runTurn: () => Promise<BrainTurnResult>): Orchestrator {
  const brain = { runTurn } as unknown as OrchestratorOpts["brain"];
  return new Orchestrator({
    agentName: "llm-resilience-test",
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

// ──────────────────────────────────────────────────────────────────────────
// Part A — pure classifier (isTransientLlmProviderError)
// ──────────────────────────────────────────────────────────────────────────

test("classifier: OpenRouter `400 Provider returned error` is TRANSIENT (the #1 bug)", () => {
  assert.equal(isTransientLlmProviderError(err400Provider()), true);
});

test("classifier: a GENUINE validation 400 is NOT transient (our bug must surface)", () => {
  const bug = Object.assign(new Error("400 model `foo` is not a valid model id"), { status: 400 });
  assert.equal(isTransientLlmProviderError(bug), false);
});

test("classifier (L5): a STATUS-LESS provider error is transient (HTTP 200 + body marker)", () => {
  // Some SDK/transport variants surface the upstream failure without a `.status`
  // (e.g. 200 + `{error:{message:"Provider returned error"}}`). Pre-L5 the
  // status===400 gate dropped this → think() threw → agent died.
  const noStatusMsg = new Error("Provider returned error");
  assert.equal(isTransientLlmProviderError(noStatusMsg), true);
  const noStatusNested = Object.assign(new Error("request failed"), {
    error: { message: "Provider returned error" },
  });
  assert.equal(isTransientLlmProviderError(noStatusNested), true);
});

test("classifier: 408/429/5xx statuses are transient", () => {
  for (const s of [408, 429, 500, 502, 503, 504]) {
    assert.equal(
      isTransientLlmProviderError(Object.assign(new Error(`${s} upstream`), { status: s })),
      true,
      `status ${s} should be transient`,
    );
  }
});

test("classifier: timeout / network faults are transient", () => {
  assert.equal(isTransientLlmProviderError(new Error("Request timed out.")), true);
  assert.equal(isTransientLlmProviderError(new Error("ECONNRESET socket hang up")), true);
  assert.equal(isTransientLlmProviderError(new Error("fetch failed")), true);
});

test("classifier: malformed / empty completion is transient", () => {
  assert.equal(isTransientLlmProviderError(new Error("malformed completion: empty choices")), true);
});

test("classifier: a programming error (TypeError) is NOT transient", () => {
  assert.equal(isTransientLlmProviderError(new TypeError("cannot read properties of undefined")), false);
});

test("classifier: non-Error values are NOT transient", () => {
  assert.equal(isTransientLlmProviderError("400 Provider returned error"), false);
  assert.equal(isTransientLlmProviderError(undefined), false);
  assert.equal(isTransientLlmProviderError(null), false);
});

// ──────────────────────────────────────────────────────────────────────────
// Part B — think() skip-and-continue (not fatal)
// ──────────────────────────────────────────────────────────────────────────

test("#1 fix: a transient 400 SKIPS the turn (returns []) — agent survives", async () => {
  const orch = makeOrch(async () => {
    throw err400Provider();
  });
  const result = await orch.think(DIGEST);
  assert.deepEqual(result, [], "transient provider error → no invocations (turn skipped, next tick re-reads)");
  assert.equal(orch.getCounters().llmProviderFailureCount, 1, "consecutive streak counter bumped");
  assert.equal(orch.getMetrics().llmProviderFailures, 1, "cumulative metric surfaced");
});

test("#1 fix: think() throws ONLY after maxConsecutiveLlmFailures in a row (default 8)", async () => {
  const orch = makeOrch(async () => {
    throw err400Provider();
  });
  // Calls 1..7 are survived (skip); the 8th hits the threshold → fatal.
  for (let i = 1; i <= 7; i++) {
    const r = await orch.think(DIGEST);
    assert.deepEqual(r, [], `call ${i} skipped (still under the threshold)`);
    assert.equal(orch.getCounters().llmProviderFailureCount, i, `streak == ${i}`);
  }
  await assert.rejects(
    () => orch.think(DIGEST),
    /maxConsecutiveLlmFailures=8/,
    "the 8th consecutive transient error is fatal (genuinely-down provider)",
  );
});

test("#1 fix: a SUCCESSFUL turn resets the streak (a blip is not a sustained outage)", async () => {
  let calls = 0;
  const orch = makeOrch(async () => {
    calls++;
    if (calls <= 3) throw err400Provider();
    return okTurn();
  });
  for (let i = 1; i <= 3; i++) await orch.think(DIGEST);
  assert.equal(orch.getCounters().llmProviderFailureCount, 3, "3 consecutive failures accrued");
  await orch.think(DIGEST); // success
  assert.equal(orch.getCounters().llmProviderFailureCount, 0, "streak reset to 0 on a successful turn");
  // Cumulative total never resets — telemetry must remember the 3 blips.
  assert.equal(orch.getMetrics().llmProviderFailures, 3, "cumulative total is preserved across the reset");
});

test("#1 fix: a NON-transient error (TypeError) is NOT swallowed — surfaces immediately", async () => {
  const orch = makeOrch(async () => {
    throw new TypeError("real programming bug");
  });
  await assert.rejects(() => orch.think(DIGEST), /real programming bug/, "a genuine bug must surface, not skip");
  assert.equal(orch.getCounters().llmProviderFailureCount, 0, "a non-transient error does not touch the streak");
});
