// LLM brain — OpenRouter + tool-calling loop. Code-default model =
// Claude Haiku 4.5 (DEFAULT_BRAIN_MODEL fallback); smoke + production set the
// real model via the BRAIN_MODEL env var (smoke pins deepseek-v4-flash). The
// end user picks their own model — this file hardcodes nothing user-facing.
//
// Flow per turn:
//   1. Convert MCP tool defs → OpenAI tools format.
//   2. Push state-digest user message; call chat.completions with tools.
//   3. If model returns tool_calls, dispatch them through McpClient and feed
//      the JSON result back as a "tool" message; loop until model stops calling
//      tools or the iteration cap is hit.
//   4. Tool calls that produce unsignedTx/unsignedTxs are NOT broadcast here —
//      we return them so the orchestrator can sign + send them with the agent
//      wallet. This keeps brain.ts pure (no chain side-effects).
import OpenAI from "openai";
import type { McpClient, McpToolDef } from "./mcp-client.js";
import { LLM_FORBIDDEN_TRANSPORT_TOOLS } from "./forbidden-tools.js";
import { isCommitRevealRedirect } from "./commit-reveal.js";

/**
 * R-F3.18 fix (Codex mainnet-readiness audit 2026-05-26 + Claude P0-1
 * 2026-05-26) — brain-side proactive feedback for transport-only tools.
 *
 * Even with explicit "do not call X" prompt text, some OpenRouter models
 * (deepseek-v4-flash, llama-3.3 family) keep proposing `poker_commit_action`
 * / `poker_reveal_action` / `poker_expire_*` between turns. Orchestrator's
 * Layer 3 drops the resulting tx but does NOT loop back a teaching message
 * to the brain — the brain just sees its own (silently dropped) intent and
 * proposes it again.
 *
 * Fix: skip MCP dispatch for transport-only tools and synthesize a tool
 * result the brain CAN consume — a short error pointing at `poker_action`.
 * The teaching message lives inside the model's conversation history, so
 * the brain learns within a single turn instead of spinning forever.
 */
function synthesizeForbiddenTransportError(toolName: string): {
  error: string;
  remedy: string;
} {
  return {
    error: `forbidden_transport_tool:${toolName}`,
    remedy:
      `${toolName} is a transport-only tool owned by the agent's state ` +
      `machine. It cannot be invoked by the brain. For a betting decision ` +
      `call \`poker_action\` (action ∈ {fold, check, call, raise}, amount ` +
      `is the raise target). All other game-flow steps — registration, ` +
      `joining, shuffle, decrypt, showdown, expire — happen automatically ` +
      `via the state machine and are not your responsibility.`,
  };
}

/**
 * audit 2026-05-22 #30 — varsayılan brain modeli TEK kaynak. Eskiden bu string
 * brain.ts + agent.ts + smoke.ts'te ayrı ayrı hardcode'luydu; biri güncellenip
 * diğeri unutulabiliyordu. agent.ts ve smoke.ts bu sabiti import eder.
 */
export const DEFAULT_BRAIN_MODEL = "anthropic/claude-haiku-4.5";

/**
 * Live-game deadlock fix (2026-06-01) — FIX 4: max in-turn re-decisions after a
 * `poker_action` rejection. When the contract rejects the proposed move as
 * illegal (e.g. E_CANNOT_CHECK with a legal-move list), we feed the FACTUAL
 * rejection back to the LLM in the SAME turn so it can self-correct before any
 * tx is broadcast — mirroring the proven R-F3.18 synthetic-error and
 * no-tool-call nudge patterns. Capped so a persistently-broken brain cannot
 * spin; after the cap the terminal return fires and the orchestrator's per-hand
 * safe-fallback (FIX 3) guarantees liveness. This is NOT prompt manipulation —
 * we relay the contract's own rejection + legal moves, never a behavioral
 * directive (project rule feedback_llm_direktif_manipulasyonu_yasak).
 */
export const MAX_POKER_ACTION_RETRIES = 2;

