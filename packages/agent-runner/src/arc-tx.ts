// Tx broadcast + viem client factory + read-retry / gas estimation logic.
//
// Split out of chain.ts (Bulgu #13, 2026-05-22) — chain.ts is now a barrel
// re-exporting this module. This file owns responsibilities (4) tx-lifecycle
// and (5) retry-proxy.
//
// Dependency direction: tx → wallet + config. It imports ARC_TESTNET, the RPC
// URLs, transport factories and fee constants directly from arc-chain-config.js
// (NOT from the chain.js barrel — that would create an import cycle).
import { createPublicClient, createWalletClient, keccak256, type PublicClient } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { isPreStartVoidOrGateError } from "./expire-rules.js";
import { assertAllowedTx } from "./tx-whitelist.js";
// 2026-06-09 audit (secret-propagation) — viem RPC errors echo the full request
// URL into their message, which can carry an embedded provider credential
// (dRPC ?dkey=, QuickNode token, Bearer). Redact BEFORE slicing so a token that
// straddles the slice boundary can't leak a partial. Pattern-matching below
// still runs on the raw `msg` — only the LOGGED copy is redacted.
import { redactStringInline } from "./redact-secrets.js";
import {
  ARC_MAX_FEE_FLOOR_GWEI_DEFAULT,
  ARC_PRIORITY_FEE_DEFAULT_GWEI,
  ARC_READ_RPC_URL,
  ARC_TESTNET,
  ARC_TX_RPC_URL,
  CHAIN_ID,
  GWEI,
  makeArcTransport,
  makeReadTransport,
} from "./arc-chain-config.js";

// G3 (2026-06-29 resume audit) — Arc surfaces a MINED custom-error revert with NO
// decoded name (the receipt carries only status; gas-carrying txs also skip the
// estimateGas pre-decode at line ~482). The harness classifies benign already-done
// reverts BY NAME, so a nameless "[mined-revert]" silently defeats it — the live
// "4mkT" resume brick + every gas:2.5M invoke-showdown / reveal / expire tx. Map the
// resume-relevant 4-byte selectors back to their contract error names so a best-effort
// revert-data replay can re-attach the name. Pure classification aid — NEVER changes
// control flow. Selectors verified with `cast sig` against the live contracts.
export const KNOWN_REVERT_SELECTORS: Record<string, string> = {
  "0x346d6b54": "SessionPkAfterInit",
  "0xa06e8c57": "SessionPkAlreadyPublished",
  "0xc7e0352d": "DealAlreadyInitialized",
  "0xfde8e277": "DealAlreadyAdvanced",
  "0x25f17d62": "ResetNotAllowedYet",
  "0x319bfd1a": "HandAlreadyInProgress",
  "0x1b85d964": "RoundAlreadyInitialized",
  "0xddd5602a": "RoundAlreadyComplete",
  "0x4d833779": "RoundNotInitializedForPhase",
  "0xc5fd956c": "HandNotInProgress",
  "0x3a6632ae": "NotInShowdown",
  "0x560ff900": "AlreadySettled",
  "0x003b2682": "AlreadyJoined",
  "0x6bb8812e": "SeatTaken",
  "0x5e5dd837": "MustLeaveBetweenHands",
  "0xb89bd5bf": "HandRosterSealed",
  "0xcb566600": "TableFull",
  "0xa89ac151": "AlreadyRevealed",
  "0xb35165c9": "AlreadyFoldedOrAllIn",
  "0x42f53b8c": "HandNotSettled",
  "0x6b570130": "NoCommitPending",
  "0x2d99ca6e": "PhaseTooEarly",
};

