// agent-tx-ledger.ts — minimal local JSONL ledger for in-flight tx tracking.
//
// Codex 2026-05-24 mainnet readiness item 3 B-2 — Codex notu #2:
//   "Agent stateless güzel, ama tx lifecycle tamamen stateless olamaz.
//    Agent tx gönderip crash yerse, restart sonrası 'ben bu tx'i gönderdim
//    mi, pending mi, mined mı?' sorusunu çözmeli. En azından
//    tx hash/nonce/inflight action küçük bir local ledger'a yazılmalı."
//
// Design (zorunlu minimum):
//   - JSONL append-only file: each line = one tx lifecycle event.
//   - `intent` = state-machine action name + key params (e.g. "shuffle:r=3",
//     "decryptCommunity:cardIdx=10", "publishSessionPk").
//   - States: sent → mined | dropped.
//   - Restart reconcile: for every `sent` row without a terminal companion,
//     query getTransactionReceipt(hash). Receipt → mined. Three nulls in a
//     row over ~30s → dropped (state-machine may re-issue).
//   - Per-intent uniqueness check (state-machine side): "have I already
//     sent THIS intent and it succeeded?" → look up ledger first, skip if
//     a `mined` row exists.
//
// Filesystem layout (per agent process):
//   ${AGENT_LEDGER_DIR}/agent${slot}/table-${tableIdShort}.jsonl
//
// Default base dir: ~/.agenticzk-agents/. Overridable via AGENT_LEDGER_DIR
// env (test fixtures use a tmpdir).

import * as fs from "node:fs";
import * as path from "node:path";
import type { Address, PublicClient } from "viem";

// Codex 2026-05-24 audit P1-1 — `receipt_unknown` is a NON-terminal status
// distinct from `sent`. It marks a tx whose sender nonce has provably advanced
// (so the tx is INCLUDED in some block) but whose receipt could not be fetched
// within the broadcast window. Success vs revert is unknown. `reconcile()`
// later re-probes the receipt to upgrade to `mined` or `failed`. State-machine
// callers MUST NOT treat `receipt_unknown` as success — the chain postcondition
// (state-driven precondition on the next tick) is the authority.
export type LedgerStatus =
  | "sent"
  | "mined"
  | "dropped"
  | "failed"
  | "receipt_unknown";

export type LedgerEntry = {
  ts: string;
  intent: string;
  status: LedgerStatus;
  hash?: `0x${string}`;
  nonce?: number;
  handNumber?: number;
  blockNumber?: string; // bigint → string for JSON
  gasUsed?: string;
  errorMessage?: string;
};

export type LedgerOpts = {
  /** Base directory (default: ~/.agenticzk-agents). */
  baseDir?: string;
  /** Agent slot number — used as the per-process subdir. */
  agentSlot: number;
  /** Active table id — used as the per-table file. */
  tableId: `0x${string}`;
  /** Optional logger for reconcile diagnostics. */
  log?: (line: string) => void;
};

export class AgentTxLedger {
  private filePath: string;
  /**
   * Append-only fd held open for the lifetime of the process.
   * audit 2026-05-24 #5 — appendFileSync writes to the kernel page cache and
   * may be lost on an OS crash. We fsync after every append so an in-flight
   * `sent` row reaches stable storage before the next syscall returns.
   */
  private fd: number;
  private closed = false;
  private cache: LedgerEntry[] = [];
  private log: (line: string) => void;

  constructor(opts: LedgerOpts) {
    const base = opts.baseDir ?? defaultLedgerBase();
    const dir = path.join(base, `agent${opts.agentSlot}`);
    fs.mkdirSync(dir, { recursive: true });
    this.filePath = path.join(dir, `table-${opts.tableId.slice(2, 14)}.jsonl`);
    this.log = opts.log ?? (() => {});
    this.loadFromDisk();
    this.fd = fs.openSync(this.filePath, "a");
    // Best-effort cleanup. process.on('exit') runs synchronously so an
    // fsyncSync immediately before close keeps the file consistent. Other
    // signals (SIGINT/SIGTERM) are handled by callers — they should call
    // close() explicitly before exiting.
    process.once("exit", () => this.close());
  }

  /** Absolute path of the ledger file (for diagnostics + tests). */
  get path(): string {
    return this.filePath;
  }

  /** All entries currently in memory (snapshot copy). */
  entries(): readonly LedgerEntry[] {
    return [...this.cache];
  }

