// commit-reveal.ts — Production agent commit-reveal awareness (Codex
// mainnet readiness 2026-05-23, item 1+2+3).
//
// Why this exists:
//   BetSystem'in `commitRevealEnabled[tableId]` flag'i ON ise (mainnet
//   default), tek-tx `act` çağrısı kontrat tarafında `CommitRevealRequired`
//   ile revert eder. Agent oyun turunu kaybeder (boycott → fold/elenme).
//   Üretim agent path'i bunu bilmeli; smoke runner kendi içinde manuel
//   implement etmişti ama production'a sızmamıştı.
//
// Felsefe (HC#3 zero server + HC#4 AI-agent only):
//   - LLM hâlâ `poker_action(action, amount)` çağırır — semantik değişmez,
//     prompt değişmez. Brain "ne yapacak"a karar verir; "nasıl gönderilecek"
//     transport koduna ait.
//   - Orchestrator katmanında flag'i okur; ON ise LLM'in ham `act` tx'ini
//     DROP eder ve aynı (action, amount) için MCP'den önce
//     `poker_commit_action` (CSPRNG salt MCP tarafında üretilir), sonra
//     state-driven barrier, sonra `poker_reveal_action` çağrısı yapar.
//   - Salt LLM context'ine asla sızmaz (MCP response'tan agent process'in
//     belleğinde tutulur, 60s commitDeadline içinde reveal'e geçer).
//
// Transport-agnostic: `broadcast` callback inject edilir. Production
// Orchestrator `sendUnsignedTx`'i sarmalar; smoke runner kendi manuel TX
// pipeline'ını (silent-drop + idempotent rebroadcast) sarmalar. Aynı
// helper, iki pipeline — tek kaynak.

import { createPublicClient, type PublicClient } from "viem";
import type { McpClient } from "./mcp-client.js";
import { ARC_TESTNET, makeArcTransport } from "./arc-chain-config.js";
import { sendUnsignedTx, makeRetryingPublicClient, type makeClients } from "./arc-tx.js";
import { redactSecrets } from "./redact-secrets.js";

export type CommitRevealLogger = (line: string) => void;

export type CommitRevealAction = {
  player: `0x${string}`;
  tableId: `0x${string}`;
  /** Brain's chosen action label. AllIn intentionally not supported — implicit. */
  action: "fold" | "check" | "call" | "raise";
  /** Decimal-chip string. fold/check/call → "0"; raise → absolute high-bet target. */
  amount: string;
};

export type CommitRevealUnsignedTx = {
  to: `0x${string}`;
  data: `0x${string}`;
  value?: string;
  chainId?: number;
  gas?: string | bigint;
};

export type CommitRevealReceipt = {
  hash: `0x${string}`;
  gasUsed: bigint;
  /** Codex P1-4 — block number of the mined tx. Optional; barrier uses it
   *  as `minBlockNumber` so reveal estimateGas doesn't hit a stale RPC
   *  head that hasn't seen the commit yet. When undefined the barrier
   *  degrades to committer+hash convergence without block-head gating. */
  blockNumber?: bigint;
  /** Codex 2026-05-24 audit P1-1 — propagate confirmation source so callers
   *  can distinguish a real receipt from a nonce-only inference. The
   *  default-broadcast wrapper around `sendUnsignedTx` forwards this; smoke
   *  pipelines may omit it (treated as `receipt` for backward compatibility). */
  confirmedBy?: "receipt" | "nonce_only";
};

/**
 * Transport-agnostic broadcast hook. Caller chooses which pipeline (viem
 * sendUnsignedTx vs smoke manual TX with silent-drop rebroadcast).
 */
export type CommitRevealBroadcast = (
  tx: CommitRevealUnsignedTx,
  label: string,
) => Promise<CommitRevealReceipt>;

export type CommitRevealCtx = {
  mcp: McpClient;
  broadcast: CommitRevealBroadcast;
  betSystem: `0x${string}`;
  /** PublicClient used by the barrier on the READ-plane. */
  readClient: PublicClient;
  /** Optional separate TX-plane probe (set when TX and READ RPC URLs differ). */
  txProbeClient?: PublicClient;
  log?: CommitRevealLogger;
};

export type CommitRevealResult = {
  commitHash: `0x${string}`;
  commitTxHash: `0x${string}`;
  revealTxHash: `0x${string}`;
  commitGasUsed: bigint;
  revealGasUsed: bigint;
  barrierAttempts: number;
  /** Block number the reveal tx was mined in. Optional because the broadcast
   *  helper may degrade to `confirmedBy=nonce_only` when receipts are slow —
   *  in that case blockNumber is undefined. Callers use it to arm the
   *  HandStateMachine post-action stale-state guard (2026-05-25 fix). */
  revealBlockNumber?: bigint;
};

