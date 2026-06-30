// orchestrator-layer3-invariant.test.ts — Codex Layer 3 audit 2026-05-25 regression.
//
// The 21:00 R1/R2 incident proved that the LLM (with maxIterations=6) could
// legitimately return multiple poker_action invocations in one think() — the
// signer boundary was then dispatching them sequentially: the first landed,
// the rest hit E_NOT_CURRENT_ACTOR / NoCommitPending. The fix added two
// guards in orchestrator.think():
//   1. Drop any LLM_FORBIDDEN_TRANSPORT_TOOLS invocation (state-machine
//      territory; brain should never touch it).
//   2. Drop extra poker_action invocations after the first one is handled.
//
// These tests pin the invariants — a regression in the broadcast loop is
// caught even when an end-to-end smoke run happens to mask it (the original
// bug class is exactly that the loop *looks fine* until it doesn't).

import { test } from "node:test";
import assert from "node:assert/strict";

import {
  LLM_FORBIDDEN_TRANSPORT_TOOLS,
  layerThreeFilterInvocation,
} from "../src/orchestrator.js";

// -------------------------------------------------------------------------
// Invariant 1 — every transport-owned MCP tool is on the forbidden list.
// If a future MCP feature adds a new transport-owned tool the orchestrator
// MUST drop it; this list is the registry the broadcast loop consults.
// -------------------------------------------------------------------------

test("layer3: every state-machine-owned MCP tool is on the LLM forbidden list", () => {
  // Snapshot of every state-machine / commit-reveal owned tool as of 2026-05-25.
  // Adding a transport-owned MCP tool? Add it here AND to LLM_FORBIDDEN_TRANSPORT_TOOLS
  // in orchestrator.ts. The list is intentionally explicit (no glob) so a typo
  // or forgotten entry surfaces here, not in a midnight smoke run.
  const expectedForbidden = [
    "poker_commit_action",
    "poker_reveal_action",
    "poker_register_for_tournament",
    "poker_join_table",
    "poker_publish_session_pk",
    "poker_hand_start",
    "poker_shuffle_prove",
    "poker_decrypt_share",
    "poker_decrypt_batch",
    "poker_advance_phase",
    "poker_invoke_showdown",
    // F-05 (2026-05-25) — expire rescue tools are state-machine territory.
    "poker_expire_action",
    "poker_expire_reveal",
    "poker_expire_shuffle",
    "poker_expire_decrypt",
    // ROUND-3 (2026-06-01, Codex round-2 finding B3) — owner-share/decrypt ARM
    // + owner-share EXPIRE are liveness rails owned by tryShowdownReveal /
    // tryExpireDeadlines. If the brain could call an arm tool it would start a
    // 60s forfeit clock on an honest opponent's card early (grief surface).
    "poker_arm_owner_share_deadline",
    "poker_arm_decrypt_deadline",
    "poker_expire_owner_share",
    // ROUND-4 (2026-06-01, round-3 internal-verify B3) — more state-machine-owned
    // write/rescue tools that returned a broadcastable unsignedTx to the brain.
    "poker_report_shuffle_da_fault",
    "poker_expire_unseated",
    "poker_retry_tournament_finalize",
    // BASE (non-poker) MCP tools — wallet-drain surface (Codex pre-mainnet 2026-06-08).
    // The Circle App Kit / ERC-8004 money-movers sign+send with the MCP server's
    // PLAYER_PK, bypassing the agent-runner tx-whitelist; the poker brain needs
    // NONE of them, so the whole base surface is forbidden (defense-in-depth).
    "send_token",
    "bridge_send",
    "swap",
    "nano_pay",
    "nano_deposit",
    "job_create",
    "job_fund",
    "job_set_budget",
    "job_submit",
    "job_complete",
    "job_reject",
    "job_claim_refund",
    "job_status",
    "agent_register",
    "agent_validate",
    "agent_reputation",
    "balance",
  ];
  for (const name of expectedForbidden) {
    assert.equal(
      LLM_FORBIDDEN_TRANSPORT_TOOLS.has(name),
      true,
      `${name} should be on the LLM forbidden list (state-machine territory)`,
    );
  }
  assert.equal(
    LLM_FORBIDDEN_TRANSPORT_TOOLS.size,
    expectedForbidden.length,
    "no extra entries silently snuck onto the forbidden list",
  );
});

test("layer3: poker_action is NOT forbidden (brain's only legitimate tool)", () => {
  assert.equal(
    LLM_FORBIDDEN_TRANSPORT_TOOLS.has("poker_action"),
    false,
    "poker_action is the brain's ONE side-effect tool — never on the forbidden list",
  );
});

