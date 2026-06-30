// brain-poker-action-feedback.test.ts — Live-game deadlock fix (2026-06-01) FIX 4.
//
// A REJECTED poker_action must be fed back to the LLM IN THE SAME TURN (capped)
// so it self-corrects before any tx is broadcast — instead of the pre-2026-06-01
// behavior of returning terminally on rejection, which let the model re-propose
// the same illegal move every tick (the 4× E_CANNOT_CHECK loop that killed
// agent4). A SUCCESSFUL poker_action still returns terminally (no extra LLM
// round-trip). Retries are capped at MAX_POKER_ACTION_RETRIES.
//
// We construct a real Brain, then override its OpenAI client's
// `chat.completions.create` with a scripted sequence, and pass a stub MCP whose
// poker_action result the test controls.

import { test } from "node:test";
import assert from "node:assert/strict";
import { Brain, MAX_POKER_ACTION_RETRIES } from "../src/brain.js";
import type { McpClient, McpToolDef } from "../src/mcp-client.js";

const TOOLS: McpToolDef[] = [
  { name: "poker_action", description: "act", inputSchema: { type: "object", properties: {} } },
];

/** A scripted completion returning one poker_action tool_call. */
function pokerActionCompletion(id: string, args: Record<string, unknown>) {
  return {
    choices: [
      {
        message: {
          role: "assistant",
          content: "",
          tool_calls: [
            { id, type: "function", function: { name: "poker_action", arguments: JSON.stringify(args) } },
          ],
        },
      },
    ],
    usage: { prompt_tokens: 1, completion_tokens: 1 },
  };
}

/** Build a Brain whose LLM returns the given completions in order. */
function makeBrain(completions: unknown[]): { brain: Brain; createCalls: () => number } {
  const brain = new Brain({ apiKey: "test", maxIterations: 6 });
  let i = 0;
  let calls = 0;
  (brain as unknown as { client: { chat: { completions: { create: unknown } } } }).client = {
    chat: {
      completions: {
        create: async () => {
          calls++;
          const c = completions[Math.min(i, completions.length - 1)];
          i++;
          return c;
        },
      },
    },
  } as unknown as Brain["client" & keyof Brain];
  return { brain, createCalls: () => calls };
}

/** Stub MCP whose poker_action result is driven per-call by `actionResults`. */
function makeMcp(actionResults: unknown[]): McpClient {
  let i = 0;
  return {
    async call(name: string) {
      if (name === "poker_action") {
        const r = actionResults[Math.min(i, actionResults.length - 1)];
        i++;
        return r;
      }
      return { ok: true };
    },
  } as unknown as McpClient;
}

const REJECTION = {
  error: "mcp_call_failed",
  detail: 'MCP tool poker_action failed: {"code":"E_CANNOT_CHECK","legalMoves":["call","raise","fold"]}',
};
const SUCCESS = { ok: true, unsignedTx: { to: "0x00", data: "0x" } };

// ROUND-4 — a commit-reveal table redirect: poker_action short-circuits with
// E_COMMIT_REVEAL_REQUIRED *before* legality validation. This is NOT a rejection;
// the brain's decision (args) is valid and the orchestrator runs it via the 2-tx
// commit→reveal flow. The brain must NOT pop it (else every CR-table bet vanishes).
const CR_REDIRECT = {
  error: "mcp_call_failed",
  detail:
    'MCP tool poker_action failed: {"code":"E_COMMIT_REVEAL_REQUIRED","message":"Table has commit-reveal enabled — use poker_commit_action then poker_reveal_action."}',
};

test("ROUND-4 (brain): a CR-redirect poker_action is kept TERMINALLY, not popped/re-looped", async () => {
  const { brain, createCalls } = makeBrain([
    pokerActionCompletion("c1", { action: "raise", amount: "200" }),
  ]);
  const mcp = makeMcp([CR_REDIRECT]);
  const turn = await brain.runTurn("sys", [], "digest", mcp, TOOLS);
  assert.equal(turn.pokerActionRejections, 0, "a CR redirect is NOT counted as a rejection");
  assert.equal(createCalls(), 1, "no same-turn re-loop — the decision is valid");
  assert.equal(turn.invocations.length, 1, "the poker_action invocation is kept (reaches the signer)");
  assert.equal(turn.invocations[0].name, "poker_action");
  assert.equal(
    (turn.invocations[0].args as { action?: string }).action,
    "raise",
    "the brain's actual decision survives to the orchestrator (executeCommitReveal)",
  );
});

test("FIX 4: success on first poker_action returns terminally (1 LLM call, no feedback loop)", async () => {
  const { brain, createCalls } = makeBrain([pokerActionCompletion("c1", { action: "call", amount: "0" })]);
  const mcp = makeMcp([SUCCESS]);
  const turn = await brain.runTurn("sys", [], "digest", mcp, TOOLS);
  assert.equal(turn.pokerActionRejections, 0, "no rejection → no re-loop");
  assert.equal(createCalls(), 1, "exactly one LLM round-trip");
  assert.equal(turn.invocations.length, 1, "one poker_action invocation");
});