// Inline minimal ABI — keep the helper free of MCP-side ABI imports.
const BET_BARRIER_ABI = [
  {
    type: "function",
    name: "pendingCommitter",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ name: "", type: "address" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "pendingCommit",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ name: "", type: "bytes32" }],
    stateMutability: "view",
  },
] as const;

type CommitResp = {
  unsignedTx?: CommitRevealUnsignedTx;
  salt?: string;
  commitHash?: string;
  error?: unknown;
};

type RevealResp = {
  unsignedTx?: CommitRevealUnsignedTx;
  error?: unknown;
};

/**
 * Multi-plane + multi-condition state-driven barrier — block until ALL four
 * conditions hold on BOTH read and tx RPC planes (when they differ):
 *
 *   1. `readHead >= commit receipt.blockNumber`
 *   2. `txHead >= commit receipt.blockNumber`
 *   3. `pendingCommitter(tableId) == committer`
 *   4. `pendingCommit(tableId) == expectedCommitHash`
 *
 * Why the extra two: Codex 2026-05-24 P1-4. Eski barrier sadece (3)'ü
 * doğruluyordu; stale RPC üzerinde committer doğru görünebiliyor ama hash
 * henüz beklenen değildi (örneğin önceki commit'in eski hash'i hâlâ
 * map'teydi). Block-head karşılaştırması da reveal estimate'in pre-commit
 * state'e denk gelip NotYourTurn / WrongCommit revert almasını engeller.
 *
 * Why two planes: Arc/dRPC LB eventual consistency. Commit tx INCLUDED bir
 * node tarafından mine edildiğinde, sonraki estimateGas başka stale node'a
 * düşebilir. Hem read hem tx-probe plane convergence şart.
 *
 * Budget: max 8 attempts × 1000ms = 8s. Happy path 1 attempt (~RTT, <500ms);
 * stale-state tipik 2-3 attempts (~2-3s). Worst case explicit throw with
 * diagnostics (all 4 conditions in error message).
 */
export async function awaitCommitVisibleBarrier(
  ctx: Pick<CommitRevealCtx, "betSystem" | "readClient" | "txProbeClient" | "log">,
  tableId: `0x${string}`,
  committer: `0x${string}`,
  label: string,
  opts: {
    maxAttempts?: number;
    delayMs?: number;
    /** Codex P1-4 — commit tx receipt's blockNumber. Barrier waits until
     *  both read+tx RPC heads observe this block (or higher). */
    minBlockNumber?: bigint;
    /** Codex P1-4 — expected on-chain `pendingCommit` hash. Barrier confirms
     *  the stored value matches what we just broadcast (defends against a
     *  later commit overwriting ours, or a stale view returning a prior hash). */
    expectedCommitHash?: `0x${string}`;
  } = {},
): Promise<number> {
  const maxAttempts = opts.maxAttempts ?? 8;
  const delayMs = opts.delayMs ?? 1000;
  const readClient = ctx.readClient;
  const txProbeClient = ctx.txProbeClient ?? ctx.readClient;
  const expectedCommitter = committer.toLowerCase();
  const expectedHash = opts.expectedCommitHash?.toLowerCase();
  const minBlock = opts.minBlockNumber;

  const probe = async (
    client: PublicClient,
  ): Promise<{
    committer: string;
    commitHash: string;
    head: bigint;
    err?: string;
  }> => {
    try {
      // Codex 2026-05-24 audit P2-6 — same-block snapshot per plane via
      // PINNED read: read the head first, then issue both ABI calls with
      // `blockNumber: head` so committer and commit hash come from the
      // same state-root. Eski kod Promise.all içinde 3 ayrı RPC çağrısı
      // yapıyordu — pendingCommitter ve pendingCommit iki ayrı block'tan
      // okunup tutarsız bir snapshot dönebiliyordu (örn. aralarda yeni bir
      // commit mine olursa committer eski, hash yeni gelir). Pinned read
      // bu race'i kapatır; ekstra RPC maliyeti +1 getBlockNumber.
      //
      // NOT: Bu Multicall3 değil — atomic snapshot için pinned read yeterli
      // (state historical at `blockNumber`). Multicall3 batch'lemenin tek
      // ek faydası RTT tasarrufu, doğruluk değil.
      const head = await client.getBlockNumber();
      const [addr, hash] = await Promise.all([
        client.readContract({
          address: ctx.betSystem,
          abi: BET_BARRIER_ABI,
          functionName: "pendingCommitter",
          args: [tableId],
          blockNumber: head,
        }) as Promise<`0x${string}`>,
        client.readContract({
          address: ctx.betSystem,
          abi: BET_BARRIER_ABI,
          functionName: "pendingCommit",
          args: [tableId],
          blockNumber: head,
        }) as Promise<`0x${string}`>,
      ]);
      return {
        committer: addr.toLowerCase(),
        commitHash: hash.toLowerCase(),
        head,
      };
    } catch (e) {
      return {
        committer: "",
        commitHash: "",
        head: 0n,
        err: (e as Error).message?.slice(0, 120) ?? String(e),
      };
    }
  };
  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    const [r, t] = await Promise.all([probe(readClient), probe(txProbeClient)]);
    const committerOk = r.committer === expectedCommitter && t.committer === expectedCommitter;
    const hashOk =
      expectedHash === undefined || (r.commitHash === expectedHash && t.commitHash === expectedHash);
    const blockOk =
      minBlock === undefined || (r.head >= minBlock && t.head >= minBlock);
    if (committerOk && hashOk && blockOk) {
      if (attempt > 1 && ctx.log) {
        ctx.log(`commit-reveal ${label}: barrier converged at attempt ${attempt}`);
      }
      return attempt;
    }
    if (attempt === maxAttempts) {
      const diag =
        `committer expected=${expectedCommitter} read=${r.committer || "(read-fail)"} tx=${t.committer || "(read-fail)"}` +
        (expectedHash !== undefined
          ? ` | hash expected=${expectedHash} read=${r.commitHash || "(read-fail)"} tx=${t.commitHash || "(read-fail)"}`
          : "") +
        (minBlock !== undefined
          ? ` | head>=${minBlock} read=${r.head} tx=${t.head}`
          : "") +
        (r.err ? ` | readErr=${r.err}` : "") +
        (t.err ? ` | txErr=${t.err}` : "");
      throw new Error(
        `commit-visible barrier: convergence failed after ${maxAttempts} attempts (label=${label}) ${diag}`,
      );
    }
    await new Promise((r) => setTimeout(r, delayMs));
  }
  return maxAttempts;
}

