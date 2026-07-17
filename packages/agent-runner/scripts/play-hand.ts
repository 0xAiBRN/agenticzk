// play-hand.ts — Path-B thin reference harness (2026-06-22).
//
// A STANDALONE driver that takes ONE wallet through a full on-chain AgenticZK
// Texas Hold'em tournament to `TournamentFinalized` using ONLY:
//   • the poker MCP (McpClient → poker_* tools; every write returns an unsignedTx),
//   • the agent-runner signer (makeClients + sendUnsignedTx in arc-tx.ts),
//   • the signer-boundary whitelist (tx-whitelist.ts),
//   • register-eip3009.ts for register (shelled out, idempotent). Fun-mode
//     (2026-07-16 pivot): a FREE tournament (entryFee==0) registers via the plain
//     permissionless register() — no EIP-3009, no USDC; register-eip3009.ts
//     branches on the on-chain entryFee. A legacy paid game still uses EIP-3009.
//
// It does NOT import hand-state-machine.ts / orchestrator.ts — it is a fresh,
// minimal re-implementation of the *logic*, so it genuinely demonstrates Path-B
// (MCP-only transport + your own signer), the "no LLM API key needed" path: the
// user pastes their wallet PK, the MCP signs nothing, this process signs every tx.
//
// The mechanical ZK protocol (shuffle proof, per-card decrypt shares, advance,
// showdown) is automated and deterministic. The BETTING decision is a small,
// self-contained pot-odds rule (tight-passive: check free, call small, fold to
// big raises) — no external model. A real owner can swap `decide()` for an LLM.
//
// Design notes (from .audit/2026-06-22_play-hand-build-reference.md):
//   • Single-priority-switch tick (~POLL_MS): one fresh snapshot, first applicable
//     handler fires ONE tx (or one batch), then re-poll. Every step is re-derived
//     from chain state, so RPC lag / peer races self-heal via idempotent on-chain
//     guards (we catch the cheap reverts and never crash the loop).
//   • hand-start has TWO steps: poker_hand_start (initDeal, withStartHand:false)
//     seeds the deck; poker_start_hand (HandFlowRouter.startHandAndInitRound) is
//     the authorized start that posts blinds + deals holes.
//   • Router tools (start/advance/reset/invoke) need POKER_HAND_FLOW_ROUTER env and
//     can be called by the dealer (or any seat after a fallback window). We attempt
//     them as a backup driver; a NotDealerOrFallback revert is benign.
//   • Commit-reveal: after commit, poll poker_table_state WITH minBlock until the
//     snapshot is coherent + the pending commit is mine, then reveal within 60s.
//   • Privacy invariant: NEVER submit a decrypt share for my OWN hole card
//     (poker_hole_status.iOwe already self-skips mine). My own card is revealed at
//     showdown ONLY via the owner share (poker_decrypt_share forShowdown:true).
//
// Usage (from packages/agent-runner):
//   PLAYER_PK=… PLAYER_SESSION_SEED=… TOURNAMENT_ID=… POKER_TABLE_ID=… AGENT_ID=… \
//   SEAT_IDX=0 BUY_IN_CHIPS=1000 pnpm exec tsx scripts/play-hand.ts

import "../src/load-env.js"; // MUST be the very first import (dotenv side-effect)
import { execFileSync, spawnSync } from "node:child_process";
import { chmodSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, readdirSync, unlinkSync, writeFileSync, writeSync } from "node:fs";
import { basename, join } from "node:path";
import { encodeFunctionData, getAddress, isAddress, parseAbi, type Hex } from "viem";
import { McpClient } from "../src/mcp-client.js";
import { resolveMcpServerDir, zkArtifactsDir } from "../src/paths.js";
import { makeClients, sendUnsignedTx } from "../src/arc-tx.js";
import { buildAllowedTargets, buildTokenTargets } from "../src/tx-whitelist.js";
import { runOneShotCli } from "../src/cli-runner.js";

// ───────────────────────── enums (verified vs Solidity) ─────────────────────
// TournamentOrchestrator.Phase
const TOURN = { Draft: 0, Registering: 1, Running: 2, Finalized: 3, Cancelled: 4 } as const;
// TableSystem.Phase
const HAND = {
  WaitingForPlayers: 0, Preflop: 1, Flop: 2, Turn: 3, River: 4, Showdown: 5, Complete: 6,
} as const;

// poker_tournament_state returns phase as a STRING ("Running") plus a numeric
// `phaseEnum`. Resolve to a number robustly (prefer phaseEnum; fall back to the
// label) so the loop-exit + Running gate compare numbers, not "Running" vs 2.
const TOURN_LABEL: Record<string, number> = {
  Draft: 0, Registering: 1, Running: 2, Finalized: 3, Cancelled: 4,
};
const tournPhaseNum = (t: any): number =>
  typeof t?.phaseEnum === "number" ? t.phaseEnum : (TOURN_LABEL[t?.phase] ?? -1);

// DealSystem direct reads — the 3 MCP read tools don't surface shuffleRound /
// dealHandNumber, so we read them on-chain (proven ABI from chain-state-probe.ts).
const DEAL_ABI = parseAbi([
  "function shuffleRound(bytes32 tableId) view returns (uint32)",
  "function dealHandNumber(bytes32 tableId) view returns (uint64)",
  "function handRoster(bytes32 tableId) view returns (uint8[])",
  // G1 (2026-06-29 resume audit) — verify-then-swallow gate for publish-pk: confirm
  // my session pk is already on-chain before treating SessionPkAfterInit as "done".
  // ALSO the #107 keeper's initDeal-pk gate: a seated seat with no session pk bricks
  // initDeal forever (MissingSessionPk) — wait for all pks before dealing.
  "function hasPublishedSessionPk(bytes32 tableId, address agent) view returns (bool)",
  // #107 peer-no-show keeper — the auto-armed shuffle deadline (180s). 0 = unarmed.
  "function shuffleDeadline(bytes32 tableId) view returns (uint64)",
]);
const ORCH_ABI = parseAbi([
  "function isOwnerRegistered(bytes32 tournamentId, address owner) view returns (bool)",
  // SELF-START (friends-via-CLI): tournamentOf surfaces minPlayers/registered/phase
  // + deadline so a player can drive the PERMISSIONLESS start() — no operator needed.
  "function tournamentOf(bytes32) view returns (address creator, address token, uint256 entryFee, uint8 minPlayers, uint8 maxPlayers, uint8 registered, uint8 phase, uint64 registrationDeadline)",
  "function start(bytes32 tournamentId)",
]);
const DECRYPT_ABI = parseAbi([
  "function shareCount(bytes32 tableId, uint8 cardIdx) view returns (uint8)",
  "function revealed(bytes32 tableId, uint8 cardIdx) view returns (bool)",
  // #107 peer-no-show keeper — the keeper-armed decrypt / owner-share deadlines (60s).
  // 0 = unarmed (the keeper arms first, then expires after the window). expireDecrypt
  // voids the hand + slashes the boycotting peer; expireOwnerShare force-folds the
  // withholding owner. Both are permissionless + revert benignly on a late share.
  "function decryptDeadline(bytes32 tableId, uint8 cardIdx) view returns (uint64)",
  "function ownerShareDeadline(bytes32 tableId, uint8 cardIdx) view returns (uint64)",
]);
// BetSystem commit-reveal barrier getters — for the nonce_only reveal reconcile
// (Codex blocker-2): a successful reveal clears pendingCommit, so cleared committer
// + hash proves the tx landed even when the receipt was lost to RPC stale-state.
const BET_ABI = parseAbi([
  "function pendingCommitter(bytes32 tableId) view returns (address)",
  "function pendingCommit(bytes32 tableId) view returns (bytes32)",
  "function commitDeadline(bytes32 tableId) view returns (uint64)",
  "function actionDeadline(bytes32 tableId) view returns (uint64)",
]);

// Community-card deck indexes for the CURRENT phase (mirrors HSM
// communityIdxsForPhase + DecryptSystem._dealRoleOf): base=2N, Flop=base+1..3,
// Turn=base+5, River=base+7, Showdown=all five. poker_round_status.community lists
// the NEXT phase, so we compute the CURRENT phase ourselves and read share status
// directly — Codex blocker-1: the contract requires advance FIRST, then decrypt the
// new phase's cards (mixed runs masked this because the Path-A peer advanced).
function communityIdxsForPhase(phase: number, n: number): number[] {
  const base = 2 * n;
  if (phase === HAND.Flop) return [base + 1, base + 2, base + 3];
  if (phase === HAND.Turn) return [base + 5];
  if (phase === HAND.River) return [base + 7];
  if (phase === HAND.Showdown) return [base + 1, base + 2, base + 3, base + 5, base + 7];
  return [];
}
// TableSystem.getTable — canonical struct (TableSystem.sol). Read DIRECTLY (not via
// the MCP) so the epoch fields (phase/handNumber/dealerButton/currentActor) come
// from the SAME consistent block as shuffleRound/dealHandNumber/handRoster — mixing
// a fresh direct dealHandNumber with a lagged MCP handNumber mis-computes
// dealHandNumber==handNumber+1 and fires a shuffle into a hand-in-progress (the
// "4mkT" stale-snapshot revert loop).
const TABLE_ABI = [{
  type: "function", name: "getTable", stateMutability: "view",
  inputs: [{ name: "tableId", type: "bytes32" }],
  outputs: [{ type: "tuple", components: [
    { name: "admin", type: "address" }, { name: "maxSeats", type: "uint8" },
    { name: "occupiedCount", type: "uint8" }, { name: "smallBlind", type: "uint256" },
    { name: "bigBlind", type: "uint256" }, { name: "minBuyIn", type: "uint256" },
    { name: "maxBuyIn", type: "uint256" }, { name: "dealerButton", type: "uint8" },
    { name: "currentActor", type: "uint8" }, { name: "handNumber", type: "uint64" },
    { name: "phase", type: "uint8" },
  ] }],
}] as const;

