// tx-whitelist-gate-integration.test.ts — Gate-1 send-path integration
// (audit 2026-05-30 D3 / V6 MEDIUM-2).
//
// tx-whitelist.test.ts already pins the PURE builder + assertAllowedTx. V6
// MEDIUM-2 flagged the missing INTEGRATION proof: that a poisoned unsigned-tx
// (attacker `to`) produced by the brain loop is actually REFUSED on the real
// orchestrator send path, and that the rejection routes through the
// consecutive-failure machinery to halt the agent (not loop forever).
//
// This drives the REAL Orchestrator.run() loop (same stub-loop pattern as
// orchestrator-counters.test.ts) with a stub MCP (Running tournament) + a stub
// brain that returns an invocation carrying an unsignedTx to an UN-whitelisted
// address. With allowedTargets armed + maxConsecutiveTxFailures=1, Gate-1 must
// reject it and throw the "whitelist-reddi" halt.
import { test } from "node:test";
import assert from "node:assert/strict";
import { getAddress } from "viem";
import { Orchestrator, type OrchestratorOpts } from "../src/orchestrator.js";

const DUMMY_PK = ("0x" + "11".repeat(32)) as `0x${string}`;
const TOURNAMENT = ("0x" + "22".repeat(32)) as `0x${string}`;
const TABLE = ("0x" + "33".repeat(32)) as `0x${string}`;
const ADDR = "0x000000000000000000000000000000000000dEaD" as `0x${string}`;

const BET = getAddress("0x00000000000000000000000000000000000000B1");
const ATTACKER = getAddress("0x00000000000000000000000000000000DeaDBeeF");

/** Running tournament + a non-actionable table (so the loop falls to think()). */
function makeStubMcp() {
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
            handNumber: 1,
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

/** A stub brain whose runTurn returns one invocation carrying `result`. */
function makeStubBrain(invName: string, result: unknown): OrchestratorOpts["brain"] {
  return {
    async runTurn() {
      return {
        finalText: "",
        invocations: [{ name: invName, args: {}, result }],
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

function makeOrch(opts: {
  brain: OrchestratorOpts["brain"];
  allowedTargets?: ReadonlySet<`0x${string}`>;
  maxConsecutiveTxFailures?: number;
}): Orchestrator {
  const o = new Orchestrator({
    agentName: "gate-test",
    agentAddress: ADDR,
    agentPk: DUMMY_PK,
    agentId: "1",
    tournamentId: TOURNAMENT,
    tableId: TABLE,
    mcp: makeStubMcp(),
    brain: opts.brain,
    pollMs: 1,
    maxTurns: 1, // single turn — first poll forces shouldThink
    maxConsecutiveTxFailures: opts.maxConsecutiveTxFailures ?? 1,
    log: () => {},
    allowedTargets: opts.allowedTargets,
  });
  // Bypass boot() network calls (listTools/connect). No state-machine injected,
  // so the loop skips the state-machine tick and falls straight to think().
  const self = o as unknown as { boot: () => Promise<void> };
  self.boot = async () => {};
  return o;
}

test("Gate-1: brain-produced unsignedTx to an UN-whitelisted `to` halts the agent", async () => {
  // Non-forbidden, non-poker_action tool name → reaches the Gate-1 rawTxs path.
  const brain = makeStubBrain("poker_claim_payout", {
    unsignedTx: { to: ATTACKER, value: "0", data: "0x" },
  });
  const orch = makeOrch({
    brain,
    allowedTargets: new Set([BET]), // attacker NOT in the whitelist
    maxConsecutiveTxFailures: 1,
  });
  await assert.rejects(() => orch.run(), /whitelist-reddi|compromised MCP child/);
});

test("Gate-1: allowedTargets UNSET → no-op (legacy path, attacker tx not gate-rejected)", async () => {
  // With no whitelist the gate is a no-op; the tx is NOT dropped by Gate-1. It
  // would proceed to the signer (which we don't reach here because run() ends
  // after one turn). The point: an unset whitelist does NOT spuriously halt —
  // run() resolves without the whitelist-reddi throw.
  const brain = makeStubBrain("poker_claim_payout", {
    unsignedTx: { to: ATTACKER, value: "0", data: "0x" },
  });
  // No allowedTargets → Gate-1 pushes the tx through; the send attempt will
  // fail on the throwaway client, but that is the legacy tx-FAIL path, not a
  // whitelist halt. maxConsecutiveTxFailures high so a single send-fail (if
  // reached) does not throw.
  const orch = makeOrch({ brain, maxConsecutiveTxFailures: 99 });
  await orch.run(); // resolves — NO whitelist-reddi throw
});
