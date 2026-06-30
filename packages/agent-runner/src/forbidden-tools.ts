// Single source of truth for transport-owned MCP tools that the LLM brain must
// never invoke directly. Lives in its own leaf module to break the
// brain.ts ⇄ orchestrator.ts value-import cycle (ESM init-order hazard: a cyclic
// value binding could surface as `undefined` and silently disable the guard).
//
// Moved verbatim from orchestrator.ts (audit 2026-05-30 D4-C). ZERO behavior change.

/**
 * Transport-owned MCP tools that the brain MUST NOT call directly — these
 * belong to the state-machine / commit-reveal helper layer. If the LLM ever
 * returns one of these in a `think()` response, Orchestrator drops it before
 * broadcast. (Full rationale: see orchestrator.ts signer-boundary comment.)
 *
 * Codex Layer 3 audit fix (2026-05-25) — original rationale:
 * Without this guard the signer boundary executes raw transport tx's from the
 * brain, producing same-turn duplicate writes that the chain rejects with
 * E_NOT_CURRENT_ACTOR / NoCommitPending.
 */
export const LLM_FORBIDDEN_TRANSPORT_TOOLS: ReadonlySet<string> = new Set([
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
  // F-05 (2026-05-25) — permissionless timeout rescue belongs to the state
  // machine's tryExpireDeadlines, not to the brain. If the LLM started
  // broadcasting expire* tx mid-turn the state-driven precondition tracking
  // would be undermined.
  "poker_expire_action",
  "poker_expire_reveal",
  "poker_expire_shuffle",
  "poker_expire_decrypt",
  // ROUND-3 (2026-06-01, Codex round-2 finding B3) — the owner-share + decrypt
  // *arm* and owner-share *expire* tools are liveness rails owned by the state
  // machine's tryShowdownReveal / tryExpireDeadlines, NOT the brain. If the LLM
  // could call `poker_arm_*_deadline` it would start a 60s forfeit clock on an
  // honest opponent's hole/community card early → grief slash/void of live
  // players (LLM-manipulation surface; see feedback_llm_direktif_manipulasyonu).
  // `poker_expire_owner_share` was likewise missing from this set.
  "poker_arm_owner_share_deadline",
  "poker_arm_decrypt_deadline",
  "poker_expire_owner_share",
  // ROUND-4 (2026-06-01, round-3 internal-verify MEDIUM/B3) — three more
  // state-machine-owned WRITE tools that return a broadcastable unsignedTx and
  // were reachable by the brain. The brain's ONLY legitimate write is
  // poker_action; these are liveness/rescue rails driven by the state machine
  // (e.g. hand-state-machine.ts:1055 calls poker_report_shuffle_da_fault). Worst
  // case if the brain spams one is a contract-side revert that trips the
  // consecutive-failure rail — not fund loss — but they belong off the brain.
  "poker_report_shuffle_da_fault",
  "poker_expire_unseated",
  "poker_retry_tournament_finalize",
  // ──────────────────────────────────────────────────────────────────────────
  // BASE (non-poker) MCP tools — WALLET-DRAIN surface closure.
  // (Codex pre-mainnet review 2026-06-08; assessed + located in this repo.)
  //
  // agenticzk-mcp also exposes general-purpose "base" tools (Circle App Kit +
  // ERC-8004 job/identity). Of these, EXACTLY FOUR read PLAYER_PK from the MCP
  // server's OWN env (wallet-env.ts) and sign with the wallet key directly —
  // send_token + bridge_send (sign+broadcast) and nano_deposit + nano_pay (sign
  // an EIP-3009 / Gateway authorization). They do NOT return an unsignedTx, so
  // they BYPASS the agent-runner tx-whitelist (assertAllowedTx only guards the
  // runner's own signer path). A prompt-injected / manipulated brain calling
  // send_token(attacker, allUSDC) would drain the user's wallet straight past the
  // round-3 calldata guard. (The job_* tools below return unsignedTx — they do
  // NOT self-sign — but are forbidden anyway as defense-in-depth.)
  //
  // The poker agent's brain legitimately calls NONE of these — its only write is
  // poker_action, and every value movement it needs (entry-fee register, claim)
  // is a poker_* tool or the runner's own EIP-3009 path. So we forbid the WHOLE
  // base surface from the brain (defense-in-depth): brain.ts strips them from the
  // advertised menu AND hard-rejects any call. Direct agent-runner mcp.call()s
  // (e.g. smoke `balance`) are unaffected — this guard is brain-scoped only.
  //
  // 2026-06-09 — the MCP-layer hardening this note flagged as "tracked for owner
  // approval" is now DONE: the four self-signing money tools are OFF by default
  // in the MCP (ARCENT_ENABLE_MONEY_TOOLS, index.ts) and PLAYER_PK is stripped
  // from the MCP child env (mcp-client.ts). So a default poker clone exposes zero
  // PK-signing tools; this brain-scoped list remains as defense-in-depth, chiefly
  // for the deliberate ARCENT_ENABLE_MONEY_TOOLS=1 opt-in case.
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
]);