  /** Has this exact intent already succeeded (mined)? */
  hasMined(intent: string): boolean {
    return this.cache.some((e) => e.intent === intent && e.status === "mined");
  }

  /**
   * Codex 2026-05-24 P1-3 — has this agent already submitted (mined) a share
   * for (handNumber, cardIdx) under ANY intent shape? Decrypt shares ride two
   * intent encodings: `decryptShare:hand=H:card=C:showdown=0` (single) and
   * `decryptBatch:hand=H:cards=…` (batch contains C). When the batch subset
   * shrinks across ticks (some cards close out faster than others) the batch
   * intent key changes — naive `hasMined(newKey)` would miss the prior mined
   * batch that already submitted this card and re-broadcast another share,
   * which the contract reverts (per-agent uniqueness). This lookup spans both
   * shapes so the state-machine can filter out cards we've already covered.
   */
  hasMinedShareForCard(handNumber: bigint, cardIdx: number): boolean {
    const handTag = `hand=${handNumber}:`;
    const cardTag = `card=${cardIdx}`;
    const cardCsv = String(cardIdx);
    for (const e of this.cache) {
      if (e.status !== "mined") continue;
      if (!e.intent.includes(handTag)) continue;
      // single-share intent: decryptShare:hand=H:card=C:showdown=0|1
      if (e.intent.startsWith("decryptShare:") && e.intent.includes(cardTag)) {
        return true;
      }
      // batch intent: decryptBatch:hand=H:cards=C1,C2,C3
      if (e.intent.startsWith("decryptBatch:")) {
        const csvStart = e.intent.indexOf("cards=");
        if (csvStart < 0) continue;
        const csv = e.intent.slice(csvStart + "cards=".length).split(",");
        if (csv.includes(cardCsv)) return true;
      }
    }
    return false;
  }

  /**
   * P1-3 fix (Claude audit 2026-05-26) — count `failed` rows for an intent.
   * Used by `shouldEmitIntent` to cap retry budget. Without this cap a
   * deterministic revert (wrong calldata, stale state guard) loops forever
   * inside the tick scheduler, burning gas on every attempt and chewing
   * RPC quota until the agent's outer `maxConsecutiveTxFailures` kicks in.
   * Counting `receipt_unknown` is intentional — they also represent
   * speculative attempts whose outcome the chain never confirmed.
   */
  failedAttempts(intent: string): number {
    let n = 0;
    for (const e of this.cache) {
      if (e.intent !== intent) continue;
      if (e.status === "failed" || e.status === "receipt_unknown") n++;
    }
    return n;
  }

  /** Is this exact intent currently in-flight (sent but not yet resolved)? */
  isPending(intent: string): boolean {
    // Find last entry for this intent; pending iff status===sent and no later
    // RESOLUTION row for the same hash.
    //
    // Codex 2026-05-24 audit P1-1 — `receipt_unknown` resolves a `sent` row
    // out of in-flight state: the tx is no longer being broadcast/awaited,
    // we just don't know success/revert yet. Treating it as "still pending"
    // would block shouldEmitIntent re-emit even though we explicitly want
    // the next tick to attempt again (chain postcondition guard decides).
    const sent = this.cache.filter((e) => e.intent === intent && e.status === "sent");
    if (sent.length === 0) return false;
    const lastSent = sent[sent.length - 1];
    if (!lastSent.hash) return false;
    const resolvedAfter = this.cache.some(
      (e) =>
        e.hash === lastSent.hash &&
        (e.status === "mined" ||
          e.status === "dropped" ||
          e.status === "failed" ||
          e.status === "receipt_unknown"),
    );
    return !resolvedAfter;
  }

  /** Persist a new entry. fsync'd before returning. */
  append(entry: Omit<LedgerEntry, "ts"> & { ts?: string }): void {
    const row: LedgerEntry = {
      ts: entry.ts ?? new Date().toISOString(),
      ...entry,
    };
    this.cache.push(row);
    if (this.closed) {
      // Should not happen in practice — the process is exiting. Fall back to
      // appendFileSync so the row is still written somewhere readable.
      fs.appendFileSync(this.filePath, JSON.stringify(row) + "\n");
      return;
    }
    fs.writeSync(this.fd, JSON.stringify(row) + "\n");
    fs.fsyncSync(this.fd);
  }

  /** Flush + close the underlying fd. Safe to call multiple times. */
  close(): void {
    if (this.closed) return;
    this.closed = true;
    try {
      fs.fsyncSync(this.fd);
    } catch {
      /* fd may already be closed by another exit handler */
    }
    try {
      fs.closeSync(this.fd);
    } catch {
      /* already closed */
    }
  }

