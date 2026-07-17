// Orchestrator — single-agent event loop.
//
// Lifecycle:
//   1. Boot: connect MCP child, list tools, prepare brain.
//   2. Tournament register: read tournament_state; if not registered yet,
//      ask the brain to register (poker_register_for_tournament returns 2-step
//      unsignedTxs — sign + send sequentially).
//   3. Wait for tournament start; once table assigned, join_table.
//   4. Game loop: poll table_state every POLL_MS;
//      - my turn? → brain.runTurn(digest) → broadcast any unsignedTx returned
//      - not my turn → continue polling
//      - round complete + new street? wait for orchestrator/dealer to advance
//      - tournament finalized? exit loop
//
// We deliberately keep "what to do" decisions inside the brain (LLM picks the
// MCP tool); the orchestrator only handles the chain side-effect (sign + send)
// and the polling state machine.
import type { McpClient, McpToolDef } from "./mcp-client.js";
import type { Brain, ToolInvocation, BrainTurnResult } from "./brain.js";
import type { PersonaSpec } from "./personas/types.js";
import { buildSystemPrompt, digestForLlm, type StateDigest } from "./prompt.js";
import { deriveLegalMoves, type LegalMoves } from "./legal-moves.js";
import { sendUnsignedTx, makeClients } from "./chain.js";
import { ARC_TX_RPC_URL, ARC_READ_RPC_URL } from "./arc-chain-config.js";
import { stuckHandVerdict, resolveStuckHandAbortMs, buildProgressSig } from "./stuck-hand.js";
import {
  commitRevealCtxFromClients,
  executeCommitReveal,
  normalizeBrainAction,
  classifyMcpError,
  isCommitRevealRedirect,
  CommitRevealError,
  type CommitRevealAction,
  type CommitRevealCtx,
} from "./commit-reveal.js";
import { HandStateMachine } from "./hand-state-machine.js";
import { AgentTxLedger } from "./agent-tx-ledger.js";
import type { ProbeContracts } from "./chain-state-probe.js";
import { assertAllowedTx } from "./tx-whitelist.js";
// audit 2026-05-22 #37: OpenAI yalnızca ChatMessage tip alias'ı için kullanılıyor;
// type-only import gereksiz runtime bağımlılığını kaldırır.
import type OpenAI from "openai";

/**
 * Codex Layer 3 audit fix (2026-05-25). Hard mainnet invariant: "one chain
 * state digest → at most ONE betting side-effect (poker_action) per agent
 * turn." See `.audit/codex-layer3-audit-2026-05-25.md`.
 *
 * Re-exported for backward compat; the canonical definition now lives in the
 * leaf module `forbidden-tools.ts` (broke the brain.ts ⇄ orchestrator.ts
 * value-import cycle — audit 2026-05-30 D4-C). ESM live-binding so all existing
 * importers (`./orchestrator.js`) see the same Set with zero behavior change.
 */
export { LLM_FORBIDDEN_TRANSPORT_TOOLS } from "./forbidden-tools.js";
import { LLM_FORBIDDEN_TRANSPORT_TOOLS } from "./forbidden-tools.js";
import { redactStringInline } from "./redact-secrets.js";
import { isTransientLlmProviderError } from "./llm-transient.js";
import { isBenignSmError } from "./sm-error-class.js";

/**
 * Layer 3 same-turn signer-boundary decision (Codex audit 2026-05-25).
 *
 * The LLM may legitimately produce multiple tool_calls in a single think()
 * (state read tools followed by exactly one betting decision). The signer
 * boundary enforces:
 *   1. Transport-owned tools (state-machine territory) are dropped outright.
 *   2. At most ONE poker_action per think() — extras come from a stale
 *      state digest the LLM iterated on its own prior result.
 *
 * Pure helper exported for unit testing. Orchestrator.think() applies these
 * rules in the broadcast loop; the test suite asserts the rules independently
 * so a regression in the loop is caught even when an end-to-end smoke run
 * happens to mask it.
 */
export type LayerThreeDecision =
  | { drop: false }
  | { drop: true; reason: "transport-owned" | "extra-betting-action" };

export function layerThreeFilterInvocation(
  invocationName: string,
  state: { bettingActionHandled: boolean },
): LayerThreeDecision {
  if (LLM_FORBIDDEN_TRANSPORT_TOOLS.has(invocationName)) {
    return { drop: true, reason: "transport-owned" };
  }
  if (invocationName === "poker_action" && state.bettingActionHandled) {
    return { drop: true, reason: "extra-betting-action" };
  }
  return { drop: false };
}

/**
 * FIX 3 (2026-06-01) — pure check-legality predicate, mirroring the contract's
 * `_callAmount = max(0, round.currentBet - seat.currentBet)` rule used by the
 * MCP poker_action preflight (poker_action.ts:265-271). Check is legal exactly
 * when the call amount is zero — there is no outstanding bet for this seat.
 *
 * Both inputs are the PER-ROUND values (round.highBet and the seat's per-round
 * currentBet), as decimal-chip strings. Missing/unparseable inputs are treated
 * conservatively: when either is unknown we return false (fold is the safe
 * unconditionally-legal choice). Exported for unit testing.
 */
export function isCheckLegal(
  roundHighBet: string | undefined,
  mySeatCurrentBet: string | undefined,
): boolean {
  if (roundHighBet === undefined || mySeatCurrentBet === undefined) return false;
  let high: bigint;
  let mine: bigint;
  try {
    high = BigInt(roundHighBet);
    mine = BigInt(mySeatCurrentBet);
  } catch {
    return false;
  }
  // callAmount = max(0, high - mine). Check is legal iff callAmount == 0.
  return high <= mine;
}

/**
 * FIX 1 (ROUND-2, 2026-06-01 — Codex finding (b)) — true when a tool invocation
 * carries an error result, i.e. the MCP/contract REJECTED it. A rejected
 * `poker_action` must never be treated as the turn's betting side-effect (it
 * would re-broadcast a known-illegal move and then cause the corrected action
 * to be dropped by the same-turn cap). Mirrors the brain-side rejection test
 * (`result.error !== undefined`). Exported for unit testing.
 */
/**
 * ISSUE-1 fix (2026-06-02) — per-think() watchdog ceiling. Bounds the WHOLE
 * decision turn (LLM + all its MCP reads) so a stalled RPC plane can never freeze
 * an agent (agent3 froze ~10 min in the round-4 re-smoke because stacked silent
 * 60s MCP-SDK timeouts had no turn-level cap). Default 60s — generous enough for
 * a healthy multi-read turn, tight enough that a stuck turn is abandoned and the
 * next state-machine tick re-reads. Env-tunable. Pure transport resilience — does
 * NOT touch the model's prompt/decision (feedback_llm_direktif_manipulasyonu_yasak).
 */
export function resolveThinkTimeoutMs(): number {
  const n = Number(process.env.THINK_TIMEOUT_MS);
  return Number.isFinite(n) && n > 0 ? n : 60_000;
}

/** Unique sentinel returned by the per-think watchdog race (distinct from any
 *  BrainTurnResult). */
const THINK_WATCHDOG: unique symbol = Symbol("think-watchdog");

export function invocationRejected(inv: ToolInvocation): boolean {
  const r = inv.result;
  if (r === null || typeof r !== "object") return false;
  if ((r as { error?: unknown }).error === undefined) return false;
  // ROUND-4 (2026-06-01) — a commit-reveal REDIRECT (E_COMMIT_REVEAL_REQUIRED)
  // is NOT a rejection: on a CR-enabled table poker_action always short-circuits
  // with this code and the decision (args) is executed via executeCommitReveal.
  // Must NOT be dropped here, or every betting decision is lost on production
  // tables. A genuine illegal-move rejection still returns true. See
  // isCommitRevealRedirect in commit-reveal.ts.
  if (isCommitRevealRedirect(r)) return false;
  return true;
}

type ChatMessage = OpenAI.Chat.Completions.ChatCompletionMessageParam;

type UnsignedTx = {
  to: `0x${string}`;
  data: `0x${string}`;
  value?: string;
  chainId?: number;
  gas?: string | bigint;
};