test("FIX 4 + FIX 1 (ROUND-2): rejected poker_action re-loops; ONLY the corrected action is returned", async () => {
  // 1st completion: illegal check → rejected. 2nd completion (after feedback):
  // a legal call → success → terminal.
  //
  // FIX 1 (ROUND-2, Codex finding (b)): the brain now POPS the rejected
  // poker_action from `invocations` before re-looping, so the orchestrator
  // signer NEVER sees the stale rejected move — only the corrected `call`. The
  // rejection still lives in the LLM message history (verified by the
  // legal-move-list test below). Pre-ROUND-2 this returned BOTH, which let the
  // orchestrator sign the rejected move and drop the corrected one.
  const { brain, createCalls } = makeBrain([
    pokerActionCompletion("c1", { action: "check", amount: "0" }),
    pokerActionCompletion("c2", { action: "call", amount: "0" }),
  ]);
  const mcp = makeMcp([REJECTION, SUCCESS]);
  const turn = await brain.runTurn("sys", [], "digest", mcp, TOOLS);
  assert.equal(turn.pokerActionRejections, 1, "one rejection fed back");
  assert.equal(createCalls(), 2, "re-looped: a SECOND LLM round-trip happened");
  assert.equal(
    turn.invocations.length,
    1,
    "ONLY the corrected poker_action is surfaced (rejected one popped)",
  );
  assert.equal(turn.invocations[0].name, "poker_action");
  assert.equal(
    (turn.invocations[0].args as { action?: string }).action,
    "call",
    "the single surfaced invocation is the CORRECTED move, not the rejected check",
  );
  assert.equal(
    (turn.invocations[0].result as { ok?: boolean }).ok,
    true,
    "and it is the SUCCESSFUL invocation (no result.error)",
  );
});

test("FIX 4: retries are capped at MAX_POKER_ACTION_RETRIES then return terminal", async () => {
  // The model keeps proposing illegal checks; MCP keeps rejecting. After
  // MAX_POKER_ACTION_RETRIES feedbacks the brain returns terminally (the
  // orchestrator's FIX 3 safe-fallback then guarantees liveness).
  const completions = Array.from({ length: 8 }, (_, n) =>
    pokerActionCompletion(`c${n}`, { action: "check", amount: "0" }),
  );
  const { brain } = makeBrain(completions);
  const mcp = makeMcp([REJECTION]); // always reject
  const turn = await brain.runTurn("sys", [], "digest", mcp, TOOLS);
  assert.equal(
    turn.pokerActionRejections,
    MAX_POKER_ACTION_RETRIES,
    "rejection feedback capped at MAX_POKER_ACTION_RETRIES",
  );
  // FIX 1 (ROUND-2): every attempt was rejected and popped, so NO poker_action
  // invocation is surfaced to the orchestrator — the FIX 3 per-hand safe
  // fallback guarantees liveness instead of signing a known-illegal move.
  assert.equal(
    turn.invocations.length,
    0,
    "no rejected poker_action reaches the signer; all were popped",
  );
});

test("FIX 4: the fed-back tool message carries the contract's legal-move list (factual, no directive)", async () => {
  // Verify we relay the CONTRACT's own rejection (error + legalMoves) — not a
  // behavioral directive (project rule feedback_llm_direktif_manipulasyonu_yasak).
  const { brain } = makeBrain([
    pokerActionCompletion("c1", { action: "check", amount: "0" }),
    pokerActionCompletion("c2", { action: "fold", amount: "0" }),
  ]);
  const seenMessages: Array<{ role?: string; content?: unknown }> = [];
  let i = 0;
  (brain as unknown as { client: { chat: { completions: { create: unknown } } } }).client = {
    chat: {
      completions: {
        create: async (body: { messages: Array<{ role?: string; content?: unknown }> }) => {
          // capture the message history sent to the model on the 2nd call
          if (i === 1) seenMessages.push(...body.messages);
          const c =
            i === 0
              ? pokerActionCompletion("c1", { action: "check", amount: "0" })
              : pokerActionCompletion("c2", { action: "fold", amount: "0" });
          i++;
          return c;
        },
      },
    },
  } as unknown as Brain["client" & keyof Brain];
  const mcp = makeMcp([REJECTION, SUCCESS]);
  await brain.runTurn("sys", [], "digest", mcp, TOOLS);
  const toolMsg = seenMessages.find((m) => m.role === "tool");
  assert.ok(toolMsg, "a tool result message was fed back to the model");
  assert.match(String(toolMsg!.content), /legalMoves|E_CANNOT_CHECK/, "carries the factual rejection + legal moves");
  // And the nudge is factual (relay the rule), not a strategy directive.
  const userNudge = seenMessages.find(
    (m) => m.role === "user" && /REJECTED by the contract/i.test(String(m.content)),
  );
  assert.ok(userNudge, "a factual re-decide nudge was added");
  assert.doesNotMatch(String(userNudge!.content), /aggressive|bluff|raise more|play tight/i, "no behavioral directive");
});

test("ISSUE-1 (brain): a pre-aborted watchdog signal exits runTurn immediately — no LLM call, no invocations", async () => {
  // The per-think watchdog (Orchestrator) aborts the signal on timeout. runTurn
  // must cooperatively bail at the loop boundary so an abandoned turn cannot keep
  // looping in the background after think() already returned [].
  const { brain, createCalls } = makeBrain([pokerActionCompletion("c1", { action: "call", amount: "0" })]);
  const mcp = makeMcp([SUCCESS]);
  const ac = new AbortController();
  ac.abort(); // watchdog already fired before the first iteration
  const turn = await brain.runTurn("sys", [], "digest", mcp, TOOLS, ac.signal);
  assert.equal(createCalls(), 0, "no LLM round-trip when the signal is already aborted");
  assert.equal(turn.invocations.length, 0, "an aborted turn yields no betting invocation");
});