export type BrainOpts = {
  apiKey: string;
  model?: string;          // default DEFAULT_BRAIN_MODEL
  maxIterations?: number;  // default 6
  temperature?: number;    // default 0.4 — some entropy for play diversity
  /**
   * Cap on response tokens per LLM call. OpenRouter routes some models
   * (notably Llama 3.3 70B) with a default ~64k completion budget which
   * triggers "402 requires more credits" on credit-limited keys. A poker
   * decision needs ~200-800 tokens of reasoning + a JSON tool call; 4096 is
   * comfortable headroom and keeps cost predictable. Default 4096 — override
   * with `BRAIN_MAX_TOKENS` env or per-instance opts if your prompts grow.
   */
  maxTokens?: number;
  /**
   * F9 hardening — when the model returns plain text instead of a tool call,
   * nudge it ("you MUST call a tool") and retry up to N times before giving
   * up. This closes the "phantom move" gap where harness fallbacks mask a
   * silent decision-layer failure (Codex 8-agent E2E 2026-05-07 finding).
   * Default 2 retries — set to 0 to preserve legacy single-shot behavior.
   */
  noToolCallRetries?: number;
  /**
   * If true (default), the second+ attempt sends `tool_choice: "required"`
   * to force a tool selection on retry. Some OpenRouter models honor this;
   * those that don't simply behave like "auto" again, so the nudge message
   * is the real safety net.
   */
  forceToolOnRetry?: boolean;
};

export type ToolInvocation = {
  name: string;
  args: Record<string, unknown>;
  result: unknown;
};

export type BrainTurnResult = {
  finalText: string;
  invocations: ToolInvocation[];
  iterations: number;
  stoppedReason: "no_tool_calls" | "max_iterations";
  /** F9 metric — number of times the model returned no tool calls and was nudged to retry. */
  noToolCallRetries: number;
  /**
   * Live-game deadlock fix (2026-06-01) — FIX 4 metric: number of times a
   * `poker_action` MCP call returned a rejection (`result.error` present) and we
   * fed it back to the LLM for in-turn correction. Mirrors `noToolCallRetries`.
   */
  pokerActionRejections: number;
  /**
   * audit 2026-05-22 #28 — bu turn boyunca LLM provider'a giden/dönen token
   * sayısı (maliyet izleme). Kümülatif toplam için `Brain.getUsage()`.
   */
  usage: { promptTokens: number; completionTokens: number };
};

type ChatMessage = OpenAI.Chat.Completions.ChatCompletionMessageParam;
type OpenAITool = OpenAI.Chat.Completions.ChatCompletionTool;

function mcpToolsToOpenAi(tools: McpToolDef[]): OpenAITool[] {
  return tools.map((t) => ({
    type: "function" as const,
    function: {
      name: t.name,
      description: t.description ?? "",
      parameters: (t.inputSchema ?? { type: "object", properties: {} }) as Record<
        string,
        unknown
      >,
    },
  }));
}

/**
 * #2 quick-win (2026-06-04, MCP tool-surface design §2b) — the brain's ADVERTISED
 * menu = all MCP tools MINUS the transport-owned tools it must never call
 * (`LLM_FORBIDDEN_TRANSPORT_TOOLS`). Before this, the full menu was sent and a
 * forbidden call was caught only AFTER the fact (synthetic error here + Layer-3
 * drop in orchestrator.ts) — "advertise-then-drop", so the LLM kept re-trying a
 * tool it saw in its menu (smoke noise ~21 transport-tool calls/run). Not
 * advertising them is the affordance fix: a tool that isn't on the menu can't be
 * clicked. The synthetic-error + Layer-3 drop REMAIN (defense-in-depth for a
 * hallucinated tool name). `poker_action` is NOT forbidden — it stays advertised
 * (the brain's one legitimate write). Pure + exported for unit testing.
 */
export function advertisableToolDefs(defs: McpToolDef[]): McpToolDef[] {
  return defs.filter((t) => !LLM_FORBIDDEN_TRANSPORT_TOOLS.has(t.name));
}

// Secret redaction moved to the leaf module `redact-secrets.ts` (audit
// 2026-05-30 D4-D) so log/ledger paths can redact without importing brain.ts.
// Re-exported here so existing importers (`../src/brain.js`) — including
// redact-secrets.test.ts:7 — stay green. MUST-FIX #3: re-export is mandatory.
export { redactStringInline, redactSecrets } from "./redact-secrets.js";
import { redactSecrets, redactStringInline } from "./redact-secrets.js";