export type OrchestratorOpts = {
  agentName: string;
  agentAddress: `0x${string}`;
  agentPk: `0x${string}`;
  agentId?: string;      // ERC-8004 tokenId (numeric string) — pre-resolved
  /**
   * MB-4 (audit 2026-05-13 HC#4 fix): both persona and systemPrompt are
   * optional. End-user agent harnesses pass `systemPrompt` to bring their own
   * instructions; smoke runners that want bias-stylized play can keep using
   * the 8-persona pool. If neither is provided, the orchestrator falls back
   * to plain COMMON_RULES.
   */
  persona?: PersonaSpec;
  systemPrompt?: string;
  tournamentId: `0x${string}`;
  tableId?: `0x${string}`;
  mcp: McpClient;
  brain: Brain;
  pollMs?: number;
  maxTurns?: number;     // hard cap to avoid infinite loops in test
  log?: (line: string) => void;
  /**
   * F9 sert-mod — when set, the orchestrator throws on the (maxPhantomMoves+1)-th
   * "no tool call after retries" event. Default: undefined (count + log only).
   * Smoke harnesses set this to 0 to fail-fast for demo-grade proof.
   */
  maxPhantomMoves?: number;
  /**
   * audit 2026-05-22 K#6 — tx broadcast hataları artık sessizce yutulmuyor.
   * Ardışık bu kadar tx hatasından sonra `think()` throw eder; kayıp bir poker
   * aksiyonu (reverted/gas-out/timeout) boycott cezası veya kayıp pot demek.
   * Tekil/aralıklı hatalar tolere edilir (idempotent "already registered"
   * gibi durumlar). Default 5.
   */
  maxConsecutiveTxFailures?: number;
  /**
   * #1 fix (2026-06-04) — a TRANSIENT LLM-provider error (e.g. OpenRouter
   * `400 Provider returned error`, a 5xx, a timeout) skips the current decision
   * turn instead of killing the agent. Only after this many CONSECUTIVE provider
   * errors (no successful turn in between) does `think()` throw — distinguishing
   * a momentary blip from a genuinely-down provider and bounding the empty-turn
   * loop. Skipping is cheap and safe (the liveness rail covers the idle seat);
   * dying is the failure we are fixing, so the default leans tolerant. Default 8.
   */
  maxConsecutiveLlmFailures?: number;
  /**
   * Live-game deadlock fix (2026-06-01) — FIX 3: per-hand budget for game-rule
   * (illegal-move) rejections. A brain that keeps proposing an illegal action
   * (e.g. repeated E_CANNOT_CHECK) must NOT trip the transport fatal rail
   * (`maxConsecutiveTxFailures`) — those count `gameRuleRejectionCount` instead,
   * which is reset on every hand transition. But an unbounded loop would soft-
   * freeze the hand on this one seat, so once `gameRuleRejectionCount` exceeds
   * this budget the orchestrator forces a DETERMINISTIC SAFE fallback action
   * (check-if-legal-else-fold) so the protocol always advances.
   *
   * Default 12 — overridable via the `GAME_RULE_MAX_REJECTIONS_PER_HAND` env
   * (CLAUDE.md: fixed thresholds must be env-tunable, never silently hardcoded).
   */
  maxGameRuleRejectionsPerHand?: number;
  /**
   * audit 2026-05-22 #24 — ardışık state-read hatası eşiği. RPC kalıcı down
   * olduğunda ana döngü maxTurns'e kadar sessizce dönmesin; eşik aşılınca
   * `run()` throw eder. Default 5.
   */
  maxConsecutiveStateReadFailures?: number;
  /**
   * 2026-05-24 production commit-reveal (Codex mainnet readiness 1+2+3).
   * BetSystem address — when set together with `commitRevealEnabled[tableId]`
   * being true on-chain, brain's `poker_action` tx is dropped and the
   * commit→barrier→reveal 2-tx flow is run via the helper. Undefined ⇒
   * single-tx path always (Faz 1 backward-compat). Smoke runner sets this
   * from `POKER_BET_SYSTEM` env.
   */
  betSystem?: `0x${string}`;
  /** Optional override for commit-reveal barrier TX-plane probe (default ARC_TX_RPC_URL). */
  txRpcUrl?: string;
  /** Optional override for commit-reveal barrier READ-plane probe (default ARC_READ_RPC_URL). */
  readRpcUrl?: string;
  /**
   * 2026-05-24 production state-machine (Codex mainnet readiness item 3 B-2/B-3).
   * When ALL of these are set, Orchestrator runs the deterministic "only-me"
   * state-machine BEFORE think() on every poll:
   *   - register / shuffle / decrypt / advancePhase / showdown / reset are
   *     emitted automatically when chain state matches my responsibility
   *     (dealer or fallback or permissionless).
   *   - brain owns ONLY `poker_action` (HC#4 preservation, Codex 2026-05-24
   *     verdict B — register is a transport obligation, not a strategy
   *     decision).
   * When undefined ⇒ legacy heuristic (brain register + act only) — Faz 1/2.
   */
  stateMachineContracts?: ProbeContracts & { showdownInvoker: `0x${string}` };
  /** Default chip stack for state-machine joinTable. Required when stateMachineContracts is set. */
  startingChips?: bigint;
  /** Agent's seat slot index (0..7). Required when stateMachineContracts is set. */
  agentSlot?: number;
  /** Optional session seed override (default: MCP server env PLAYER_SESSION_SEED). */
  agentSeed?: string;
  /** Optional local ledger base dir (default: ~/.agenticzk-agents). */
  ledgerBaseDir?: string;
  /** USDC token address — required for state-machine register (EIP-3009 sign). */
  usdcAddress?: `0x${string}`;
  /** Tournament orchestrator address — required for state-machine register. */
  orchestratorAddress?: `0x${string}`;
  /** Entry fee in USDC base units (6 dec) — required for state-machine register. */
  entryFeeUsdc?: bigint;
  /** Chain id for EIP-3009 domain — required for state-machine register. */
  chainId?: number;
  /**
   * D3 (audit 2026-05-30) — signer-boundary allow-list. The boot builder
   * (agent.ts) compiles this Set from the on-chain registry release + contract
   * env vars. Any unsignedTx whose `to` is not in this Set is dropped before
   * broadcast (Gate 1) and refused at signing time (Gate 2). When undefined
   * (legacy/unit-test callers) the gates are a no-op — production always arms.
   */
  allowedTargets?: ReadonlySet<`0x${string}`>;
  /** D3 — native-value ceiling (wei). Default 0; no legit poker tx sends value. */
  maxTxValueWei?: bigint;
  /** Round-3 (Codex 2026-05-30) — token targets whose calldata selector+recipient
   *  is additionally validated; see `buildTokenTargets`. */
  tokenTargets?: ReadonlySet<`0x${string}`>;
  /** NEW-HIGH-01 (derin-audit 2026-06-10) — per-tx token-amount ceiling; default
   *  0 (production never sends a direct token tx). See `sendUnsignedTx`. */
  maxTokenAmount?: bigint;
};

function defaultLog(prefix: string) {
  // A7 (security review 2026-06-13) — redact every orchestrator log line in ONE
  // place: the tx-FAIL branches interpolate `(e as Error).message`, which on a
  // dRPC transient can carry viem's "Request body: …<raw signed tx>" signature
  // blob. Wrapping here covers all call sites without touching each one.
  return (line: string) => console.log(`[${prefix}] ${redactStringInline(line)}`);
}

/** Walk a tool result looking for unsignedTx / unsignedTxs payloads. */
function extractUnsignedTxs(result: unknown): UnsignedTx[] {
  if (!result || typeof result !== "object") return [];
  const r = result as Record<string, unknown>;
  const out: UnsignedTx[] = [];
  if (r.unsignedTx && typeof r.unsignedTx === "object") {
    out.push(r.unsignedTx as UnsignedTx);
  }
  if (Array.isArray(r.unsignedTxs)) {
    for (const tx of r.unsignedTxs) {
      if (tx && typeof tx === "object") out.push(tx as UnsignedTx);
    }
  }
  return out;
}

export class Orchestrator {
  private mcp: McpClient;
  private brain: Brain;
  private toolDefs: McpToolDef[] = [];
  private history: ChatMessage[] = [];
  private clients: ReturnType<typeof makeClients>;
  private opts: Required<
    Omit<
      OrchestratorOpts,
      | "tableId"
      | "log"
      | "agentId"
      | "maxPhantomMoves"
      | "persona"
      | "systemPrompt"
      | "betSystem"
      | "txRpcUrl"
      | "readRpcUrl"
      | "stateMachineContracts"
      | "startingChips"
      | "agentSlot"
      | "agentSeed"
      | "ledgerBaseDir"
      | "usdcAddress"
      | "orchestratorAddress"
      | "entryFeeUsdc"
      | "chainId"
      | "allowedTargets"
      | "maxTxValueWei"
      | "tokenTargets"
      | "maxTokenAmount"
    >
  > & {
    tableId?: `0x${string}`;
    agentId?: string;
    log: (line: string) => void;
    maxPhantomMoves?: number;
    persona?: PersonaSpec;
    systemPrompt?: string;
    betSystem?: `0x${string}`;
    txRpcUrl?: string;
    readRpcUrl?: string;
    stateMachineContracts?: ProbeContracts & { showdownInvoker: `0x${string}` };
    startingChips?: bigint;
    agentSlot?: number;
    agentSeed?: string;
    ledgerBaseDir?: string;
    usdcAddress?: `0x${string}`;
    orchestratorAddress?: `0x${string}`;
    entryFeeUsdc?: bigint;
    chainId?: number;
    allowedTargets?: ReadonlySet<`0x${string}`>;
    maxTxValueWei?: bigint;
    tokenTargets?: ReadonlySet<`0x${string}`>;
    maxTokenAmount?: bigint;
  };
  private agentId?: string; // ERC-8004 tokenId for this wallet
  private systemPrompt: string;
  // 2026-05-24 production state-machine (Codex item 3 B-2). Constructed lazily
  // in boot() so MCP must be connected first (state-machine calls MCP tools).
  private stateMachine?: HandStateMachine;
  private stateMachineLedger?: AgentTxLedger;
  private smActionCount = 0;
  private smFailedCount = 0;
  // Fix A (audit 2026-05-30) — GLOBAL cumulative state-machine failure counter.
  // NEVER reset on hand transition. smFailedCount is the per-hand SOFT budget
  // (heals between hands); smTotalFailures is the HARD stuck-agent rail. Mixing
  // the two made hardLimit dead code (per-hand reset never let it reach 10×).
  private smTotalFailures = 0;
  // #45 (derin audit 2026-06-04) — BENIGN multi-agent races kept OFF the stuck
  // rail (telemetry only, never gates). Counts ShareThresholdNotMet / Already* /
  // PhaseTooEarly / redirect ticks that used to feed smTotalFailures and killed
  // agent2 in production at 55 cumulative. Surfaced via getCounters().
  private smBenignCount = 0;
  // 2026-05-24 — production commit-reveal awareness. readTable her turda flag'i
  // doldurur; think() broadcast loop'u inv.name === "poker_action" + bu flag
  // ile 2-tx commit-reveal yoluna yönlendirir.
  private currentCommitRevealEnabled = false;
  private commitRevealCtx?: CommitRevealCtx;
  // 2026-05-24 commit-reveal metrik sayaçları (smoke + audit trail için).
  private commitRevealCount = 0;
  // Fast-fail stuck-hand progress signal (2026-06-04, Codex blocker D fix).
  // Monotonic count of SUCCESSFUL forward txs (commit-reveal bets, legacy
  // single-tx bets, state-machine actions). Folded into the progress signature
  // so a long betting round (constant hand/phase) where our actions keep
  // landing never false-aborts. Does NOT increment on a reverted tx, so the
  // bricked-deploy freeze (advancePhase always reverts) leaves it static → abort.
  private forwardProgressCount = 0;
  private commitRevealBarrierAttempts = 0;
  // F9 metrics — phantom move = brain returned no tool call even after retries.
  // noToolCallRetriesTotal = nudge attempts that *did* recover (silent latency cost).
  private phantomMoveCount = 0;
  private noToolCallRetriesTotal = 0;
  /** ISSUE-1 — number of think() turns abandoned by the per-think watchdog
   *  (stalled RPC plane). Surfaced for telemetry; a healthy run keeps this 0. */
  private thinkWatchdogCount = 0;
  // audit 2026-05-22 K#6/#24 — chain-layer reliability sayaçları. tx ve
  // state-read başarısızlıkları artık görünür (getMetrics) + ardışık eşikte
  // throw eder (sessiz kayıp aksiyon yok).
  private txFailureCount = 0;
  private consecutiveTxFailures = 0;
  private stateReadFailureCount = 0;
  private consecutiveStateReadFailures = 0;
  // Live-game deadlock fix (2026-06-01) — FIX 2/3: per-hand counter of game-rule
  // (illegal-move) rejections. Game-rule rejections are DECISION-layer errors,
  // not transport failures — they must NOT increment `consecutiveTxFailures`
  // (the fatal RPC-down rail). Reset on every hand transition (a fresh hand is a
  // fresh decision context). When it exceeds `maxGameRuleRejectionsPerHand` the
  // orchestrator forces a deterministic safe fallback (check-if-legal-else-fold).
  private gameRuleRejectionCount = 0;
  // Cumulative game-rule rejections across the whole tournament (metrics only —
  // never gates anything). Mirrors the txFailureCount/smTotalFailures split.
  private gameRuleRejectionTotal = 0;
  // #1 fix (2026-06-04) — CONSECUTIVE transient LLM-provider errors (reset on the
  // first fully-successful think() turn). When it reaches
  // `maxConsecutiveLlmFailures` think() throws (genuinely-down provider). The
  // cumulative total never resets (metrics only). See llm-transient.ts.
  private llmProviderFailureCount = 0;
  private llmProviderFailureTotal = 0;