test("layer3: read-only state tools are NOT forbidden", () => {
  // The brain legitimately calls these every turn.
  for (const readOnly of [
    "poker_table_state",
    "poker_tournament_state",
    "poker_round_status",
    "poker_recover_card",
  ]) {
    assert.equal(
      LLM_FORBIDDEN_TRANSPORT_TOOLS.has(readOnly),
      false,
      `${readOnly} is a read-only state tool — brain must keep access`,
    );
  }
});

// -------------------------------------------------------------------------
// Invariant 2 — filter decision for each invocation type.
// -------------------------------------------------------------------------

test("layer3-filter: transport-owned tool is dropped with reason=transport-owned", () => {
  const dec = layerThreeFilterInvocation("poker_commit_action", {
    bettingActionHandled: false,
  });
  assert.deepEqual(dec, { drop: true, reason: "transport-owned" });
});

test("layer3-filter: every forbidden tool returns drop=transport-owned regardless of state", () => {
  for (const name of LLM_FORBIDDEN_TRANSPORT_TOOLS) {
    const dec = layerThreeFilterInvocation(name, { bettingActionHandled: false });
    assert.deepEqual(
      dec,
      { drop: true, reason: "transport-owned" },
      `${name} must be dropped before any state check`,
    );
    const dec2 = layerThreeFilterInvocation(name, { bettingActionHandled: true });
    assert.deepEqual(
      dec2,
      { drop: true, reason: "transport-owned" },
      `${name} drop is independent of bettingActionHandled`,
    );
  }
});

test("layer3-filter: first poker_action passes (drop=false)", () => {
  const dec = layerThreeFilterInvocation("poker_action", {
    bettingActionHandled: false,
  });
  assert.deepEqual(dec, { drop: false });
});

test("layer3-filter: second poker_action dropped with reason=extra-betting-action", () => {
  // The R1/R2 incident root cause: brain returns 2-6 poker_action invocations
  // from a single state digest. First one is the legitimate decision; extras
  // come from same-turn LLM iteration on its own prior tool_call result.
  const dec = layerThreeFilterInvocation("poker_action", {
    bettingActionHandled: true,
  });
  assert.deepEqual(dec, { drop: true, reason: "extra-betting-action" });
});

test("layer3-filter: read-only tools pass regardless of bettingActionHandled", () => {
  for (const name of ["poker_table_state", "poker_round_status", "poker_recover_card"]) {
    assert.deepEqual(
      layerThreeFilterInvocation(name, { bettingActionHandled: false }),
      { drop: false },
      `${name} when bettingActionHandled=false`,
    );
    assert.deepEqual(
      layerThreeFilterInvocation(name, { bettingActionHandled: true }),
      { drop: false },
      `${name} when bettingActionHandled=true`,
    );
  }
});

test("layer3-filter: simulating a 3-call think() yields exactly one broadcast", () => {
  // Brain returns [state-read, poker_action, poker_action, poker_action] in
  // one think(). Loop equivalent of orchestrator.think():
  const invocations = [
    "poker_table_state",
    "poker_action",
    "poker_action",
    "poker_action",
  ];
  let bettingActionHandled = false;
  const broadcasted: string[] = [];
  for (const name of invocations) {
    const dec = layerThreeFilterInvocation(name, { bettingActionHandled });
    if (dec.drop) continue;
    broadcasted.push(name);
    if (name === "poker_action") bettingActionHandled = true;
  }
  assert.deepEqual(
    broadcasted,
    ["poker_table_state", "poker_action"],
    "exactly one poker_action survives; reads pass; extras dropped",
  );
});

test("layer3-filter: 6-invocation worst-case (R2 reproduction) yields one bet broadcast", () => {
  // R2 log showed 3 ardışık tx FAIL in 41-108ms (LLM round-trip much slower
  // than that → must be same-turn). Reproduced here: brain returns 6
  // poker_action calls; loop must dispatch ONLY the first. The other 5 are
  // the bug-class the fix targets.
  const invocations = Array.from({ length: 6 }, () => "poker_action");
  let bettingActionHandled = false;
  const broadcasted: string[] = [];
  for (const name of invocations) {
    const dec = layerThreeFilterInvocation(name, { bettingActionHandled });
    if (dec.drop) continue;
    broadcasted.push(name);
    if (name === "poker_action") bettingActionHandled = true;
  }
  assert.equal(
    broadcasted.length,
    1,
    "out of 6 same-turn poker_action attempts, ONLY the first reaches the signer",
  );
});
