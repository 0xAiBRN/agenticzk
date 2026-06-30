// brain-advertised-tools.test.ts — #2 quick-win (2026-06-04, MCP tool-surface
// design §2b). The brain's advertised tool menu must EXCLUDE the transport-owned
// tools it may never call, so the LLM never sees — and never wastefully re-tries
// — a tool that would only be dropped post-hoc ("advertise-then-drop" → "don't
// advertise"). poker_action (the one legitimate write) must stay advertised.

import { test } from "node:test";
import assert from "node:assert/strict";

import { advertisableToolDefs } from "../src/brain.js";
import { LLM_FORBIDDEN_TRANSPORT_TOOLS } from "../src/forbidden-tools.js";
import type { McpToolDef } from "../src/mcp-client.js";

const def = (name: string): McpToolDef => ({ name }) as McpToolDef;

test("advertisableToolDefs: drops forbidden transport tools from the menu", () => {
  const defs = [
    def("poker_action"),
    def("poker_table_state"),
    def("poker_commit_action"), // forbidden (transport-owned)
    def("poker_decrypt_share"), // forbidden
    def("poker_expire_action"), // forbidden
  ];
  const out = advertisableToolDefs(defs).map((d) => d.name);
  assert.deepEqual(out, ["poker_action", "poker_table_state"], "only non-forbidden tools are advertised");
});

test("advertisableToolDefs: keeps poker_action (the brain's one legitimate write)", () => {
  assert.ok(!LLM_FORBIDDEN_TRANSPORT_TOOLS.has("poker_action"), "poker_action must NOT be on the forbidden list");
  assert.deepEqual(advertisableToolDefs([def("poker_action")]).map((d) => d.name), ["poker_action"]);
});

test("advertisableToolDefs: the base MCP wallet-drain tools are forbidden + dropped (Codex 2026-06-08)", () => {
  // The Circle App Kit + ERC-8004 base tools sign+send with the MCP server's
  // PLAYER_PK, bypassing the agent-runner tx-whitelist — the brain must never
  // see them. Pin the money-movers so a future MCP tool addition can't silently
  // re-expose a wallet-drain path to a prompt-injected brain.
  for (const name of [
    "send_token",
    "bridge_send",
    "nano_pay",
    "nano_deposit",
    "job_create",
    "job_fund",
    "job_set_budget",
  ]) {
    assert.ok(LLM_FORBIDDEN_TRANSPORT_TOOLS.has(name), `${name} (money-mover) must be forbidden`);
  }
  // ...and they never reach the advertised menu.
  const menu = [def("poker_action"), def("send_token"), def("bridge_send"), def("nano_pay")];
  assert.deepEqual(
    advertisableToolDefs(menu).map((d) => d.name),
    ["poker_action"],
    "no base money-mover is advertised to the brain",
  );
});

test("advertisableToolDefs: every forbidden tool is excluded; a clean menu passes through unchanged", () => {
  // A menu of ONLY forbidden tools advertises nothing.
  const allForbidden = [...LLM_FORBIDDEN_TRANSPORT_TOOLS].map(def);
  assert.deepEqual(advertisableToolDefs(allForbidden), [], "all-forbidden menu → empty advertised set");

  // A menu with no forbidden tools is returned intact (same names, same order).
  const clean = [def("poker_action"), def("poker_table_state"), def("poker_hole_cards")];
  assert.deepEqual(
    advertisableToolDefs(clean).map((d) => d.name),
    ["poker_action", "poker_table_state", "poker_hole_cards"],
    "a clean menu is untouched",
  );
});