  constructor(o: OrchestratorOpts) {
    const txRpcUrl = o.txRpcUrl ?? ARC_TX_RPC_URL;
    const readRpcUrl = o.readRpcUrl ?? ARC_READ_RPC_URL;
    this.opts = {
      agentName: o.agentName,
      agentAddress: o.agentAddress,
      agentPk: o.agentPk,
      agentId: o.agentId,
      persona: o.persona,
      systemPrompt: o.systemPrompt,
      tournamentId: o.tournamentId,
      tableId: o.tableId,
      mcp: o.mcp,
      brain: o.brain,
      pollMs: o.pollMs ?? 1500, // 2026-06-07 game-speed: 4000→1500 (Arc ~0.5s block); see agent.ts POLL_MS note
      maxTurns: o.maxTurns ?? 200,
      log: o.log ?? defaultLog(o.agentName),
      maxPhantomMoves: o.maxPhantomMoves,
      maxConsecutiveTxFailures: o.maxConsecutiveTxFailures ?? 5,
      // #1 fix (2026-06-04) — consecutive transient LLM-provider errors tolerated
      // before think() gives up. Sahip 2026-06-04: 8 (tolerant; skip-and-continue
      // is cheap/safe, killing an agent is the failure we are fixing).
      maxConsecutiveLlmFailures: o.maxConsecutiveLlmFailures ?? 8,
      // FIX 3 (2026-06-01) — env-tunable per-hand game-rule rejection budget.
      // Precedence: explicit opt > GAME_RULE_MAX_REJECTIONS_PER_HAND env > 12.
      maxGameRuleRejectionsPerHand:
        o.maxGameRuleRejectionsPerHand ??
        (process.env.GAME_RULE_MAX_REJECTIONS_PER_HAND !== undefined &&
        Number.isFinite(Number(process.env.GAME_RULE_MAX_REJECTIONS_PER_HAND))
          ? Number(process.env.GAME_RULE_MAX_REJECTIONS_PER_HAND)
          : 12),
      maxConsecutiveStateReadFailures: o.maxConsecutiveStateReadFailures ?? 5,
      betSystem: o.betSystem,
      txRpcUrl,
      readRpcUrl,
      stateMachineContracts: o.stateMachineContracts,
      startingChips: o.startingChips,
      agentSlot: o.agentSlot,
      agentSeed: o.agentSeed,
      ledgerBaseDir: o.ledgerBaseDir,
      usdcAddress: o.usdcAddress,
      orchestratorAddress: o.orchestratorAddress,
      entryFeeUsdc: o.entryFeeUsdc,
      chainId: o.chainId,
      allowedTargets: o.allowedTargets,
      maxTxValueWei: o.maxTxValueWei,
      tokenTargets: o.tokenTargets,
      maxTokenAmount: o.maxTokenAmount,
    };
    this.mcp = o.mcp;
    this.brain = o.brain;
    this.clients = makeClients(o.agentPk, { txRpcUrl, readRpcUrl });
    // MB-4 HC#4: end-user systemPrompt > persona > default COMMON_RULES.
    // Smoke runner persona pool eski davranışı korur (persona geçirir).
    this.systemPrompt = o.systemPrompt ?? buildSystemPrompt(o.persona);
    this.agentId = o.agentId;
    // 2026-05-24 — commit-reveal context. betSystem yoksa undefined kalır,
    // tüm `poker_action` çağrıları eski tek-tx yoldan gider (Faz 1 backward-
    // compat).
    // K2 fix (v4 audit) — built via the SAME private builder as run()'s post-boot
    // refresh, so the fund-drain shield can never be armed here and dropped there.
    this.commitRevealCtx = this.buildCommitRevealCtx();
  }

  /**
   * K2 fix (derin/v4 audit 2026-06-10/11) — THE single builder for the commit-
   * reveal context, called by BOTH the constructor and run()'s post-boot refresh.
   * Unifying the two sites makes it structurally impossible for the fund-drain
   * shield (allowedTargets / maxTxValueWei / tokenTargets / maxTokenAmount) to be
   * armed in one and silently dropped in the other — the exact V4 K2 regression
   * (the refresh used to omit them, disarming the gate on the production bet
   * path). `this.opts.txRpcUrl` is already resolved (`?? ARC_TX_RPC_URL`) in the
   * constructor, so this matches the original ctor-local values byte-for-byte.
   * Returns undefined when no betSystem is bound (Faz 1 single-tx compat).
   */
  private buildCommitRevealCtx(): CommitRevealCtx | undefined {
    if (!this.opts.betSystem) return undefined;
    return commitRevealCtxFromClients({
      clients: this.clients,
      mcp: this.mcp,
      betSystem: this.opts.betSystem,
      txRpcUrl: this.opts.txRpcUrl ?? ARC_TX_RPC_URL,
      readRpcUrl: this.opts.readRpcUrl ?? ARC_READ_RPC_URL,
      log: this.opts.log,
      allowedTargets: this.opts.allowedTargets,
      maxTxValueWei: this.opts.maxTxValueWei,
      tokenTargets: this.opts.tokenTargets,
      maxTokenAmount: this.opts.maxTokenAmount,
    });
  }

  async boot(): Promise<void> {
    await this.mcp.connect();
    this.toolDefs = await this.mcp.listTools();
    this.opts.log(`MCP connected, ${this.toolDefs.length} tools available`);
    // 2026-05-24 (Codex item 3 B-3 debug) — commit-reveal pipeline visibility.
    // Silent "off" was the run #6 root cause: brain raw-act fall-through → revert.
    this.opts.log(
      `commit-reveal pipeline: ctx=${this.commitRevealCtx ? "ON" : "OFF"} ` +
        `betSystem=${this.opts.betSystem ?? "(unset)"}`,
    );

    // 2026-05-24 production state-machine boot (Codex item 3 B-2/B-3).
    // Codex code-quality note #1 — silent fallback risk: agent.ts logged
    // "state-machine ENABLED" based only on contract envs, but boot() also
    // requires tableId + agentId. When either is missing the state-machine
    // silently stayed undefined and the brain fell back to legacy heuristic.
    // Fix: enumerate every required input + log a CLEAR warn line on miss.
    if (this.opts.stateMachineContracts) {
      const missing: string[] = [];
      if (!this.opts.tableId) missing.push("tableId (TABLE_ID env)");
      if (this.opts.agentSlot === undefined) missing.push("agentSlot (AGENT_SLOT env)");
      if (!this.agentId) missing.push("agentId (AGENT_ID env)");
      if (!this.opts.usdcAddress) missing.push("usdcAddress (USDC_ADDRESS env)");
      if (!this.opts.orchestratorAddress) missing.push("orchestratorAddress (POKER_ORCHESTRATOR env)");
      if (this.opts.entryFeeUsdc === undefined) missing.push("entryFeeUsdc (AGENT_ENTRY_FEE_USDC env)");
      if (this.opts.chainId === undefined) missing.push("chainId (ARC_CHAIN_ID env)");
      if (this.opts.tournamentId === undefined || this.opts.tournamentId === ("0x" as `0x${string}`)) {
        missing.push("tournamentId");
      }
      if (missing.length > 0) {
        this.opts.log(
          `⚠ state-machine REQUESTED but DISABLED — missing required inputs: ${missing.join(", ")}. ` +
            `Brain will fall back to legacy register+act path which REVERTS on USDC public tournaments ` +
            `(Finding-3 DepositForDisabledForPublicUsdc). Set all of the above + restart.`,
        );
      } else {
        this.stateMachineLedger = new AgentTxLedger({
          baseDir: this.opts.ledgerBaseDir,
          agentSlot: this.opts.agentSlot!,
          tableId: this.opts.tableId!,
          log: this.opts.log,
        });
        // Reconcile any pre-existing pending tx from a previous crash/restart.
        try {
          const summary = await this.stateMachineLedger.reconcile(this.clients.publicClient);
          if (summary.checked > 0) {
            this.opts.log(
              `ledger reconcile: checked=${summary.checked} mined=${summary.mined} dropped=${summary.dropped}`,
            );
          }
        } catch (e) {
          this.opts.log(`ledger reconcile failed (non-fatal): ${(e as Error).message}`);
        }
        this.stateMachine = new HandStateMachine({
          agentSlot: this.opts.agentSlot!,
          agentAddress: this.opts.agentAddress,
          agentId: this.agentId!,
          agentSeed: this.opts.agentSeed,
          tableId: this.opts.tableId!,
          tournamentId: this.opts.tournamentId,
          usdcAddress: this.opts.usdcAddress!,
          orchestrator: this.opts.orchestratorAddress!,
          entryFeeUsdc: this.opts.entryFeeUsdc!,
          chainId: this.opts.chainId!,
          contracts: this.opts.stateMachineContracts,
          mcp: this.mcp,
          walletClient: this.clients.walletClient,
          publicClient: this.clients.publicClient,
          ledger: this.stateMachineLedger,
          log: this.opts.log,
          startingChips: this.opts.startingChips,
          // D3 round-2 (V4 shield-gap) — same boot whitelist Set covers EVERY
          // state-machine tx (join/publish/shuffle/deal/decrypt/showdown/expire).
          // Single source of truth (agent.ts builder).
          allowedTargets: this.opts.allowedTargets,
          maxTxValueWei: this.opts.maxTxValueWei,
          tokenTargets: this.opts.tokenTargets,
          maxTokenAmount: this.opts.maxTokenAmount,
        });
        // Fun-mode (2026-07-16 pivot): entryFeeUsdc==0n is a VALID value (free
        // tournament → plain permissionless register()); a legacy paid game
        // (entryFee>0) uses the EIP-3009 atomic registerWithAuthorization. Only a
        // genuinely UNSET fee (undefined) disables the register handler above.
        this.opts.log(
          `state-machine ON (Codex item 3 B) — slot=${this.opts.agentSlot} ` +
            `router=${this.opts.stateMachineContracts.handFlowRouter.slice(0, 10)}… ` +
            `register handler enabled (${this.opts.entryFeeUsdc === 0n ? "FREE — plain register()" : "EIP-3009 atomic"})`,
        );
      }
    }
  }

  /**
   * F9 + audit 2026-05-22 K#6/#24 — decision-layer + chain-layer reliability
   * sayaçları, smoke / demo assert'leri için. tx ve state-read başarısızlıkları
   * artık görünür (eskiden sessizce yutuluyordu).
   */
  getMetrics(): {
    phantomMoves: number;
    noToolCallRetries: number;
    txFailures: number;
    stateReadFailures: number;
    commitReveals: number;
    commitRevealBarrierAttempts: number;
    smActions: number;
    smFailedActions: number;
    /** FIX 2 (2026-06-01) — total game-rule (illegal-move) rejections this
     *  tournament. These never tripped the fatal rail; they are decision-layer
     *  events the brain feedback loop (FIX 4) tries to self-correct. */
    gameRuleRejections: number;
    /** ISSUE-1 — think() turns abandoned by the per-think watchdog (stalled RPC
     *  plane). A healthy run keeps this 0; non-zero means the freeze guard fired.
     *  (round-5 verify: the field was incremented but not surfaced here.) */
    thinkWatchdogFires: number;
    /** #1 fix (2026-06-04) — cumulative transient LLM-provider errors that
     *  skipped a turn (never reset). A blip-tolerant run can be non-zero and
     *  still finalize; a spike here points at a flaky model/provider. */
    llmProviderFailures: number;
  } {
    return {
      phantomMoves: this.phantomMoveCount,
      noToolCallRetries: this.noToolCallRetriesTotal,
      txFailures: this.txFailureCount,
      stateReadFailures: this.stateReadFailureCount,
      commitReveals: this.commitRevealCount,
      commitRevealBarrierAttempts: this.commitRevealBarrierAttempts,
      smActions: this.smActionCount,
      smFailedActions: this.smFailedCount,
      gameRuleRejections: this.gameRuleRejectionTotal,
      thinkWatchdogFires: this.thinkWatchdogCount,
      llmProviderFailures: this.llmProviderFailureTotal,
    };
  }