// Pull a 4-byte custom-error selector out of a viem revert error: viem nests the raw
// return-data on .data / .cause.data; fall back to scanning the message for a 0x-hex.
export function extractRevertSelector(err: unknown): string | undefined {
  const e = err as any;
  // Primary: viem sets the raw revert return-data on .data / .cause.data for a reverted
  // call (CallExecutionError → RawContractError). Walk a few cause levels.
  const cand = e?.data ?? e?.cause?.data ?? e?.cause?.cause?.data ?? e?.cause?.cause?.cause?.data;
  if (typeof cand === "string" && /^0x[0-9a-fA-F]{8}/.test(cand)) return cand.slice(0, 10).toLowerCase();
  // Fallback: only an explicit "data: 0x…" revert payload in the message. Deliberately
  // NOT any stray 0x-hex — a contract address (40 hex) or tx hash (64 hex) elsewhere in
  // the message would otherwise be misread as a bogus 4-byte selector.
  const m = String(e?.message ?? "").match(/\bdata:?\s*"?(0x[0-9a-fA-F]{8,})/i);
  return m ? m[1].slice(0, 10).toLowerCase() : undefined;
}

export function makeClients(pk: `0x${string}`, opts: { txRpcUrl?: string; readRpcUrl?: string } = {}) {
  const txUrl = opts.txRpcUrl ?? ARC_TX_RPC_URL;
  const readUrl = opts.readRpcUrl ?? ARC_READ_RPC_URL;
  const account = privateKeyToAccount(pk);
  // opts.readRpcUrl explicit verildiyse tek-URL davranışı (geri-uyum, test fixture'ları).
  // Verilmediyse env'den fallback yapısı: ARC_READ_RPC_URLS boşsa eski tek-URL,
  // doluysa viem fallback transport (primary + CSV listesi sıralı).
  const readTransport = opts.readRpcUrl
    ? makeArcTransport(readUrl)
    : makeReadTransport(readUrl);
  const rawPublicClient = createPublicClient({
    chain: ARC_TESTNET,
    transport: readTransport,
  });
  const publicClient = makeRetryingPublicClient(rawPublicClient);
  const walletClient = createWalletClient({
    account,
    chain: ARC_TESTNET,
    transport: makeArcTransport(txUrl),
  });
  return { account, publicClient, walletClient };
}

export function envInt(name: string, fallback: number, min: number, max: number): number {
  const raw = process.env[name];
  if (raw === undefined || raw === "") return fallback;
  const parsed = Number(raw);
  if (!Number.isInteger(parsed)) return fallback;
  return Math.min(Math.max(parsed, min), max);
}

function envGwei(name: string, fallback: bigint): bigint {
  const raw = process.env[name];
  if (!raw || !/^\d+$/.test(raw)) return fallback;
  return BigInt(raw);
}

function resolveTxBroadcastUrls(primary: string): string[] {
  const urls = [primary, ...(process.env.ARC_TX_RACE_URLS ?? "").split(",")]
    .map((u) => u.trim())
    .filter((u) => u.length > 0);
  return Array.from(new Set(urls));
}

function acceptedBroadcastError(message: string): boolean {
  return /already known|known transaction|ALREADY_EXISTS/i.test(message);
}

function permanentBroadcastError(message: string): boolean {
  return /insufficient funds|invalid sender|invalid chain id|fee cap less than block base fee|intrinsic gas too low/i.test(message);
}

async function estimateArcFees(publicClient: ReturnType<typeof makeClients>["publicClient"]) {
  const priority = envGwei("ARC_PRIORITY_FLOOR_GWEI", ARC_PRIORITY_FEE_DEFAULT_GWEI) * GWEI;
  const floor = envGwei("ARC_MAX_FEE_FLOOR_GWEI", ARC_MAX_FEE_FLOOR_GWEI_DEFAULT) * GWEI;
  try {
    const block = await publicClient.getBlock({ blockTag: "latest" });
    const baseFee = block.baseFeePerGas ?? ARC_MAX_FEE_FLOOR_GWEI_DEFAULT * GWEI;
    // Arc EWMA moves gradually under light load BUT can spike under burst:
    // Gemini 2026-05-25 P1 audit — 5 tables shuffling concurrently fills the
    // ~30M-gas L2 block (~5.6M/table at 8-player N=8); base fee then jumps
    // sharply and the prior 20% buffer is below the next block's required
    // cap → tx sits in mempool until expireAction (60s) slashes the honest
    // shuffler. 50% headroom is the same regime Hedera + several L2 RPC
    // strategies use; it still respects the protocol floor at idle.
    const adjusted = (baseFee * 15n) / 10n + priority;
    return {
      maxFeePerGas: adjusted > floor ? adjusted : floor,
      maxPriorityFeePerGas: priority,
    };
  } catch {
    return {
      maxFeePerGas: floor + priority,
      maxPriorityFeePerGas: priority,
    };
  }
}

async function broadcastRawTx(signed: `0x${string}`, urls: string[]) {
  const results = await Promise.all(urls.map(async (url) => {
    const client = createPublicClient({ chain: ARC_TESTNET, transport: makeArcTransport(url) });
    try {
      await client.request({
        method: "eth_sendRawTransaction",
        params: [signed],
      } as unknown as Parameters<typeof client.request>[0]);
      return { ok: true, permanent: false, error: undefined as string | undefined };
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      return {
        ok: acceptedBroadcastError(msg),
        permanent: permanentBroadcastError(msg),
        // A7 (security review 2026-06-13) — redact BEFORE slice so viem's
        // "Request body: …<raw signed tx>" (the ECDSA signature blob) is stripped
        // on the broadcast-error path the same way the read-retry path already is.
        // This `error` feeds both broadcast throws (the permanent + not-included paths).
        error: `${url}: ${redactStringInline(msg).slice(0, 180)}`,
      };
    }
  }));
  return {
    accepted: results.some((r) => r.ok),
    permanent: results.some((r) => r.permanent),
    errors: results.flatMap((r) => r.error ? [r.error] : []),
  };
}

// =====================================================================
// Read-call retry — Codex 2026-05-13 mission-hardening B1
// =====================================================================
//
// dRPC free-tier observed failure: `eth_call` returned text response
// "Request timeout on the free tier, please upgrade to paid". viem treats
// it as a CallExecutionError (HTTP 200 + JSON-RPC error body) and does NOT
// auto-retry. A single such transient killed an otherwise healthy live run
// during getSeat(tableId, 3) right after HAND 1 preflop actions.
//
// `withReadRetry` classifies the error message and retries transient ones
// with exponential backoff. Permanent reverts (execution reverted /
// contract function revert) are thrown immediately.
//
// `makeRetryingPublicClient` wraps an existing viem PublicClient so that
// readContract / getTransactionCount / getBlockNumber / getBytecode /
// getBalance / getStorageAt / multicall / call / estimateGas all transparently
// retry. Tx submission and event subscriptions are not wrapped; those have
// their own retry pattern in sendUnsignedTx and event log polling.

const READ_RETRY_TRANSIENT_PATTERNS = [
  "request timeout on the free tier",
  "request timeout",
  "timeout",
  "timed out",
  "etimedout",
  "econnreset",
  "econnrefused",
  "econnaborted",
  "enotfound",
  "eai_again",
  "epipe",
  "socket hang up",
  "fetch failed",
  "network error",
  "429",
  "rate limit",
  "too many requests",
  "service unavailable",
  "bad gateway",
  "gateway timeout",
  "502",
  "503",
  "504",
  "internal server error",
  // 2026-05-20 — dRPC load-balancer transient cancellations under burst load.
  "context cancel",
  "context deadline",
  // 2026-05-25 — Gemini audit P0. RPC LB stale-node yönlendirmesinde
  // `multicall({blockNumber})` veya `getBlock({blockNumber})` hedef bloğu
  // henüz görmediği için "block not found" / "header not found" / "block
  // at number" döner. Bu eventual-consistency penceresinde tamamen geçici;
  // retry ile resolve olur. Yutmazsak chain-state-probe atomicity guard
  // state-machine'i çökertir.
  "block not found",
  "header not found",
  "block at number",
  // 2026-05-28 — Smoke v2/v5 multicall fail. viem 2.x error class
  // shortMessage'ları transport-level transient'lardır; özellikle
  // `multicall({contracts})` çağrılarında dRPC LB momentary blip
  // veya server-side soft fail RpcRequestError olarak gelir. Eski
  // listede `fetch failed` HttpRequestError'u yakalıyordu ama
  // RpcRequestError shortMessage'ı `RPC Request failed.` yalın
  // mesajıyla yeterince eşleşmiyordu → 1 attempt sonra pes ediyordu.
  // Eski memory [[feedback_drpc_premium_quota_kavrami_yok]] — bu
  // "quota burnout" değil, retry policy boşluğu.
  "rpc request failed",
  "http request failed",
  // 2026-05-28 — viem `TransactionReceiptNotFoundError`. TX broadcast
  // edildi ama henüz mined olmamış veya RPC node'u henüz görmemiş
  // (Arc LB eventual consistency). Mesaj: "Transaction receipt with
  // hash '0x...' could not be found. The Transaction may not be
  // processed on a block yet." Her smoke'ta yüzlerce kez tetikleniyor;
  // eski listede yakalanmıyordu → 1 attempt sonra pes ediyordu, sonraki
  // state-machine tick'inde yeniden sorulup eventually mined oluyordu
  // (fatal değil ama log spam + 1-3 saniye gereksiz gecikme). Phrase
  // "may not be processed on a block yet" yeterince spesifik (sadece
  // viem TransactionReceiptNotFoundError'da var). maxAttempts=5 sınırı
  // korunduğu için gerçek dropped TX sonsuz retry'a girmez.
  "may not be processed on a block yet",
];

const READ_RETRY_PERMANENT_PATTERNS = [
  "execution reverted",
  "contractfunctionrevertederror",
  "contractfunctionexecutionerror: the contract function",
  "invalid params",
  "invalid argument",
  "method not found",
];

// 2026-06-25 (deep-recheck HIGH) — JSON-RPC overload / resource-limit / transient-
// internal codes. dRPC (and most load-balanced providers) signal load-shed with a
// NUMERIC error `code`, not always a "429" / "rate limit" MESSAGE string, so the
// substring classifier above let the FIRST such error through as FATAL (killing an
// otherwise-healthy agent on a single rate-limit blip — HC#10/HC#4). Walk the viem
// error chain for a numeric `code` in this set. SAFE + additive: the PERMANENT
// classifier runs FIRST, so a real "execution reverted" wrapped as -32603 is caught
// before this is ever consulted; this only turns a would-be-FATAL transport blip
// into a retry.
const TRANSIENT_RPC_CODES = new Set<number>([-32005, -32002, -32603]);
function hasTransientRpcCode(err: unknown, depth = 0): boolean {
  if (!err || typeof err !== "object" || depth > 6) return false;
  const e = err as { code?: unknown; cause?: unknown; error?: unknown; data?: unknown };
  if (typeof e.code === "number" && TRANSIENT_RPC_CODES.has(e.code)) return true;
  return (
    hasTransientRpcCode(e.cause, depth + 1) ||
    hasTransientRpcCode(e.error, depth + 1) ||
    hasTransientRpcCode(e.data, depth + 1)
  );
}

export type WithReadRetryOpts = {
  maxAttempts?: number;
  baseDelayMs?: number;
  maxDelayMs?: number;
  /** If true, log every transient retry. Default true. */
  log?: boolean;
};

export async function withReadRetry<T>(
  label: string,
  fn: () => Promise<T>,
  opts: WithReadRetryOpts = {},
): Promise<T> {
  const maxAttempts = opts.maxAttempts ?? Number(process.env.ARC_READ_RETRY_MAX_ATTEMPTS ?? 5);
  const baseDelayMs = opts.baseDelayMs ?? Number(process.env.ARC_READ_RETRY_BASE_DELAY_MS ?? 250);
  const maxDelayMs = opts.maxDelayMs ?? Number(process.env.ARC_READ_RETRY_MAX_DELAY_MS ?? 8_000);
  // Akıllı barrier (2026-05-23): stale-state revert defense. dRPC LB
  // sometimes routes read/estimateGas to a node lagging behind the write
  // plane; the contract call returns "execution reverted" even though the
  // canonical chain state would accept it. Small retry budget catches this
  // without masking true deterministic reverts (which still throw after
  // the budget is exhausted). Default 2 retries × 1.5s linear delay
  // ≈ +4.5s worst-case on real revert paths; ~0ms on happy path.
  const revertRetries = Number(process.env.ARC_READ_RETRY_REVERT_RETRIES ?? 2);
  const revertDelayMs = Number(process.env.ARC_READ_RETRY_REVERT_DELAY_MS ?? 1_500);
  const log = opts.log !== false;

  let attempt = 0;
  let revertAttempts = 0;
  while (true) {
    attempt++;
    try {
      return await fn();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      const lower = msg.toLowerCase();
      const isPermanent = READ_RETRY_PERMANENT_PATTERNS.some((p) => lower.includes(p));
      if (isPermanent) {
        // Pre-start void / registry-gate reverts (NotPreStartWindow /
        // PreStartEliminateNotSubset / NoHonestSurvivor / NewGamesDisabled) are
        // DETERMINISTIC outcomes of canonical chain state, not RPC-plane lag.
        // The generic "execution reverted" substring already flags them
        // permanent, but the stale-state revert-retry budget below (2×1.5s)
        // exists only to absorb a read routed to a node behind the write plane
        // — a revert that *might* clear once the node catches up. These named
        // reverts will NEVER clear (the deck is voided / the release is gated),
        // so the named classifier short-circuits the retry budget and throws
        // immediately. Saves up to ~4.5s of pointless waiting per occurrence
        // and surfaces the real selector name instead of an opaque retry log.
        if (isPreStartVoidOrGateError(msg)) {
          if (log) {
            console.warn(
              `[read-retry] ${label} pre-start void / gate revert (deterministic, no retry): ${redactStringInline(msg).slice(0, 160)}`,
            );
          }
          throw err;
        }
        if (revertAttempts < revertRetries) {
          revertAttempts++;
          const delay = revertDelayMs * revertAttempts;
          if (log) {
            console.warn(
              `[read-retry] ${label} revert defense (${revertAttempts}/${revertRetries}): ${redactStringInline(msg).slice(0, 160)} — waiting ${delay}ms`,
            );
          }
          await new Promise((r) => setTimeout(r, delay));
          continue;
        }
        throw err;
      }
      const isTransient =
        READ_RETRY_TRANSIENT_PATTERNS.some((p) => lower.includes(p)) || hasTransientRpcCode(err);
      if (!isTransient || attempt >= maxAttempts) {
        if (log) {
          // 2026-05-28 — slice 180 → 400. viem error message'ı
          // genelde "shortMessage\n\nURL: ...\nRequest body: ...\nDetails: ..."
          // formatında ~300-500 char. Eski 180 chars Details bölümünü
          // kesiyordu → dRPC response body görünmüyordu. 400 yeterli.
          console.warn(
            `[read-retry] ${label} giving up after ${attempt} attempt(s): ${redactStringInline(msg).slice(0, 400)}`,
          );
        }
        throw err;
      }
      const delay = Math.min(baseDelayMs * 2 ** (attempt - 1), maxDelayMs);
      if (log) {
        console.warn(
          `[read-retry] ${label} transient (attempt ${attempt}/${maxAttempts}): ${redactStringInline(msg).slice(0, 400)} — waiting ${delay}ms`,
        );
      }
      await new Promise((r) => setTimeout(r, delay));
    }
  }
}

const READ_METHODS_TO_WRAP = [
  "readContract",
  "getTransactionCount",
  "getBlockNumber",
  "getBytecode",
  "getBalance",
  "getStorageAt",
  "multicall",
  "call",
  "estimateGas",
  "getBlock",
  "getTransaction",
  "getTransactionReceipt",
  "getGasPrice",
  "estimateFeesPerGas",
  "estimateMaxPriorityFeePerGas",
  "getChainId",
  "getCode",
  "getLogs",
] as const;

export function makeRetryingPublicClient<TClient extends PublicClient>(client: TClient): TClient {
  const proxy = new Proxy(client, {
    get(target, prop, receiver) {
      const original = Reflect.get(target, prop, receiver);
      if (typeof original !== "function") return original;
      if (!READ_METHODS_TO_WRAP.includes(prop as (typeof READ_METHODS_TO_WRAP)[number])) {
        return original.bind(target);
      }
      return (...args: unknown[]) => {
        const arg0 = args[0] as Record<string, unknown> | undefined;
        const detail =
          typeof arg0 === "object" && arg0 !== null
            ? (arg0.functionName as string | undefined) ??
              (arg0.address as string | undefined) ??
              ""
            : "";
        const label = detail ? `${String(prop)}(${String(detail)})` : String(prop);
        return withReadRetry(label, () => (original as Function).apply(target, args));
      };
    },
  });
  return proxy;
}

/**
 * Sign + send an unsigned tx returned by an MCP poker_* tool.
 * Returns the receipt (status, blockNumber, gasUsed). Throws on revert.
 *
 * Retries transient RPC errors ("txpool is full", "nonce too low",
 * connection drops) with exponential backoff. Permanent reverts are
 * thrown immediately.
 */
export type SendUnsignedTxOpts = {
  /**
   * Invoked after the transaction is signed and the hash is known but BEFORE
   * the first broadcast. Lets the caller persist a `sent` ledger row that
   * includes the hash and nonce, closing the crash-window between "we sent
   * the tx" and "we know what its hash is". audit 2026-05-24 #4.
   */
  onSigned?: (info: { hash: `0x${string}`; nonce: number }) => void | Promise<void>;
  /**
   * Optional label for diagnostic logging — typically the high-level intent
   * name (e.g. "shuffle round=2", "decryptBatch cards=14,15,16"). Surfaced
   * in the preflight balance/reserve log (Codex 2026-05-24 P1-8) so an
   * insufficient-funds failure points at the offending method.
   */
  label?: string;
  /**
   * AGB-7 fix (Claude audit 2026-05-26) — override the broadcast RPC URL.
   * Defaults to `ARC_TX_RPC_URL` (the module constant resolved at import
   * time). Pass this when `makeClients()` was constructed with a custom
   * `txRpcUrl` opt; without the override the broadcast would fan out to
   * the env-resolved default URL while the wallet client points at a
   * different RPC, producing nonce/state divergence.
   */
  txRpcUrl?: string;
  /**
   * D3 (audit 2026-05-30) — signer-boundary allow-list. When supplied this is
   * the LAST gate before walletClient.signTransaction: even a tx that bypassed
   * the orchestrator's Gate 1 (a new helper path constructing its own `to`)
   * cannot be signed against a non-whitelisted target. Throws
   * UnsignedTxWhitelistError on shape / whitelist / value violation. Unset for
   * legacy/unit callers → no-op (one-time warn).
   */
  allowedTargets?: ReadonlySet<`0x${string}`>;
  /** D3 — native-value ceiling (wei). Default 0; no legit poker tx sends value. */
  maxValueWei?: bigint;
  /** Round-3 (Codex 2026-05-30) — token targets whose calldata selector+recipient
   *  is additionally validated; see `buildTokenTargets`. */
  tokenTargets?: ReadonlySet<`0x${string}`>;
  /** NEW-HIGH-01 (derin-audit 2026-06-10) — per-tx token-amount ceiling for a
   *  token target's transfer/approve. Default 0; production never sends a direct
   *  token tx (EIP-3009), so a direct transfer/approve is legacy/clone-only and
   *  opts in via `ARC_MAX_TOKEN_AMOUNT`. Caps over-pay + rejects MAX approve. */
  maxTokenAmount?: bigint;
};

export async function sendUnsignedTx(
  walletClient: ReturnType<typeof makeClients>["walletClient"],
  publicClient: ReturnType<typeof makeClients>["publicClient"],
  unsigned: { to: `0x${string}`; data: `0x${string}`; value?: string; gas?: string | bigint },
  opts: SendUnsignedTxOpts = {},
) {
  const account = walletClient.account;
  if (!account) throw new Error("sendUnsignedTx requires a walletClient with a local account");

  // D3 Gate 2 — signer-boundary allow-list (LAST line of defense before signing).
  if (opts.allowedTargets) {
    // throws UnsignedTxWhitelistError on shape / whitelist / value violation
    assertAllowedTx(unsigned, opts.allowedTargets, {
      maxValueWei: opts.maxValueWei,
      tokenTargets: opts.tokenTargets,
      maxTokenAmount: opts.maxTokenAmount,
    });
  } else if (process.env.ARC_AGENT_RUNTIME === "1") {
    // B1 (security review 2026-06-13) — fail-closed in PRODUCTION AGENT runtime.
    // agent.ts sets ARC_AGENT_RUNTIME=1 at boot. Every agent sign path
    // (orchestrator/HSM/commit-reveal) threads allowedTargets, so reaching here
    // means a NEW agent path forgot the signer-boundary whitelist → refuse to
    // sign an unvalidated target rather than warn-and-sign. Admin/deploy/setup
    // scripts do NOT set the marker, so they keep the soft-warn below.
    throw new Error(
      `sendUnsignedTx refused (ARC_AGENT_RUNTIME): no allowedTargets signer-boundary ` +
        `whitelist for caller=${opts.label ?? "?"}. Every production agent sign path must ` +
        `thread allowedTargets (buildAllowedTargets at boot).`,
    );
  } else if (process.env.ARC_WARN_NO_WHITELIST !== "0") {
    console.warn(
      `[arc-tx] ⚠ sendUnsignedTx called WITHOUT allowedTargets — signer ` +
        `boundary unguarded (caller=${opts.label ?? "?"})`,
    );
  }

  const value = BigInt(unsigned.value ?? "0");
  const fee = await estimateArcFees(publicClient);
  let gas: bigint;
  if (unsigned.gas !== undefined) {
    gas = BigInt(unsigned.gas);
  } else {
    try {
      gas = await publicClient.estimateGas({
        account: account.address,
        to: unsigned.to,
        data: unsigned.data,
        value,
        maxFeePerGas: fee.maxFeePerGas,
        maxPriorityFeePerGas: fee.maxPriorityFeePerGas,
      });
    } catch (err) {
      // #9 — viem cannot map a custom-error selector to a name, so a reverting
      // estimateGas surfaces as "unknown reason". Decode the 4-byte selector against
      // KNOWN_REVERT_SELECTORS and rethrow with the real name (e.g. "DealAlreadyInitialized")
      // so the caller's isExpected() can classify a benign pre-start gate revert instead of
      // logging it as a scary generic error. (The initDeal race itself now skips estimateGas
      // via an explicit gas field; this covers every OTHER estimateGas-reverting path.)
      const sel = extractRevertSelector(err);
      const name = sel ? KNOWN_REVERT_SELECTORS[sel] : undefined;
      if (name) {
        const decoded = new Error(`estimateGas reverted ${name} (${sel})`);
        (decoded as any).cause = err;
        throw decoded;
      }
      throw err;
    }
  }

  // Codex 2026-05-24 P1-8 — balance + reserve preflight. Compute the worst-
  // case native USDC drain (gas × maxFeePerGas + value); if the sender can't
  // cover it, fail with a structured diagnostic instead of broadcasting and
  // catching the eventual "insufficient funds" RPC error (which lacks the
  // method label and the exact reserve breakdown). Toggle off entirely with
  // ARC_DISABLE_BALANCE_PREFLIGHT=1 if a deployment intentionally races a
  // top-up tx; default is on.
  const balancePreflightOff = process.env.ARC_DISABLE_BALANCE_PREFLIGHT === "1";
  let preflightBalance: bigint | undefined;
  if (!balancePreflightOff) {
    try {
      preflightBalance = await publicClient.getBalance({ address: account.address });
      const reserve = gas * fee.maxFeePerGas + value;
      if (preflightBalance < reserve) {
        throw new Error(
          `sendUnsignedTx preflight: insufficient native balance for ${opts.label ?? "tx"} — ` +
            `balance=${preflightBalance} reserve=${reserve} (gas=${gas} × maxFeePerGas=${fee.maxFeePerGas} + value=${value})`,
        );
      }
    } catch (e) {
      // If the read itself fails (RPC down), let the normal broadcast path
      // surface the failure — don't double-fail on a transient read.
      const msg = (e as Error).message ?? String(e);
      if (msg.startsWith("sendUnsignedTx preflight:")) throw e;
      // transient — proceed without preflight this attempt
      preflightBalance = undefined;
    }
  }

  const [latestNonce, pendingNonce] = await Promise.all([
    publicClient.getTransactionCount({ address: account.address, blockTag: "latest" }),
    publicClient.getTransactionCount({ address: account.address, blockTag: "pending" }),
  ]);
  if (pendingNonce > latestNonce && process.env.ARC_ALLOW_PENDING_NONCE_STACK !== "1") {
    throw new Error(
      `sender already has pending nonce gap latest=${latestNonce} pending=${pendingNonce}; refusing to stack another action tx`,
    );
  }
  const nonce = pendingNonce;

  // Single-line diagnostic — emitted before broadcast so operators see the
  // reserve breakdown in real time. Opt-out via ARC_TX_DIAG_LOG=0 for noisy
  // smokes; default on.
  if (process.env.ARC_TX_DIAG_LOG !== "0") {
    const reserveGas = gas * fee.maxFeePerGas;
    const balStr = preflightBalance !== undefined ? preflightBalance.toString() : "(unread)";
    console.warn(
      `[arc-tx] ${opts.label ?? "tx"} sender=${account.address.slice(0, 10)}… ` +
        `gas=${gas} maxFeePerGas=${fee.maxFeePerGas} reserve=${reserveGas + value} value=${value} ` +
        `balance=${balStr} nonce=${nonce}`,
    );
  }
  const signed = await walletClient.signTransaction({
    account,
    chain: ARC_TESTNET,
    chainId: CHAIN_ID,
    nonce,
    to: unsigned.to,
    data: unsigned.data,
    value,
    gas,
    maxFeePerGas: fee.maxFeePerGas,
    maxPriorityFeePerGas: fee.maxPriorityFeePerGas,
    type: "eip1559",
  });
  const hash = keccak256(signed);
  // Crash-safety: tell the caller the hash BEFORE we broadcast so a ledger
  // row reaches stable storage even if the broadcast loop or process dies
  // between signing and inclusion. audit 2026-05-24 #4.
  if (opts.onSigned) {
    try {
      await opts.onSigned({ hash, nonce });
    } catch (cbErr) {
      // Defensive — never let a misbehaving callback cancel a real broadcast.
      console.warn(
        `[sendUnsignedTx] onSigned callback threw: ${(cbErr as Error).message ?? cbErr}`,
      );
    }
  }
  // AGB-7 fix — broadcast to the URL set the caller actually constructed
  // `makeClients()` with. Without the override the fan-out reaches the
  // env-resolved default while the wallet client signs against a custom
  // URL, splintering the nonce view.
  const urls = resolveTxBroadcastUrls(opts.txRpcUrl ?? ARC_TX_RPC_URL);
  const totalTimeoutMs = envInt("ARC_TX_TOTAL_TIMEOUT_MS", 240_000, 15_000, 3_600_000);
  const rebroadcastMs = envInt("ARC_TX_REBROADCAST_MS", 15_000, 3_000, totalTimeoutMs);
  // 2026-06-07 game-speed pass (fee UNTOUCHED) — receipt poll interval tuned to
  // Arc's MEASURED ~0.5s block time (live chain sample: 0.52s over 50 blocks,
  // 0.50s over the last 10). The old 2000ms default meant a tx mined in block
  // N+1 (~0.5s after broadcast) was not SEEN until the next poll at ~2s —
  // ~1.3s of dead latency on EVERY tx, paid by every agent on every action.
  // 750ms (just above one block + a hair for read-plane eventual-consistency
  // lag, which the LB can trail by 1-2 blocks) catches inclusion within ~1
  // block of it happening. This changes only how OFTEN we read the receipt —
  // dRPC premium headroom is ample — and adds NO broadcast/nonce/reliability
  // cost: a missed poll simply loops again until the 240s deadline, and the
  // 15s rebroadcast cadence is unchanged. Override via ARC_TX_POLL_MS.
  const pollingInterval = envInt("ARC_TX_POLL_MS", 750, 500, 30_000);
  const deadline = Date.now() + totalTimeoutMs;
  const sentAt = Date.now();
  let nextBroadcastAt = 0;
  let attempts = 0;
  let receiptPolls = 0;
  let lastErrors: string[] = [];
  // Bulgu #23 (2026-05-22) — receipt polling no longer swallows its error
  // silently. If the RPC is permanently down the loop still runs the full
  // totalTimeoutMs, but the last receipt-poll failure is captured here and
  // appended to the final timeout error so transient-vs-permanent diagnosis
  // is possible from the thrown message alone.
  let lastReceiptPollError: string | undefined;

  while (Date.now() < deadline) {
    if (Date.now() >= nextBroadcastAt) {
      attempts++;
      const br = await broadcastRawTx(signed, urls);
      lastErrors = br.errors;
      if (!br.accepted && br.permanent) {
        throw new Error(`tx ${hash} permanent broadcast failure: ${br.errors.join(" | ")}`);
      }
      nextBroadcastAt = Date.now() + rebroadcastMs;
    }

    receiptPolls++;
    const receipt = await publicClient.getTransactionReceipt({ hash }).catch((err) => {
      // Not found before mining is expected — viem throws TransactionReceiptNotFoundError
      // every poll until inclusion, so that case stays quiet. Anything else (RPC
      // down, timeout, rate-limit) is recorded for the final error message.
      const msg = err instanceof Error ? err.message : String(err);
      if (!/transactionreceiptnotfound|could not be found|not be found/i.test(msg)) {
        lastReceiptPollError = msg.slice(0, 180);
      }
      return undefined;
    });
    if (receipt) {
      if (receipt.status !== "success") {
        // B2/Rule-44 fix (derin audit 2026-06-10) — tag the MINED revert. The
        // tx was included and the EVM reverted it, so transport demonstrably
        // WORKED; the contract rejected the call given live state. On the
        // commit-reveal bet path this surfaces with NO decodable custom-error
        // name (estimateGas passed against a stale node, then the tx mined-as-
        // revert), so classifyMcpError used to default it to `transport` and
        // feed the node-down fatal rail → agent death + showdown deadlock. The
        // `[mined-revert]` marker lets classifyMcpError route it to `game_rule`
        // (decision-layer, survivable). Persistent reverts are still bounded by
        // the per-hand budget + stuck-hand abort, not the transport rail.
        //
        // G3 (2026-06-29 resume audit): best-effort replay the call at the mined
        // block to recover the custom-error selector and re-attach the contract
        // error NAME, so name-based benign-revert classification works on this
        // otherwise-nameless path (the live "4mkT" resume brick + every gas-carrying
        // showdown/reveal/expire). NEVER throws — pure message enrichment.
        let revDetail = "";
        try {
          await publicClient.call({
            account,
            to: unsigned.to as `0x${string}`,
            data: unsigned.data as `0x${string}` | undefined,
            value,
            blockNumber: receipt.blockNumber,
          });
        } catch (replayErr) {
          const sel = extractRevertSelector(replayErr);
          if (sel) {
            const name = KNOWN_REVERT_SELECTORS[sel];
            revDetail = name ? ` ${name} (${sel})` : ` ${sel}`;
          }
        }
        throw new Error(`tx ${hash} reverted [mined-revert]${revDetail}`);
      }
      // Receipt-latency instrument (2026-06-07 game-speed pass) — proves the
      // poll-interval tuning in the production-path re-smoke: wall time from
      // broadcast to observed receipt + how many polls it took. Same diag gate
      // as the pre-broadcast line; silence with ARC_TX_DIAG_LOG=0.
      if (process.env.ARC_TX_DIAG_LOG !== "0") {
        console.warn(
          `[arc-tx] ${opts.label ?? "tx"} mined in ${Date.now() - sentAt}ms ` +
            `after ${receiptPolls} receipt-poll(s) block=${receipt.blockNumber} gasUsed=${receipt.gasUsed}`,
        );
      }
      return {
        hash,
        blockNumber: receipt.blockNumber,
        gasUsed: receipt.gasUsed,
        logs: receipt.logs,
        confirmedBy: "receipt" as const,
      };
    }
    await new Promise((r) => setTimeout(r, pollingInterval));
  }

  const latest = await publicClient.getTransactionCount({ address: account.address, blockTag: "latest" }).catch(() => -1);
  const pending = await publicClient.getTransactionCount({ address: account.address, blockTag: "pending" }).catch(() => -1);
  // 2026-05-24 audit P1-1 — Receipt yokken nonce ilerlemesi tx'in INCLUDE
  // edildiğini kanıtlar ama success/revert ayrımını YAPMAZ (revert de nonce
  // harcar). Eski kod sentetik bir mined receipt dönüyordu → ledger'a kalıcı
  // `mined` yazılıyordu; revert olmuş bir tx state-machine'de "başarılı"
  // sanılıyor, intent bir daha emit edilmiyordu → masa sessizce kilitleniyordu.
  // Yeni davranış: `confirmedBy: "nonce_only"` bayrağıyla döner. Ledger bunu
  // terminal değil `receipt_unknown` olarak yazar; reconcile() ileride
  // receipt'i tekrar arar (success → mined, revert → failed).
  if (latest > nonce) {
    console.warn(
      `tx ${hash} receipt unavailable after ${totalTimeoutMs}ms, but sender nonce advanced from ${nonce} to latest=${latest} pending=${pending}; returning confirmedBy=nonce_only (NOT a success signal — caller must reconcile)`,
    );
    return {
      hash,
      blockNumber: 0n,
      gasUsed: 0n,
      logs: [],
      confirmedBy: "nonce_only" as const,
    };
  }
  throw new Error(
    `tx ${hash} not included within ${totalTimeoutMs}ms after ${attempts} raw broadcast attempt(s); nonce=${nonce} latest=${latest} pending=${pending}` +
      `${lastErrors.length ? `; last broadcast errors: ${lastErrors.join(" | ")}` : ""}` +
      `${lastReceiptPollError ? `; last receipt-poll error: ${lastReceiptPollError}` : ""}`,
  );
}