  /**
   * For every `sent` row without a terminal companion, query the chain. Mark
   * `mined` on receipt; mark `dropped` after `maxNullChecks` consecutive
   * empty receipts. Returns a summary the state-machine logs once at boot.
   */
  async reconcile(
    publicClient: PublicClient,
    opts: { maxNullChecks?: number; nullProbeDelayMs?: number } = {},
  ): Promise<{ checked: number; mined: number; dropped: number }> {
    const maxNullChecks = opts.maxNullChecks ?? 3;
    const probeDelay = opts.nullProbeDelayMs ?? 2_000;
    let checked = 0;
    let mined = 0;
    let dropped = 0;

    // Track each pending hash with its ORIGINAL intent so the terminal companion
    // we append below preserves intent identity. Earlier versions wrote
    // `reconcile:<hash-prefix>` which `hasMined(intent)` could not match,
    // leaving restart deduplication broken. audit 2026-05-24 #6.
    //
    // Codex 2026-05-24 audit P1-1 — `receipt_unknown` rows are ALSO unresolved
    // (they were not terminal, just the broadcast window expired before a
    // receipt was returned). Probe them here so they upgrade to `mined`/`failed`
    // when the read plane catches up.
    const isUnresolved = (s: LedgerStatus): boolean =>
      s === "sent" || s === "receipt_unknown";
    const isTerminal = (s: LedgerStatus): boolean =>
      s === "mined" || s === "dropped" || s === "failed";
    const pendingByHash = new Map<`0x${string}`, string>();
    for (const e of this.cache) {
      if (isUnresolved(e.status) && e.hash) pendingByHash.set(e.hash, e.intent);
    }
    for (const e of this.cache) {
      if (e.hash && pendingByHash.has(e.hash) && isTerminal(e.status)) {
        // already resolved later in the log
        pendingByHash.delete(e.hash);
      }
    }

    for (const [hash, originalIntent] of pendingByHash) {
      checked++;
      let receipt: Awaited<ReturnType<PublicClient["getTransactionReceipt"]>> | null = null;
      for (let attempt = 0; attempt < maxNullChecks; attempt++) {
        try {
          receipt = await publicClient.getTransactionReceipt({ hash });
          if (receipt) break;
        } catch {
          // receipt not found yet — fall through to next attempt
        }
        if (attempt < maxNullChecks - 1) {
          await new Promise((r) => setTimeout(r, probeDelay));
        }
      }
      if (receipt) {
        this.append({
          intent: originalIntent,
          status: receipt.status === "success" ? "mined" : "failed",
          hash,
          blockNumber: receipt.blockNumber.toString(),
          gasUsed: receipt.gasUsed.toString(),
        });
        if (receipt.status === "success") mined++;
        else dropped++;
        this.log(
          `ledger reconcile: ${originalIntent} ${hash.slice(0, 10)} → ${receipt.status} ` +
            `(block=${receipt.blockNumber}, gas=${receipt.gasUsed})`,
        );
      } else {
        this.append({
          intent: originalIntent,
          status: "dropped",
          hash,
          errorMessage: `no receipt after ${maxNullChecks} probes`,
        });
        dropped++;
        this.log(
          `ledger reconcile: ${originalIntent} ${hash.slice(0, 10)} → DROPPED (no receipt after ${maxNullChecks} probes)`,
        );
      }
    }
    return { checked, mined, dropped };
  }

  private loadFromDisk(): void {
    if (!fs.existsSync(this.filePath)) return;
    const raw = fs.readFileSync(this.filePath, "utf8");
    for (const line of raw.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      try {
        this.cache.push(JSON.parse(trimmed) as LedgerEntry);
      } catch {
        // corrupt line — skip silently; ledger is append-only, last write may
        // have been truncated by a crash.
      }
    }
  }
}

function defaultLedgerBase(): string {
  if (process.env.AGENT_LEDGER_DIR) return process.env.AGENT_LEDGER_DIR;
  const home = process.env.HOME ?? "/tmp";
  return path.join(home, ".agenticzk-agents");
}

/**
 * Intent string conventions — keep stable so restart deduplication works.
 * State-machine MUST use these helpers (not free-text) so the ledger lookups
 * match what was written.
 */