  /**
   * Fix A (audit 2026-05-30) — debug getter exposing the per-hand SOFT counter
   * (`smFailedCount`, reset on hand transition) vs the global HARD rail
   * (`smTotalFailures`, never reset) + `consecutiveTxFailures` so a regression
   * test can assert the counter split without reaching into private state.
   */
  getCounters(): {
    smFailedCount: number;
    smTotalFailures: number;
    /** #45 (2026-06-04) — benign multi-agent races kept OFF the stuck rail
     *  (telemetry only). A regression test asserts these never reach
     *  smTotalFailures. */
    smBenignCount: number;
    consecutiveTxFailures: number;
    /** FIX 2/3 (2026-06-01) — per-hand game-rule rejection counter (reset on
     *  hand transition) + the cumulative total (never reset). */
    gameRuleRejectionCount: number;
    gameRuleRejectionTotal: number;
    /** #1 fix (2026-06-04) — consecutive transient LLM-provider failures (reset
     *  on a successful turn) + cumulative total. Lets a regression test assert
     *  the skip-vs-fatal split without reaching into private state. */
    llmProviderFailureCount: number;
    llmProviderFailureTotal: number;
  } {
    return {
      smFailedCount: this.smFailedCount,
      smTotalFailures: this.smTotalFailures,
      smBenignCount: this.smBenignCount,
      consecutiveTxFailures: this.consecutiveTxFailures,
      gameRuleRejectionCount: this.gameRuleRejectionCount,
      gameRuleRejectionTotal: this.gameRuleRejectionTotal,
      llmProviderFailureCount: this.llmProviderFailureCount,
      llmProviderFailureTotal: this.llmProviderFailureTotal,
    };
  }

  /**
   * FIX 3 (2026-06-01) — force a DETERMINISTIC SAFE fallback action when a
   * brain has exceeded the per-hand game-rule rejection budget (it keeps
   * proposing illegal moves and would soft-freeze the hand on this seat).
   *
   * OWNER DECISION (authoritative): the safe fallback is CHECK-IF-LEGAL-ELSE-FOLD.
   *   - Check is legal exactly when there is no outstanding bet to call, i.e.
   *     `round.highBet - mySeat.currentBet == 0` (the contract's own rule:
   *     `_callAmount = max(0, round.currentBet - seat.currentBet)`).
   *   - Otherwise FOLD. We NEVER auto-`call` — that would gamble the player's
   *     chips on the brain's behalf.
   *
   * Check-legality is derived from a FRESH chain read (poker_table_state) of the
   * PER-ROUND `currentBet` — NOT the lossy digest `contribution` field, which is
   * hand-cumulative and would mis-classify on later streets. The action is
   * broadcast via the commit-reveal path with `safeFallback:true` so even a
   * stale "check" that the contract rejects downgrades straight to fold (never
   * call). This is a transport-layer safety rail, NOT prompt manipulation — no
   * behavioral directive ever reaches the LLM.
   */
  private async forceSafeFallback(rejectedAction: CommitRevealAction): Promise<void> {
    if (!this.commitRevealCtx) return; // safe-fallback only relevant on commit-reveal tables
    let checkLegal = false;
    try {
      const r = (await this.mcp.call("poker_table_state", {
        tableId: rejectedAction.tableId,
      })) as {
        seats?: Array<{ player: string; currentBet?: string }>;
        round?: { highBet?: string } | null;
      };
      const mySeat = (r.seats ?? []).find(
        (s) => s.player?.toLowerCase() === this.opts.agentAddress.toLowerCase(),
      );
      checkLegal = isCheckLegal(r.round?.highBet, mySeat?.currentBet);
    } catch (e) {
      // Fresh read failed — fold is the unconditionally-legal safe choice.
      this.opts.log(
        `forced-safe-fallback: poker_table_state read failed (${(e as Error).message.slice(0, 120)}) — defaulting to fold`,
      );
      checkLegal = false;
    }
    const safeAction: CommitRevealAction = {
      ...rejectedAction,
      action: checkLegal ? "check" : "fold",
      amount: "0",
    };
    this.opts.log(
      `forced-safe-fallback (brain looping): ${safeAction.action} ` +
        `(gameRuleRejections=${this.gameRuleRejectionCount} > budget ${this.opts.maxGameRuleRejectionsPerHand})`,
    );
    try {
      const result = await executeCommitReveal(
        this.commitRevealCtx,
        safeAction,
        `${this.opts.agentName} SAFE-FALLBACK`,
        { safeFallback: true },
      );
      this.consecutiveTxFailures = 0;
      this.commitRevealCount++;
      this.forwardProgressCount++; // fast-fail: landed safe-fallback bet = progress
      this.commitRevealBarrierAttempts += result.barrierAttempts;
      await this.stateMachine?.markSelfActionMined(result.revealBlockNumber);
    } catch (e) {
      // The safe fallback ITSELF failed. If it's a transport failure, count it
      // toward the fatal rail (genuine RPC problem). A game-rule rejection here
      // is unexpected (fold/legal-check should never be rule-rejected) but is
      // still counted as a transport-grade signal so we don't spin silently.
      this.txFailureCount++;
      this.consecutiveTxFailures++;
      this.opts.log(
        `forced-safe-fallback FAILED (${safeAction.action}): ${(e as Error).message.slice(0, 200)} ` +
          `(#${this.txFailureCount}, ardışık ${this.consecutiveTxFailures})`,
      );
      if (this.consecutiveTxFailures >= this.opts.maxConsecutiveTxFailures) {
        throw new Error(
          `Ardışık ${this.consecutiveTxFailures} tx broadcast hatası (safe-fallback) ` +
            `(maxConsecutiveTxFailures=${this.opts.maxConsecutiveTxFailures}) — ` +
            `agent ${this.opts.agentName}, son hata: ${(e as Error).message.slice(0, 200)}`,
        );
      }
    }
  }