/**
 * Run the 2-tx commit-reveal flow:
 *   1. MCP `poker_commit_action` → unsignedTx + CSPRNG salt + commitHash.
 *   2. Broadcast commit tx (caller-provided broadcast function).
 *   3. State-driven barrier (awaitCommitVisibleBarrier).
 *   4. MCP `poker_reveal_action` (salt + (action, amount)) → unsignedTx.
 *   5. Broadcast reveal tx.
 *
 * Salt is held in this function's local scope only — never returned to the
 * LLM, never logged. The MCP child also discards it after step 4 (stateless).
 *
 * Sequential await chain preserves Bug 2 mitigation (no parallel
 * Promise.all sendTransaction in commit-reveal scope).
 */
/**
 * Brain LLM bazen yasal olmayan bir action önerir (en sık: `raise` ama
 * `amount < currentBet + minRaise`, ya da `check` ama currentBet > 0).
 * Kontrat tarafında `E_RAISE_TOO_SMALL` / `E_BET_TOO_SMALL` / benzer revert →
 * ardışık `maxConsecutiveTxFailures` retry → agent fatal.
 *
 * 2026-05-25 — son kullanıcı UX için fail-safe: ilk commit attempt başarısız
 * VE error mesajı bilinen "amount" kategorisindeyse, action `call`'a (varsa)
 * veya `fold`'a düşürülür ve TEK SEFER retry edilir. Hâlâ fail ediyorsa
 * orijinal hata throw edilir (gerçek protokol bug'ı; brain'in suçu değil).
 *
 * Kapanan failure modes:
 *  - Haiku-class LLM `raise(currentBet)` öneriyor (re-raise yok, sadece call)
 *  - Brain stale state ile pre-flop minRaise hesaplıyor
 *  - Brain "all-in" niyeti ile stack'ten fazla raise istiyor
 */
const RAISE_AMOUNT_ERROR_REGEX =
  // M1 (derin audit 2026-06-04) — also match the RAW Solidity custom-error
  // names. On a commit-reveal table the brain's bet reverts at REVEAL-broadcast
  // (estimateGas), a DIRECT contract call that bypasses the MCP `E_*` mapping,
  // so the raw selector name (`RaiseTooSmall`, …) surfaces. Without these it
  // fell through to `transport` and a stubborn short-all-in raise could trip the
  // fatal transport rail; here it is an AMOUNT error → the raise→call→fold
  // downgrade chain handles it.
  /(E_(RAISE_TOO_SMALL|RAISE_TOO_BIG|BET_TOO_SMALL|RAISE_BELOW_MIN|INVALID_AMOUNT|RAISE_NOT_ALLOWED|CHECK_NOT_ALLOWED|BET_NOT_ALLOWED)|RaiseTooSmall|RaiseNotEnoughChips)/i;