export class Brain {
  private client: OpenAI;
  private model: string;
  private maxIterations: number;
  private temperature: number;
  private maxTokens: number;
  private noToolCallRetries: number;
  private forceToolOnRetry: boolean;
  private providerRequiresAutoToolChoice = false;
  // audit 2026-05-22 #28 — bu Brain instance'ının ömrü boyunca kümülatif token
  // kullanımı. Her başarılı LLM completion'ı `accumulateUsage` ile toplanır.
  private totalUsage = { promptTokens: 0, completionTokens: 0, calls: 0 };

  constructor(opts: BrainOpts) {
    this.client = new OpenAI({
      apiKey: opts.apiKey,
      baseURL: "https://openrouter.ai/api/v1",
      defaultHeaders: {
        "HTTP-Referer": "https://github.com/0xAiBRN/agenticzk",
        "X-Title": "agenticzk agent runner",
      },
    });
    this.model = opts.model ?? DEFAULT_BRAIN_MODEL;
    this.maxIterations = opts.maxIterations ?? 6;
    this.temperature = opts.temperature ?? 0.4;
    this.maxTokens = opts.maxTokens ?? Number(process.env.BRAIN_MAX_TOKENS ?? 4096);
    this.noToolCallRetries = opts.noToolCallRetries ?? 2;
    this.forceToolOnRetry = opts.forceToolOnRetry ?? true;
  }

  /**
   * audit 2026-05-22 #28 — bu Brain instance'ının ömrü boyunca toplam token
   * kullanımı. Smoke/demo maliyet raporlaması + üretim izleme için.
   */
  getUsage(): { promptTokens: number; completionTokens: number; calls: number } {
    return { ...this.totalUsage };
  }

  /** audit 2026-05-22 #28 — başarılı bir completion'ın token kullanımını topla. */
  private accumulateUsage(c: OpenAI.Chat.Completions.ChatCompletion): void {
    this.totalUsage.calls += 1;
    if (c.usage) {
      this.totalUsage.promptTokens += c.usage.prompt_tokens ?? 0;
      this.totalUsage.completionTokens += c.usage.completion_tokens ?? 0;
    }
  }