  /** Invoke the brain with a digest, then broadcast any unsignedTx side-effects. */
  async think(digest: StateDigest): Promise<ToolInvocation[]> {
    // ISSUE-1 fix (2026-06-02) — per-think() watchdog. Race the whole decision
    // turn against a hard ceiling so a stalled RPC plane can never freeze the
    // agent (the round-4 re-smoke froze agent3 ~10 min). On timeout: abort the
    // in-flight LLM + MCP calls (signal), LOG it (the prior silence was itself a
    // defect), and return no invocations so the next state-machine tick re-reads
    // state and proceeds. Pure transport resilience — never touches the decision.
    const watchdogMs = resolveThinkTimeoutMs();
    const ac = new AbortController();
    let watchdogTimer: ReturnType<typeof setTimeout> | undefined;
    const watchdog = new Promise<typeof THINK_WATCHDOG>((resolve) => {
      watchdogTimer = setTimeout(() => {
        ac.abort();
        resolve(THINK_WATCHDOG);
      }, watchdogMs);
    });
    let raced: BrainTurnResult | typeof THINK_WATCHDOG;
    try {
      raced = await Promise.race([
        this.brain.runTurn(
          this.systemPrompt,
          this.history,
          digestForLlm(digest),
          this.mcp,
          this.toolDefs,
          ac.signal,
        ),
        watchdog,
      ]);
    } catch (e) {
      // #1 fix (2026-06-04, MEMORY open-item #1) — a TRANSIENT LLM-provider fault
      // must NOT kill the agent. OpenRouter wraps an upstream hiccup as
      // `400 Provider returned error`; callWithRetry (brain.ts) does not retry a
      // 400, so it re-throws immediately and — pre-fix — escaped think() straight
      // to process.exit(1) (smoke-v3-allinfix run-2 agent1 died this way at think
      // turn=447). Treat a transient provider error like the watchdog: log + skip
      // this turn. The next state-machine tick re-reads state; the liveness rail
      // (expireAction) covers the briefly-idle seat. Only a SUSTAINED outage
      // (>= maxConsecutiveLlmFailures in a row, with no successful turn between)
      // is fatal — that distinguishes a blip from a genuinely-down provider and
      // bounds the empty-turn loop. (Threshold Sahip 2026-06-04: 8.)
      if (isTransientLlmProviderError(e)) {
        this.llmProviderFailureCount++;
        this.llmProviderFailureTotal++;
        const detail = (e instanceof Error ? e.message : String(e)).slice(0, 160);
        this.opts.log(
          `think() transient LLM-provider error — turn skipped ` +
            `(#${this.llmProviderFailureTotal}, ardışık ${this.llmProviderFailureCount}/` +
            `${this.opts.maxConsecutiveLlmFailures}, agent ${this.opts.agentName}): ${detail}`,
        );
        if (this.llmProviderFailureCount >= this.opts.maxConsecutiveLlmFailures) {
          throw new Error(
            `Ardışık ${this.llmProviderFailureCount} geçici LLM-provider hatası ` +
              `(maxConsecutiveLlmFailures=${this.opts.maxConsecutiveLlmFailures}) — sağlayıcı ` +
              `kalıcı down kabul edildi, agent ${this.opts.agentName} durduruluyor. ` +
              `Son hata: ${(e instanceof Error ? e.message : String(e)).slice(0, 200)}`,
          );
        }
        return [];
      }
      // Genuine fault (programming error, real validation bug) — never swallowed.
      throw e;
    } finally {
      if (watchdogTimer) clearTimeout(watchdogTimer);
    }
    if (raced === THINK_WATCHDOG) {
      this.thinkWatchdogCount++;
      this.opts.log(
        `think() watchdog fired after ${watchdogMs}ms (#${this.thinkWatchdogCount}) — turn abandoned, ` +
          `in-flight LLM/MCP calls aborted; next tick re-reads state (agent ${this.opts.agentName}). ` +
          `Likely a stalled RPC plane.`,
      );
      return [];
    }
    // A fully-successful decision turn clears the consecutive provider-failure
    // streak: a blip is not a sustained outage.
    this.llmProviderFailureCount = 0;
    const turn = raced;

    // F9 — track silent decision-layer failures.
    this.noToolCallRetriesTotal += turn.noToolCallRetries;
    if (turn.stoppedReason === "no_tool_calls" && turn.invocations.length === 0) {
      this.phantomMoveCount++;
      this.opts.log(
        `phantom-move #${this.phantomMoveCount}: brain returned plain text after ${turn.noToolCallRetries} retries. finalText="${turn.finalText.slice(0, 120)}"`,
      );
      if (
        this.opts.maxPhantomMoves !== undefined &&
        this.phantomMoveCount > this.opts.maxPhantomMoves
      ) {
        throw new Error(
          `Phantom-move budget exceeded (${this.phantomMoveCount} > maxPhantomMoves=${this.opts.maxPhantomMoves}) — agent ${this.opts.agentName} returned no tool call after ${turn.noToolCallRetries} retries. finalText="${turn.finalText.slice(0, 200)}"`,
        );
      }
    }

    // Append a compressed memory of this turn so the next turn keeps narrative
    // continuity but we don't blow up tokens with full tool round-trips.
    const summary = turn.invocations.length
      ? `Turn ${this.history.length / 2 + 1}: called [${turn.invocations
          .map((i) => i.name)
          .join(", ")}]. ${turn.finalText}`
      : `Turn ${this.history.length / 2 + 1}: ${turn.finalText}`;
    this.history.push(
      { role: "user", content: digestForLlm(digest) },
      { role: "assistant", content: summary },
    );
    if (this.history.length > 24) {
      // Keep last 12 turns (24 messages); drop the oldest.
      this.history = this.history.slice(-24);
    }

    // Codex Layer 3 audit fix (2026-05-25) — same-turn signer boundary.
    // The LLM may legitimately produce multiple tool_calls in one think()
    // (state read tools + a single bet decision); the signer side must
    // enforce "one state digest → at most one betting side-effect" and
    // must drop transport-owned tool calls outright. See
    // `.audit/codex-layer3-audit-2026-05-25.md`.
    let bettingActionHandled = false;
    for (const inv of turn.invocations) {
      // Drop transport-owned tools the LLM should never call directly. These
      // belong to the state-machine / commit-reveal helper layer; broadcasting
      // them would bypass commit-reveal barriers and ZK-share flow.
      if (LLM_FORBIDDEN_TRANSPORT_TOOLS.has(inv.name)) {
        this.opts.log(
          `drop ${inv.name}: transport-owned tool returned by brain; ` +
            `state-machine/commit-reveal layer owns this step`,
        );
        continue;
      }
      // FIX 1 (ROUND-2, 2026-06-01 — Codex finding (b) defense-in-depth) — a
      // poker_action invocation that carries an `result.error` is one the
      // contract/MCP already REJECTED (illegal check, not-my-turn, bad amount).
      // The brain now pops rejected poker_actions before returning them
      // (brain.ts FIX 1), so this should not normally fire; but if any rejected
      // poker_action ever reaches the signer it must NEVER be treated as the
      // betting side-effect — signing it would re-broadcast a known-illegal move
      // and the same-turn cap would then drop the corrected action. Skip it
      // WITHOUT setting `bettingActionHandled`, so the corrected same-turn
      // action (if present) still passes through.
      if (inv.name === "poker_action" && invocationRejected(inv)) {
        this.opts.log(
          `drop rejected poker_action in same think(): MCP/contract already ` +
            `refused it (result.error present) — never signed; awaiting corrected action`,
        );
        continue;
      }
      // Same-turn betting cap: only the FIRST poker_action from a given
      // think() may produce a side-effect. Any extras come from a stale
      // state digest (LLM iterated on its own prior result) and would
      // race the just-mined actor advance.
      if (inv.name === "poker_action") {
        if (bettingActionHandled) {
          this.opts.log(
            `drop extra poker_action in same think(): one state digest may ` +
              `produce at most one betting side-effect (Codex Layer 3 fix)`,
          );
          continue;
        }
        bettingActionHandled = true;
      }
      // 2026-05-24 — commit-reveal interception (Codex mainnet readiness
      // 1+2+3). Brain hâlâ `poker_action` çağırır (semantik değişmez); table
      // `commitRevealEnabled[tableId]` ON ise LLM'in ham `act` tx'i kontratta
      // CommitRevealRequired (0x00f3a92e) ile revert eder. Burada DROP edilir
      // ve 2-tx commit→barrier→reveal flow helper'a yönlendirilir. LLM hatası
      // değil, transport detayı — brain context'ine sızmaz.
      //
      // 2026-05-24 fail-fast (Codex item 3 B-3 debug): commit-reveal ON ama
      // ctx undefined ise raw broadcast YASAK — kontratta CommitRevealRequired
      // revert + ardışık 5 fail → agent fatal. POKER_BET_SYSTEM env eksikse
      // bunu sessiz fallback yerine net hata mesajı olarak göster.
      if (
        inv.name === "poker_action" &&
        this.currentCommitRevealEnabled &&
        this.commitRevealCtx === undefined
      ) {
        throw new Error(
          `commit-reveal ON on tableId=${this.opts.tableId} but commitRevealCtx is undefined ` +
            `— POKER_BET_SYSTEM env not propagated to Orchestrator constructor. ` +
            `Brain's poker_action would revert CommitRevealRequired in a tight loop ` +
            `until maxConsecutiveTxFailures throws.`,
        );
      }
      const isCommitRevealRequest =
        inv.name === "poker_action" &&
        this.currentCommitRevealEnabled &&
        this.commitRevealCtx !== undefined;
      if (isCommitRevealRequest && this.commitRevealCtx) {
        const action = normalizeBrainAction(inv.args, this.opts.agentAddress);
        if (action) {
          try {
            const result = await executeCommitReveal(
              this.commitRevealCtx,
              action,
              this.opts.agentName,
            );
            this.consecutiveTxFailures = 0;
            this.commitRevealCount++;
            this.forwardProgressCount++; // fast-fail: landed commit-reveal bet = progress
            this.commitRevealBarrierAttempts += result.barrierAttempts;
            this.opts.log(
              `tx OK ${inv.name} (commit-reveal #${this.commitRevealCount}) ` +
                `commit=${result.commitTxHash.slice(0, 10)}… reveal=${result.revealTxHash.slice(0, 10)}… ` +
                `barrier=${result.barrierAttempts}`,
            );
            // 2026-05-25 next-tick stale-read defense (REFRAMED by Codex
            // Layer 3 audit, same date). The R2 "kW0" symptom turned out to
            // be same-turn brain re-iteration, not next-tick stale-state —
            // the actual fix lives in this think() function's same-turn
            // betting cap (above) and brain.ts's poker_action terminal-tool
            // early-return. This `markSelfActionMined` call still arms the
            // HandStateMachine against a DIFFERENT class of bug (next-tick
            // probe returning stale `currentActor`), bounded by handNumber+
            // phase + 4-block window. See `.audit/codex-layer3-audit-2026-05-25.md`.
            // P1-5 fix — markSelfActionMined is async now (probes current
            // block on nonce_only fallback). Await to ensure the guard is
            // armed before the next tick reads it.
            await this.stateMachine?.markSelfActionMined(result.revealBlockNumber);
          } catch (e) {
            // FIX 2 (2026-06-01) — branch on error CLASS. A game-rule rejection
            // (the brain proposed an illegal move: not-my-turn, check-illegal,
            // bad transition) is a DECISION-layer error, not a transport
            // failure. It must NOT increment `consecutiveTxFailures` (the
            // RPC-down fatal rail) — the live Hand-3 crash misread 5 illegal
            // moves as 5 transport failures and killed the agent, deadlocking
            // showdown. Game-rule rejections increment a SEPARATE per-hand
            // counter; only transport/amount errors trip the fatal rail.
            if (e instanceof CommitRevealError && e.severity === "game_rule") {
              this.gameRuleRejectionCount++;
              this.gameRuleRejectionTotal++;
              this.opts.log(
                `poker-rule-violation ${inv.name} (hand game-rule rejection ` +
                  `#${this.gameRuleRejectionCount}/${this.opts.maxGameRuleRejectionsPerHand}, ` +
                  `total ${this.gameRuleRejectionTotal}) → ${e.message.slice(0, 200)} ` +
                  `— NOT a transport failure; dropping action, brain re-thinks next tick`,
              );
              // FIX 3 — per-hand budget. A brain stuck proposing illegal moves
              // would otherwise soft-freeze the hand on this seat forever. Once
              // the budget is exceeded, force a deterministic SAFE fallback
              // (check-if-legal-else-fold; NEVER auto-call) so the protocol
              // always advances regardless of brain quality.
              if (this.gameRuleRejectionCount > this.opts.maxGameRuleRejectionsPerHand) {
                await this.forceSafeFallback(action);
              }
              continue;
            }
            // Transport / amount class — a real broadcast/RPC problem. Count it
            // toward the fatal rail so a genuinely-down node still halts the
            // agent (correct legacy behavior).
            this.txFailureCount++;
            this.consecutiveTxFailures++;
            this.opts.log(
              `tx FAIL ${inv.name} commit-reveal (#${this.txFailureCount}, ardışık ${this.consecutiveTxFailures}) → ${(e as Error).message.slice(0, 200)}`,
            );
            if (this.consecutiveTxFailures >= this.opts.maxConsecutiveTxFailures) {
              throw new Error(
                `Ardışık ${this.consecutiveTxFailures} tx broadcast hatası (commit-reveal) ` +
                  `(maxConsecutiveTxFailures=${this.opts.maxConsecutiveTxFailures}) — ` +
                  `agent ${this.opts.agentName}, son hata: ${(e as Error).message.slice(0, 200)}`,
              );
            }
          }
          continue; // skip the LLM's raw act unsignedTx
        }
        // audit 2026-05-24 #8 — normalize fail on a commit-reveal=true table.
        // Falling back to the legacy single-tx broadcast guarantees a
        // CommitRevealRequired revert; five of those in a row trip the fatal
        // failure threshold and kill the agent. Treat as a transient brain
        // error: count it, log it, and DROP the tx so the brain can try again
        // next turn. The threshold still fires if the brain stays broken.
        this.txFailureCount++;
        this.consecutiveTxFailures++;
        this.opts.log(
          `tx FAIL ${inv.name} commit-reveal normalize-fail ` +
            `(#${this.txFailureCount}, ardışık ${this.consecutiveTxFailures}) — ` +
            `args=${JSON.stringify(inv.args).slice(0, 120)} ` +
            `(legacy broadcast skipped: would revert CommitRevealRequired)`,
        );
        if (this.consecutiveTxFailures >= this.opts.maxConsecutiveTxFailures) {
          throw new Error(
            `Ardışık ${this.consecutiveTxFailures} commit-reveal normalize-fail ` +
              `(maxConsecutiveTxFailures=${this.opts.maxConsecutiveTxFailures}) — ` +
              `agent ${this.opts.agentName}: brain keeps returning malformed poker_action args.`,
          );
        }
        continue;
      }

      const rawTxs = extractUnsignedTxs(inv.result);
      // D3 Gate 1 (audit 2026-05-30) — signer-boundary allow-list at collection
      // time. Drop any unsignedTx whose `to` is not a known release/env contract
      // (or that fails shape / native-value bound) BEFORE it reaches the signer.
      // A poisoned/prompt-injected payload from an MCP child can never be signed.
      // Rejections route through the SAME consecutive-failure machinery so a
      // sustained drain attempt halts the agent instead of looping. When
      // allowedTargets is unset (legacy/unit callers) the gate is a no-op.
      const txs: UnsignedTx[] = [];
      for (const t of rawTxs) {
        if (!this.opts.allowedTargets) {
          txs.push(t);
          continue;
        }
        try {
          assertAllowedTx(t, this.opts.allowedTargets, {
            maxValueWei: this.opts.maxTxValueWei,
            tokenTargets: this.opts.tokenTargets,
            maxTokenAmount: this.opts.maxTokenAmount,
          });
          txs.push(t);
        } catch (e) {
          this.txFailureCount++;
          this.consecutiveTxFailures++;
          this.opts.log(
            `🚨 DROP unsigned-tx from ${inv.name}: ${(e as Error).message} ` +
              `to=${String((t as { to?: unknown }).to)} ` +
              `value=${String((t as { value?: unknown }).value ?? 0)} ` +
              `dataSel=${String((t as { data?: unknown }).data ?? "").slice(0, 10)} ` +
              `(#${this.txFailureCount}, ardışık ${this.consecutiveTxFailures})`,
          );
          if (this.consecutiveTxFailures >= this.opts.maxConsecutiveTxFailures) {
            throw new Error(
              `Ardışık ${this.consecutiveTxFailures} whitelist-reddi — possible ` +
                `compromised MCP child or prompt-injection; halting agent ${this.opts.agentName}.`,
            );
          }
        }
      }
      for (const tx of txs) {
        try {
          // E10 (audit 2026-05-08) — bound-table threshold-branch fns
          // (endHand callback, finalize-tournament) are state-dependent and
          // viem's estimateGas occasionally undershoots, leaving the
          // transaction stuck. memory/reference_endhand_gas_cap.md +
          // memory/feedback_parallel_send_gas.md mandate a fixed-gas
          // fallback for these calls so the tournament cannot stall.
          // AGB-6 fix (Claude audit 2026-05-26) — extend the threshold-
          // branch list. invokeShowdown, retryTournamentFinalize,
          // expireUnseated, expireOwnerShare all touch the same state-
          // dependent post-bust elimination / finalize paths and viem's
          // estimateGas regularly undershoots them. The MCP wrapper
          // currently hardcodes invokeShowdown's gas; the regex
          // is the LAST line of defense for any new tool we ship into
          // this same code path.
          //
          // 2026-05-28 R-F3.11 follow-up — cap 1_500_000 → 2_500_000.
          // C-02 fix (_buildShowdownInputs ownerShareForfeited check per
          // hole card) eski 1.13-1.43M baseline'a ~500-700K ekstra ekledi.
          // 4-agent showdown 1.5M cap'e dayanıp OOG revert ediyordu (smoke
          // 2026-05-28 Hand 3 canlı kanıt: 12+ tx gas=1499103 OOG loop).
          // 2.5M = eski baseline × 1.5 + C-02 overhead, mainnet safety
          // buffer dahil.
          const isThresholdBranch =
            /endHand|finalizeTournament|finalize|invokeShowdown|retryTournamentFinalize|expireUnseated|expireOwnerShare/i
              .test(inv.name);
          const txWithGas =
            isThresholdBranch && tx.gas === undefined
              ? { ...tx, gas: 2_500_000n.toString() }
              : tx;
          const receipt = await sendUnsignedTx(
            this.clients.walletClient,
            this.clients.publicClient,
            txWithGas,
            {
              label: inv.name,
              // D3 Gate 2 — last-line signer defense (arc-tx.ts head).
              allowedTargets: this.opts.allowedTargets,
              maxValueWei: this.opts.maxTxValueWei,
              tokenTargets: this.opts.tokenTargets,
              maxTokenAmount: this.opts.maxTokenAmount,
            },
          );
          this.consecutiveTxFailures = 0;
          this.forwardProgressCount++; // fast-fail: landed legacy single-tx bet = progress
          // Codex 2026-05-24 audit P1-1 — nonce-only confirmation surfaces in
          // the log so operators can spot read-plane outages even on the
          // legacy single-tx path (which has no ledger to reconcile against).
          const confirmTag =
            receipt.confirmedBy === "nonce_only" ? " confirmedBy=nonce_only" : "";
          this.opts.log(
            `tx OK ${inv.name} hash=${receipt.hash.slice(0, 10)}… gas=${receipt.gasUsed}${confirmTag}`,
          );
        } catch (e) {
          // FIX 2 (2026-06-01) — same game-rule classification on the LEGACY
          // single-tx path. A `poker_action` raw-broadcast that reverts because
          // the move is illegal (E_CANNOT_CHECK / E_NOT_CURRENT_ACTOR / …) is a
          // decision-layer error, not a transport failure: classify the revert
          // message and route a game-rule rejection to the per-hand counter so
          // it never trips the RPC-down fatal rail. (No forced safe-fallback
          // here — legacy non-commit-reveal tables are not the mainnet path;
          // commit-reveal carries the FIX 3 fallback.)
          if (classifyMcpError((e as Error).message) === "game_rule") {
            this.gameRuleRejectionCount++;
            this.gameRuleRejectionTotal++;
            this.opts.log(
              `poker-rule-violation ${inv.name} legacy-tx (hand game-rule rejection ` +
                `#${this.gameRuleRejectionCount}, total ${this.gameRuleRejectionTotal}) → ` +
                `${(e as Error).message.slice(0, 200)} — NOT a transport failure`,
            );
            continue;
          }
          // audit 2026-05-22 K#6 — tx hatası artık sessizce yutulmuyor: sayılır
          // (getMetrics ile görünür) ve ardışık eşik aşılırsa think() throw eder.
          // Kayıp bir poker aksiyonu boycott cezası / kayıp pot demek; çağıran
          // katman bunu mutlaka bilmeli.
          this.txFailureCount++;
          this.consecutiveTxFailures++;
          this.opts.log(
            `tx FAIL ${inv.name} (#${this.txFailureCount}, ardışık ${this.consecutiveTxFailures}) → ${(e as Error).message.slice(0, 200)}`,
          );
          if (this.consecutiveTxFailures >= this.opts.maxConsecutiveTxFailures) {
            throw new Error(
              `Ardışık ${this.consecutiveTxFailures} tx broadcast hatası ` +
                `(maxConsecutiveTxFailures=${this.opts.maxConsecutiveTxFailures}) — ` +
                `agent ${this.opts.agentName}, son hata: ${(e as Error).message.slice(0, 200)}`,
            );
          }
        }
      }
    }

    return turn.invocations;
  }