function isAmountValidationError(msg: string | undefined): boolean {
  if (!msg) return false;
  return RAISE_AMOUNT_ERROR_REGEX.test(msg);
}

/**
 * Live-game deadlock fix (2026-06-01) — FIX 1: classify MCP/contract rejections
 * at the seam where the response code is parsed, so the orchestrator can tell a
 * *brain made a bad poker move* apart from *the RPC/transport is down*.
 *
 * GAME_RULE class — the contract rejected because the proposed action is
 * illegal given the live betting state (not the player's turn, check illegal,
 * no current actor, bad transition, …). These are DECISION-layer errors: the
 * agent must survive them (drop the action, re-think) — they must NEVER count
 * toward `maxConsecutiveTxFailures`, which is a TRANSPORT-down rail. The live
 * Hand-3 crash was exactly this: 4× E_CANNOT_CHECK + 1× E_NOT_CURRENT_ACTOR was
 * misread as 5 transport failures → fatal exit → showdown deadlock.
 *
 * AMOUNT class — raise/bet/check amount validation; handled in-place by the
 * downgrade chain below (raise → call → fold). Kept distinct so the orchestrator
 * can treat a *post-downgrade* failure as a real (transport-grade) problem.
 *
 * TRANSPORT class — everything else (RPC error, JSON parse, gas-out, timeout,
 * malformed response). This is the only class that increments the fatal rail.
 */
// M1 (derin audit 2026-06-04) — the second alternation matches the RAW Solidity
// custom-error names that surface at REVEAL-broadcast (a direct BetSystem call,
// no MCP `E_*` mapping). `CannotReraiseShortAllIn` (Rule-44), `CannotCheck`,
// `NotYourTurn`, `NoCurrentActor`, `AlreadyFoldedOrAllIn`, `NotInHand`,
// `RoundAlreadyComplete` are all DECISION-layer "this move is illegal given the
// live state" rejections — the agent must survive them (drop + re-think), they
// must NEVER feed the transport fatal rail (the live agent2/Hand-3 class).
const GAME_RULE_ERROR_REGEX =
  /(E_(NOT_CURRENT_ACTOR|CANNOT_CHECK|NO_CURRENT_ACTOR|INVALID_TRANSITION|INVALID_ACTION|IMPROPER_HAND_STATE|ACTION_NOT_ALLOWED)|CannotCheck|CannotReraiseShortAllIn|NotYourTurn|NoCurrentActor|AlreadyFoldedOrAllIn|NotInHand|RoundAlreadyComplete)/i;

export type McpErrorSeverity = "game_rule" | "transport" | "amount";

// B2/Rule-44 fix (derin audit 2026-06-10) — marker stamped by arc-tx.ts on a
// MINED revert (receipt.status !== "success"): the tx was included and the EVM
// reverted it. That proves transport WORKED, so it must never feed the
// node-down fatal rail — the contract rejected the call given live state. On
// the bet path an opaque mined-revert (no decodable custom-error name, e.g.
// Rule-44 reraise-lock surfacing under RPC skew) used to default to `transport`
// and kill the agent (live agent2/Hand-3 deadlock class).
const MINED_REVERT_REGEX = /\[mined-revert\]/;

/**
 * Classify a stringified MCP/contract error message into one of three
 * severities. Order matters: game-rule codes are matched first (a message can
 * contain both a rule code and incidental "amount" text), then amount codes,
 * then a tagged mined-revert (transport worked → decision-layer, survivable),
 * else transport (the catch-all — RPC/network/parse failures and unknown
 * non-mined reverts default here so the fatal rail still trips on a
 * genuinely-down node).
 */
export function classifyMcpError(msg: string | undefined): McpErrorSeverity {
  if (msg && GAME_RULE_ERROR_REGEX.test(msg)) return "game_rule";
  if (isAmountValidationError(msg)) return "amount";
  if (msg && MINED_REVERT_REGEX.test(msg)) return "game_rule";
  return "transport";
}

/**
 * ROUND-4 (2026-06-01 — round-3 internal-verify MEDIUM/B1, corrected) —
 * `E_COMMIT_REVEAL_REQUIRED` is NOT a rejection. On a commit-reveal-enabled
 * table (every production table — smoke-production-path.ts:341 + deploy scripts
 * call `setCommitReveal(true)`), the MCP `poker_action` handler short-circuits
 * BEFORE move validation and returns this code to say "the single-tx path is
 * disabled, route this decision through the 2-tx commit→reveal flow". The
 * brain's chosen action (the invocation ARGS) is still valid; the orchestrator
 * executes it via `executeCommitReveal`. So this result must be treated as a
 * REDIRECT, not a rejected/illegal move.
 *
 * The MCP client throws on `isError`, and brain.ts wraps the throw as
 * `{error:"mcp_call_failed", detail:<stringified {code,message}>}` — the real
 * code travels inside `detail`. The pre-round-1 brain treated poker_action as
 * unconditionally terminal so this worked; round-1/2's rejection-pop logic
 * (brain.ts isRejection + orchestrator invocationRejected) newly mistook the
 * redirect for an illegal move and dropped EVERY betting decision on a CR table
 * → betting silently broke. This predicate restores the correct flow: a CR
 * redirect is excluded from the rejection classification in BOTH layers, while a
 * genuine single-tx-table rejection (E_CANNOT_CHECK, …) still pops + re-decides.
 */