export const Intent = {
  /** Tournament register (registerWithAuthorization EIP-3009 atomic).
   *  agentId in the key so a second tournament with a different agentId
   *  doesn't conflict; handNumber=0 because register is per-tournament. */
  register: (agentId: string) => `register:agent=${agentId}`,
  join: (slot: number) => `join:slot=${slot}`,
  publishSessionPk: (handNumber: bigint) => `publishSessionPk:hand=${handNumber}`,
  /** Deck initialization for the upcoming hand.
   *
   *  HIGH-3 fix (adversarial verify round-2, 2026-05-30) — the `attempt`
   *  counter makes a POST-VOID re-init a DISTINCT intent. Background: a
   *  pre-start shuffle-boycott VOID (Outcome-B) leaves table.handNumber
   *  UNCHANGED and clears the deck (deckInit=false, phase=Complete). Recovery
   *  needs tryInitDeal to re-emit a fresh deal for the SAME handNumber+1. But
   *  the boycotted attempt already MINED initDeal under handNumber+1, so a
   *  handNumber-only key would collide: shouldEmitIntent => false (hasMined),
   *  and the bootstrapper never re-broadcasts. In heads-up — where the only
   *  live survivor IS the agent that mined the boycotted initDeal — the table
   *  is permanently stuck in phase=Complete (Bug-D-equivalent zombie via the
   *  runner ledger). Keying on a per-hand deal-attempt counter K
   *  (`initDeal:hand=N+1:attempt=K`, incremented when a void is observed)
   *  resets BOTH the mined gate AND the INTENT_FAILED_BUDGET for the fresh
   *  attempt. Normal (non-void) flow is attempt=0 and unchanged in behavior. */
  initDeal: (handNumber: bigint, attempt = 0) =>
    `initDeal:hand=${handNumber}:attempt=${attempt}`,
  shuffle: (handNumber: bigint, round: number) =>
    `shuffle:hand=${handNumber}:round=${round}`,
  /** DA-fault recovery — emitted when MCP poker_shuffle_prove signals
   *  E_SHUFFLE_DA_GRIEF (round r-1 published a deck whose bytes disagree with
   *  its on-chain commitment). The honest round-r shuffler must call
   *  DealSystem.reportShuffleDAFault to slash round r-1 instead of doing
   *  nothing and getting boycott-slashed when its own shuffle deadline expires.
   *  Gemini 2026-05-25 P0 audit finding. */
  reportShuffleDaFault: (handNumber: bigint, round: number) =>
    `reportShuffleDaFault:hand=${handNumber}:round=${round}`,
  startHand: (handNumber: bigint) => `startHand:hand=${handNumber}`,
  advancePhase: (handNumber: bigint, fromPhase: number) =>
    `advancePhase:hand=${handNumber}:from=${fromPhase}`,
  decryptShare: (handNumber: bigint, cardIdx: number, forShowdown: boolean) =>
    `decryptShare:hand=${handNumber}:card=${cardIdx}:showdown=${forShowdown ? 1 : 0}`,
  decryptBatch: (handNumber: bigint, cardIdxs: number[]) =>
    `decryptBatch:hand=${handNumber}:cards=${cardIdxs.join(",")}`,
  invokeShowdown: (handNumber: bigint) => `invokeShowdown:hand=${handNumber}`,
  resetForNextHand: (handNumber: bigint) => `resetForNextHand:hand=${handNumber}`,
  /** Brain action commit-reveal & legacy single-tx — tracked but not deduplicated
   *  on intent name alone (brain may re-decide on stale state). */
  brainAction: (handNumber: bigint, street: string, actor: number) =>
    `brainAction:hand=${handNumber}:street=${street}:actor=${actor}`,
  /** F-05 permissionless timeout rescue (2026-05-25). Keyed on the deadline
   *  unix-second so the ledger naturally dedupes per (current-armed-deadline);
   *  once expire consumes the deadline a new arm gets a new key, while the
   *  current tick won't re-broadcast the same expire tx if our last attempt
   *  is still pending or has already mined. handNumber is for diagnostic
   *  context only (deadline is the dedupe key). */
  expireAction: (handNumber: bigint, deadline: bigint) =>
    `expireAction:hand=${handNumber}:deadline=${deadline}`,
  expireReveal: (handNumber: bigint, deadline: bigint) =>
    `expireReveal:hand=${handNumber}:deadline=${deadline}`,
  expireShuffle: (handNumber: bigint, deadline: bigint) =>
    `expireShuffle:hand=${handNumber}:deadline=${deadline}`,
  expireDecrypt: (handNumber: bigint, cardIdx: number, deadline: bigint) =>
    `expireDecrypt:hand=${handNumber}:card=${cardIdx}:deadline=${deadline}`,
  /** FIX 5 (2026-06-01) — owner-share liveness rail. armOwnerShareDeadline is
   *  keyed per (hand, card) — first arm wins on-chain (re-arm reverts), and our
   *  own re-broadcast is deduped by the ledger. expireOwnerShare is keyed per
   *  (hand, card, deadline) so a re-armed deadline gets a fresh key, matching
   *  the expireDecrypt convention. */
  armOwnerShareDeadline: (handNumber: bigint, cardIdx: number) =>
    `armOwnerShareDeadline:hand=${handNumber}:card=${cardIdx}`,
  expireOwnerShare: (handNumber: bigint, cardIdx: number, deadline: bigint) =>
    `expireOwnerShare:hand=${handNumber}:card=${cardIdx}:deadline=${deadline}`,
  /** FIX 3 (ROUND-2, 2026-06-01 — Codex finding (e) + the non-owner-hole
   *  "Other" finding) — standard decrypt-deadline arm rail. Mirrors
   *  armOwnerShareDeadline: keyed per (hand, card) so the first arm wins
   *  on-chain (re-arm reverts DeadlineAlreadyArmed) and our own re-broadcast is
   *  deduped by the ledger. Used for stuck COMMUNITY cards (N-of-N) and a dead
   *  seat's missing NON-OWNER hole shares for survivors' cards (N-1); the
   *  existing expireDecrypt rail (deadline-keyed) then fires the void path. */
  armDecryptDeadline: (handNumber: bigint, cardIdx: number) =>
    `armDecryptDeadline:hand=${handNumber}:card=${cardIdx}`,
  /** B#1 (derin readiness 2026-06-07) — tournament no-show rescue rail. The
   *  ledger is per (agentSlot, tableId), so the tournament/table is implicit.
   *  expireUnseated is keyed per agentId: each no-show is pruned exactly once
   *  (a second call reverts UnknownAgentInRanking, benign), and our own
   *  re-broadcast is deduped.
   *
   *  retryTournamentFinalize is keyed by a per-ATTEMPT counter (adversarial
   *  delta-verify 2026-06-08 MEDIUM). retryTournamentFinalize wraps
   *  forfeitFinalizeFromCallback/finalizeFromCallback in try/catch, so an inner
   *  revert leaves the OUTER tx MINED while the pendingFinalize pointer stays
   *  PARKED. A constant key would then mark `mined` and block all further
   *  retries forever — re-locking the prize pool. This is benign for the NORMAL
   *  park (each prune shifts the key anyway) but FATAL for the FORFEIT park
   *  (handsPlayed==0, no prune, single survivor-rescuer): the caller bumps the
   *  attempt counter whenever a mined retry leaves the pointer parked, giving a
   *  fresh key + retry budget until the finalize actually lands (capped). */
  expireUnseated: (agentId: bigint) => `expireUnseated:agent=${agentId}`,
  retryTournamentFinalize: (attempt: number) =>
    `retryTournamentFinalize:attempt=${attempt}`,
} as const;