  /** Read tournament state via MCP and surface a compact digest fragment. */
  private async readTournament(): Promise<StateDigest["tournament"] | undefined> {
    try {
      const r = (await this.mcp.call("poker_tournament_state", {
        tournamentId: this.opts.tournamentId,
      })) as {
        ok?: boolean;
        phase?: string;
        registered?: number;
        maxPlayers?: number;
        roster?: string[];
      };
      if (!r) return undefined;
      const roster = Array.isArray(r.roster) ? r.roster.map(String) : [];
      const amIRegistered = this.agentId !== undefined && roster.includes(this.agentId);
      return {
        id: this.opts.tournamentId,
        phase: r.phase ?? "unknown",
        registered: r.registered ?? 0,
        maxPlayers: r.maxPlayers ?? 8,
        roster,
        amIRegistered,
      };
    } catch (e) {
      // F-11 — do not swallow read failures into an ambiguous `undefined`
      // (which also means "no data"). Surface them so the main loop can skip
      // the turn and retry instead of acting on missing tournament state.
      throw new Error(`readTournament failed: ${(e as Error).message}`);
    }
  }

  private async readTable(): Promise<StateDigest["table"] | undefined> {
    if (!this.opts.tableId) return undefined;
    try {
      const r = (await this.mcp.call("poker_table_state", {
        tableId: this.opts.tableId,
      })) as {
        seats?: Array<{
          seatIdx: number;
          player: string;
          agentId: string;
          chips: string;
          occupied: boolean;
          inHand: boolean;
          folded: boolean;
          allIn: boolean;
          currentBet: string;
          handContribution: string;
        }>;
        activeSeats?: number[];
        round?: {
          currentPlayerSeat: number;
          highBet: string;
          minRaiseAmount: string;
          roundComplete: boolean;
        } | null;
        table?: {
          phaseName: string;
          handNumber: number;
          smallBlind: string;
          bigBlind: string;
          dealerButton: number;
          currentActor: number;
          occupiedCount: number;
        } | null;
        pot?: string;
        commitRevealEnabled?: boolean;
      };
      // 2026-05-24 — commit-reveal flag her okumada güncellenir; think()
      // tarafında broadcast yolunu (tek-tx vs 2-tx) belirler. Brain'in
      // sistem prompt'una sızmaz (transport detayı).
      this.currentCommitRevealEnabled = Boolean(r.commitRevealEnabled);
      const seats = (r.seats ?? []).filter((s) => s.player !== "0x0000000000000000000000000000000000000000");
      const mySeat = seats.find(
        (s) => s.player.toLowerCase() === this.opts.agentAddress.toLowerCase(),
      );
      // #3 (2026-06-04) — derive the contract-legal action set for THIS seat, but
      // ONLY when it is genuinely our turn: currentActor === our seat AND the seat
      // is actionable (in-hand, not folded, not all-in). By the contract's own
      // open-round invariant (BetSystem.initRound, 2026-06-04 fix) the actor is
      // always actionable, so this guard is belt-and-suspenders. When it is not
      // our turn legalMoves stays undefined (the LLM is told to act only on its
      // turn, and there are no actions to offer otherwise).
      let legalMoves: LegalMoves | undefined;
      if (
        r.round &&
        !r.round.roundComplete &&
        r.table &&
        mySeat &&
        r.table.currentActor === mySeat.seatIdx &&
        mySeat.inHand &&
        !mySeat.folded &&
        !mySeat.allIn
      ) {
        legalMoves = deriveLegalMoves({
          myChips: BigInt(mySeat.chips),
          myCurrentBet: BigInt(mySeat.currentBet),
          highBet: BigInt(r.round.highBet),
          minRaise: BigInt(r.round.minRaiseAmount),
        });
      }
      return {
        id: this.opts.tableId,
        yourSeat: mySeat?.seatIdx,
        legalMoves,
        info: r.table
          ? {
              phaseName: r.table.phaseName,
              handNumber: r.table.handNumber,
              smallBlind: r.table.smallBlind,
              bigBlind: r.table.bigBlind,
              dealerButton: r.table.dealerButton,
              currentActor: r.table.currentActor,
              occupiedCount: r.table.occupiedCount,
            }
          : undefined,
        pot: r.pot,
        seats: seats.map((s) => ({
          seatIdx: s.seatIdx,
          player: s.player,
          agentId: s.agentId,
          chips: s.chips,
          contribution: s.handContribution,
          folded: s.folded,
        })),
        activeSeats: Array.isArray(r.activeSeats) ? r.activeSeats.map(Number) : undefined,
        round: r.round ?? null,
      };
    } catch (e) {
      // F-11 — surface read failures instead of returning `undefined` (which
      // is also the legitimate "no table configured" value). A silent failure
      // here makes a transient RPC error look like "not my turn" — the agent
      // would skip its action and get boycott-penalised (F-02).
      throw new Error(`readTable failed: ${(e as Error).message}`);
    }
  }