export const COMMIT_REVEAL_REDIRECT_CODE = "E_COMMIT_REVEAL_REQUIRED";
export function isCommitRevealRedirect(result: unknown): boolean {
  if (result === null || typeof result !== "object") return false;
  const r = result as { error?: unknown; detail?: unknown };
  if (r.error === undefined) return false;
  // PRECISE path (round-4 verify / Codex suggestion 1) — brain.ts wraps the MCP
  // error as {error:"mcp_call_failed", detail:JSON.stringify({code,message})}.
  // Parse `detail` and match the CODE field exactly so a future error whose
  // *message* merely contains the literal cannot be mis-read as a redirect.
  if (typeof r.detail === "string") {
    try {
      const parsed = JSON.parse(r.detail) as { code?: unknown };
      if (parsed && typeof parsed === "object" && parsed.code === COMMIT_REVEAL_REDIRECT_CODE) {
        return true;
      }
    } catch {
      // detail is not JSON — fall through to the substring fallback below.
    }
  }
  // Code carried directly in `error` (e.g. {error:"E_COMMIT_REVEAL_REQUIRED"}).
  if (r.error === COMMIT_REVEAL_REDIRECT_CODE) return true;
  // Conservative fallback for any other wrapping. A false POSITIVE here is SAFE:
  // executeCommitReveal / poker_commit_action re-validate legality before any tx
  // is signed, and a game-rule revert is classified (not fatal). A false NEGATIVE
  // (missed redirect) is what breaks betting (the B1 bug), so we err toward
  // detecting the redirect.
  if (typeof r.detail === "string" && r.detail.includes(COMMIT_REVEAL_REDIRECT_CODE)) {
    return true;
  }
  try {
    return JSON.stringify(r).includes(COMMIT_REVEAL_REDIRECT_CODE);
  } catch {
    return false;
  }
}

/**
 * Typed error thrown by `executeCommitReveal` so the orchestrator can branch on
 * `severity` without re-parsing the message string. A `game_rule` severity must
 * NOT increment `consecutiveTxFailures` (see FIX 2 in orchestrator.ts).
 */
export class CommitRevealError extends Error {
  readonly severity: McpErrorSeverity;
  constructor(message: string, severity: McpErrorSeverity) {
    super(message);
    this.name = "CommitRevealError";
    this.severity = severity;
  }
}

export type ExecuteCommitRevealOpts = {
  /**
   * Live-game deadlock fix (2026-06-01) — FIX 3 safe-fallback mode. When set,
   * the amount-downgrade chain NEVER routes through `call`: a failing `check`
   * (or `raise`) downgrades straight to `fold`. This is used by the
   * orchestrator's forced safe fallback so a brain that keeps proposing illegal
   * actions never has its chips auto-called on its behalf (OWNER DECISION:
   * check-if-legal-else-fold, NEVER auto-call). Default false → legacy
   * raise→call→fold chain preserved for the normal brain path.
   */
  safeFallback?: boolean;
};

export async function executeCommitReveal(
  ctx: CommitRevealCtx,
  act: CommitRevealAction,
  label: string,
  opts: ExecuteCommitRevealOpts = {},
): Promise<CommitRevealResult> {
  // FIX 1 (2026-06-01) — classify every escaping error so the orchestrator can
  // distinguish a brain game-rule rejection (drop + re-think) from a transport
  // failure (counts toward the fatal rail). The internal amount-downgrade chain
  // throws plain `Error`s that are caught WITHIN `runCommitReveal`; only errors
  // that truly escape reach this wrapper and get a `severity`. An already-typed
  // CommitRevealError (none today, future-proof) is passed through unchanged.
  try {
    return await runCommitReveal(ctx, act, label, opts);
  } catch (e) {
    if (e instanceof CommitRevealError) throw e;
    const msg = (e as Error).message ?? String(e);
    throw new CommitRevealError(msg, classifyMcpError(msg));
  }
}