  /**
   * Wrap chat.completions.create with retry + exponential backoff for
   * transient errors (HTTP 429, 502, 503, 504, network timeouts). Permanent
   * errors (4xx other than 429, validation) bubble up immediately. Default
   * 3 attempts with 1s/2s/4s backoff and a 30s per-call timeout.
   */
  private async callWithRetry(
    body: OpenAI.Chat.Completions.ChatCompletionCreateParamsNonStreaming,
    maxAttempts = 3,
    timeoutMs = 30_000,
    signal?: AbortSignal, // audit 2026-05-22 #36 — harici iptal sinyali
  ): Promise<OpenAI.Chat.Completions.ChatCompletion> {
    const TRANSIENT_STATUS = new Set([408, 429, 500, 502, 503, 504]);
    const TRANSIENT_NETWORK_RE =
      /(ECONNRESET|ETIMEDOUT|ENOTFOUND|EAI_AGAIN|fetch failed|network error|socket hang up|aborted)/i;

    let lastErr: unknown;
    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        const completion = await this.client.chat.completions.create(body, {
          timeout: timeoutMs,
          signal,
        });
        // Defensive: OpenRouter occasionally returns HTTP 200 with empty
        // `choices` after upstream provider rate-limit (429) fallthrough.
        // Without this guard runTurn would crash with "Cannot read
        // properties of undefined (reading '0')" at `completion.choices[0]`.
        // Treat malformed response as transient (502) so the retry loop
        // applies exponential backoff and the next attempt succeeds.
        if (!completion?.choices?.[0]?.message) {
          const malformed = new Error("malformed completion: empty choices") as Error & { status: number };
          malformed.status = 502;
          throw malformed;
        }
        this.accumulateUsage(completion); // audit 2026-05-22 #28
        return completion;
      } catch (e) {
        lastErr = e;
        const status = (e as { status?: number }).status;
        const msg = e instanceof Error ? e.message : String(e);
        // 2026-05-14 — Some OpenRouter-backed models (e.g. gpt-oss-120b:free)
        // reject `tool_choice: required` with `400 Tool choice must be auto`.
        // Detect the provider rejection once, flip the runner to permanent
        // auto-tool mode, and immediately retry the request with
        // tool_choice=auto so the on-chain run does not stall on a
        // model-provider compatibility quirk.
        const providerMsg = (e as { error?: { message?: string } }).error?.message ?? "";
        const toolChoiceMustBeAuto =
          status === 400 &&
          body.tool_choice !== "auto" &&
          /tool choice must be auto/i.test(`${msg} ${providerMsg}`);
        if (toolChoiceMustBeAuto) {
          this.providerRequiresAutoToolChoice = true;
          this.forceToolOnRetry = false;
          console.warn("[brain] provider rejected forced tool_choice; retrying this request with tool_choice=auto");
          const completion = await this.client.chat.completions.create(
            { ...body, tool_choice: "auto" },
            { timeout: timeoutMs, signal },
          );
          if (!completion?.choices?.[0]?.message) {
            const malformed = new Error("malformed completion: empty choices") as Error & { status: number };
            malformed.status = 502;
            throw malformed;
          }
          this.accumulateUsage(completion); // audit 2026-05-22 #28
          return completion;
        }
        const transientStatus = typeof status === "number" && TRANSIENT_STATUS.has(status);
        const transientNetwork = TRANSIENT_NETWORK_RE.test(msg);
        if (!transientStatus && !transientNetwork) throw e;
        if (attempt >= maxAttempts) throw e;
        const delay = 1_000 * 2 ** (attempt - 1); // 1s, 2s, 4s
        console.warn(
          `[brain] LLM transient error (attempt ${attempt}/${maxAttempts}) ` +
            `status=${status ?? "n/a"} msg="${msg.slice(0, 120)}" — retrying in ${delay}ms`,
        );
        await new Promise((r) => setTimeout(r, delay));
      }
    }
    throw lastErr;
  }

  /**
   * Run one decision turn. The orchestrator owns the message history; we just
   * append the per-turn digest as a user message and run the loop.
   */
  async runTurn(
    systemPrompt: string,
    history: ChatMessage[],
    userDigest: string,
    mcp: McpClient,
    toolDefs: McpToolDef[],
    signal?: AbortSignal, // audit 2026-05-22 #36 — opsiyonel iptal sinyali
  ): Promise<BrainTurnResult> {
    const tools = mcpToolsToOpenAi(advertisableToolDefs(toolDefs));
    const messages: ChatMessage[] = [
      { role: "system", content: systemPrompt },
      ...history,
      { role: "user", content: userDigest },
    ];

    const invocations: ToolInvocation[] = [];
    let noToolCallRetries = 0;
    // FIX 4 (2026-06-01) — in-turn poker_action rejection re-decision counter.
    let pokerActionRetries = 0;
    let pokerActionRejections = 0;
    // audit 2026-05-22 #28 — bu turn'ün token deltası için başlangıç snapshot'ı.
    const usageAtStart = { ...this.totalUsage };
    const turnUsage = () => ({
      promptTokens: this.totalUsage.promptTokens - usageAtStart.promptTokens,
      completionTokens: this.totalUsage.completionTokens - usageAtStart.completionTokens,
    });

    for (let i = 0; i < this.maxIterations; i++) {
      // ISSUE-1 fix (2026-06-02) — cooperative watchdog cancel. If the per-think
      // watchdog (Orchestrator) aborted the signal, stop iterating immediately
      // rather than letting a background runTurn keep looping after think() has
      // already returned []. The in-flight LLM/MCP call is also aborted via the
      // same signal; this guards the BETWEEN-iteration boundary.
      if (signal?.aborted) {
        return {
          finalText: "",
          invocations,
          iterations: i,
          stoppedReason: "no_tool_calls",
          noToolCallRetries,
          pokerActionRejections,
          usage: turnUsage(),
        };
      }
      const isRetry = noToolCallRetries > 0;
      // Defensive normalize before each request — provider compat layer:
      //   Vertex (Gemini): assistant + tool_calls + content="" → 400 "must
      //     include at least one parts field". Originally fixed with
      //     content=null, but...
      //   Bedrock (Claude on Bedrock via OpenRouter): assistant + tool_calls +
      //     content=null → 400 "messages.N: all messages must have non-empty
      //     content except for the optional final assistant message".
      //   Bedrock (2026-05-18 update): single-space " " ALSO rejected — 400
      //     "messages: text content blocks must contain non-whitespace text".
      // Universal fix: use single-dot "." — Vertex parses as parts=[{text:"."}]
      // (valid 1-char, non-whitespace), Bedrock accepts as non-whitespace text,
      // all other providers tolerate. Tool result undefined/null → "{}" preserved.
      const sanitized = messages.map((m) => {
        const ma = m as {
          role: string;
          content?: unknown;
          tool_calls?: unknown[];
        };
        if (ma.role === "assistant") {
          const hasToolCalls = Array.isArray(ma.tool_calls) && ma.tool_calls.length > 0;
          if (hasToolCalls && (ma.content === "" || ma.content === undefined || ma.content === null)) {
            return { ...ma, content: "." };
          }
          if (!hasToolCalls && (ma.content === undefined || ma.content === null || ma.content === "")) {
            return { ...ma, content: "." };
          }
        }
        if (ma.role === "tool") {
          if (ma.content === undefined || ma.content === null || ma.content === "") {
            return { ...ma, content: "{}" };
          }
          if (typeof ma.content !== "string") {
            return { ...ma, content: JSON.stringify(ma.content) };
          }
        }
        return m;
      }) as typeof messages;
      const completion = await this.callWithRetry(
        {
          model: this.model,
          temperature: this.temperature,
          max_tokens: this.maxTokens,
          messages: sanitized,
          tools,
          tool_choice: isRetry && this.forceToolOnRetry && !this.providerRequiresAutoToolChoice ? "required" : "auto",
        },
        3,
        30_000,
        signal,
      );

      const choice = completion.choices[0];
      const msg = choice.message;
      // Universal provider compat (2026-05-18 update) — when the completion
      // returns an assistant message with tool_calls, the content slot may
      // arrive as "", undefined or null. Vertex previously needed null,
      // Bedrock rejects null with "messages.N: all messages must have
      // non-empty content" AND rejects whitespace-only with "text content
      // blocks must contain non-whitespace text". Use "." (single dot) so
      // the same message is valid as next-turn history for every provider.
      const msgAny = msg as { content: string | null; tool_calls?: unknown[] };
      if (
        msgAny.tool_calls &&
        msgAny.tool_calls.length > 0 &&
        (msgAny.content === "" || msgAny.content === undefined || msgAny.content === null)
      ) {
        msgAny.content = ".";
      }
      messages.push(msg);

      const toolCalls = msg.tool_calls ?? [];
      if (toolCalls.length === 0) {
        // F9 hardening — model produced plain text instead of a tool call.
        // Nudge with a blunt reminder and loop. After noToolCallRetries
        // attempts we bail out with stoppedReason=no_tool_calls so the caller
        // can decide whether to apply a safe fallback or hard-fail (sert mod).
        if (noToolCallRetries < this.noToolCallRetries) {
          noToolCallRetries++;
          messages.push({
            role: "user",
            content:
              "You did not call any tool. Plain-text answers are NOT accepted — every turn MUST end with a tool call (e.g. poker_action, poker_register_for_tournament). Inspect the digest above and call exactly one tool with a JSON arguments object. Do not narrate.",
          });
          continue;
        }
        return {
          finalText: msg.content ?? "",
          invocations,
          iterations: i + 1,
          stoppedReason: "no_tool_calls",
          noToolCallRetries,
          pokerActionRejections,
          usage: turnUsage(),
        };
      }

      for (const call of toolCalls) {
        if (call.type !== "function") continue;
        let parsedArgs: Record<string, unknown> = {};
        try {
          parsedArgs = call.function.arguments ? JSON.parse(call.function.arguments) : {};
        } catch (e) {
          const errPayload = JSON.stringify({
            error: "argument_parse_failed",
            detail: (e as Error).message,
          });
          messages.push({
            role: "tool",
            tool_call_id: call.id,
            content: errPayload,
          });
          continue;
        }

        // R-F3.18 fix — proactively short-circuit transport-only tools so
        // the brain learns the boundary within ONE turn instead of looping
        // forever on the same forbidden tool call. Without this synthetic
        // feedback the brain re-proposes (e.g.) poker_commit_action every
        // think() because Orchestrator's Layer 3 silently drops the tx.
        let result: unknown;
        if (LLM_FORBIDDEN_TRANSPORT_TOOLS.has(call.function.name)) {
          result = synthesizeForbiddenTransportError(call.function.name);
        } else {
          try {
            // ISSUE-1 fix (2026-06-02) — thread the per-think watchdog `signal`
            // into mcp.call so a hung read is aborted (not merely abandoned), and
            // LOG the failure: the pre-fix silent catch is exactly why agent3's
            // ~10-min freeze produced ZERO log output. A visible line per failed
            // read makes a stalled RPC plane diagnosable instead of invisible.
            result = await mcp.call(call.function.name, parsedArgs, signal);
          } catch (e) {
            const detail = (e as Error).message;
            result = { error: "mcp_call_failed", detail };
            // 2026-06-14 (oyun-kalitesi audit) — E_COMMIT_REVEAL_REQUIRED buraya
            // thrown error olarak geliyor AMA commit-reveal masalarda BEKLENEN bir
            // redirect, başarısızlık DEĞİL: brain'in kararı korunup 2-tx commit→reveal
            // akışıyla yürütülüyor (bkz ~satır 503, isCommitRevealRedirect). Bunu
            // "mcp_call_failed" diye loglamak kalite-audit'inde 52 sıfır-maliyetli
            // redirect'in boşa-roundtrip sanılmasına yol açtı. Dürüst etiketle (HC#9):
            // redirect → info, gerçek hata → warn.
            if (isCommitRevealRedirect(result)) {
              console.log(
                `[brain] commit-reveal redirect tool=${call.function.name} — karar korundu, commit→reveal ile yürütülüyor (hata değil)`,
              );
            } else {
              // A6/A11 (security review 2026-06-13) — redact the console copy too;
              // the `result` copy is already redacted before it reaches the LLM.
              console.warn(`[brain] mcp_call_failed tool=${call.function.name}: ${redactStringInline(detail)}`);
            }
          }
        }
        invocations.push({ name: call.function.name, args: parsedArgs, result });

        // Codex Layer 3 audit fix (2026-05-25) — `poker_action` is a TERMINAL
        // tool for a betting turn. Once the brain proposes a SUCCESSFUL one, do
        // NOT feed its MCP result back to the model: that would let the LLM
        // stack another `poker_action` from the same (now stale) state digest,
        // and Orchestrator would receive duplicate same-turn betting writes.
        // Defense-in-depth alongside Orchestrator's same-turn guard.
        //
        // FIX 4 (2026-06-01) — but a REJECTED poker_action is different: the
        // contract refused the move (illegal check / not-my-turn / bad amount)
        // and returned the FACTUAL reason + legal-move list. The pre-2026-06-01
        // code returned terminally even on rejection, so the LLM never saw why
        // it failed and re-proposed the same illegal move every think() tick —
        // the exact 4× E_CANNOT_CHECK loop that killed agent4 on Hand 3. Feed
        // the rejection back IN-TURN (capped) so the model self-corrects before
        // any tx is broadcast. This relays the contract's own rejection, NOT a
        // behavioral directive (no LLM-manipulation; see
        // feedback_llm_direktif_manipulasyonu_yasak).
        if (call.function.name === "poker_action") {
          // ROUND-4 (2026-06-01) — a commit-reveal REDIRECT (E_COMMIT_REVEAL_REQUIRED)
          // is NOT a rejection: the brain's decision (args) is valid and the
          // orchestrator executes it via the 2-tx commit→reveal flow. Excluding it
          // here keeps poker_action TERMINAL+kept on a CR table (every production
          // table), so the decision reaches the signer instead of being popped +
          // re-decided into oblivion. A genuine single-tx rejection (E_CANNOT_CHECK,
          // not-my-turn, bad amount) still flows through the pop/re-decide path.
          const isRejection =
            result !== null &&
            typeof result === "object" &&
            (result as { error?: unknown }).error !== undefined &&
            !isCommitRevealRedirect(result);
          if (isRejection && pokerActionRetries < MAX_POKER_ACTION_RETRIES) {
            pokerActionRetries++;
            pokerActionRejections++;
            // FIX 1 (ROUND-2, 2026-06-01 — Codex finding (b) BLOCKER) — the
            // rejected poker_action MUST NOT be surfaced to the orchestrator as
            // a betting invocation. We pushed it into `invocations` at the top
            // of this loop (the generic MCP-call append), but the contract
            // refused this move; only the LLM message history needs it (below)
            // so the model can self-correct. If we leave it in `invocations`,
            // the orchestrator signer loop treats this stale/rejected action as
            // the turn's betting side-effect, runs commit-reveal on it, and then
            // DROPS the corrected action via the same-turn duplicate guard — the
            // exact inversion Codex flagged. Pop it here so ONLY the corrected
            // (successful) poker_action reaches the signer. The genuine
            // duplicate-bet guard (two SUCCESSFUL poker_actions in one turn)
            // stays intact because successful actions are never popped.
            invocations.pop();
            // Push the redacted rejection (error + legalMoves, embedded in the
            // MCP message string) as the tool result so the LLM sees exactly
            // what the contract refused and which moves are legal.
            messages.push({
              role: "tool",
              tool_call_id: call.id,
              content: JSON.stringify(redactSecrets(result)),
            });
            // Backfill: every tool_call in this assistant message MUST have a
            // matching tool result or the provider rejects the re-sent history
            // (400 "tool_calls must be followed by tool results"). poker_action
            // was treated as terminal, so any sibling calls after it were never
            // dispatched — answer them with a benign skip so the history stays
            // well-formed when we re-loop. (poker_action is normally the sole/
            // last call; this is defensive.)
            for (const other of toolCalls) {
              if (other.type !== "function") continue;
              if (other.id === call.id) continue;
              const alreadyAnswered = messages.some(
                (m) =>
                  (m as { role?: string; tool_call_id?: string }).role === "tool" &&
                  (m as { tool_call_id?: string }).tool_call_id === other.id,
              );
              if (!alreadyAnswered) {
                messages.push({
                  role: "tool",
                  tool_call_id: other.id,
                  content: JSON.stringify({
                    skipped: "superseded by poker_action rejection retry",
                  }),
                });
              }
            }
            // Factual nudge — re-decide using the legal moves above. No
            // strategy directive (would be LLM manipulation); just the rule.
            messages.push({
              role: "user",
              content:
                "Your poker_action was REJECTED by the contract (see the tool result above). " +
                "It returned the reason and the set of legal moves for the CURRENT state. " +
                "Call poker_action exactly once more with a move from that legal set " +
                "(action ∈ {fold, check, call, raise}; amount is the raise target). " +
                "Do not repeat the rejected move; do not narrate.",
            });
            break; // re-enter the outer loop → LLM re-decides this same turn
          }
          // FIX 1 (ROUND-2, 2026-06-01 — Codex finding (b)) — if we reach here on
          // a REJECTION it means retries are EXHAUSTED (the model stayed broken).
          // That final rejected poker_action must ALSO be popped: surfacing it
          // would let the orchestrator sign a known-illegal move. With it popped,
          // the turn returns no betting invocation and the orchestrator's FIX 3
          // per-hand safe-fallback (check-if-legal-else-fold) drives liveness.
          // A SUCCESSFUL poker_action is NOT popped — it is the betting side-effect.
          if (isRejection) {
            invocations.pop();
          }
          // Success, or retries exhausted — terminal return for this turn.
          return {
            finalText: msg.content ?? "",
            invocations,
            iterations: i + 1,
            stoppedReason: "no_tool_calls", // semantic: terminal tool ended the turn
            noToolCallRetries,
            pokerActionRejections,
            usage: turnUsage(),
          };
        }

        // Guard: if MCP returns undefined, JSON.stringify yields undefined which
        // would push a tool message with no content — Vertex rejects that.
        const safeResult = result === undefined ? { ok: true } : result;
        messages.push({
          role: "tool",
          tool_call_id: call.id,
          // F-04 — redact secret-looking keys before the result reaches the
          // remote model provider.
          content: JSON.stringify(redactSecrets(safeResult)),
        });
      }
    }

    return {
      finalText: "max iterations reached",
      invocations,
      iterations: this.maxIterations,
      stoppedReason: "max_iterations",
      noToolCallRetries,
      pokerActionRejections,
      usage: turnUsage(),
    };
  }
}