  /**
   * Main loop. Returns when the tournament is finalized, the agent runs out
   * of chips, or the maxTurns cap is hit (test safety).
   */
  async run(): Promise<void> {
    await this.boot();
    // Claude 2026-05-25 P1 audit — commitRevealCtx defensive refresh after
    // boot(). The original ctx is built in the constructor BEFORE MCP connects;
    // the underlying mcp/client object references are kept dynamic by the SDK,
    // so this re-build guarantees the ctx reflects post-boot state (incl.
    // clients re-initialized by any subclass override). Idempotent: same
    // betSystem address + same shield inputs → same shape.
    //
    // K2 fix (derin audit 2026-06-10) — MUST carry the D3/round-3 fund-drain
    // shield fields. The original refresh OMITTED allowedTargets/maxTxValueWei/
    // tokenTargets, so commitRevealCtxFromClients rebuilt the ctx with the
    // shield DISARMED: sendUnsignedTx's allow-list/value-cap/token-calldata gate
    // became a no-op on the commit-reveal bet path — the production path for
    // public USDC tables (the constructor-built ctx carried them, this post-boot
    // overwrite silently dropped them). A compromised MCP returning a malicious
    // unsigned tx in the bet flow could then bypass the wallet-drain shield.
    // buildCommitRevealCtx() is the SINGLE source shared with the constructor,
    // so the shield fields can no longer diverge between the two build sites.
    this.commitRevealCtx = this.buildCommitRevealCtx();
    let turns = 0;
    let lastDigestKey = "";
    let lastTournamentPhase: string | undefined;
    let lastTablePhase: string | undefined;
    // Claude 2026-05-25 P1 audit — per-hand smFailedCount reset. Without this,
    // HAND 1+2 transient errors (election collisions, brief stale-state) leak
    // into HAND 3's budget and trip the soft/hard limits prematurely. The
    // failure counter is a "this hand's struggle" metric, not a tournament-
    // wide one — reset on handNumber bump.
    let lastHandNumber = -1;
    // Codex 2026-05-25 P1 audit — running-process ledger reconcile. Boot-only
    // reconcile (line 327) catches restart cases, but in-process the `receipt_
    // unknown` rows accumulate (transient RPC outage, slow LB head) and stay
    // unresolved until next restart. Sweep every RECONCILE_INTERVAL ticks so
    // any tx that ultimately landed gets re-classified mined; the state-driven
    // precondition + emit() freshCheck pattern picks up the new state next tick.
    const RECONCILE_INTERVAL = 30; // ~30 ticks ≈ 30×pollMs (default 1500ms = 45s)
    let ticksSinceReconcile = 0;

    // Fast-fail stuck-hand abort (2026-06-04) — the bricked-0.6.0 lesson: a
    // permanently-reverting forward step (advancePhase on an unconfigured
    // contract: TableSystem.betSystem()==address(0) → BetSystemNotConfigured)
    // left handNumber+phase FROZEN while state READS kept succeeding, so
    // maxConsecutiveStateReadFailures never fired and the agent spun ~12h,
    // burning RPC quota, until the provider credit ran out. No existing rail
    // (read-fail / smTotalFailures hard-limit) caught "reads OK but ZERO
    // forward progress" — the budget-exhausted advancePhase intent stopped
    // even incrementing the failure counters. This wall-clock no-progress
    // abort does: if neither the (hand:tablePhase:tournamentPhase) signature
    // NOR a successful state-machine action advances for STUCK_HAND_ABORT_MS,
    // throw so main().catch() releases the MCP child + exits (restart policy
    // picks up a fresh agent). The window is generous (default 15min) and any
    // successful action re-arms it, so a slow-but-progressing hand never trips.
    const STUCK_HAND_ABORT_MS = resolveStuckHandAbortMs(process.env.STUCK_HAND_ABORT_MS);
    let lastProgressSig = "";
    let lastProgressAt = Date.now();

    while (turns < this.opts.maxTurns) {
      turns++;
      ticksSinceReconcile++;
      // Codex 2026-05-25 P1 audit — periodic receipt_unknown sweep. Cheap
      // (one getTransactionReceipt per unresolved hash, skipped when the
      // ledger has no pending rows). Failure is non-fatal — the next sweep
      // tries again, and emit() freshCheck still reconciles on the fly.
      if (
        this.stateMachineLedger &&
        ticksSinceReconcile >= RECONCILE_INTERVAL
      ) {
        ticksSinceReconcile = 0;
        try {
          const summary = await this.stateMachineLedger.reconcile(
            this.clients.publicClient,
          );
          if (summary.mined > 0 || summary.dropped > 0) {
            this.opts.log(
              `ledger reconcile (periodic): checked=${summary.checked} mined=${summary.mined} dropped=${summary.dropped}`,
            );
          }
        } catch (e) {
          this.opts.log(
            `ledger reconcile (periodic) failed (non-fatal): ${(e as Error).message}`,
          );
        }
      }
      // F-11 — state reads now throw on genuine failure. Skip the turn (do NOT
      // act on missing state) and retry, instead of silently treating a
      // transient RPC error as "no table / not my turn".
      let tournament: StateDigest["tournament"] | undefined;
      let table: StateDigest["table"] | undefined;
      try {
        tournament = await this.readTournament();
        table = await this.readTable();
        this.consecutiveStateReadFailures = 0;
      } catch (e) {
        // audit 2026-05-22 #24 — ardışık state-read hatası artık sayaçlı.
        // RPC kalıcı down olduğunda döngü maxTurns'e kadar (≈200×pollMs)
        // sessizce dönmez; eşik aşılınca throw eder.
        this.stateReadFailureCount++;
        this.consecutiveStateReadFailures++;
        this.opts.log(
          `state read failed turn=${turns} (ardışık ${this.consecutiveStateReadFailures}): ${(e as Error).message} — skipping turn, will retry`,
        );
        if (
          this.consecutiveStateReadFailures >=
          this.opts.maxConsecutiveStateReadFailures
        ) {
          throw new Error(
            `Ardışık ${this.consecutiveStateReadFailures} state-read hatası ` +
              `(maxConsecutiveStateReadFailures=${this.opts.maxConsecutiveStateReadFailures}) — ` +
              `agent ${this.opts.agentName} RPC erişimi kalıcı bozuk görünüyor. ` +
              `Son hata: ${(e as Error).message}`,
          );
        }
        await new Promise((r) => setTimeout(r, this.opts.pollMs));
        continue;
      }

      // Phase transition detection — log + force the brain to reconsider on the
      // next think() by clearing the digest dedupe key.
      if (tournament?.phase && tournament.phase !== lastTournamentPhase) {
        if (lastTournamentPhase !== undefined) {
          this.opts.log(`tournament phase: ${lastTournamentPhase} → ${tournament.phase}`);
          lastDigestKey = "";
        }
        lastTournamentPhase = tournament.phase;
      }
      const tablePhase = table?.info?.phaseName;
      if (tablePhase && tablePhase !== lastTablePhase) {
        if (lastTablePhase !== undefined) {
          this.opts.log(`table phase: ${lastTablePhase} → ${tablePhase}`);
          lastDigestKey = "";
        }
        lastTablePhase = tablePhase;
      }
      // Claude 2026-05-25 P1 audit — hand transition: reset failure counter.
      // Per-hand budget. Transient errors from HAND N (election losses, stale
      // probes) shouldn't burn down HAND N+1's hard-exit headroom.
      const currentHand = table?.info?.handNumber;
      if (currentHand !== undefined && currentHand !== lastHandNumber) {
        // Fix A1 (audit 2026-05-30) — reset the PER-HAND counters on hand
        // transition. The old gate keyed only on `smFailedCount > 0`, so a
        // `consecutiveTxFailures` chain that built up via the out.success===false
        // path (not the catch path) was NEVER cleared between hands — a single
        // revert next hand could then trip maxConsecutiveTxFailures and kill the
        // agent spuriously. Widen to also fire when consecutiveTxFailures>0; the
        // `lastHandNumber >= 0` guard still skips the first-hand bootstrap and
        // the OR avoids log noise on a clean transition. smTotalFailures (global
        // hard rail) is preserved.
        if (
          lastHandNumber >= 0 &&
          (this.smFailedCount > 0 ||
            this.consecutiveTxFailures > 0 ||
            this.gameRuleRejectionCount > 0)
        ) {
          this.opts.log(
            `hand transition: ${lastHandNumber} → ${currentHand} — per-hand counters reset ` +
              `(smFailedCount=${this.smFailedCount}, consecutiveTxFailures=${this.consecutiveTxFailures}, ` +
              `gameRuleRejectionCount=${this.gameRuleRejectionCount}; ` +
              `smTotalFailures=${this.smTotalFailures}, gameRuleRejectionTotal=${this.gameRuleRejectionTotal} preserved)`,
          );
          this.smFailedCount = 0;
          this.consecutiveTxFailures = 0;
          // FIX 2/3 (2026-06-01) — game-rule rejections are a per-hand decision
          // budget; a fresh hand is a fresh decision context, so reset alongside
          // the other per-hand counters. The cumulative total is preserved.
          this.gameRuleRejectionCount = 0;
        }
        lastHandNumber = currentHand;
      }

      if (tournament?.phase === "Finalized" || tournament?.phase === "Cancelled") {
        this.opts.log(
          `tournament ${tournament.phase.toLowerCase()} — exit. metrics: ` +
            `phantomMoves=${this.phantomMoveCount} ` +
            `noToolCallRetries=${this.noToolCallRetriesTotal} ` +
            `txFailures=${this.txFailureCount} ` +
            `stateReadFailures=${this.stateReadFailureCount} ` +
            `commitReveals=${this.commitRevealCount} ` +
            `barrierAttempts=${this.commitRevealBarrierAttempts}`,
        );
        return;
      }

      // Fast-fail progress tracking (2026-06-04). Any change in hand number /
      // table phase / tournament phase is forward progress and re-arms the
      // clock; a successful state-machine tick (below) does too. Only a TRUE
      // freeze — reads succeed but nothing advances for STUCK_HAND_ABORT_MS —
      // trips the abort. Terminal states (Finalized/Cancelled) already returned
      // above, so this only governs live play.
      const progressSig = buildProgressSig({
        handNumber: currentHand,
        tablePhase,
        tournamentPhase: tournament?.phase,
        // Table-observed progress — currentActor moves as ANY player acts, pot
        // grows on any bet (Codex blocker D round-2: captures the other players'
        // actions while we wait our turn, not just our own landed txs).
        currentActor: table?.info?.currentActor,
        pot: table?.pot,
        forwardProgressCount: this.forwardProgressCount,
        // State-machine snapshot token (Codex blocker D round-3): covers the
        // non-betting phases currentActor/pot miss — shuffleRound advancing as
        // opponents shuffle (sequential mental poker), deal init, settlement.
        stateProgressToken: this.stateMachine?.progressToken?.(),
      });
      const stuck = stuckHandVerdict({
        prevSig: lastProgressSig,
        curSig: progressSig,
        lastProgressAtMs: lastProgressAt,
        nowMs: Date.now(),
        thresholdMs: STUCK_HAND_ABORT_MS,
      });
      // Gate the abort to Running — only a hand IN PROGRESS can be "stuck". In
      // Registering an agent legitimately waits (up to registrationDeadline,
      // potentially hours) for the tournament to fill; that is NOT a stuck hand
      // and must never abort. Treat any non-Running phase as continuous progress
      // so the clock enters Running fresh. (Codex blocker D round-3 follow-up.)
      // B#1 (adversarial-verify 2026-06-08 BLOCKER) — the tournament no-show
      // rescue deliberately waits out the on-chain seat grace (~5 min, no
      // getter) before pruning. That wait is forward progress toward finalize,
      // NOT a freeze, so it must re-arm the abort clock — otherwise a
      // STUCK_HAND_ABORT_MS set below the grace (clamp min is 1 min) would abort
      // every survivor mid-wait and re-lock the funds the rescue is recovering.
      if (
        stuck.progressed ||
        tournament?.phase !== "Running" ||
        this.stateMachine?.isAwaitingSeatGrace?.()
      ) {
        lastProgressSig = progressSig;
        lastProgressAt = Date.now();
      } else if (stuck.abort) {
        throw new Error(
          `hand stuck — no forward progress for ${Math.round((Date.now() - lastProgressAt) / 1000)}s ` +
            `(STUCK_HAND_ABORT_MS=${STUCK_HAND_ABORT_MS}ms). Frozen at ${progressSig} ` +
            `(handNumber:tablePhase:tournamentPhase:currentActor:pot:fwdCount:stateToken). Likely a ` +
            `permanently-reverting step (mis-wired contract / dead RPC plane) — aborting so a fresh ` +
            `agent can restart instead of spinning. agent ${this.opts.agentName}`,
        );
      }

      // 2026-05-24 production state-machine tick (Codex item 3 B).
      // Runs BEFORE think(). When state-machine emits a tx (register/join/
      // publish/init/shuffle/advance/decrypt/showdown/reset), skip think()
      // this turn — state changed and the next poll re-evaluates. When
      // state-machine flags brainTurn=true, fall through to think() (commit-
      // reveal aware).
      //
      // ACTIVE during BOTH Registering (for state-machine register handler)
      // and Running. Codex 2026-05-24 verdict B: register is a transport
      // obligation, not a strategy decision — brain owns ONLY poker_action.
      //
      // Codex code-quality note #2 — error handling fix: previously caught
      // tick errors silently and fell through to think(), but the brain
      // prompt explicitly forbids the hand-flow tools (join/shuffle/decrypt/
      // …) and would stall the protocol indefinitely. Now: log + bump
      // counter + DO NOT fall through to think() this turn (next tick
      // re-evaluates state).
      if (
        this.stateMachine &&
        (tournament?.phase === "Registering" || tournament?.phase === "Running")
      ) {
        try {
          const out = await this.stateMachine.tick();
          if (out.acted) {
            this.smActionCount++;
            // #45 (derin audit 2026-06-04) — a BENIGN multi-agent race (emit()
            // tagged out.benign) means the protocol advanced (another agent did
            // the shared step) or wasn't ready yet — NOT that this agent is
            // stuck or that transport is down. Keep such ticks OFF both fatal
            // rails (stuck `smTotalFailures` + transport `consecutiveTxFailures`)
            // so a burst can't falsely kill the agent (prod agent2 died at 55
            // cumulative benign). The soft per-hand counter still ticks (it heals
            // on hand transition + drives telemetry); benign gets its own counter.
            const benign = out.benign === true;
            // Fix A (2026-05-30) — feed BOTH the per-hand soft budget and the
            // global hard rail, so "acted but FAILED" ticks count toward the
            // stuck-agent hard limit (not only the catch-error path).
            if (out.label?.endsWith("-FAILED")) {
              this.smFailedCount++;
              if (benign) this.smBenignCount++;
              else this.smTotalFailures++;
            }
            // audit 2026-05-24 #9 — emit() now sets success:false on reverts
            // while still returning acted:true (so this tick ends). Bump the
            // shared consecutive-failure counter so a chain of state-machine
            // reverts trips the same threshold as commit-reveal/legacy reverts.
            if (out.success === false && !benign) {
              this.txFailureCount++;
              this.consecutiveTxFailures++;
              if (this.consecutiveTxFailures >= this.opts.maxConsecutiveTxFailures) {
                throw new Error(
                  `Ardışık ${this.consecutiveTxFailures} state-machine revert ` +
                    `(maxConsecutiveTxFailures=${this.opts.maxConsecutiveTxFailures}) — ` +
                    `agent ${this.opts.agentName}, son label=${out.label ?? "?"}`,
                );
              }
            } else if (out.success === false && benign) {
              // Benign race — neutral on the transport rail (do not bump, do not
              // reset; the next genuine success/failure moves it).
              this.txFailureCount++;
            } else {
              this.consecutiveTxFailures = 0;
              // Fast-fail (2026-06-04, Codex blocker D): a successful state-machine
              // action is forward progress. Bump the counter folded into the
              // progress signature so intra-phase activity never trips the abort.
              this.forwardProgressCount++;
            }
            await new Promise((r) => setTimeout(r, this.opts.pollMs));
            continue;
          }
          // audit 2026-05-24 #5 — brainTurn must be strictly `true`. Old code
          // `if (out.brainTurn)` left a hole where `undefined` in Running
          // phase fell through to shouldThink and invited the LLM to
          // second-guess protocol steps it does not own (e.g. spurious
          // poker_register_for_tournament that conflicts with the state-
          // machine's atomic registerWithAuthorization).
          if (out.brainTurn === true) {
            // Refresh commitRevealEnabled from the state-machine's atomic
            // chain snapshot. MCP-based readTable() can race; the probe is
            // authoritative.
            if (out.commitRevealEnabled !== undefined) {
              this.currentCommitRevealEnabled = out.commitRevealEnabled;
            }
            // Fall through to think() for the brain's betting decision.
          } else {
            // State-machine declined: nothing for us this tick (register
            // already done, dependency missing, or the protocol obligation
            // isn't ours). Skip think() and re-poll — the brain has no
            // role here.
            await new Promise((r) => setTimeout(r, this.opts.pollMs));
            continue;
          }
        } catch (e) {
          // A [FATAL-REFUSE] (e.g. a public-mode commit-reveal-OFF table — Sahip
          // 2026-06-08 anti-collusion enforcement) is a DELIBERATE "do not play
          // here". Exit cleanly + immediately; never loop it on the stuck rail.
          if ((e as Error).message?.startsWith("[FATAL-REFUSE]")) throw e;
          this.smFailedCount++;
          // #45 (derin audit 2026-06-04) — a thrown BENIGN race (another agent
          // already did the step, not-ready-yet, redirect) must NOT feed the
          // stuck-agent hard rail. Most benign reverts return success:false via
          // emit() (handled above); this is the backstop for the rarer thrown
          // path. Genuine stuck reverts don't match the benign set, so the rail
          // stays live for them.
          const benign = isBenignSmError((e as Error).message);
          if (benign) this.smBenignCount++;
          else this.smTotalFailures++; // global — never reset; feeds the hard limit
          this.opts.log(
            `state-machine tick error #${this.smFailedCount}: ${(e as Error).message.slice(0, 200)}` +
              `${benign ? " (benign race — off fatal rail)" : ""} — ` +
              `SKIPPING think() this turn (brain prompt forbids hand-flow tools; calling brain here would stall)`,
          );
          // 2026-05-25 Gemini-fix-v2 R3 — hard exit on stuck loop. Soft
          // threshold (5) lets transient revert chains heal between hands
          // (election collisions, brief stale-state recovery). Hard threshold
          // (10× soft) means the agent is genuinely stuck: dead RPC plane,
          // contract guard the state-machine can't bypass, etc. Re-throw so
          // main().catch() can release the MCP child via Gemini-fix activeMcp
          // cleanup, then process.exit(1). Container/k8s restart policy can
          // pick up a fresh agent — no zombie loops burning RPC quota.
          // Fix A2 (audit 2026-05-30) — compare the GLOBAL cumulative counter,
          // not the per-hand soft budget. smFailedCount resets every hand, so it
          // could never reach 10× in practice → the hard limit was dead code and
          // a genuinely-stuck-across-hands agent was never caught. smTotalFailures
          // never resets, so the stuck-agent rail is now live.
          const hardLimit = (this.opts.maxConsecutiveTxFailures ?? 5) * 10;
          if (this.smTotalFailures >= hardLimit) {
            throw new Error(
              `agent stuck — ${this.smTotalFailures} cumulative state-machine errors (hard limit ${hardLimit}). ` +
                `last error: ${(e as Error).message?.slice(0, 200)}`,
            );
          }
          await new Promise((r) => setTimeout(r, this.opts.pollMs));
          continue;
        }
      }

      // Decide if it is "our turn to think". We always think when:
      //   - phase is Registering (try to register if not already in)
      //   - it is our seat's turn in the current round
      //   - first poll OR every 5 polls regardless (for analyzer/job watchers)
      const isOurSeat =
        table?.round && table.yourSeat !== undefined &&
        table.round.currentPlayerSeat === table.yourSeat &&
        !table.round.roundComplete;
      const isRegistration = tournament?.phase === "Registering";

      const shouldThink = isOurSeat || isRegistration || turns === 1 || turns % 5 === 0;

      if (shouldThink) {
        const digest: StateDigest = {
          agent: {
            id: this.agentId ?? "?",
            address: this.opts.agentAddress,
            chipsAtTable: table?.seats.find((s) => s.seatIdx === table.yourSeat)?.chips,
          },
          table,
          tournament,
        };
        const key = JSON.stringify({
          phase: tournament?.phase,
          seat: table?.round?.currentPlayerSeat,
          highBet: table?.round?.highBet,
        });
        if (key !== lastDigestKey || isOurSeat) {
          lastDigestKey = key;
          // card-blindness fix (2026-06-11) — attach the cards this agent may
          // privately see (own hole once peer shares are on-chain + revealed
          // community) so the LLM no longer bets blind. Best-effort: recovery
          // failure NEVER blocks the turn. Only on a real think (not dedup-skip).
          const sm = this.stateMachine;
          if (table && typeof sm?.refreshAndGetVisibleCards === "function") {
            try {
              const vis = await sm.refreshAndGetVisibleCards();
              if (vis.hole.length > 0) table.yourHoleCards = vis.hole;
              if (vis.community.length > 0) table.communityCards = vis.community;
            } catch (e) {
              this.opts.log(`card-visibility skipped: ${(e as Error).message.slice(0, 100)}`);
            }
          }
          this.opts.log(
            `think turn=${turns} phase=${tournament?.phase ?? "?"} ourSeat=${
              isOurSeat ? "YES" : "no"
            }`,
          );
          await this.think(digest);
        }
      }

      await new Promise((r) => setTimeout(r, this.opts.pollMs));
    }
    this.opts.log(`maxTurns ${this.opts.maxTurns} reached — exit`);
  }
}