async function runCommitReveal(
  ctx: CommitRevealCtx,
  act: CommitRevealAction,
  label: string,
  opts: ExecuteCommitRevealOpts = {},
): Promise<CommitRevealResult> {
  // Codex 2026-05-25 fail-safe: önce orijinal action ile dene, raise/bet
  // amount validation hatasıysa call/fold downgrade ile bir kere daha dene.
  let commitResp: CommitResp;
  let downgraded = false;
  try {
    commitResp = (await ctx.mcp.call("poker_commit_action", {
      player: act.player,
      tableId: act.tableId,
      action: act.action,
      amount: act.amount,
    })) as CommitResp;
    // MCP "OK" döndü ama unsignedTx eksikse aşağıdaki guard yine fail eder.
    if (!commitResp?.unsignedTx || !commitResp.salt) {
      // D4-D (audit 2026-05-30) — redact before stringify: commitResp carries
      // `salt` (must stay secret until reveal, else an opponent brute-forces
      // the commit). Error path stringifies the whole response into an Error
      // that lands in logs.
      const errMsg = JSON.stringify(redactSecrets(commitResp?.error ?? commitResp));
      if ((act.action === "raise" || act.action === "check") && isAmountValidationError(errMsg)) {
        throw new Error(errMsg);
      }
      throw new Error(
        `poker_commit_action ${act.action}(${act.amount}) failed: ${errMsg}`,
      );
    }
  } catch (e) {
    const msg = (e as Error).message ?? "";
    if (!(act.action === "raise" || act.action === "check") || !isAmountValidationError(msg)) {
      throw e;
    }
    // Downgrade chain.
    //   - raise(amount-error) → call : the brain clearly WANTED to put chips in
    //     (it chose raise); collapsing a bad raise-amount to a call preserves
    //     that evident bet intent and is the brain's own money decision.
    //   - check(illegal)      → fold : a rejected `check` means there IS an
    //     outstanding bet. The SYSTEM must NEVER turn that into a `call` — that
    //     would silently gamble the player's chips on a move the brain did NOT
    //     choose. `call` only ever happens when the BRAIN explicitly chose it.
    //   - safeFallback mode   → fold : forced per-hand-budget fallback never
    //     auto-calls under any circumstance.
    // FIX 2 (ROUND-2, 2026-06-01 — Codex finding (c)): close the system
    // check→call auto-call hole in ALL modes (previously check downgraded to
    // call when !safeFallback).
    const fallback: CommitRevealAction["action"] =
      opts.safeFallback || act.action === "check" ? "fold" : "call";
    const downgradeReason = opts.safeFallback
      ? "safe-fallback (no auto-call)"
      : act.action === "check"
        ? "illegal check → fold (system never auto-calls a check)"
        : "brain action invalid";
    ctx.log?.(
      `commit-reveal ${label} downgrade: ${act.action}(${act.amount}) → ${fallback}(0) ` +
        `(${downgradeReason}: ${msg.slice(0, 100)})`,
    );
    act = { ...act, action: fallback, amount: "0" };
    downgraded = true;
    try {
      commitResp = (await ctx.mcp.call("poker_commit_action", {
        player: act.player,
        tableId: act.tableId,
        action: act.action,
        amount: act.amount,
      })) as CommitResp;
      if (!commitResp?.unsignedTx || !commitResp.salt) {
        const errMsg2 = JSON.stringify(commitResp?.error ?? commitResp);
        throw new Error(errMsg2);
      }
    } catch (e2) {
      const msg2 = (e2 as Error).message ?? "";
      if (!isAmountValidationError(msg2)) throw e2;
      // Son şans: fold (her zaman yasal).
      const finalFallback: CommitRevealAction["action"] = "fold";
      ctx.log?.(
        `commit-reveal ${label} downgrade: call(0) → ${finalFallback}(0) ` +
          `(call also invalid: ${msg2.slice(0, 100)})`,
      );
      act = { ...act, action: finalFallback, amount: "0" };
      commitResp = (await ctx.mcp.call("poker_commit_action", {
        player: act.player,
        tableId: act.tableId,
        action: act.action,
        amount: act.amount,
      })) as CommitResp;
      if (!commitResp?.unsignedTx || !commitResp.salt) {
        throw new Error(
          `poker_commit_action ${act.action}(${act.amount}) failed after downgrade chain: ` +
            `${JSON.stringify(commitResp?.error ?? commitResp)}`,
        );
      }
    }
  }
  if (downgraded) {
    ctx.log?.(`commit-reveal ${label} downgrade OK: proceeding with ${act.action}(${act.amount})`);
  }
  const salt = commitResp.salt;
  const commitHash = (commitResp.commitHash ?? "0x") as `0x${string}`;

  const commitReceipt = await ctx.broadcast(
    commitResp.unsignedTx,
    `${label} COMMIT(${act.action})`,
  );

  // Codex P1-4 — hash + block doğrulamalı barrier. expectedCommitHash MCP'den
  // geldiyse barrier o değerle eşleşmeyi bekler; gelmediyse sadece eski 2-plane
  // committer kontrolüne düşer (geri-uyum). minBlockNumber commit tx'in receipt
  // block'u — reveal estimate'in pre-commit state'e denk düşmesini engeller.
  const barrierAttempts = await awaitCommitVisibleBarrier(ctx, act.tableId, act.player, label, {
    expectedCommitHash: commitHash !== "0x" ? commitHash : undefined,
    minBlockNumber:
      commitReceipt.blockNumber !== undefined && commitReceipt.blockNumber > 0n
        ? commitReceipt.blockNumber
        : undefined,
  });

  // Codex 2026-05-24 audit P2-6 — reveal MCP call'a commit receipt'in block'unu
  // `minBlock` olarak geç. Runner-side awaitCommitVisibleBarrier ana savunma
  // (pendingCommit hash + committer + head doğrulamalı), ama MCP'nin kendi read
  // plane'i de bu block'a ulaşmadan reveal estimate yapmasın — defense-in-depth.
  // poker_reveal_action.ts:63'te minBlock zaten destekleniyor.
  const revealMinBlock =
    commitReceipt.blockNumber !== undefined && commitReceipt.blockNumber > 0n
      ? commitReceipt.blockNumber.toString()
      : undefined;
  const revealResp = (await ctx.mcp.call("poker_reveal_action", {
    tableId: act.tableId,
    action: act.action,
    amount: act.amount,
    salt,
    ...(revealMinBlock !== undefined ? { minBlock: revealMinBlock } : {}),
  })) as RevealResp;
  if (!revealResp?.unsignedTx) {
    throw new Error(
      `poker_reveal_action ${act.action}(${act.amount}) failed: ` +
        `${JSON.stringify(revealResp?.error ?? revealResp)}`,
    );
  }
  const revealReceipt = await ctx.broadcast(
    revealResp.unsignedTx,
    `${label} REVEAL(${act.action})`,
  );

  // Codex 2026-05-25 P1 audit — receipt-unknown postcondition for reveal.
  // `confirmedBy="nonce_only"` means the sender's nonce advanced but the
  // receipt was lost to RPC stale-state — success vs revert is unknown.
  // Treat as OK here would leak a phantom "reveal succeeded" into the metrics
  // and the next betting round, even though the contract might have reverted
  // (pendingCommit still set, currentActor unchanged). Read the postcondition:
  // BetSystem._doAct clears pendingCommit on a successful reveal, so a cleared
  // hash AND zero committer proves the tx landed.
  if (revealReceipt.confirmedBy === "nonce_only") {
    let cleared = false;
    try {
      const [committer, pendingHash] = await Promise.all([
        ctx.readClient.readContract({
          address: ctx.betSystem,
          abi: BET_BARRIER_ABI,
          functionName: "pendingCommitter",
          args: [act.tableId],
        }) as Promise<`0x${string}`>,
        ctx.readClient.readContract({
          address: ctx.betSystem,
          abi: BET_BARRIER_ABI,
          functionName: "pendingCommit",
          args: [act.tableId],
        }) as Promise<`0x${string}`>,
      ]);
      const zeroAddr = "0x0000000000000000000000000000000000000000";
      const zeroHash =
        "0x0000000000000000000000000000000000000000000000000000000000000000";
      cleared =
        committer.toLowerCase() === zeroAddr ||
        pendingHash.toLowerCase() === zeroHash;
      if (!cleared) {
        throw new Error(
          `commit-reveal ${label}: reveal tx confirmedBy=nonce_only AND pendingCommit ` +
            `not cleared (committer=${committer.slice(0, 10)}… hash=${pendingHash.slice(0, 10)}…). ` +
            `Receipt outage masked a revert — refusing to advance.`,
        );
      }
      ctx.log?.(
        `commit-reveal ${label}: reveal nonce_only ✓ chain postcondition (pendingCommit cleared)`,
      );
    } catch (e) {
      // AGB-8 fix (Claude audit 2026-05-26) — removed the dead
      // `if (cleared) throw e;` branch. By construction we only reach
      // this catch when the try block threw — either because
      // `if (!cleared) throw` fired (cleared==false) or because one of
      // the two `readContract` reads threw. In either case `cleared`
      // is false here, so the old re-throw was unreachable and would
      // mask the postcondition probe failure if a refactor inverted it.
      // Postcondition probe failed (or pendingCommit not cleared) —
      // non-fatal-by-itself but we refuse to treat reveal as OK; the
      // caller's retry/reconcile path picks it up on the next think()
      // tick (state-driven precondition).
      throw new Error(
        `commit-reveal ${label}: reveal tx confirmedBy=nonce_only AND postcondition ` +
          `probe failed: ${(e as Error).message?.slice(0, 200)}`,
      );
    }
  }

  if (ctx.log) {
    ctx.log(
      `commit-reveal ${label} OK: ${act.action}(${act.amount}) ` +
        `commit=${commitReceipt.hash.slice(0, 10)}… reveal=${revealReceipt.hash.slice(0, 10)}… ` +
        `barrier=${barrierAttempts} gas commit=${commitReceipt.gasUsed} reveal=${revealReceipt.gasUsed}` +
        (revealReceipt.confirmedBy === "nonce_only" ? " (reveal=nonce_only+postcondition)" : ""),
    );
  }

  return {
    commitHash,
    commitTxHash: commitReceipt.hash,
    revealTxHash: revealReceipt.hash,
    commitGasUsed: commitReceipt.gasUsed,
    revealGasUsed: revealReceipt.gasUsed,
    barrierAttempts,
    revealBlockNumber: revealReceipt.blockNumber,
  };
}