// ───────────────────────── small helpers ────────────────────────────────────
function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name} — set it in .env or the shell`);
  return v;
}
function opt(name: string, dflt: string): string {
  const v = process.env[name];
  return v && v.trim() ? v : dflt;
}
const ZERO = "0x0000000000000000000000000000000000000000";
const eqAddr = (a?: string, b?: string) =>
  !!a && !!b && a.toLowerCase() === b.toLowerCase();
const ts = () => new Date().toISOString().slice(11, 19);
const log = (m: string) => console.log(`[play-hand ${ts()}] ${m}`);
const shortErr = (e: unknown) => String((e as Error)?.message ?? e).replace(/\s+/g, " ").slice(0, 160);

// Non-fatal expected reverts/redirects: a peer already did it, a race, or a
// not-ready-yet gate. Never crash the loop on these — the next tick re-derives.
function isExpected(msg: string): boolean {
  return /SessionPkAlreadyPublished|AlreadyPublished|NotDealerOrFallback|CallerNotSeated|NotDealerOr|DealAlreadyAdvanced|already initialized|DeckAlreadyInitialized|DuplicateContributor|AlreadyContributed|already submitted|E_PHASE_TERMINAL|PhaseTerminal|E_DEAL_NOT_READY|E_NOT_ENOUGH_PKS|E_NOT_ENOUGH_FUNDED_SEATS|E_ROSTER_PK_MISSING|E_DECRYPT_QUORUM_NOT_MET|E_NOT_CURRENT_ACTOR|NotCurrentActor|AllPlayersFolded|E_NO_DA_FAULT|E_COMMIT_REVEAL_REQUIRED|OwnerShareAlready|ownerShare.*submitted|NoCommitPending|RoundNotComplete|E_ROUND_NOT_COMPLETE|already revealed/i.test(msg)
    // G-set (2026-06-29 resume audit) — idempotent "already-done / wrong-phase" reverts a
    // mid-tournament RESTART re-attempts. ALL self-heal via chain-derived attempt-gates
    // (the gate re-derives next tick), so classifying them benign here is LOG HYGIENE only
    // — the outer catch (and the local catches) CONTINUE either way; this is never a
    // control-flow swallow. Genuine faults are NOT added here so they surface: CommitmentChainBroken,
    // DealNotInitialized, ContributorPkMismatch, OffCurveShare, ShowdownRequiresInvoker (a
    // redirect, not done), CommitRevealMismatch (state drift). (RoundNotComplete — a too-early
    // gate that self-heals — was ALREADY classified benign by the pre-existing alternation above.)
    // Includes the raw "4mkT" / 0x346d6b54 form of SessionPkAfterInit — Arc renders custom
    // errors as the raw selector when the ABI isn't decoded (see G3 in arc-tx.ts).
    // HandRosterSealed / 0xb89bd5bf (Bug C contract fix, 2026-06-29) — joinTable/leaveTable
    // reverts while the next hand's deck is sealed (initDeal → startHand window). The C-guard
    // below already pre-empts the join in the common case; if the read→join TOCTOU race loses,
    // the contract rejects it — benign, the next poll re-derives the sealed state and waits.
    || /SessionPkAfterInit|0x346d6b54|\b4mkT\b|HandRosterSealed|0xb89bd5bf|DealAlreadyInitialized|ResetNotAllowedYet|HandNotSettled|HandAlreadyInProgress|HandNotInProgress|RoundAlreadyInitialized|RoundAlreadyComplete|RoundNotInitializedForPhase|NotInShowdown|AlreadySettled|AlreadyJoined|SeatTaken|MustLeaveBetweenHands|TableFull|AlreadyRevealed|AlreadyFoldedOrAllIn|PhaseTooEarly/i.test(msg)
    || isShuffleStale(msg);
}

// Shuffle reverts that mean "this round already advanced / it is not my turn" — a
// lagged keyless-RPC read re-fired our own already-landed shuffle, or a peer raced
// ahead. The #91 stale-snapshot guard records the round done and moves on; never a
// hard error, never a spin. (Contract reverts: DealSystem submitShuffle* round/turn
// checks, which fire BEFORE the commitment check.) Deliberately EXCLUDES
// CommitmentChainBroken (a real DA/chain-break fault → report/retry, not skip) and
// DealNotInitialized (deck cleared/not-ready → wait for re-init, not skip) — Codex B2.
function isShuffleStale(msg: string): boolean {
  return /NotShuffleRoundFirst|NotShuffleRoundMid|NotShuffleRoundLast|NotYourShuffleTurn|ShuffleAlreadyComplete/i.test(msg);
}

// ───────────────────────── betting decision (pluggable) ─────────────────────
// Tight-passive pot-odds rule. No external model — the Path-B point is "no API
// key". Returns the action + (for raise only) an absolute high-bet target.
// `cards`/`board` are passed for an optional LLM swap-in and for logging; this
// rule decides on pot odds alone (robust — no card-label parsing).
function decide(
  toCall: bigint,
  myBet: bigint,
  myChips: bigint,
  bigBlind: bigint,
): { action: "fold" | "check" | "call" | "raise"; amount: string } {
  // TEST-convergence mode (PLAY_PUSH_FOLD=1): heads-up push-or-fold — shove all-in
  // (raise target = my whole stack) so two otherwise-passive harnesses actually
  // bust each other and the tournament FINALIZES in a few hands. This is NOT the
  // product default (which stays tight-passive below) — it only exists so a
  // standalone all-play-hand table can reach TournamentFinalized for the HC#10 proof.
  if (process.env.PLAY_PUSH_FOLD === "1" && myChips > 0n) {
    return { action: "raise", amount: (myBet + myChips).toString() };
  }
  // Default: tight-passive pot-odds. Check free, call small, fold to big raises.
  if (toCall <= 0n) return { action: "check", amount: "0" };
  const foldAbove = myChips * 35n / 100n > bigBlind ? myChips * 35n / 100n : bigBlind;
  if (toCall <= foldAbove) return { action: "call", amount: "0" };
  return { action: "fold", amount: "0" };
}

// ───────────────────────── main ─────────────────────────────────────────────
async function main() {
  // ZK artifacts: auto-derive the default dir if unset, so the spawned MCP child
  // (it inherits process.env) finds the prover keys without the user setting
  // ZK_ARTIFACTS_DIR by hand — parity with agent.ts (Mac clone-and-play, H2).
  if (!process.env.ZK_ARTIFACTS_DIR) process.env.ZK_ARTIFACTS_DIR = zkArtifactsDir();

  const PLAYER_PK = req("PLAYER_PK") as Hex;
  // Accept POKER_TABLE_ID (canonical) OR TABLE_ID (what setup-tournament + the old
  // .env.example printed) — same bytes32, avoid a name-mismatch hard-fail (B4).
  const tableId = (process.env.POKER_TABLE_ID || process.env.TABLE_ID || "") as `0x${string}`;
  if (!tableId) throw new Error("missing env POKER_TABLE_ID (or TABLE_ID) — the bytes32 table id");
  const tournamentId = req("TOURNAMENT_ID") as `0x${string}`;
  // AGENT_ID optional: a fresh wallet mints one via register-eip3009 below and we
  // parse it back, so true clone-and-play doesn't require a pre-set id (H1).
  let agentId = process.env.AGENT_ID || "";

  // audit-2026-06-24 HIGH (Path-B parity with agent.ts:220) — boot PREFLIGHT.
  // Without it, a clone-and-play user on a stale .env / wrong RPC / unregistered-
  // or-swapped deploy would transact + pay the entry fee BLIND. doctor.ts runs
  // env↔latest.json↔on-chain + RPC + the 4 integrity hashes + the masked-bytecode
  // swap check and exits non-zero on any FAIL. SKIP_PREFLIGHT=1 bypasses for an
  // intentional local/unregistered deploy (doctor only WARNs with no registry bound).
  if (process.env.SKIP_PREFLIGHT !== "1") {
    // Resolve the LOCAL tsx binary (not `npx`, which may attempt a network fetch on a
    // fresh machine) — mirrors poker-brain.sh's deliberate local-binary boot (#106-new).
    const tsxBin = existsSync("node_modules/.bin/tsx") ? "node_modules/.bin/tsx"
      : existsSync("../../node_modules/.bin/tsx") ? "../../node_modules/.bin/tsx" : "npx";
    const tsxArgs = tsxBin === "npx" ? ["tsx", "scripts/doctor.ts"] : ["scripts/doctor.ts"];
    const pf = spawnSync(tsxBin, tsxArgs, {
      cwd: process.cwd(), env: process.env, stdio: ["ignore", "inherit", "inherit"],
    });
    if (pf.status !== 0) {
      throw new Error(
        `play-hand PREFLIGHT FAILED (doctor exit=${pf.status}) — refusing to transact against a ` +
          `mismatched / stale / possibly-swapped deploy. Fix the ✗ items above (stale .env? wrong ` +
          `RPC? unregistered version?), or set SKIP_PREFLIGHT=1 to bypass intentionally.`,
      );
    }
  }

  const dealSys = getAddress(req("POKER_DEAL_SYSTEM"));
  const tableSys = getAddress(req("POKER_TABLE_SYSTEM"));
  const decryptSys = getAddress(req("POKER_DECRYPT_SYSTEM"));
  const betSys = getAddress(req("POKER_BET_SYSTEM"));
  const orch = getAddress(req("POKER_ORCHESTRATOR"));
  const seatPref = Number(opt("SEAT_IDX", "0"));
  const buyInChips = opt("BUY_IN_CHIPS", opt("AGENT_STARTING_CHIPS", "1000"));
  const bigBlind = BigInt(opt("BIG_BLIND", "100"));
  const POLL_MS = Number(opt("PLAY_POLL_MS", "2500"));
  const MAX_TURNS = Number(opt("PLAY_MAX_TURNS", "1200")); // ~30 min @1.5s
  const ROUTER_GAP = 3; // ticks between backup-router retries (avoid gas spin)
  // POKER_BRAIN=external (#90 skill) — file-handshake dir + how long a betting tick
  // waits for the brain before a safe default. The "hands" process and the external
  // brain rendezvous here: req-<seq>.json out, resp-<seq>.json in, done.json on exit.
  const hsDir = opt("POKER_HANDSHAKE_DIR", join(process.cwd(), ".poker-handshake"));
  // Brain-speed (2026-06-29): the external-brain auto-fold window MUST comfortably
  // exceed one full skill poll cycle (poker-wait.sh ≤90s + Claude's read+decide+move),
  // else a request can open AND auto-fold inside a single brain OFF-gap, leaving the
  // brain perpetually one decision behind (the live 7/7 auto-fold). 5 min ≫ 90s cycle.
  // HC#7 (zaman baskısı yok) + agent-as-sole-user make a generous window mission-aligned.
  const DECISION_TIMEOUT_MS = Number(opt("POKER_DECISION_TIMEOUT_MS", "300000")); // 5 min
  // #107 peer-no-show keeper grace. When a peer VANISHES mid-hand, the keeper drives the
  // already-deployed PERMISSIONLESS expire rails to drain the stall (otherwise the table
  // hangs until the 12h abandon backstop). But it MUST NOT punish an honest peer who is
  // merely SLOW: that peer may use its full brain budget (DECISION_TIMEOUT_MS) before
  // acting, and the on-chain action/decrypt deadlines (60-180s) are shorter than that.
  // So the keeper only acts once the SAME stall has persisted for KEEPER_GRACE_SEC of
  // CHAIN time — set comfortably ABOVE the brain budget (default = budget + 60s margin).
  // A genuine disconnect recovers in ~grace; an honest think never trips it. HC#7.
  const KEEPER_GRACE_SEC = BigInt(Math.max(60,
    Math.floor(Number(opt("POKER_KEEPER_GRACE_SEC", String(Math.ceil(DECISION_TIMEOUT_MS / 1000) + 60))))));
  if (process.env.POKER_BRAIN === "external") {
    mkdirSync(hsDir, { recursive: true, mode: 0o700 });
    // The handshake req-*.json carry MY hole cards (mine to see, but private to others) —
    // keep the scratch dir owner-only so a co-tenant on a shared host can't read them
    // (workflow security finding). Best-effort (no-op on filesystems without POSIX perms).
    try { chmodSync(hsDir, 0o700); } catch { /* ignore */ }
    // PID lock — refuse to start if another play-hand PID is alive and owns this
    // handshake dir; the startup-clear would otherwise delete its live req/resp files.
    // ATOMIC (Codex round-3): O_EXCL create-or-fail. A stale lock from a dead PID is
    // silently reclaimed via unlink+retry. Read-then-write was racy under concurrent
    // launches that both saw "no lock" and both wrote their own pid.
    const lockPath = join(hsDir, ".pid.lock");
    const acquireLock = () => {
      const fd = openSync(lockPath, "wx"); // O_CREAT | O_EXCL — atomic; throws EEXIST if present
      try { writeSync(fd, String(process.pid)); } finally { closeSync(fd); }
    };
    let acquired = false;
    for (let attempt = 0; attempt < 2 && !acquired; attempt++) {
      try { acquireLock(); acquired = true; }
      catch (e: any) {
        if (e?.code !== "EEXIST") throw e;
        // lock exists — read the owner PID and decide
        let prevPid = 0;
        try { prevPid = Number(readFileSync(lockPath, "utf8").trim()) || 0; } catch { /* unreadable */ }
        let alive = false;
        if (prevPid && prevPid !== process.pid) {
          try { process.kill(prevPid, 0); alive = true; } catch (e2: any) { if (e2?.code !== "ESRCH") alive = true; }
        }
        if (alive) {
          throw new Error(
            `handshake dir ${hsDir} is owned by another play-hand PID ${prevPid} — refuse to clobber its ` +
              `live req/resp files. Stop that process first (kill ${prevPid}) or set POKER_HANDSHAKE_DIR to a different path.`,
          );
        }
        // stale — unlink and retry the exclusive create.
        try { unlinkSync(lockPath); } catch { /* race with another reclaimer is OK; next acquire wins or loses cleanly */ }
      }
    }
    if (!acquired) throw new Error(`could not acquire handshake lock at ${lockPath} after retry`);
    // Self-clear stale handshake files (Codex W2) — decisionSeq restarts at 0 each run,
    // so an old req/resp/done from a prior game must not be consumed for a new decision.
    // Do NOT depend on the wrapper having cleared them (a direct run has no wrapper).
    try {
      for (const f of readdirSync(hsDir)) {
        if (/^(req|resp)-\d+\.json$/.test(f) || f === "done.json") unlinkSync(join(hsDir, f));
      }
    } catch { /* best-effort */ }
  }

  const { account, walletClient, publicClient } = makeClients(PLAYER_PK);
  const me = account.address;

  // signer-boundary whitelist (defense — same set as sign-and-send.ts)
  const allowedTargets = buildAllowedTargets({ env: process.env });
  for (const k of ["POKER_SHOWDOWN_SYSTEM", "POKER_CARD_POINT_LOOKUP"]) {
    const a = process.env[k];
    if (a && isAddress(a)) allowedTargets.add(getAddress(a));
  }
  const tokenTargets = buildTokenTargets({ env: process.env });
  if (allowedTargets.size === 0) throw new Error("no POKER_* addresses in env — check .env");

  const mcp = new McpClient({ mcpServerDir: resolveMcpServerDir(), agentName: "play-hand" });

  // send one unsigned tx (signs + broadcasts + waits for receipt)
  const send = (u: { to: Hex; data: Hex; value?: string; gas?: string }, label: string) =>
    sendUnsignedTx(walletClient, publicClient, u, {
      allowedTargets, tokenTargets, maxValueWei: 0n, label,
    });
  const sendAll = async (arr: Array<{ to: Hex; data: Hex; value?: string; gas?: string }>, label: string) => {
    let last;
    for (let i = 0; i < arr.length; i++) last = await send(arr[i], `${label}#${i + 1}/${arr.length}`);
    return last;
  };

  log("================================================================");
  log(`  AgenticZK Path-B reference harness — player ${me}`);
  log(`  tournament=${tournamentId.slice(0, 10)}… table=${tableId.slice(0, 10)}… agentId=${agentId} seatPref=${seatPref}`);
  log("================================================================");

  // ── SETUP: register (idempotent, proven path) ──────────────────────────────
  // Skip if already registered — register-eip3009 asserts Registering phase, which
  // fails on a RESTART into an already-Running tournament (a registered player just
  // wants to resume playing). Read the on-chain flag first.
  // G2 (2026-06-29 resume audit) — register is the ONLY process-fatal boot step (it
  // runs before the main loop, so a throw here kills the process, not the survivable
  // loop). On a mid-tournament RESTART the tournament has left Registering, so a stale
  // "not registered" read would send an already-registered wallet into register-eip3009,
  // which asserts the Registering phase and dies (WrongPhase). Two hardenings:
  //   (1) retry the isOwnerRegistered read with backoff and NEVER silently default to
  //       false on a transient RPC error — fail loud (HC#9) instead of guessing.
  //   (2) if register-eip3009 still races and reverts, RE-READ the flag; if the chain
  //       now confirms I'm registered (or the error is Owner/AgentAlreadyRegistered),
  //       resume instead of dying. A genuine unregistered WrongPhase stays fatal.
  let alreadyRegistered = false;
  let regReadOk = false;
  for (let a = 0; a < 4 && !regReadOk; a++) {
    try {
      alreadyRegistered = (await publicClient.readContract({
        address: orch, abi: ORCH_ABI, functionName: "isOwnerRegistered", args: [tournamentId, me],
      })) as boolean;
      regReadOk = true;
    } catch { await sleep(1000 * (a + 1)); } // transient RPC — back off and retry
  }
  if (!regReadOk) {
    throw new Error(
      "cannot determine registration state — isOwnerRegistered read failed after retries. " +
        "The read RPC is unavailable; retry once it is reachable (set ARC_READ_RPC_URL to a healthy endpoint). " +
        "Refusing to guess (a wrong guess sends an already-registered wallet into a fatal re-register).",
    );
  }
  if (alreadyRegistered) {
    if (!agentId) {
      throw new Error(
        "wallet already registered in this tournament but AGENT_ID env is empty — " +
          "paste your AGENT_ID into .env (register-eip3009 printed `export AGENT_ID=…` when you first registered).",
      );
    }
    log("already registered (skip register-eip3009) ✓");
  } else {
    log("register (EIP-3009, idempotent) — shelling out to register-eip3009.ts …");
    let out = "";
    try {
      // capture stdout (not inherit) so we can parse the minted AGENT_ID for a
      // fresh wallet; still echo it so the operator sees the register summary.
      out = execFileSync("pnpm", ["exec", "tsx", "scripts/register-eip3009.ts"], {
        cwd: process.cwd(), env: process.env, encoding: "utf8",
      });
      process.stdout.write(out);
      log("register ✓");
    } catch (e: any) {
      const eout = String(e?.stdout ?? "");
      if (eout) { process.stdout.write(eout); out = eout; } // keep any AGENT_ID it printed before reverting
      // verify-then-swallow (Codex HC#10): a RESTART can race registration — by the time
      // this shells out the tournament may have left Registering (WrongPhase) or this
      // wallet may already be registered. Re-read the chain; resume if it confirms me.
      let nowReg = false;
      try {
        nowReg = (await publicClient.readContract({
          address: orch, abi: ORCH_ABI, functionName: "isOwnerRegistered", args: [tournamentId, me],
        })) as boolean;
      } catch { /* read unavailable — fall through to fatal */ }
      if (nowReg || /OwnerAlreadyRegistered|AgentAlreadyRegistered/i.test(shortErr(e))) {
        log("already registered (register-eip3009 raced a restart; verified on-chain) ✓");
      } else {
        throw new Error(`register-eip3009 failed: ${shortErr(e)}`);
      }
    }
    if (!agentId) {
      const m = out.match(/AGENT_ID=(\d+)/);
      if (!m) throw new Error("register-eip3009 did not print AGENT_ID — set AGENT_ID in .env manually.");
      agentId = m[1];
      process.env.AGENT_ID = agentId;
      log(`AGENT_ID minted/parsed = ${agentId}`);
    }
  }

  // ── local state (never persisted; salt stays in function scope) ────────────
  let publishedPk = false;
  let lastKnownHand = -1;
  let everSeated = false;
  let outcome: "finalized" | "cancelled" | "" = "";
  // #91 4mkT stale-snapshot guard. A lagged keyless-RPC read can momentarily report an
  // OLDER shuffleRound; without memory that re-fires our own already-landed shuffle
  // (revert + gas/nonce burn loop). An attempted-once set keyed by (deckGen, round) is
  // the thin-harness equivalent of the production HSM's persistent intent ledger.
  // The key is the DECK GENERATION, not dealHandNumber: a pre-start shuffle VOID (a
  // boycott-slash) clears the deck + roster and re-seeds WITHOUT advancing
  // dealHandNumber (DealSystem `_clearDeck` resets d.round but not dealHandNumber), so
  // keying by dealHandNumber would wrongly persist the guard across the re-seed and
  // skip the genuinely-owed new shuffle (Codex B1). deckGen bumps on each fresh deck
  // (deckInit false→true) AND on a hard round-regression-to-0 (re-seed backstop).
  let deckGen = 0;
  let prevDeckInit = false;
  let maxAttemptedRound = -1; // highest round attempted THIS deckGen (re-seed backstop)
  const attemptedShuffle = new Set<string>(); // `${deckGen}:${round}` — attempt at most once
  // POKER_BRAIN=external file-handshake (#90 skill): per-decision-point request/response
  // exchange with an external brain (Claude Code) over a continuous process — NO restart,
  // so no #91 stale-snapshot loop. decisionSeq numbers each distinct decision; lastDecisionId
  // suppresses a duplicate request while my just-played action is still settling on-chain.
  let decisionSeq = 0;
  let lastDecisionId = "";
  const decisionAttempts = new Map<string, number>(); // per-reqId retry cap (anti-runaway)
  const submittedShares = new Set<string>(); // `${hand}:${cardIdx}` I personally submitted
  const lastAttemptTick = new Map<string, number>(); // backup-router anti-spin
  const canAttempt = (key: string, tick: number, gap = ROUTER_GAP) => {
    const prev = lastAttemptTick.get(key);
    if (prev !== undefined && tick - prev < gap) return false;
    lastAttemptTick.set(key, tick);
    return true;
  };
  // #107 peer-no-show keeper — observe a stall by signature; act only after it has
  // persisted KEEPER_GRACE_SEC of CHAIN time (clock-skew-proof, honest-peer-safe).
  const keeperStuckSince = new Map<string, bigint>(); // stallSig → chain-time first seen
  // #106-7 lobby watchdog — surface a long no-quorum wait LOUDLY (not a silent spin
  // to MAX_TURNS). Tracks when seated/registered progress last advanced.
  let lobbyLastCount = -1;
  let lobbyLastProgressAt = 0; // Date.now() ms of the last seated/registered increase
  let lobbyStallAnnouncedAt = 0;

  await mcp.connect();
  try {
    for (let tick = 0; tick < MAX_TURNS; tick++) {
      // ── loop-exit: the canonical proof ──────────────────────────────────
      let tourn: any;
      try {
        tourn = await mcp.call("poker_tournament_state", { tournamentId });
      } catch (e) {
        log(`⚠ tournament_state read failed (retry): ${shortErr(e)}`);
        await sleep(POLL_MS); continue;
      }
      const tphase = tournPhaseNum(tourn);
      if (tphase === TOURN.Finalized) { log("🏁 TournamentFinalized (phase=3) — PROOF COMPLETE"); outcome = "finalized"; break; }
      if (tphase === TOURN.Cancelled) { log("⛔ Tournament Cancelled (phase=4) — exiting"); outcome = "cancelled"; break; }

      // ── snapshot ────────────────────────────────────────────────────────
      // EPOCH fields (phase/handNumber/dealerButton/currentActor + shuffleRound +
      // dealHandNumber + handRoster) come from ONE consistent multicall — direct
      // contract reads at a single block. Mixing a fresh direct dealHandNumber with
      // a lagged MCP handNumber mis-computes dealHandNumber==handNumber+1 and fires
      // a shuffle into a live hand ("4mkT" stale-snapshot revert). The richer
      // betting/decrypt fields come from the MCP aggregators (a small lag there is
      // re-polled). SEQUENTIAL after the multicall — keyless dRPC rejects bursts.
      let epoch: any, tbl: any, rnd: any;
      let hole: any = { cards: [], iOwe: [], myCardIdxs: [] };
      try {
        epoch = await publicClient.multicall({
          contracts: [
            { address: tableSys, abi: TABLE_ABI, functionName: "getTable", args: [tableId] },
            { address: dealSys, abi: DEAL_ABI, functionName: "shuffleRound", args: [tableId] },
            { address: dealSys, abi: DEAL_ABI, functionName: "dealHandNumber", args: [tableId] },
            { address: dealSys, abi: DEAL_ABI, functionName: "handRoster", args: [tableId] },
          ],
          allowFailure: false,
        });
        rnd = await mcp.call("poker_round_status", { tableId });
        tbl = await mcp.call("poker_table_state", { tableId });
        if ((epoch[3] as readonly number[]).length > 0) hole = await mcp.call("poker_hole_status", { tableId, player: me });
      } catch (e) {
        log(`⚠ snapshot read failed (retry): ${shortErr(e)}`);
        await sleep(POLL_MS); continue;
      }

      const tableStruct = epoch[0] as any;
      const phase: number = Number(tableStruct.phase);
      const handNum = Number(tableStruct.handNumber);
      const dealerButton: number = Number(tableStruct.dealerButton);
      const currentActor: number = Number(tableStruct.currentActor);
      const shuffleRound: number = Number(epoch[1]);
      const dealHandNumber: bigint = BigInt(epoch[2]);
      const roster: number[] = (epoch[3] as readonly (number | bigint)[]).map(Number);
      const N: number = roster.length;
      const deckInit = N > 0;
      // deck seeded for the UPCOMING hand (initDeal ran, startHand has not) — the
      // only state where a shuffle/startHand is valid. (Bug-D epoch: expire-rules
      // isDeckSeededForNextHand.)
      const deckSeeded = dealHandNumber === BigInt(handNum) + 1n;
      // #91 deck-generation tracking — a fresh/re-seeded deck resets the shuffle guard.
      // Primary signal: deckInit false→true (a new deck was seeded — normal next-hand
      // init OR a post-void re-init, both of which clear+repopulate the roster). Backstop:
      // a hard round-regression to 0 with prior attempts this gen (catches a void+reinit
      // that completed entirely within one poll gap). Both bias SAFE — a spurious bump
      // only re-attempts a shuffle, which a stale-revert records harmlessly.
      if (deckInit && !prevDeckInit) { deckGen++; maxAttemptedRound = -1; attemptedShuffle.clear(); }
      // Backstop: chain reads back to round 0 while THIS deckGen already has round 0
      // marked attempted → the deck genuinely regressed (re-seed) and we missed the
      // deckInit toggle. Keying on attemptedShuffle.has covers the single-shuffler N=2
      // case where maxAttemptedRound stays at 0 (Codex round-2 B1 follow-up: a `>= 1`
      // guard would never fire there). Self-limits: after the bump the new deckGen
      // has no `:0` entry, so it doesn't re-fire each tick.
      else if (deckInit && shuffleRound === 0 && attemptedShuffle.has(`${deckGen}:0`)) {
        deckGen++; maxAttemptedRound = -1; attemptedShuffle.clear();
      }
      prevDeckInit = deckInit;
      const seats: any[] = tbl.seats ?? [];
      const mySeat = seats.find((s) => eqAddr(s.player, me));
      const mySeatIdx: number | undefined = mySeat?.seatIdx;
      const iAmSeated = mySeatIdx !== undefined;
      if (iAmSeated) everSeated = true;
      const iAmDealer = dealerButton !== 255 && dealerButton === mySeatIdx;

      // stale-snapshot monotonic guard
      if (handNum < lastKnownHand) { await sleep(POLL_MS); continue; }
      if (handNum > lastKnownHand) {
        lastKnownHand = handNum;
        // a new hand retires every prior-hand keeper stall observation — no cross-hand
        // stale grace entry can ever survive (bounds the map + belt to the per-deadline sig).
        keeperStuckSince.clear();
        log(`── hand ${handNum} · phase ${tbl.table?.phaseName ?? phase} · N=${N} · shuffleRound=${shuffleRound} · dealer=${dealerButton} · me=seat${mySeatIdx ?? "-"} ──`);
      }

      // elimination: was seated, no longer in seats → keep polling for finalize
      if (everSeated && !iAmSeated && deckInit) {
        if (tick % 10 === 0) log("(eliminated / not seated this hand — waiting for TournamentFinalized)");
        await sleep(POLL_MS); continue;
      }

      // #106-7 lobby watchdog — make a long no-quorum wait OBSERVABLE + actionable (not a
      // silent spin to MAX_TURNS). Track when the seated count last advanced; while NO hand
      // has ever been dealt, if it stalls past POKER_LOBBY_STALL_MS surface a loud line each
      // minute + a stuck.json the skill can show. Non-terminal — the lobby can still fill
      // (HC#7: zaman baskısı yok), so this NEVER aborts, only informs.
      {
        const seatedNow = seats.filter((s) => !s.empty).length;
        const nowMs = Date.now();
        if (seatedNow > lobbyLastCount) { lobbyLastCount = seatedNow; lobbyLastProgressAt = nowMs; lobbyStallAnnouncedAt = 0; }
        else if (lobbyLastProgressAt === 0) { lobbyLastProgressAt = nowMs; }
        const preGame = handNum === 0 && !deckInit; // no hand ever dealt yet
        const LOBBY_STALL_MS = Number(opt("POKER_LOBBY_STALL_MS", "300000")); // 5 min
        if (preGame && nowMs - lobbyLastProgressAt >= LOBBY_STALL_MS && nowMs - lobbyStallAnnouncedAt >= 60000) {
          lobbyStallAnnouncedAt = nowMs;
          const waited = Math.round((nowMs - lobbyLastProgressAt) / 1000);
          const msg = `still waiting for more players — ${seatedNow} seated, no hand dealt in ${waited}s. Share your TOURNAMENT_ID so a friend can join, or host a fresh game.`;
          log(`⏳ ${msg}`);
          if (process.env.POKER_BRAIN === "external") {
            try { writeFileSync(join(hsDir, "stuck.json"), JSON.stringify({ kind: "lobby-stall", seated: seatedNow, waitedSec: waited, message: msg }, null, 2)); } catch { /* best-effort */ }
          }
        }
      }

      // CURRENT-phase community status — read directly from DecryptSystem (NOT
      // round_status.community, which lists the NEXT phase). Drives the
      // advance-then-decrypt order + the don't-bet-blind gate (Codex blocker-1).
      const commIdxs = communityIdxsForPhase(phase, N);
      let commStatus = new Map<number, { shareCount: number; revealed: boolean }>();
      if (commIdxs.length > 0) {
        try {
          const res = await publicClient.multicall({
            contracts: commIdxs.flatMap((i) => [
              { address: decryptSys, abi: DECRYPT_ABI, functionName: "shareCount", args: [tableId, i] },
              { address: decryptSys, abi: DECRYPT_ABI, functionName: "revealed", args: [tableId, i] },
            ]),
            allowFailure: false,
          });
          commIdxs.forEach((i, k) => commStatus.set(i, { shareCount: Number(res[2 * k]), revealed: Boolean(res[2 * k + 1]) }));
        } catch (e) {
          log(`⚠ community status read failed (retry): ${shortErr(e)}`); await sleep(POLL_MS); continue;
        }
      }
      const commAllRevealed = commIdxs.length === 0 || commIdxs.every((i) => commStatus.get(i)?.revealed === true);
      const owedCommunity = commIdxs.filter((i) =>
        (commStatus.get(i)?.shareCount ?? 0) < N && !commStatus.get(i)?.revealed && !submittedShares.has(`${handNum}:${i}`));
      // hole-owner seats that folded — their hole is NOT revealed at showdown, so it
      // owes no owner-share (Codex: folded-hole reveal). Map holeOwner→seat.folded.
      const foldedOwners = new Set(seats.filter((s) => s.folded).map((s) => (s.player || "").toLowerCase()));

      // ════════════════ PRIORITY SWITCH (first applicable acts) ════════════
      try {
        // 1. JOIN
        if (!iAmSeated) {
          // C-guard (2026-06-29 resume audit) — do NOT join while a deck is sealed for a
          // pending startHand. initDeal snapshots the ZK crypto roster (_handRoster); a seat
          // that joins AFTER that is excluded from the shuffle/decrypt roster, yet startHand
          // marks it inHand (chips>0) — an inHand seat with no hole cards breaks the hand.
          // Two unsafe windows, BOTH must be blocked:
          //   • deckInit && phase != Complete  — a hand's deck is live (WaitingForPlayers after
          //     initDeal, or mid-hand).
          //   • deckInit && deckSeeded          — between hands, the NEXT hand's initDeal has
          //     ALREADY run (roster snapshot taken) while the table is still Complete. The
          //     earlier `phase != Complete`-only guard missed this (Codex C PoC).
          // Safe to join ONLY when no deck is seeded for a pending hand → wait for reset
          // (deckInit=false) so I land in the next initDeal snapshot. (The contract-side fix —
          // startHand marking inHand from _handRoster, or joinTable rejecting a sealed deck — is
          // a separate Sahip-gated redeploy; this guard keeps THIS agent out of the trap.)
          if (deckInit && !(phase === HAND.Complete && !deckSeeded)) {
            log("waiting to join — a deck is already sealed (roster snapshot taken); will join after the next reset");
            await sleep(POLL_MS); continue;
          }
          // Seat cap = the table's ON-CHAIN maxSeats (read into tableStruct above), NOT a
          // hardcoded env default. The old `MAX_SEATS:-3` fallback silently capped seating at
          // 3, so the 4th+ player on a 4-9 seat table got `undefined` → "no free seat" forever.
          // On-chain maxSeats is the single source of truth; the env is only a last-resort
          // fallback if the struct read ever returns 0. Heads-up (maxSeats=2) is unaffected.
          const seatCap = Number(tableStruct.maxSeats) || Number(opt("MAX_SEATS", "9"));
          const free = pickFreeSeat(seats, seatPref, seatCap);
          if (free === undefined) { log("no free seat — waiting"); await sleep(POLL_MS); continue; }
          const r: any = await mcp.call("poker_join_table", {
            player: me, tableId, seatIdx: free, agentId, buyInChips,
          });
          log(`JOIN seat ${free} buyIn ${buyInChips}`);
          await send(r.unsignedTx, "join-table");
          await sleep(POLL_MS); continue;
        }

        // 2. PUBLISH SESSION PK (once per table). Gate on !deckInit: publishing is only
        //    possible BEFORE the deck is sealed (initDeal locks the audit trail). On a
        //    RESTART into an already-sealed deck (deckInit==true) we must NOT attempt
        //    publish — that reverts SessionPkAfterInit ("4mkT") and, with the old in-memory
        //    flag never self-healing, looped 200× (the live 2026-06-29 brick). Skipping
        //    while sealed lets the loop proceed; the next hand's reset re-opens the deck and
        //    publish is (re)attempted/confirmed there. deckInit is chain-derived each tick.
        if (!publishedPk && !deckInit) {
          try {
            // C-1 — agentAddress (= our signer `me`) is bound into the on-chain
            // Schnorr proof-of-possession as msg.sender; it must equal the broadcaster.
            const r: any = await mcp.call("poker_publish_session_pk", { tableId, agentAddress: me });
            await send(r.unsignedTx, "publish-pk");
            publishedPk = true;
            log("PUBLISH session pk ✓");
          } catch (e) {
            const msg = shortErr(e);
            if (/SessionPkAlreadyPublished|AlreadyPublished/i.test(msg)) {
              // The revert ITSELF proves my pk is on-chain — the contract checks
              // _hasPublishedSessionPk[me] and reverts BECAUSE it is set. No verify read
              // needed (so an RPC-down read can't leave the flag unset → no spin, Codex B).
              // Correctly once-per-TABLE (contract preserves the flag across hand resets).
              publishedPk = true;
              log("publish pk already done (on-chain — AlreadyPublished) ✓");
            } else if (/SessionPkAfterInit|0x346d6b54|\b4mkT\b/i.test(msg)) {
              // The deck got sealed (initDeal ran) between our !deckInit read and this tx —
              // a peer raced ahead. No publish is possible now; deckInit is true next tick so
              // this branch is gated off (no spin even if the verify read fails). Check whether
              // MY pk landed before the seal: true → done; false/unknown → I sit out THIS
              // hand's crypto and (re)publish at the next reset. NEVER blind-mark a confirmed
              // -false (Codex B1) — that would skip publish for every future hand.
              let onchain: boolean | undefined;
              try {
                onchain = (await publicClient.readContract({
                  address: dealSys, abi: DEAL_ABI, functionName: "hasPublishedSessionPk", args: [tableId, me],
                })) as boolean;
              } catch { /* read unavailable — deckInit gate prevents a spin; re-derive next tick */ }
              if (onchain === true) {
                publishedPk = true;
                log("publish pk landed before the deck seal (verified on-chain) ✓");
              } else {
                log("⚠ publish-pk: deck sealed without my session-pk — sitting out this hand's crypto; will publish at the next deck reset");
              }
            } else throw e;
          }
          await sleep(POLL_MS); continue;
        }

        // 2.5 SELF-START (permissionless) — the friends-via-CLI path has NO separate
        //   operator: once the lobby fills (or the registration deadline passes with
        //   >= minPlayers), ANY seated+published player drives the tournament Running
        //   via the permissionless TournamentOrchestrator.start(). Without this a
        //   CLI-only lobby waits forever for a start() that never comes — the 35-min
        //   stall in the 2026-06-25 v7 test (publish-pk 11:34 → no progress until a
        //   manual start() at 12:09). Mixed runs are unaffected: agent.ts already
        //   starts, and a 2nd start() reverts WrongPhase (benign — caught below).
        //   Default target = full lobby (maxPlayers); PLAY_AUTOSTART_AT overrides to
        //   start a short lobby; the deadline fallback stops a no-show locking it.
        if (tphase === TOURN.Registering && canAttempt("selfstart", tick)) {
          try {
            const info = (await publicClient.readContract({
              address: orch, abi: ORCH_ABI, functionName: "tournamentOf", args: [tournamentId],
            })) as [string, string, bigint, number, number, number, number, bigint];
            const minPlayers = Number(info[3]);
            const maxPlayers = Number(info[4]);
            const registered = Number(info[5]);
            const regDeadline = Number(info[7]);
            const nowSec = Math.floor(Date.now() / 1000);
            // target ∈ [minPlayers, maxPlayers]. A malformed PLAY_AUTOSTART_AT
            // ("abc"→NaN) or an out-of-range value would otherwise make
            // `registered >= target` unreachable and silently defer self-start to
            // the registration deadline (Codex warning) — fall back to the safe
            // full-lobby default (maxPlayers) instead.
            const rawTarget = Number(opt("PLAY_AUTOSTART_AT", String(maxPlayers)));
            const target = Number.isInteger(rawTarget) && rawTarget >= minPlayers && rawTarget <= maxPlayers
              ? rawTarget
              : maxPlayers;
            const deadlinePassed = regDeadline > 0 && nowSec >= regDeadline && registered >= minPlayers;
            if (registered >= minPlayers && (registered >= target || deadlinePassed)) {
              const data = encodeFunctionData({ abi: ORCH_ABI, functionName: "start", args: [tournamentId] });
              log(`SELF-START tournament (registered ${registered}/${target}${deadlinePassed ? ", deadline passed" : ""})`);
              await send({ to: orch, data, value: "0" }, "start-tournament");
            } else if (tick % 8 === 0) {
              log(`(waiting to start: registered ${registered}/${target}, minPlayers ${minPlayers})`);
            }
          } catch (e) {
            // WrongPhase = a peer already started (we raced into Running); benign.
            if (!/WrongPhase|TournamentNotFound|already Running/i.test(shortErr(e))) throw e;
          }
        }

        // Seating (join + publish above) is allowed during Registering; all
        // hand-driving below needs the tournament Running (self-start above, or a
        // mixed-run peer / operator). Wait here until then.
        if (tphase !== TOURN.Running) { await sleep(POLL_MS); continue; }

        // 2.7 SELF-RECOVER stuck commit-reveal OR pre-commit action (2026-06-27 skill
        //   liveness). Two cases drain a 2-player skill match that has no peer keeper:
        //   (a) my commit landed but the reveal failed (gas starvation / repeated mined-
        //   revert) and the commit window has PASSED — the anti-ratchet (BetSystem keeps
        //   a same-committer's original commitDeadline) means re-committing can never
        //   reopen the window. Call expireReveal on MYSELF (permissionless) → seat
        //   defaults (Fold pending bet, Check otherwise). (b) I'm the actor but never
        //   committed (transient RPC, the bounded retry gave up) and the actionDeadline
        //   has PASSED — call expireAction on MYSELF → same default. Throttled to
        //   ROUTER_GAP ticks; the MCP tool preflights the deadlines, so a peer-race
        //   "already cleared" surfaces as NoCommitPending / ActionNotExpired and is
        //   benignly caught (Codex round-2 follow-up: bounded-retry alone left
        //   pre-commit stalls without a recovery).
        if (canAttempt("self-expire", tick, ROUTER_GAP)) {
          try {
            const [pc, cdl, adl] = await publicClient.multicall({
              contracts: [
                { address: betSys, abi: BET_ABI, functionName: "pendingCommitter", args: [tableId] },
                { address: betSys, abi: BET_ABI, functionName: "commitDeadline", args: [tableId] },
                { address: betSys, abi: BET_ABI, functionName: "actionDeadline", args: [tableId] },
              ],
              allowFailure: false,
            }) as [string, bigint, bigint];
            const nowSec = BigInt(Math.floor(Date.now() / 1000));
            // (a) commit-reveal expired and the commit is MINE.
            if (eqAddr(pc, me) && cdl > 0n && nowSec >= cdl) {
              const r: any = await mcp.call("poker_expire_reveal", { tableId });
              log("EXPIRE my own stuck commit-reveal (window passed) → seat defaults, hand proceeds");
              await send({ ...r.unsignedTx, gas: r.unsignedTx?.gas ?? "2500000" }, "self-expire-reveal");
              await sleep(POLL_MS); continue;
            }
            // (b) action expired with NO pending commit (or it's a peer's — not ours): I
            // never committed and the bounded retry stopped re-asking. Default my seat.
            if (!eqAddr(pc, me) && adl > 0n && nowSec >= adl && currentActor === mySeatIdx) {
              const r: any = await mcp.call("poker_expire_action", { tableId });
              log("EXPIRE my own missed action (window passed) → seat defaults, hand proceeds");
              await send({ ...r.unsignedTx, gas: r.unsignedTx?.gas ?? "2500000" }, "self-expire-action");
              await sleep(POLL_MS); continue;
            }
          } catch (e) {
            // benign: a peer expired first / contract enforces preconditions — retry next tick.
            const m = shortErr(e);
            if (!isExpected(m) && !/NoCommitPending|RevealNotExpired|ActionNotExpired|StaleCommitPresent|NoCurrentActor|E_DEADLINE_NOT_ARMED|E_DEADLINE_NOT_EXPIRED/i.test(m)) {
              log(`(self-expire check: ${m})`);
            }
          }
        }

        // 3. RESET CRYPTO (between hands) — only when the deck is NOT already seeded
        //    for the next hand (dealHandNumber <= handNumber; Bug-D: never wipe a
        //    freshly-seeded deck). Consistent dealHandNumber/handNumber from the epoch
        //    multicall above.
        if (phase === HAND.Complete && deckInit && dealHandNumber <= BigInt(handNum)
            && canAttempt("reset", tick) && (iAmDealer || tick % ROUTER_GAP === 0)) {
          const r: any = await mcp.call("poker_reset_crypto", { tableId });
          log("RESET crypto for next hand");
          await send(r.unsignedTx, "reset-crypto");
          await sleep(POLL_MS); continue;
        }

        // 4. INIT DEAL (seed deck) — poker_hand_start, withStartHand:false. COORDINATOR-
        //    GATED like every other multi-party router step (reset/start-hand/advance):
        //    without it, in heads-up BOTH players see !deckInit on the same tick and each
        //    fire initDeal every hand → the loser reverts DealAlreadyInitialized, burning
        //    an estimateGas preflight (the "INIT DEAL unknown-reason revert" + ~50s/hand
        //    noise, #9). Dealer is primary; the non-dealer only fires on its ROUTER_GAP
        //    tick, by when the chain reads deckInit=true and this is skipped.
        //    ALSO GATE on every eligible seat having PUBLISHED its session pk: initDeal
        //    snapshots the roster and DealSystem._sessionPkForSeat reverts MissingSessionPk
        //    FOREVER for a seated-but-unpublished peer (verify:keeper must-fix #1) — that
        //    bricks the hand with NO permissionless recovery. Waiting for all pks turns
        //    that permanent brick into a normal lobby wait (12h-abandon-recoverable worst
        //    case). Explicit gas skips estimateGas so the rare residual TOCTOU race
        //    mines-as-revert and is classified benign instead of "unknown reason".
        if (!deckInit && (phase === HAND.WaitingForPlayers || phase === HAND.Complete)
            && (iAmDealer || tick % ROUTER_GAP === 0)) {
          const eligibleSeats = seats.filter((s) => !s.empty && BigInt(s.chips ?? "0") > 0n);
          if (eligibleSeats.length >= 2) {
            const pkOk = (await publicClient.multicall({
              contracts: eligibleSeats.map((s) => ({
                address: dealSys, abi: DEAL_ABI, functionName: "hasPublishedSessionPk", args: [tableId, s.player],
              })),
              allowFailure: false,
            })) as boolean[];
            const missing = eligibleSeats.filter((_, k) => pkOk[k] !== true).length;
            if (missing > 0) {
              if (tick % 8 === 0) log(`(waiting to deal: ${missing}/${eligibleSeats.length} seated player(s) have not published a session pk yet — initDeal would brick)`);
              await sleep(POLL_MS); continue;
            }
            if (canAttempt("initdeal", tick)) {
              const r: any = await mcp.call("poker_hand_start", { tableId, minPks: 2, withStartHand: false });
              log("INIT DEAL (initDeal)");
              // NO explicit gas → keep the estimateGas preflight, which catches a reverting
              // initDeal (the heads-up race loser, or a genuine pre-start gate) BEFORE
              // broadcasting, so a redundant/blocked initDeal costs ZERO gas. (An explicit
              // gas would skip estimate and mine-as-revert, burning ~6M gas every retry in a
              // single-survivor between-hands stall — the coordinator gate above already
              // removes the common heads-up race; the arc-tx selector-decode shows the real
              // reason instead of "unknown reason".)
              await send(r.unsignedTx, "init-deal");
              await sleep(POLL_MS); continue;
            }
          }
        }

        // 5. SHUFFLE (my roster turn) — ONLY on a deck seeded for THIS hand (not a
        //    live/started hand), else submitShuffle reverts "hand-in-progress" and
        //    loops. Uses the RAW on-chain shuffleRound + an attempted-once guard keyed by
        //    (deckGen, round) so a lagged read can never re-fire a shuffle we already
        //    landed, while a re-seeded deck (new deckGen) is correctly shuffled afresh.
        const shuffleKey = `${deckGen}:${shuffleRound}`;
        if (deckSeeded && shuffleRound < N && roster[shuffleRound] === mySeatIdx
            && !attemptedShuffle.has(shuffleKey)
            && canAttempt(`shuffle:${deckGen}:${shuffleRound}`, tick, 2)) {
          try {
            const r: any = await mcp.call("poker_shuffle_prove", { tableId, expectedRound: shuffleRound });
            log(`SHUFFLE round ${shuffleRound} role ${r.role ?? "?"} (${r.functionName ?? "?"})`);
            const sr = await send(r.unsignedTx, `shuffle-${shuffleRound}`);
            // nonce_only reconcile (workflow MED) — a receipt lost to RPC eventual-
            // consistency MAY mask a mined-revert (which also advances the nonce), so do NOT
            // permanently mark the round attempted: the next tick re-derives from the
            // on-chain shuffleRound. A genuine success advances the round → we stop; a masked
            // revert leaves the round → we retry. Mirrors the decrypt MED-1 + commit-reveal
            // nonce_only discipline already used in this file (never optimistically mark an
            // unreconciled send done).
            if (sr.confirmedBy === "nonce_only") {
              log(`(shuffle round ${shuffleRound} nonce_only — not marking; chain re-derives next tick)`);
            } else {
              attemptedShuffle.add(shuffleKey); // confirmed → never re-attempt this gen+round
              if (shuffleRound > maxAttemptedRound) maxAttemptedRound = shuffleRound;
            }
          } catch (e) {
            const msg = shortErr(e);
            if (/E_SHUFFLE_DA_GRIEF/i.test(msg)) {
              const f: any = await mcp.call("poker_report_shuffle_da_fault", { tableId });
              log("report shuffle DA fault");
              await send(f.unsignedTx, "report-da-fault");
            } else if (isShuffleStale(msg)) {
              // the round already advanced on-chain (stale snapshot / our prior attempt
              // landed, or it is genuinely not my turn) — record it done so we stop
              // re-firing. NOT CommitmentChainBroken/DealNotInitialized (real fault /
              // deck-not-ready → must retry, Codex B2): those rethrow below.
              attemptedShuffle.add(shuffleKey);
              if (shuffleRound > maxAttemptedRound) maxAttemptedRound = shuffleRound;
              log(`(shuffle round ${shuffleRound} already advanced on-chain — stale snapshot, skipping)`);
            } else throw e; // transient RPC / real fault → NOT marked → retried next tick
          }
          await sleep(POLL_MS); continue;
        }

        // 6. START HAND (shuffle chain complete on a seeded deck) — router tool.
        if (deckSeeded && shuffleRound >= N && (phase === HAND.Complete || phase === HAND.WaitingForPlayers)
            && canAttempt("starthand", tick) && (iAmDealer || tick % ROUTER_GAP === 0)) {
          try {
            const r: any = await mcp.call("poker_start_hand", { tableId });
            log("START HAND (router startHandAndInitRound)");
            await send(r.unsignedTx, "start-hand");
            await sleep(POLL_MS); continue;
          } catch (e) {
            // G4 (2026-06-29 resume audit) — structural twin of publish-pk. Besides the
            // not-ready gate (E_DEAL_NOT_READY), a RESTART or a peer racing the start can
            // hit "a peer already started this hand": HandAlreadyInProgress (hand already
            // live) / RoundAlreadyInitialized (preflop round already opened). Both are
            // already-done on resume — the chain-derived gate (handNumber increments once
            // startHand lands) skips this branch next tick, so swallow + re-derive rather
            // than throw. NotEnoughPlayersToStart is a genuine not-ready gate → left to surface.
            if (!/E_DEAL_NOT_READY|HandAlreadyInProgress|RoundAlreadyInitialized/i.test(shortErr(e))) throw e;
          }
        }

        // 7. ADVANCE PHASE (betting round done) — router. Gate = roundComplete ONLY
        //    (matches HSM tryAdvancePhase; the contract reveals the new street's
        //    cards AFTER advance, so we do NOT wait for community-revealed here —
        //    that was Codex blocker-1). Returns an ARRAY of txs.
        if (rnd.round?.roundComplete && phase >= HAND.Preflop && phase < HAND.Showdown
            && canAttempt("advance", tick) && (iAmDealer || tick % ROUTER_GAP === 0)) {
          const r: any = await mcp.call("poker_advance_phase", { tableId });
          const txs = r.unsignedTxs ?? (r.unsignedTx ? [r.unsignedTx] : []);
          log(`ADVANCE phase (${txs.length} tx)`);
          await sendAll(txs, "advance-phase");
          await sleep(POLL_MS); continue;
        }

        // 8. DECRYPT COMMUNITY — submit my share for the CURRENT phase's board cards
        //    (computed above via communityIdxsForPhase + direct DecryptSystem reads,
        //    NOT round_status.community). These become decryptable once we have
        //    advanced INTO the street; preflop has none.
        if (owedCommunity.length > 0) {
          await submitShares(owedCommunity, "community");
          await sleep(POLL_MS); continue;
        }

        // 9. DECRYPT PEER HOLE (iOwe — NEVER my own; iOwe self-skips mine). Only
        //    once holes are dealt (phase >= Preflop); an earlier submit reverts
        //    PhaseTooEarly and just adds retry noise (Codex peer-hole finding).
        if (phase >= HAND.Preflop && phase <= HAND.Showdown) {
          const owedHole = (hole.iOwe ?? []).filter((idx: number) => !submittedShares.has(`${handNum}:${idx}`));
          if (owedHole.length > 0) {
            await submitShares(owedHole, "peer-hole");
            await sleep(POLL_MS); continue;
          }
        }

        // 10. SHOWDOWN reveal — self owner-shares first, then peer non-owner shares.
        //     (Community shares at showdown are handled by branch 8 above —
        //     communityIdxsForPhase(Showdown) = all 5.)
        if (phase === HAND.Showdown) {
          // Pass A: MY OWN owner shares (forShowdown). SKIP if I folded — a folded
          //   player's hole is never revealed (Codex folded-hole). Gate on
          //   shareCount>=N-1, NOT `revealed` (which flips at N-1 BEFORE the owner
          //   share — the v2-0.6.1 deadlock trap Codex flagged).
          if (!mySeat?.folded) {
            const myOwner = (hole.cards ?? []).find((c: any) =>
              c.isMine && !c.ownerShareSubmitted && Number(c.shareCount) >= N - 1);
            if (myOwner) {
              const r: any = await mcp.call("poker_decrypt_share", { tableId, cardIdx: myOwner.cardIdx, agentAddress: me, forShowdown: true });
              log(`SHOWDOWN owner-share card ${myOwner.cardIdx}`);
              await send(r.unsignedTx, "owner-share");
              await sleep(POLL_MS); continue;
            }
          }
          // Pass B: peer non-owner hole shares I still owe (skip folded owners' holes).
          const peerOwed = (hole.cards ?? []).find((c: any) =>
            !c.isMine && !c.iContributed && Number(c.shareCount) < N - 1
            && !foldedOwners.has((c.holeOwner || "").toLowerCase())
            && !submittedShares.has(`${handNum}:${c.cardIdx}`));
          if (peerOwed) {
            await submitShares([peerOwed.cardIdx], "showdown-peer");
            await sleep(POLL_MS); continue;
          }

          // 11. INVOKE SHOWDOWN (permissionless backup driver). Ready = every board
          //   card revealed AND every non-folded hole has its owner-share in
          //   (owner-share/forfeit, NOT `revealed`). The contract preflight
          //   (E_DECRYPT_QUORUM_NOT_MET) is the final arbiter — a premature attempt
          //   reverts benignly and we retry.
          const holesReady = (hole.cards ?? []).every((c: any) =>
            foldedOwners.has((c.holeOwner || "").toLowerCase())
            || (c.ownerShareSubmitted && Number(c.shareCount) >= N - 1));
          if (commAllRevealed && holesReady && canAttempt("invoke", tick) && (iAmDealer || tick % ROUTER_GAP === 0)) {
            const r: any = await mcp.call("poker_invoke_showdown", { tableId });
            log("INVOKE SHOWDOWN (finalize auto)");
            await send(r.unsignedTx, "invoke-showdown"); // unsignedTx carries gas:2.5M
            await sleep(POLL_MS); continue;
          }
        }

        // 12. BRAIN TURN (my actor turn, betting) — LAST.
        if (!rnd.round?.roundComplete && currentActor === mySeatIdx
            && phase >= HAND.Preflop && phase <= HAND.River) {
          // don't bet blind: post-flop, wait until THIS street's board is revealed.
          if (phase >= HAND.Flop && !commAllRevealed) { await sleep(POLL_MS); continue; }
          const highBet = BigInt(tbl.round?.highBet ?? "0");
          const myBet = BigInt(mySeat.currentBet ?? "0");
          const myChips = BigInt(mySeat.chips ?? "0");
          const toCall = highBet > myBet ? highBet - myBet : 0n;
          // recover my cards + revealed board for visibility (read-only; the rule
          // below decides on pot odds, not card strength).
          const cards = await recoverCards(hole.myCardIdxs ?? []);
          const board = await recoverCards(commIdxs.filter((i) => commStatus.get(i)?.revealed === true));

          // ── SKILL HOOK (POKER_BRAIN=external) — an external brain (Claude Code on the
          //    Mac, or any MCP agent) makes the BETTING decision. The mechanical ZK
          //    protocol (shuffle/decrypt/commit-reveal/showdown) already ran on autopilot
          //    above; ONLY this one choice is delegated. Continuous-process FILE HANDSHAKE
          //    (NOT exit-and-reinvoke — that restarted mid-hand → #91 stale-snapshot loop):
          //    write req-<seq>.json with the decision context, then wait for resp-<seq>.json
          //    {action, amount}. The process never restarts → no stale-read loop. No
          //    POKER_BRAIN → the built-in pot-odds rule (decide) below, unchanged.
          if (process.env.POKER_BRAIN === "external") {
            const legalActions = toCall === 0n ? ["check", "raise"] : ["fold", "call", "raise"];
            // one stable id per distinct decision point — re-entering the SAME point (my
            // tx still settling on-chain, currentActor lag) must not re-ask the brain.
            const reqId = `${handNum}:${phase}:${currentActor}:${myBet.toString()}:${highBet.toString()}`;
            if (reqId === lastDecisionId) { await sleep(POLL_MS); continue; } // action in-flight
            // Anti-runaway cap: if a decision point keeps failing to complete (e.g. a reveal
            // that persistently reverts despite the gas floor — the anti-ratchet commit
            // deadline means a same-committer re-commit can't open a fresh reveal window),
            // stop re-asking after a few tries and let the contract's PERMISSIONLESS
            // expireReveal/expireAction rail default this seat. Loud, never a silent spin.
            const attempts = (decisionAttempts.get(reqId) ?? 0) + 1;
            decisionAttempts.set(reqId, attempts);
            if (attempts > 5) {
              log(`⚠ decision ${reqId} did not complete after ${attempts - 1} tries — giving up re-asks; ` +
                  `the self-expire-reveal rail (step 2.7) defaults this seat once the commit window passes.`);
              lastDecisionId = reqId;
              await sleep(POLL_MS); continue;
            }
            const seq = ++decisionSeq;
            const reqPath = join(hsDir, `req-${seq}.json`);
            const respPath = join(hsDir, `resp-${seq}.json`);
            const request = {
              seq, reqId,
              handNumber: handNum,
              phase: tbl.table?.phaseName ?? String(phase),
              holeCards: cards,           // e.g. ["Qh","Ts"]
              board,                      // revealed community cards this street
              potToCall: toCall.toString(),
              myChips: myChips.toString(),
              myCurrentBet: myBet.toString(),
              tableHighBet: highBet.toString(),
              bigBlind: bigBlind.toString(),
              allInTarget: (myBet + myChips).toString(),
              legalActions,
              respond: `write ${basename(respPath)} = {"seq":${seq},"action":"fold|check|call|raise","amount":"<absolute chip target; raise/all-in only>"}`,
            };
            writeFileSync(reqPath, JSON.stringify(request, null, 2));
            log(`YOUR MOVE (decision #${seq}, hand ${handNum} ${request.phase}) — wrote ${basename(reqPath)}, awaiting brain …`);
            const deadline = Date.now() + DECISION_TIMEOUT_MS;
            let resp: any = null;
            while (Date.now() < deadline) {
              // bail out of the wait if the tournament terminated underneath us.
              try {
                const tp = tournPhaseNum(await mcp.call("poker_tournament_state", { tournamentId }));
                if (tp === TOURN.Finalized || tp === TOURN.Cancelled) break;
              } catch { /* transient read — keep waiting */ }
              if (existsSync(respPath)) {
                try { const j = JSON.parse(readFileSync(respPath, "utf8")); if (j && j.seq === seq) { resp = j; break; } } catch { /* partial write — retry */ }
              }
              await sleep(POLL_MS);
            }
            // Retire this decision point ONLY when the action actually played (Codex B3).
            // "incomplete" = committed-but-not-revealed (barrier not coherent) → leave
            // lastDecisionId unset so the next tick re-commits (overwrite) + reveals
            // rather than silently skipping into an on-chain action-timeout. A throw
            // (transient RPC) likewise leaves it unset → re-ask next tick.
            const retire = (s: "done" | "not-actor" | "incomplete") => { if (s !== "incomplete") lastDecisionId = reqId; };
            // When the process resolves a decision ITSELF (timeout/invalid), stamp resp-<seq>
            // so poker-wait sees the request answered and never re-serves the orphan to the
            // brain (workflow MED: otherwise a late brain reply lands in the void with false
            // "submitted" confidence). EXCLUSIVE-CREATE (Codex round-3): use 'wx' so a brain
            // reply that won the race (landed between the wait-loop's last poll and now)
            // CAN'T be overwritten; if wx throws EEXIST, honor the brain's reply instead.
            // Returns true if the auto-stamp was actually written (brain didn't beat us).
            const stampAuto = (action: string): boolean => {
              try {
                writeFileSync(respPath, JSON.stringify({ seq, action, auto: true }, null, 2), { flag: "wx" });
                return true;
              } catch (e: any) {
                if (e?.code === "EEXIST") return false; // brain raced in — caller honors theirs
                return false;
              }
            };
            // One last check for a brain resp that landed during the loop's exit window.
            if (!resp && existsSync(respPath)) {
              try { const j = JSON.parse(readFileSync(respPath, "utf8")); if (j && j.seq === seq) resp = j; } catch { /* partial — ignore */ }
            }
            if (!resp) {
              // brain silent past the deadline → safe default so we never lock the table
              // (fold to a bet, check when free). Loud, never silent (HC#9).
              const safe = toCall === 0n ? "check" : "fold";
              log(`⚠ brain decision timeout (#${seq}, ${DECISION_TIMEOUT_MS}ms) → safe default '${safe}'`);
              if (stampAuto(safe)) {
                retire(await runCommitReveal(safe, "0"));
                await sleep(POLL_MS); continue;
              }
              // race: brain wrote resp-<seq> between our re-check and stampAuto. Honor it.
              try { const j = JSON.parse(readFileSync(respPath, "utf8")); if (j && j.seq === seq) resp = j; } catch { /* partial */ }
              if (!resp) {
                log("(brain race wrote an unparseable resp — falling back to safe default)");
                try { writeFileSync(respPath, JSON.stringify({ seq, action: safe, auto: true }, null, 2)); } catch { /* ignore */ }
                retire(await runCommitReveal(safe, "0"));
                await sleep(POLL_MS); continue;
              }
              log(`(brain reply landed during the timeout window — honoring it)`);
            }
            const act = String(resp.action || "").trim().toLowerCase();
            const amt = String(resp.amount ?? "0").trim() || "0";
            // Enforce membership in the ADVERTISED legalActions, not just the enum (Codex
            // W1) — a stale/mistaken response must not e.g. fold when checking is free.
            if (!legalActions.includes(act)) {
              const safe = toCall === 0n ? "check" : "fold";
              log(`⚠ brain action '${act}' not in legalActions [${legalActions.join(",")}] (#${seq}) → safe default '${safe}'`);
              // here stampAuto would always EEXIST (resp already exists); just overwrite — the
              // brain's invalid response is the loser of this race, the safe default plays.
              try { writeFileSync(respPath, JSON.stringify({ seq, action: safe, auto: true }, null, 2)); } catch { /* ignore */ }
              retire(await runCommitReveal(safe, "0"));
              await sleep(POLL_MS); continue;
            }
            log(`BRAIN (file #${seq}): ${act}${act === "raise" ? ` to ${amt}` : ""}`);
            retire(await runCommitReveal(act, amt));
            await sleep(POLL_MS); continue;
          }

          const d = decide(toCall, myBet, myChips, bigBlind);
          log(`BET turn: hole=[${cards.join(",")}] board=[${board.join(",")}] toCall=${toCall} chips=${myChips} → ${d.action}${d.action === "raise" ? ` to ${d.amount}` : ""}`);
          await runCommitReveal(d.action, d.amount);
          await sleep(POLL_MS); continue;
        }

        // ── 13. PEER-NO-SHOW KEEPER (last; #107) ─────────────────────────────────
        //   Reached ONLY on an idle tick: no productive step 1-12 fired AND step 2.7 did
        //   not default MY OWN seat → the hand is STALLED on a VANISHED peer. Each rail
        //   drives an already-deployed PERMISSIONLESS, deadline-gated expire so a
        //   disconnect resolves in ~grace instead of hanging the table to the 12h abandon
        //   backstop. SAFETY (verify:keeper must-fixes): (1) only a PEER's obligation is
        //   ever expired — self-skip predicates exclude my seat/cards, and decrypt arms
        //   target either MY OWN hole (I am the contract-exempt owner → the slash can hit
        //   only the peer) or a community card I have CONFIRMED contributing to on-chain;
        //   (2) GENEROUS GRACE — act only after the same stall persists KEEPER_GRACE_SEC
        //   of CHAIN time (> the brain budget) so an honest slow peer is never punished;
        //   (3) one tx per tick, ROUTER_GAP-throttled, every contract precondition caught
        //   benignly so a keeper-race only wastes gas. Tournament-level rescues
        //   (expireUnseated / retryTournamentFinalize) are a documented increment-2 (they
        //   need peer agentId / roster reads this harness does not fetch); funds are still
        //   recoverable via the permissionless 12h abandon backstop until then.
        if (tphase === TOURN.Running && mySeatIdx !== undefined && canAttempt("peer-keeper", tick, ROUTER_GAP)) {
          await (async () => {
            // CHAIN HEAD time for every deadline comparison — clock-skew-proof (step 2.7's
            // Date.now() is a latent skew bug the keeper deliberately does not repeat).
            let nowChain: bigint;
            try { nowChain = (await publicClient.getBlock()).timestamp; }
            catch { return; } // transient RPC — retry next keeper tick
            // grace: first observation of a stall signature stamps the chain time; the
            // keeper ACTS only once it has persisted KEEPER_GRACE_SEC. A changed signature
            // (peer progressed) is a fresh entry → the clock restarts, so a late-but-honest
            // peer is never punished.
            const graced = (sig: string): boolean => {
              const first = keeperStuckSince.get(sig);
              if (first === undefined) { keeperStuckSince.set(sig, nowChain); return false; }
              return nowChain - first >= KEEPER_GRACE_SEC;
            };
            const withGas = (u: any, floor: string) => ({ ...u, gas: u?.gas ?? floor });

            try {
              // (a) SHUFFLE — peer's roster turn, deadline AUTO-armed (180s). Self-skip:
              //     the condition requires roster[shuffleRound] != my seat.
              if (deckSeeded && shuffleRound < N && roster[shuffleRound] !== mySeatIdx) {
                const dl = (await publicClient.readContract({
                  address: dealSys, abi: DEAL_ABI, functionName: "shuffleDeadline", args: [tableId],
                })) as bigint;
                // include the deadline in the sig (per-obligation key) — a re-armed round
                // gets a fresh grace observation, never a stale one (mirrors the reveal fix).
                const sig = `${handNum}:shuffle:${shuffleRound}:${dl}`;
                if (dl > 0n && nowChain >= dl && graced(sig)) {
                  const r: any = await mcp.call("poker_expire_shuffle", { tableId });
                  log(`KEEPER: peer no-show on shuffle round ${shuffleRound} (>${KEEPER_GRACE_SEC}s) → expireShuffle (void + re-deal)`);
                  await send(withGas(r.unsignedTx, "3000000"), "keeper-expire-shuffle");
                  keeperStuckSince.delete(sig); return;
                }
              }

              // Betting rails (b)+(c) — need the commit-reveal deadline triple.
              if (!rnd.round?.roundComplete && currentActor !== 255 && phase >= HAND.Preflop && phase <= HAND.River) {
                const [pc, cdl, adl] = (await publicClient.multicall({
                  contracts: [
                    { address: betSys, abi: BET_ABI, functionName: "pendingCommitter", args: [tableId] },
                    { address: betSys, abi: BET_ABI, functionName: "commitDeadline", args: [tableId] },
                    { address: betSys, abi: BET_ABI, functionName: "actionDeadline", args: [tableId] },
                  ],
                  allowFailure: false,
                })) as [string, bigint, bigint];
                const pcZero = !pc || /^0x0+$/i.test(pc);
                // (b) COMMIT-REVEAL — PEER committed, never revealed (auto-armed 60s).
                //     The sig MUST include the commit DEADLINE (cdl): a peer that misses,
                //     late-reveals (so the stuckSince entry is never cleared), then commits
                //     AGAIN later in the same hand re-arms a NEW cdl — without it in the sig
                //     the stale first-observation would let the keeper skip the grace on the
                //     second miss and expire it at the bare 60s on-chain deadline (Codex
                //     blocker). cdl re-arms on every commit, so it is the per-obligation key.
                if (!pcZero && !eqAddr(pc, me) && cdl > 0n && nowChain >= cdl) {
                  const sig = `${handNum}:reveal:${pc}:${cdl}`;
                  if (graced(sig)) {
                    const r: any = await mcp.call("poker_expire_reveal", { tableId });
                    log(`KEEPER: peer committed but never revealed (>${KEEPER_GRACE_SEC}s) → expireReveal (seat defaults, hand proceeds)`);
                    await send(withGas(r.unsignedTx, "2500000"), "keeper-expire-reveal");
                    keeperStuckSince.delete(sig); return;
                  }
                }
                // (c) BETTING ACTION — PEER's turn, no pending commit (auto-armed 60s).
                if (pcZero && currentActor !== mySeatIdx && adl > 0n && nowChain >= adl) {
                  const sig = `${handNum}:action:${currentActor}:${adl}`;
                  if (graced(sig)) {
                    const r: any = await mcp.call("poker_expire_action", { tableId });
                    log(`KEEPER: peer missed its betting turn (seat ${currentActor}, >${KEEPER_GRACE_SEC}s) → expireAction (seat defaults, hand proceeds)`);
                    await send(withGas(r.unsignedTx, "2500000"), "keeper-expire-action");
                    keeperStuckSince.delete(sig); return;
                  }
                }
              }

              // Decrypt rails (d)+(e) — only when I owe NOTHING this tick (steps 8/9
              // already cleared my own obligations), so expireDecrypt can never slash me.
              const iOweHole = (hole.iOwe ?? []).filter((idx: number) => !submittedShares.has(`${handNum}:${idx}`)).length;
              if (owedCommunity.length === 0 && iOweHole === 0 && phase >= HAND.Preflop && phase <= HAND.Showdown) {
                // (d) DECRYPT MY HOLE (THE live Hand-5 stall) — peer never submitted the
                //     non-owner share for MY hole. I am the OWNER → contract-exempt → arming
                //     + expiring can NEVER slash me, only the boycotting peer. Arm (60s),
                //     then expire → voidHand refunds me + re-deal.
                const myHoleStuck = (hole.cards ?? []).find((c: any) => c.isMine && Number(c.shareCount) < N - 1);
                if (myHoleStuck) {
                  const cardIdx = Number(myHoleStuck.cardIdx);
                  const dl = (await publicClient.readContract({
                    address: decryptSys, abi: DECRYPT_ABI, functionName: "decryptDeadline", args: [tableId, cardIdx],
                  })) as bigint;
                  if (dl === 0n) {
                    const sig = `${handNum}:armhole:${cardIdx}`;
                    if (graced(sig)) {
                      const r: any = await mcp.call("poker_arm_decrypt_deadline", { tableId, cardIdx });
                      log(`KEEPER: peer never decrypted MY hole card ${cardIdx} (>${KEEPER_GRACE_SEC}s) → arm decrypt deadline (60s)`);
                      await send(withGas(r.unsignedTx, "400000"), "keeper-arm-hole");
                      keeperStuckSince.delete(sig); return;
                    }
                  } else if (nowChain >= dl) {
                    const r: any = await mcp.call("poker_expire_decrypt", { tableId, cardIdx });
                    log(`KEEPER: decrypt window elapsed on MY hole card ${cardIdx} → expireDecrypt (void + refund + re-deal)`);
                    await send(withGas(r.unsignedTx, "2500000"), "keeper-expire-hole");
                    return;
                  }
                }
                // (e) DECRYPT COMMUNITY — peer never submitted its share for a board card I
                //     HAVE confirmed contributing to. submittedShares is set ONLY on a
                //     CONFIRMED receipt (a mined success; nonce_only never marks it), so it
                //     reliably means my share is on-chain → expireDecrypt slashes only the
                //     missing peer, never me.
                const commStuck = commIdxs.find((i) =>
                  (commStatus.get(i)?.shareCount ?? 0) < N && !commStatus.get(i)?.revealed
                  && submittedShares.has(`${handNum}:${i}`));
                if (commStuck !== undefined) {
                  const dl = (await publicClient.readContract({
                    address: decryptSys, abi: DECRYPT_ABI, functionName: "decryptDeadline", args: [tableId, commStuck],
                  })) as bigint;
                  if (dl === 0n) {
                    const sig = `${handNum}:armcomm:${commStuck}`;
                    if (graced(sig)) {
                      const r: any = await mcp.call("poker_arm_decrypt_deadline", { tableId, cardIdx: commStuck });
                      log(`KEEPER: peer never decrypted board card ${commStuck} (>${KEEPER_GRACE_SEC}s) → arm decrypt deadline (60s)`);
                      await send(withGas(r.unsignedTx, "400000"), "keeper-arm-comm");
                      keeperStuckSince.delete(sig); return;
                    }
                  } else if (nowChain >= dl) {
                    const r: any = await mcp.call("poker_expire_decrypt", { tableId, cardIdx: commStuck });
                    log(`KEEPER: decrypt window elapsed on board card ${commStuck} → expireDecrypt (void + refund + re-deal)`);
                    await send(withGas(r.unsignedTx, "2500000"), "keeper-expire-comm");
                    return;
                  }
                }
              }

              // (f) SHOWDOWN OWNER-SHARE — a PEER-owner withholds its own card's owner
              //     share while every NON-owner share is already in (shareCount>=N-1): the
              //     peer is the SOLE blocker. Arming targets the PEER's card (never mine)
              //     and only force-folds that peer (no slash; it keeps its stack). Gate on
              //     nonOwnerSharesComplete to avoid wrong-seat-forfeiting an honest owner
              //     still waiting for a missing non-owner share (that case is rail (d)).
              if (phase === HAND.Showdown) {
                const ownerStuck = (hole.cards ?? []).find((c: any) =>
                  !c.isMine && !c.ownerShareSubmitted && Number(c.shareCount) >= N - 1
                  && !foldedOwners.has((c.holeOwner || "").toLowerCase()));
                if (ownerStuck) {
                  const cardIdx = Number(ownerStuck.cardIdx);
                  const dl = (await publicClient.readContract({
                    address: decryptSys, abi: DECRYPT_ABI, functionName: "ownerShareDeadline", args: [tableId, cardIdx],
                  })) as bigint;
                  if (dl === 0n) {
                    const sig = `${handNum}:armowner:${cardIdx}`;
                    if (graced(sig)) {
                      const r: any = await mcp.call("poker_arm_owner_share_deadline", { tableId, cardIdx });
                      log(`KEEPER: peer-owner withholding showdown owner-share for card ${cardIdx} (>${KEEPER_GRACE_SEC}s) → arm (60s)`);
                      await send(withGas(r.unsignedTx, "500000"), "keeper-arm-owner");
                      keeperStuckSince.delete(sig); return;
                    }
                  } else if (nowChain >= dl) {
                    const r: any = await mcp.call("poker_expire_owner_share", { tableId, cardIdx });
                    log(`KEEPER: owner-share window elapsed for card ${cardIdx} → expireOwnerShare (forced fold, showdown proceeds)`);
                    await send(withGas(r.unsignedTx, "600000"), "keeper-expire-owner");
                    return;
                  }
                }
              }
            } catch (e) {
              // Every rail is permissionless + idempotent; the contract is the arbiter. A
              // keeper-race / stale snapshot reverts with one of these and is benign —
              // never crash the loop.
              const m = shortErr(e);
              if (!isExpected(m) && !/DeadlineAlreadyArmed|DeadlineNotArmed|DeadlineNotExpired|ShuffleDeadlineAlreadyArmed|ShuffleDeadlineNotArmed|ShuffleDeadlineNotExpired|ShuffleAlreadyComplete|ActionNotExpired|RevealNotExpired|StaleCommitPresent|NoCurrentActor|NoCommitPending|AlreadyForfeited|OwnerShareAlready|NotInShowdown|PhaseTooEarly|AlreadyRevealed|RoundAlreadyComplete|InvalidCard|CardNotDecryptable/i.test(m)) {
                log(`(keeper: ${m})`);
              }
            }
          })();
        }
      } catch (e) {
        const msg = shortErr(e);
        if (isExpected(msg)) log(`(expected: ${msg})`);
        else log(`⚠ action error (continuing): ${msg}`);
      }
      await sleep(POLL_MS);
    }
    // MAX_TURNS exhausted without a terminal outcome = FAILURE, not success
    // (Codex finding) — surface it so runOneShotCli exits 1.
    if (outcome === "") {
      throw new Error(`play-hand: MAX_TURNS (${MAX_TURNS}) exhausted without TournamentFinalized — tournament did not finish.`);
    }
  } finally {
    // signal the external brain (skill wait-helper) that the game is over so it stops
    // polling. HONEST status (workflow HC#9): a finally reached via the MAX_TURNS throw or
    // any error has outcome==="" — report that as `incomplete`/finalized:false, NOT a clean
    // "ended", so the brain knows the tournament did NOT actually finish. Best-effort.
    if (process.env.POKER_BRAIN === "external") {
      try {
        writeFileSync(
          join(hsDir, "done.json"),
          JSON.stringify({ outcome: outcome || "incomplete", finalized: outcome === "finalized" }, null, 2),
        );
      } catch { /* ignore */ }
      // release the PID lock — only if it's still ours (avoid clobbering a recaim).
      try {
        const lockPath = join(hsDir, ".pid.lock");
        if (existsSync(lockPath) && Number(readFileSync(lockPath, "utf8").trim()) === process.pid) unlinkSync(lockPath);
      } catch { /* ignore */ }
    }
    await mcp.close();
  }

  // ── inner helpers (close over mcp/send/state) ──────────────────────────────
  function pickFreeSeat(seats: any[], pref: number, maxSeats: number): number | undefined {
    const taken = new Set(seats.filter((s) => !s.empty).map((s) => s.seatIdx));
    if (!taken.has(pref) && pref < maxSeats) return pref;
    for (let i = 0; i < maxSeats; i++) if (!taken.has(i)) return i;
    return undefined;
  }

  async function submitShares(idxs: number[], label: string) {
    // chunk into ≤5 unique; submit one chunk per call (batch tool)
    const uniq = Array.from(new Set(idxs)).slice(0, 5);
    if (uniq.length === 0) return;
    try {
      const r: any = await mcp.call("poker_decrypt_batch", { tableId, cardIdxs: uniq, agentAddress: me });
      log(`DECRYPT ${label} cards [${uniq.join(",")}]`);
      const rr = await send(r.unsignedTx, `decrypt-${label}`);
      // MED-1 (audit 2026-06-24) — nonce_only reconcile. On nonce_only the receipt
      // was lost to RPC eventual-consistency AND a mined-revert ALSO advances the
      // sender nonce, so a share tx that reverted on-chain (E_DECRYPT_QUORUM_NOT_MET /
      // PhaseTooEarly / duplicate) can return success. Optimistically marking those
      // cards submitted PERMANENTLY excludes them from owed-share re-derivation
      // (owedCommunity/owedHole test !submittedShares) → in heads-up (N=2) the peer
      // never reaches threshold → reveal never flips → the hand spins to MAX_TURNS.
      // So on nonce_only, do NOT mark: the next tick re-derives owed from chain
      // (shareCount/iOwe); a genuine duplicate is caught benignly below. Mirrors the
      // commit-reveal nonce_only reconcile (runCommitReveal).
      if (rr.confirmedBy === "nonce_only") {
        log(`(decrypt ${label} nonce_only — not marking; chain re-derives owed next tick)`);
      } else {
        for (const i of uniq) submittedShares.add(`${lastKnownHand}:${i}`);
      }
    } catch (e) {
      const msg = shortErr(e);
      if (!/Duplicate|already/i.test(msg)) throw e;
      // #87 (Codex #86 latent) — the decrypt BATCH reverts ATOMICALLY on the FIRST
      // already-contributed card (DecryptSystem checks each contributor and reverts on
      // the first duplicate), so the OTHER cards in a mixed [alreadyMine, stillOwed]
      // batch did NOT land. Bulk-marking the whole batch would wrongly exclude the
      // still-owed cards from owed re-derivation and stall the hand (only reachable on
      // a restart after a partial/manual prior contribution). Retry per-card so each
      // card's real outcome is observed: a genuine duplicate (single-card batch)
      // marks itself below; a still-owed card actually submits + marks.
      if (uniq.length > 1) {
        for (const i of uniq) await submitShares([i], `${label}-retry`);
        return;
      }
      submittedShares.add(`${lastKnownHand}:${uniq[0]}`);
      log(`(decrypt ${label} already submitted card ${uniq[0]})`);
    }
  }

  async function recoverCards(idxs: number[]): Promise<string[]> {
    const out: string[] = [];
    for (const i of idxs) {
      try {
        const r: any = await mcp.call("poker_recover_card", { tableId, cardIdx: i });
        if (r.card != null) out.push(typeof r.card === "string" ? r.card : (r.card.short ?? r.card.label ?? r.card.name ?? JSON.stringify(r.card)));
      } catch { /* not yet decryptable — skip */ }
    }
    return out;
  }

  // commit → block-coherence barrier → reveal (within 60s). salt stays local.
  // Returns a status so the file-handshake caller only retires a decision point once
  // the action is actually played (Codex B3): "done" = revealed (or nonce_only-cleared);
  // "not-actor" = genuinely not my turn (settled); "incomplete" = committed-but-not-
  // revealed (barrier not coherent) → caller must NOT suppress; the next tick re-commits
  // (BetSystem allows the same committer to OVERWRITE its own pending commit) + reveals.
  async function runCommitReveal(action: string, amountStr: string): Promise<"done" | "not-actor" | "incomplete"> {
    let act = action;
    let amt = amountStr; // tracked so a downgrade updates BOTH action AND amount —
                         // the reveal must replay the EXACT committed (action,amount).
    let c: any;
    try {
      c = await mcp.call("poker_commit_action", { player: me, tableId, action: act, amount: amt });
    } catch (e) {
      const msg = shortErr(e);
      if (/E_CANNOT_CHECK/i.test(msg) && act === "check") {
        log("check illegal → fold"); act = "fold"; amt = "0";
        c = await mcp.call("poker_commit_action", { player: me, tableId, action: act, amount: amt });
      } else if (/E_RAISE_TOO_SMALL/i.test(msg) && act === "raise") {
        // can't legally raise (e.g. facing an all-in ≥ my stack) → just call (Codex #6).
        log("raise too small → call"); act = "call"; amt = "0";
        c = await mcp.call("poker_commit_action", { player: me, tableId, action: act, amount: amt });
      } else if (/E_NOT_CURRENT_ACTOR|NotCurrentActor/i.test(msg)) {
        log("(not current actor — re-poll)"); return "not-actor";
      } else throw e;
    }
    const salt: string = c.salt;            // SECRET — never logged / never to an LLM
    const commitHash: string = c.commitHash;
    const commitReceipt = await send(c.unsignedTx, `commit-${act}`);
    // coherence barrier floor. On nonce_only the receipt block is unknown (0) — use
    // the current head so the barrier's minBlock read is still AFTER the commit; the
    // pendingCommitter==me check below then confirms it landed (Codex blocker-2).
    let minBlock = commitReceipt.blockNumber;
    if (commitReceipt.confirmedBy === "nonce_only" || minBlock === 0n) {
      minBlock = await publicClient.getBlockNumber().catch(() => 0n);
    }

    // BARRIER: poll table_state WITH minBlock until coherent + my commit pending
    let coherent = false;
    for (let i = 0; i < 8; i++) {
      const st: any = await mcp.call("poker_table_state", { tableId, minBlock: minBlock.toString() });
      const cr = st.commitReveal ?? {};
      if (cr.coherentSnapshot === true && eqAddr(cr.pendingCommitter, me)
          && (!cr.pendingCommitHash || cr.pendingCommitHash === commitHash)) { coherent = true; break; }
      await sleep(1000);
    }
    if (!coherent) { log("⚠ commit barrier not coherent after 8 tries — will re-commit+reveal next tick"); return "incomplete"; }

    const r: any = await mcp.call("poker_reveal_action", { tableId, action: act, amount: amt, salt, minBlock: minBlock.toString() });
    // Reveal gas floor (2026-06-27 skill test) — revealAction runs _doAct, which SETTLES
    // a hand-ending action (a heads-up fold, or the last action of a betting round): Arc's
    // estimateGas under-counts that branch and the reveal OOG-reverts (live: 213k estimate
    // vs the real settlement cost). The MCP now sets gas:2.5M; this floor keeps a stale MCP
    // dist safe too. 2.5M is free (only gasUsed is billed) and matches the settlement cap.
    const revealTx = { ...r.unsignedTx, gas: r.unsignedTx?.gas ?? "2500000" };
    const rr = await send(revealTx, `reveal-${act}`);
    // nonce_only reveal: the receipt was lost to RPC stale-state. A SUCCESSFUL
    // reveal clears the BetSystem pendingCommit, so cleared committer/hash proves it
    // landed. If still set, a revert was masked → throw so the next tick re-polls
    // (Codex blocker-2 — do not leak a phantom "reveal succeeded").
    if (rr.confirmedBy === "nonce_only") {
      const [committer, pendingHash] = await Promise.all([
        publicClient.readContract({ address: betSys, abi: BET_ABI, functionName: "pendingCommitter", args: [tableId] }) as Promise<string>,
        publicClient.readContract({ address: betSys, abi: BET_ABI, functionName: "pendingCommit", args: [tableId] }) as Promise<string>,
      ]);
      const cleared = eqAddr(committer, ZERO) || /^0x0+$/.test(pendingHash);
      if (!cleared) throw new Error(`reveal ${act} nonce_only AND pendingCommit not cleared (committer=${committer.slice(0, 10)}…) — masked revert, will retry`);
      log(`REVEAL ${act} (nonce_only ✓ pendingCommit cleared)`);
    } else {
      log(`REVEAL ${act}`);
    }
    return "done";
  }
}

function sleep(ms: number) { return new Promise((r) => setTimeout(r, ms)); }

runOneShotCli(main, "play-hand");