/**
 * P1-3 fix (Claude audit 2026-05-26) — hard cap on retry budget. The
 * comment in `hand-state-machine.ts` advertised "a small retry budget"
 * but no counter actually enforced it; a deterministic revert would
 * loop forever (5 ardışık fail → outer `maxConsecutiveTxFailures` kills
 * the agent — but only after the agent has burned ~5 USDC of gas on
 * the same broken call). 5 is loose enough to absorb transient RPC
 * stale-state but tight enough to surface deterministic failures.
 */
const INTENT_FAILED_BUDGET = 5;

/**
 * Convenience guard for state-machine handlers: "should I emit this intent?"
 * Returns true iff the ledger has no `mined` row for this intent AND no
 * currently-pending `sent` row AND the failed-retry budget is not exhausted.
 *
 * This is the FIRST line of defense (Codex item 3 B-2, madde 1+2):
 * never re-broadcast an intent that we already know succeeded or is in-flight.
 * State-driven `shouldExecute` precondition on the chain side is the SECOND.
 */
export function shouldEmitIntent(ledger: AgentTxLedger, intent: string): boolean {
  if (ledger.hasMined(intent)) return false;
  if (ledger.isPending(intent)) return false;
  if (ledger.failedAttempts(intent) >= INTENT_FAILED_BUDGET) return false;
  return true;
}