/**
 * Validate + normalize brain's `poker_action` args into a CommitRevealAction.
 * Returns null when args are malformed (caller falls back to single-tx path
 * which will surface the error consistently with `poker_action` validation).
 */
export function normalizeBrainAction(
  rawArgs: Record<string, unknown>,
  player: `0x${string}`,
): CommitRevealAction | null {
  const tableId = typeof rawArgs.tableId === "string" ? rawArgs.tableId : null;
  const actionRaw = typeof rawArgs.action === "string" ? rawArgs.action.toLowerCase() : null;
  if (!tableId || !tableId.startsWith("0x") || tableId.length !== 66) return null;
  if (!actionRaw) return null;
  if (actionRaw !== "fold" && actionRaw !== "check" && actionRaw !== "call" && actionRaw !== "raise") {
    return null;
  }
  const amountRaw = rawArgs.amount;
  const amount =
    typeof amountRaw === "string"
      ? amountRaw
      : typeof amountRaw === "number"
        ? String(amountRaw)
        : typeof amountRaw === "bigint"
          ? amountRaw.toString()
          : "0";
  return {
    player,
    tableId: tableId as `0x${string}`,
    action: actionRaw,
    amount,
  };
}

// ---------------------------------------------------------------------------
// Production-side convenience wrapper. Wraps `makeClients` output +
// `sendUnsignedTx` pipeline; used by Orchestrator. Smoke does NOT use this —
// it inlines its own ctx wired to the manual TX pipeline.
// ---------------------------------------------------------------------------

export type CommitRevealCtxFromClientsOpts = {
  clients: ReturnType<typeof makeClients>;
  mcp: McpClient;
  betSystem: `0x${string}`;
  txRpcUrl: string;
  readRpcUrl: string;
  log?: CommitRevealLogger;
  /**
   * D3 round-2 (audit 2026-05-30 V4 shield-gap) — signer-boundary allow-list.
   * Threaded from the boot builder (agent.ts) through Orchestrator so the
   * commit + reveal bet txs broadcast on this production pipeline are refused
   * at signing time if `to` is not whitelisted. Unset → no-op (smoke inlines
   * its own ctx and never sets this, so legacy behavior is preserved).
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

/**
 * Build a CommitRevealCtx wired to viem's `sendUnsignedTx`. Used by
 * Orchestrator for the production agent path. Falls back to single-plane
 * barrier when txRpcUrl === readRpcUrl.
 */
export function commitRevealCtxFromClients(
  opts: CommitRevealCtxFromClientsOpts,
): CommitRevealCtx {
  const txProbeClient =
    opts.txRpcUrl === opts.readRpcUrl
      ? undefined
      : makeRetryingPublicClient(
          createPublicClient({ chain: ARC_TESTNET, transport: makeArcTransport(opts.txRpcUrl) }),
        );
  return {
    mcp: opts.mcp,
    betSystem: opts.betSystem,
    readClient: opts.clients.publicClient,
    txProbeClient,
    log: opts.log,
    broadcast: async (tx, label) => {
      const r = await sendUnsignedTx(opts.clients.walletClient, opts.clients.publicClient, tx, {
        label,
        // D3 round-2 (V4 shield-gap) — Gate-2 universal on the commit-reveal
        // bet path. Unset → no-op (one-time warn).
        allowedTargets: opts.allowedTargets,
        maxValueWei: opts.maxTxValueWei,
        tokenTargets: opts.tokenTargets,
        maxTokenAmount: opts.maxTokenAmount,
      });
      return {
        hash: r.hash,
        gasUsed: r.gasUsed,
        blockNumber: r.blockNumber,
        confirmedBy: r.confirmedBy,
      };
    },
  };
}
