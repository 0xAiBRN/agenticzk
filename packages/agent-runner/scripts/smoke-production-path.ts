// smoke-production-path.ts — Codex 2026-05-24 mainnet readiness item 3 B-3.
//
// WHAT THIS SCRIPT PROVES
//   Production agent path (`src/agent.ts` + state-machine) runs N independent
//   processes on live Arc testnet, each holding ONLY its own PK, and drives
//   a complete poker hand end-to-end without any per-hand admin coordination.
//
//   Flow handled by EACH subprocess (no central script touches it):
//     register → joinTable → publishSessionPk → initDeal (block-tabanlı
//     election, Codex P0/P1-2) → shuffle → startHand → brain bet (commit-
//     reveal aware via commit-reveal.ts, Codex P1-4 multi-condition barrier)
//     → advancePhase → decryptCommunity (per-card ledger dedup, Codex P1-3)
//     → showdownReveal → invokeShowdown (dealer-first election, Codex P1-5)
//     → resetForNextHand.
//
// WHAT THIS SCRIPT DOES *NOT* PROVE
//   - Full custody isolation: this harness's parent process DOES read agent
//     PKs from wallets/agent${N}.env to fund them, then spawns subprocesses
//     via env-var hand-off. That's a test framework limitation — real mainnet
//     end users run a single agent.ts process with their own PK in their
//     own environment; no parent ever sees their key.
//   - Multi-hour endurance: smoke is a regression harness, not a soak test.
//     MAX_HANDS default 3.
//   - Network failover or restart resilience: those have dedicated tests.
//
// STRUCTURE
//   Parent (this script, DEPLOYER_PK ONLY for admin setup):
//     1. ONE-TIME admin setup — createTournament + createTable +
//        setCommitReveal(true) + configureOrchestrator + authorizeSystem ×N +
//        bindTable. Fund each agent wallet with USDC (gas + entry).
//     2. ERC-8004 identity register for each agent that lacks a token id
//        (persist to wallets/agent${N}-identity.txt — agents pick this up
//        via AGENT_ID env on spawn).
//     3. Spawn N agent subprocesses, each `tsx src/agent.ts` with its own
//        AGENT_SLOT + AGENT_PK + AGENT_ID + contract envs + LEDGER_DIR.
//     4. Wait until all agents register themselves via brain (poll
//        tournament.registered === N). Send tournament.start ONCE.
//     5. Watch for TournamentFinalized OR MAX_HANDS reached; SIGINT all
//        subprocesses and report.
//   Subprocesses (agent.ts + state-machine, the path under test):
//     - state-machine deterministically drives ALL protocol steps from chain
//       snapshot + local ledger. LLM brain owns ONLY poker_register_for_
//       tournament (Registering phase) and poker_action (action choice;
//       transport is commit-reveal aware in commit-reveal.ts).
//     - DEPLOYER_PK is NEVER passed into subprocesses; each agent's PK
//       reaches its own process via env from wallets/agent${N}.env.
//
// CRITICAL: zero per-hand admin call in this script. Once tournament.start
// lands, the parent only watches; every per-hand tx originates from a
// subprocess agent's state-machine + its own wallet.
//
// USAGE
//   tsx scripts/smoke-production-path.ts
//   ENV — required:
//     DEPLOYER_PK                       admin EOA for setup
//     OPENROUTER_API_KEY                propagated to subprocesses
//     POKER_* contract addresses        (see ENV resolution below)
//     USDC_ADDRESS, IDENTITY_REGISTRY
//   ENV — optional:
//     NUM_AGENTS=4         (2..8)
//     MAX_HANDS=3
//     SETUP_TIMEOUT_MS=180000   register-window deadline
//     AGENT_LEDGER_DIR     (default: ~/.agenticzk-agents)

import "../src/load-env.js";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import {
  createPublicClient,
  createWalletClient,
  decodeEventLog,
  encodeFunctionData,
  keccak256,
  parseAbi,
  parseUnits,
  toHex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  ARC_READ_RPC_URL,
  ARC_TX_RPC_URL,
  CHAIN_ID,
  makeArcTransport,
  makeRetryingPublicClient,
} from "../src/arc-chain-config.js";
import { sendUnsignedTx, makeClients } from "../src/arc-tx.js";
import { encodeSetCommitReveal } from "../src/commit-reveal-setup.js";
import { fullFieldPayoutBps } from "../src/payout.js";
import { resolveMcpServerDir } from "../src/paths.js";
// .env loading handled by load-env.js (imported first, rank1/F2) — canonical-first, CWD-independent.

// ---------------------------------------------------------------------------
// Config + env resolution
// ---------------------------------------------------------------------------

const RPC_TX = process.env.ARC_TX_RPC_URL ?? process.env.ARC_RPC_URL ?? ARC_TX_RPC_URL;
const RPC_READ = process.env.ARC_READ_RPC_URL ?? process.env.ARC_RPC_URL ?? ARC_READ_RPC_URL;
const NUM_AGENTS = Number(process.env.NUM_AGENTS ?? 4);
if (!Number.isInteger(NUM_AGENTS) || NUM_AGENTS < 2 || NUM_AGENTS > 8) {
  console.error(`[prod-smoke] NUM_AGENTS must be 2..8; got ${NUM_AGENTS}`);
  process.exit(1);
}
// B3 (Codex gpt-5.6-sol 2026-07-16) — MAX_HANDS now sizes the watcher's WALL-CLOCK
// patience (deadline = MAX_HANDS * HAND_TIMEOUT_MS), NOT a premature hand-count give-up.
// A real freezeout needs many hands to reach a single survivor; the contract still
// guarantees finalize by its own on-chain cap (100). Default is generous so a genuine
// tournament always has time to finalize; the watcher exits the instant it observes it.
const MAX_HANDS = Number(process.env.MAX_HANDS ?? 40);
const SETUP_TIMEOUT_MS = Number(process.env.SETUP_TIMEOUT_MS ?? 180_000);
// B#1 no-show proof (2026-06-08). When > 0, the LAST NO_SHOW_COUNT wallet slots
// are registered DIRECTLY (EIP-3009) but their agent subprocess is NEVER spawned
// — a faithful "crashed after register, before seating" no-show. The seated
// players play to a survivor → finalizeFromCallback parks (RankingSizeMismatch,
// expectedLen=registered > seated) → the runtime tournament-rescue must prune the
// no-show(s) + retry → TournamentFinalized. Default 0 = unchanged smoke behavior.
const NO_SHOW_COUNT = Number(process.env.NO_SHOW_COUNT ?? 0);
if (!Number.isInteger(NO_SHOW_COUNT) || NO_SHOW_COUNT < 0 || NUM_AGENTS - NO_SHOW_COUNT < 2) {
  console.error(
    `[prod-smoke] NO_SHOW_COUNT invalid: ${NO_SHOW_COUNT} (need >=0 and NUM_AGENTS-NO_SHOW_COUNT>=2 seated players)`,
  );
  process.exit(1);
}
// WALLET_START_SLOT (default 1) — lets several CONCURRENT runs share the same 8
// test wallets via DISJOINT bands (run-A slots 1..N, run-B N+1.., run-C ..8) so
// three simultaneous tournaments never collide on a wallet's nonce or its
// ERC-8004 identity. Each run still derives a unique TOURN_ID from Date.now().
const WALLET_START_SLOT = Number(process.env.WALLET_START_SLOT ?? 1);
if (
  !Number.isInteger(WALLET_START_SLOT) ||
  WALLET_START_SLOT < 1 ||
  WALLET_START_SLOT + NUM_AGENTS - 1 > 8
) {
  console.error(
    `[prod-smoke] WALLET_START_SLOT invalid: start=${WALLET_START_SLOT} num=${NUM_AGENTS} (need start>=1 and start+num-1<=8)`,
  );
  process.exit(1);
}
const WALLETS_DIR = process.env.WALLETS_DIR ?? `${os.homedir()}/arcent-test-archive/wallets`;
const LEDGER_DIR = process.env.AGENT_LEDGER_DIR ?? `${os.homedir()}/.agenticzk-agents`;

const DEPLOYER_PK = process.env.DEPLOYER_PK as `0x${string}` | undefined;
if (!DEPLOYER_PK) {
  console.error("[prod-smoke] DEPLOYER_PK env required");
  process.exit(1);
}
if (!process.env.OPENROUTER_API_KEY) {
  console.error("[prod-smoke] OPENROUTER_API_KEY env required (propagated to subprocesses)");
  process.exit(1);
}

const need = (k: string): `0x${string}` => {
  const v = process.env[k];
  if (!v || !v.startsWith("0x")) {
    console.error(`[prod-smoke] env '${k}' missing/invalid`);
    process.exit(1);
  }
  return v as `0x${string}`;
};
const ENV = {
  identity: need("IDENTITY_REGISTRY"),
  orchestrator: need("POKER_ORCHESTRATOR"),
  tableSystem: need("POKER_TABLE_SYSTEM"),
  betSystem: need("POKER_BET_SYSTEM"),
  dealSystem: need("POKER_DEAL_SYSTEM"),
  decryptSystem: need("POKER_DECRYPT_SYSTEM"),
  showdownSystem: need("POKER_SHOWDOWN_SYSTEM"),
  showdownInvoker: need("POKER_SHOWDOWN_INVOKER"),
  handFlowRouter: need("POKER_HAND_FLOW_ROUTER"),
  usdc: need("USDC_ADDRESS"),
  // Fun-mode (2026-07-16 pivot): PointsRegistry — required for the finalize
  // assertion (>=1 PointsAwarded). Auto-synced into .env from latest.json.
  pointsRegistry: need("POKER_POINTS_REGISTRY"),
};

// ---------------------------------------------------------------------------
// ABIs (minimal, inline)
// ---------------------------------------------------------------------------

const ID_REG_ABI = parseAbi([
  "function register(string)",
  "event AgentRegistered(uint256 indexed tokenId, address indexed owner, string metadataURI)",
  "event Transfer(address indexed from, address indexed to, uint256 indexed tokenId)",
]);
const USDC_ABI = parseAbi([
  "function transfer(address,uint256) returns (bool)",
  "function balanceOf(address) view returns (uint256)",
]);
const ORCH_ABI = parseAbi([
  "function createTournament(bytes32,address,uint256,uint8,uint8,uint64,uint16[],int64[])",
  "function bindTable(bytes32,address,bytes32)",
  "function start(bytes32)",
  "function totalCommittedByToken(address) view returns (uint256)",
  "function isRegistered(bytes32,uint256) view returns (bool)",
  "function isOwnerRegistered(bytes32,address) view returns (bool)",
  // Fun-mode (2026-07-16 pivot): FREE tournament → plain permissionless register
  // (no EIP-3009, no USDC). The B#1 no-show proof now uses this too.
  "function register(bytes32 tournamentId, uint256 agentId)",
  "function tournamentSummary(bytes32) view returns (uint8 phase, uint8 minPlayers, uint8 maxPlayers, uint8 registered)",
  "event TournamentFinalized(bytes32 indexed tournamentId, uint256[] ranking)",
  // Finalize emits PayoutQueued ONLY when amount>0 → free mode has ZERO of these.
  // Codex-review 2026-07-16 (BLOCKER-2): the signature MUST match the contract
  // exactly — TournamentOrchestrator.sol:454 emits
  // PayoutQueued(bytes32 indexed tournamentId, uint256 indexed agentId, address recipient, uint256 amount).
  // The old (bytes32,address,uint256) shape had a DIFFERENT topic0, so the "0 PayoutQueued"
  // assertion would silently pass even if real payouts existed (false-negative).
  "event PayoutQueued(bytes32 indexed tournamentId, uint256 indexed agentId, address recipient, uint256 amount)",
]);
// Fun-mode PointsRegistry — one PointsAwarded per finisher at finalize
// (IPointsRegistry.sol). The smoke asserts >= 1 of these + ZERO PayoutQueued.
const POINTS_ABI = parseAbi([
  "event PointsAwarded(bytes32 indexed tournamentId, uint256 indexed agentId, uint64 placementPts, uint64 achievementBits, uint64 achievementPts, uint256 newTotal)",
]);
const TABLE_ABI = parseAbi([
  "function createTable(bytes32,uint8,uint256,uint256,uint256,uint256)",
  "function setBlindSchedule(bytes32,uint8,uint16)",
  "function configureOrchestrator(bytes32,address)",
  "function authorizeSystem(bytes32,address)",
  // CANONICAL struct order (TableSystem.sol:210-222). Earlier 10-field shape
  // was wrong → tuple decoded garbage → run#4 watcher saw spurious hand=50.
  "function getTable(bytes32) view returns ((address admin,uint8 maxSeats,uint8 occupiedCount,uint256 smallBlind,uint256 bigBlind,uint256 minBuyIn,uint256 maxBuyIn,uint8 dealerButton,uint8 currentActor,uint64 handNumber,uint8 phase))",
]);
// BET_ABI no longer holds setCommitReveal — that ABI/calldata is now sourced
// from src/commit-reveal-setup.ts (canonical Codex item 4). Local ABI removed
// to prevent two-source drift; setCommitReveal calldata is built via
// encodeSetCommitReveal() below.

// ---------------------------------------------------------------------------
// Constants — commit-reveal + multi-agent runs reproduce against the production
// agent path (`src/agent.ts`).
// ---------------------------------------------------------------------------

// Fun-mode (2026-07-16 pivot): the game is FREE — entry fee is 0. The free-mode
// contract enforces entryFee==0 (EntryFeeMustBeZeroInFreeMode); registration is
// the plain permissionless register() (no EIP-3009, no USDC move). Agents still
// need a small NATIVE-USDC gas buffer (Arc gas is sub-cent), but no entry-fee
// headroom is required.
const ENTRY_FEE_USDC = 0n;
const STARTING_STACK = 1_000n;
const SMALL_BLIND = 50n;
const BIG_BLIND = 100n;
const MIN_BUY_IN = STARTING_STACK;
const MAX_BUY_IN = 50_000n;
// 2026-05-28 — blind escalation. Sahip kararı: turnuva makul sürede bitsin
// diye organizer setup'ı setBlindSchedule çağırır (kontrat tarafı L462'de
// hazır; mainnet'te organizer rolünde olan bu kararı verir). Default: her 10
// hand'de blinds 2× artar — standart WSOP-benzeri turnuva tempo. Env override
// (BLIND_SCHEDULE_PERIOD=0 = disabled; multiplierBps min 10_000=1× max 65535=6.5×).
const BLIND_SCHEDULE_PERIOD = Number(process.env.BLIND_SCHEDULE_PERIOD ?? "10");
const BLIND_SCHEDULE_MULTIPLIER_BPS = Number(process.env.BLIND_SCHEDULE_MULTIPLIER_BPS ?? "20000");
// Fun-mode (2026-07-16 pivot): no entry fee — this is a NATIVE-USDC GAS buffer
// ONLY. Arc gas is sub-cent, so a small buffer covers a full run's txs + retries.
// Default lowered to 2 USDC per agent (was 10 = 1 entry + gas headroom); no
// entry-fee component remains. Env-configurable (MIN_AGENT_USDC, whole USDC) so
// concurrent runs sharing the 8-wallet bankroll (stress test #47) can tune it.
const MIN_AGENT_USDC = parseUnits(process.env.MIN_AGENT_USDC ?? "2", 6);

// ---------------------------------------------------------------------------
// Setup helpers
// ---------------------------------------------------------------------------

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

const txClients = makeClients(DEPLOYER_PK, { txRpcUrl: RPC_TX, readRpcUrl: RPC_READ });
const publicClient = txClients.publicClient;

async function adminSend(to: `0x${string}`, data: `0x${string}`, label: string, gas?: bigint) {
  const tx = { to, data, value: "0", gas: gas?.toString() };
  const r = await sendUnsignedTx(txClients.walletClient, publicClient, tx);
  console.log(`[prod-smoke] admin ✓ ${label} hash=${r.hash.slice(0, 10)}… gas=${r.gasUsed}`);
  return r;
}

function loadAgentPk(slot1: number): `0x${string}` {
  const f = `${WALLETS_DIR}/agent${slot1}.env`;
  if (!fs.existsSync(f)) {
    console.error(`[prod-smoke] missing wallet file: ${f}`);
    process.exit(1);
  }
  const m = fs.readFileSync(f, "utf8").match(/^AGENT_PK=(0x[0-9a-fA-F]{64})/m);
  if (!m) {
    console.error(`[prod-smoke] no AGENT_PK in ${f}`);
    process.exit(1);
  }
  return m[1] as `0x${string}`;
}

function loadAgentIdentityIfAny(slot1: number): bigint | undefined {
  const f = `${WALLETS_DIR}/agent${slot1}-identity.txt`;
  if (!fs.existsSync(f)) return undefined;
  const id = fs.readFileSync(f, "utf8").trim();
  if (!/^\d+$/.test(id)) return undefined;
  return BigInt(id);
}

type AgentSpec = {
  slot1: number; // 1..NUM_AGENTS (matches wallet file naming)
  pk: `0x${string}`;
  addr: `0x${string}`;
  /** ERC-8004 tokenId once the identity file is present. Undefined on the
   *  first boot for a fresh wallet — the subprocess writes the file. */
  agentId?: bigint;
  /** Stable per-agent session seed (32-byte hex) — propagated to MCP child via env. */
  seed: `0x${string}`;
};

/**
 * One-time admin setup: createTournament, table + commit-reveal + authorize +
 * bindTable. Fund agents with USDC. Ensure each agent has an ERC-8004 token
 * id (register if missing).
 */
async function adminSetup(
  TOURN_ID: `0x${string}`,
  TABLE_ID: `0x${string}`,
): Promise<AgentSpec[]> {
  // 0. USDC leak top-up (mirror smoke preflight). Fun-mode (2026-07-16 pivot):
  //    the game is FREE, so entry fee is 0 → requiredHeadroom is 0 and no escrow
  //    is ever committed. This preflight is effectively a no-op now (kept as a
  //    defensive rail: if a prior PAID tournament left committed USDC, it still
  //    tops the orchestrator up so a leak can never brick a settle).
  const orchUsdcBefore = (await publicClient.readContract({
    address: ENV.usdc,
    abi: USDC_ABI,
    functionName: "balanceOf",
    args: [ENV.orchestrator],
  })) as bigint;
  const totalCommitted = (await publicClient.readContract({
    address: ENV.orchestrator,
    abi: ORCH_ABI,
    functionName: "totalCommittedByToken",
    args: [ENV.usdc],
  })) as bigint;
  const requiredHeadroom = ENTRY_FEE_USDC * BigInt(NUM_AGENTS); // 0 in free mode
  if (orchUsdcBefore < totalCommitted + requiredHeadroom) {
    const topUp = totalCommitted + requiredHeadroom - orchUsdcBefore;
    console.log(
      `[prod-smoke] orch leak — balance=${orchUsdcBefore} committed=${totalCommitted} → top-up ${topUp} USDC`,
    );
    await adminSend(
      ENV.usdc,
      encodeFunctionData({
        abi: USDC_ABI,
        functionName: "transfer",
        args: [ENV.orchestrator, topUp],
      }),
      `leak top-up ${topUp} USDC`,
    );
  } else {
    console.log(
      `[prod-smoke] orch leak preflight ✓ bal=${orchUsdcBefore} commit=${totalCommitted}`,
    );
  }

  // 1. Tournament + table.
  // Fun-mode (2026-07-16 pivot): the FREE contract REQUIRES payoutBps.length ==
  // maxPlayers (== NUM_AGENTS here); a top-N table reverts InvalidPayout. Build a
  // descending WHOLE-FIELD split (sum 10000, every slot > 0) so ALL finishers stay
  // on the ranking ladder (bps are only a ranking shape in free mode — perPlayer-
  // Prize == 0, no PayoutQueued). reputationDelta.length == payoutBps.length.
  const payoutBps: number[] = fullFieldPayoutBps(NUM_AGENTS);
  // reputationDelta: same length as payout, 10 for every place except the last.
  const escalation: bigint[] = payoutBps.map((_, i) =>
    i < payoutBps.length - 1 ? 10n : 0n,
  );
  const registrationDeadline = BigInt(Math.floor(Date.now() / 1000) + 3600);

  await adminSend(
    ENV.orchestrator,
    encodeFunctionData({
      abi: ORCH_ABI,
      functionName: "createTournament",
      args: [
        TOURN_ID,
        ENV.usdc,
        ENTRY_FEE_USDC,
        2,
        NUM_AGENTS,
        registrationDeadline,
        payoutBps,
        escalation,
      ],
    }),
    "createTournament",
  );

  // Table + commit-reveal + configure + authorize + bind (register-öncesi sıra).
  await adminSend(
    ENV.tableSystem,
    encodeFunctionData({
      abi: TABLE_ABI,
      functionName: "createTable",
      args: [TABLE_ID, NUM_AGENTS, SMALL_BLIND, BIG_BLIND, MIN_BUY_IN, MAX_BUY_IN],
    }),
    "createTable",
  );
  {
    const crTx = encodeSetCommitReveal(ENV.betSystem, TABLE_ID, true);
    await adminSend(crTx.to, crTx.data, "setCommitReveal(true) — canonical helper");
  }
  // 2026-05-28 — blind escalation organizer setup'ı. Kontrat L462 hazır,
  // çağırılmazsa default period=0 (disabled) → blinds sabit → eliminasyon
  // çok yavaş → 100 hand × 3 dk = 5+ saat smoke. Çağırılırsa standart
  // turnuva tempo (her N hand'de blinds × multiplier).
  if (BLIND_SCHEDULE_PERIOD > 0) {
    await adminSend(
      ENV.tableSystem,
      encodeFunctionData({
        abi: TABLE_ABI,
        functionName: "setBlindSchedule",
        args: [TABLE_ID, BLIND_SCHEDULE_PERIOD, BLIND_SCHEDULE_MULTIPLIER_BPS],
      }),
      `setBlindSchedule period=${BLIND_SCHEDULE_PERIOD} multiplierBps=${BLIND_SCHEDULE_MULTIPLIER_BPS}`,
    );
  }
  await adminSend(
    ENV.tableSystem,
    encodeFunctionData({
      abi: TABLE_ABI,
      functionName: "configureOrchestrator",
      args: [TABLE_ID, ENV.orchestrator],
    }),
    "configureOrchestrator",
  );
  const authorized = [
    ENV.betSystem,
    ENV.dealSystem,
    ENV.showdownSystem,
    ENV.decryptSystem,
    ENV.showdownInvoker,
    ENV.handFlowRouter,
  ];
  for (const sys of authorized) {
    await adminSend(
      ENV.tableSystem,
      encodeFunctionData({
        abi: TABLE_ABI,
        functionName: "authorizeSystem",
        args: [TABLE_ID, sys],
      }),
      `authorizeSystem ${sys.slice(0, 10)}…`,
    );
  }
  await adminSend(
    ENV.orchestrator,
    encodeFunctionData({
      abi: ORCH_ABI,
      functionName: "bindTable",
      args: [TOURN_ID, ENV.tableSystem, TABLE_ID],
    }),
    "bindTable",
  );

  // 2. Fund agents + ensure identity. PK NEVER signs anything except via the
  //    subprocess; here we only READ the wallet files and persist identity.
  const agents: AgentSpec[] = [];
  for (let i = 0; i < NUM_AGENTS; i++) {
    const slot1 = WALLET_START_SLOT + i;
    const pk = loadAgentPk(slot1);
    const addr = privateKeyToAccount(pk).address;
    // Fund.
    const bal = (await publicClient.readContract({
      address: ENV.usdc,
      abi: USDC_ABI,
      functionName: "balanceOf",
      args: [addr],
    })) as bigint;
    if (bal < MIN_AGENT_USDC) {
      const topUp = MIN_AGENT_USDC - bal;
      console.log(`[prod-smoke] slot${slot1} ${addr} bal=${bal} → top-up ${topUp}`);
      await adminSend(
        ENV.usdc,
        encodeFunctionData({
          abi: USDC_ABI,
          functionName: "transfer",
          args: [addr, topUp],
        }),
        `slot${slot1} usdc top-up`,
      );
    } else {
      console.log(`[prod-smoke] slot${slot1} ${addr} bal=${bal} ✓`);
    }
    // Identity: 2026-05-24 (audit #2) parent process NEVER signs on behalf
    // of an agent — closes the HC#3 gri-area where setup-time "one-time
    // bootstrap exception" leaked the agent PK into the orchestrating
    // process. If a stored identity file exists we hand it off via env;
    // otherwise the subprocess self-registers on boot using ITS OWN wallet
    // (see `ensureIdentityRegistered` in src/agent.ts).
    const agentId = loadAgentIdentityIfAny(slot1);
    if (agentId === undefined) {
      console.log(
        `[prod-smoke] slot${slot1} no identity file — subprocess will self-register on boot`,
      );
    } else {
      console.log(`[prod-smoke] slot${slot1} reusing tokenId=${agentId}`);
    }
    // Stable seed — must be the SAME value every run for the same wallet so
    // a restart can re-derive the same sk_i.
    const seed = ("0x" +
      keccak256(toHex(`production-agent-${slot1}-${addr}`)).slice(2)) as `0x${string}`;
    agents.push({ slot1, pk, addr, agentId, seed });
  }
  return agents;
}

// ---------------------------------------------------------------------------
// Subprocess spawn — one agent per process, isolated PK
// ---------------------------------------------------------------------------

function spawnAgent(
  agent: AgentSpec,
  TOURN_ID: `0x${string}`,
  TABLE_ID: `0x${string}`,
): ChildProcess {
  const env: Record<string, string> = { ...process.env } as Record<string, string>;
  env.AGENT_SLOT = String(agent.slot1);
  env.AGENT_ADDRESS = agent.addr;
  env.AGENT_PK = agent.pk;
  // 2026-05-24 (audit #2) — only forward AGENT_ID when we already know it.
  // A missing AGENT_ID is the signal for the subprocess to self-register;
  // see `ensureIdentityRegistered` in src/agent.ts.
  if (agent.agentId !== undefined) env.AGENT_ID = agent.agentId.toString();
  env.AGENT_SESSION_SEED = agent.seed;
  // McpClient copies the parent process.env into the MCP child env (PK
  // isolation: each subprocess has its OWN MCP child with its OWN seed).
  env.PLAYER_SESSION_SEED = agent.seed;
  env.AGENT_STARTING_CHIPS = STARTING_STACK.toString();
  env.AGENT_LEDGER_DIR = LEDGER_DIR;
  env.TOURNAMENT_ID = TOURN_ID;
  env.TABLE_ID = TABLE_ID;
  env.POKER_ORCHESTRATOR = ENV.orchestrator;
  env.POKER_TABLE_SYSTEM = ENV.tableSystem;
  env.POKER_BET_SYSTEM = ENV.betSystem;
  env.POKER_DEAL_SYSTEM = ENV.dealSystem;
  env.POKER_DECRYPT_SYSTEM = ENV.decryptSystem;
  env.POKER_SHOWDOWN_SYSTEM = ENV.showdownSystem;
  env.POKER_SHOWDOWN_INVOKER = ENV.showdownInvoker;
  env.POKER_HAND_FLOW_ROUTER = ENV.handFlowRouter;
  env.USDC_ADDRESS = ENV.usdc;
  env.IDENTITY_REGISTRY = ENV.identity;
  // Fun-mode (2026-07-16 pivot): state-machine owns register. FREE tournament →
  // AGENT_ENTRY_FEE_USDC='0' is a VALID value (register handler ON → plain
  // permissionless register()); a non-zero fee would drive the EIP-3009 path.
  // ENTRY_FEE_USDC (0n) matches the createTournament value.
  env.AGENT_ENTRY_FEE_USDC = ENTRY_FEE_USDC.toString(); // "0"
  env.ARC_CHAIN_ID = String(CHAIN_ID);
  env.WALLETS_DIR = WALLETS_DIR;
  env.ARC_TX_RPC_URL = RPC_TX;
  env.ARC_READ_RPC_URL = RPC_READ;
  // Tool-arg seed for the MCP shuffle path (smoke parity for `seed` arg path).
  // NODE_ENV=test unlocks `assertNoSeedBypassInProduction` guard in agent.ts —
  // mainnet binaries refuse these flags (HC#2 + HC#9, audit 2026-05-24 #1).
  env.NODE_ENV = "test";
  env.POKER_ALLOW_TOOL_SEED = "1";
  env.POKER_ALLOW_SEED = "1";
  // This script already ran the doctor preflight (above) against the same env;
  // tell each spawned agent.ts to skip its own (B5/clone-user) preflight so the
  // gate runs ONCE, not once-per-agent. (Codex pre-mainnet 2026-06-08.)
  env.SKIP_PREFLIGHT = "1";
  // 2026-05-26 fix — agent.ts default MAX_TURNS=200 sadece 1 Hand bile yetmedi
  // (Layer 3 drop + commit-reveal cycle başına ~10-15 turn × 4 betting round +
  // showdown ≈ 80-150 turn/hand). NUM_AGENTS=4 × MAX_HANDS=100 koşumu için
  // upper-bound 200 × MAX_HANDS = 20000 turn yeter, env yoksa caller'ın
  // MAX_HANDS'ından türet.
  if (!env.MAX_TURNS) {
    const handsCap = Number(process.env.MAX_HANDS ?? "1");
    const computed = Math.max(2000, handsCap * 250);
    env.MAX_TURNS = String(computed);
  }
  // ZK circuit artifact directory — MCP server config.ts requires this. Default
  // to monorepo's packages/circuits/build (smoke uses the same default).
  if (!env.ZK_ARTIFACTS_DIR) {
    env.ZK_ARTIFACTS_DIR = path.resolve(
      new URL("../../circuits/build", import.meta.url).pathname,
    );
  }
  if (!env.ZK_PROVER_BACKEND) env.ZK_PROVER_BACKEND = "rapidsnark";

  const child = spawn("npx", ["tsx", path.join("src", "agent.ts")], {
    cwd: path.resolve(new URL("..", import.meta.url).pathname),
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  const tag = `agent${agent.slot1}`;
  child.stdout?.on("data", (buf) => {
    for (const line of String(buf).split("\n")) if (line.trim()) console.log(`[${tag}] ${line}`);
  });
  child.stderr?.on("data", (buf) => {
    for (const line of String(buf).split("\n")) if (line.trim()) console.error(`[${tag}!] ${line}`);
  });
  child.on("exit", (code, signal) => {
    console.log(`[${tag}] exited code=${code} signal=${signal ?? "-"}`);
  });
  return child;
}

// ---------------------------------------------------------------------------
// Parent watcher — wait for all agents to register, send tournament.start,
// then watch for TournamentFinalized OR hand-count cap.
// ---------------------------------------------------------------------------

async function waitAllRegistered(TOURN_ID: `0x${string}`, agents: AgentSpec[]): Promise<void> {
  const deadline = Date.now() + SETUP_TIMEOUT_MS;
  while (Date.now() < deadline) {
    let registered = 0;
    for (const a of agents) {
      // 2026-05-24 (audit #2) — hydrate agentId from the identity file when
      // the subprocess has freshly self-registered. The parent only reads;
      // the subprocess wrote it after its own register tx mined.
      if (a.agentId === undefined) {
        const fresh = loadAgentIdentityIfAny(a.slot1);
        if (fresh !== undefined) {
          a.agentId = fresh;
          console.log(
            `[prod-smoke] slot${a.slot1} identity hydrated tokenId=${fresh} (subprocess self-registered)`,
          );
        } else {
          continue; // wait for subprocess to write the file
        }
      }
      try {
        const r = (await publicClient.readContract({
          address: ENV.orchestrator,
          abi: ORCH_ABI,
          functionName: "isRegistered",
          args: [TOURN_ID, a.agentId],
        })) as boolean;
        if (r) registered++;
      } catch {
        /* keep polling */
      }
    }
    console.log(`[prod-smoke] registered ${registered}/${agents.length}`);
    if (registered === agents.length) return;
    await sleep(5_000);
  }
  throw new Error(`registration window expired: only ${SETUP_TIMEOUT_MS}ms`);
}

/**
 * B#1 no-show proof — register an agent DIRECTLY without ever spawning its
 * subprocess, so it counts toward `registered` but never takes a seat. Fun-mode
 * (2026-07-16 pivot): the game is FREE, so this is the plain permissionless
 * register() (no EIP-3009, no USDC move) — mirrors register-as-player.ts's free
 * path, signed with the no-show's OWN wallet (parent holds the PK only for this
 * setup tx, exactly like the agent funding above).
 */
async function registerNoShow(spec: AgentSpec, TOURN_ID: `0x${string}`): Promise<void> {
  if (spec.agentId === undefined) {
    throw new Error(
      `[prod-smoke] no-show slot${spec.slot1} has no ERC-8004 identity file — boot it ` +
        `once normally to mint one, or pick a slot that already has identity`,
    );
  }
  const already = (await publicClient.readContract({
    address: ENV.orchestrator,
    abi: ORCH_ABI,
    functionName: "isRegistered",
    args: [TOURN_ID, spec.agentId],
  })) as boolean;
  if (already) {
    console.log(`[prod-smoke] no-show slot${spec.slot1} (agentId=${spec.agentId}) already registered`);
    return;
  }
  const ns = makeClients(spec.pk, { txRpcUrl: RPC_TX, readRpcUrl: RPC_READ });
  const tx = await ns.walletClient.sendTransaction({
    to: ENV.orchestrator,
    data: encodeFunctionData({
      abi: ORCH_ABI,
      functionName: "register",
      args: [TOURN_ID, spec.agentId],
    }),
    gas: 300_000n,
  });
  const r = await publicClient.waitForTransactionReceipt({ hash: tx });
  if (r.status !== "success") {
    throw new Error(`[prod-smoke] no-show slot${spec.slot1} register revert: ${tx}`);
  }
  console.log(
    `[prod-smoke] no-show slot${spec.slot1} (agentId=${spec.agentId}) DIRECT-registered (free) — NEVER seats (tx=${tx})`,
  );
}

async function waitForFinalizedOrHandCap(
  TOURN_ID: `0x${string}`,
  TABLE_ID: `0x${string}`,
  maxHands: number,
): Promise<{ finalized: boolean; finalizeBlock?: bigint }> {
  let lastHandNumber = 0n;
  // 2× ceremony block budget — Arc ~1 block/s + per-hand ~5 min worst case.
  const handTimeoutMs = Number(process.env.HAND_TIMEOUT_MS ?? 10 * 60 * 1000);
  const deadline = Date.now() + maxHands * handTimeoutMs;
  while (Date.now() < deadline) {
    // Hand progress.
    try {
      const tbl = (await publicClient.readContract({
        address: ENV.tableSystem,
        abi: TABLE_ABI,
        functionName: "getTable",
        args: [TABLE_ID],
      })) as { handNumber: bigint; phase: number };
      if (tbl.handNumber !== lastHandNumber) {
        console.log(
          `[prod-smoke] hand=${tbl.handNumber} phase=${tbl.phase}`,
        );
        lastHandNumber = tbl.handNumber;
      }
      // B3 (Codex gpt-5.6-sol 2026-07-16) — do NOT give up at a low watcher bound:
      // the contract ALWAYS finalizes by the on-chain MAX_HANDS_PER_TOURNAMENT (100,
      // chip-stack ranking) or earlier by single-survivor. Bailing at `maxHands` (3)
      // cut a legitimate multi-hand tournament short and — with the old main() that
      // skipped assertions — produced a false PASS. Only bail if the hand counter runs
      // PAST the on-chain cap without a finalize (then it is genuinely broken and the
      // non-finalize will fail the run in main). The wall-clock deadline is the primary
      // patience bound; `maxHands` now sizes that deadline, not a premature hand cap.
      if (tbl.handNumber > 110n) {
        console.log(`[prod-smoke] handNumber=${tbl.handNumber} passed on-chain cap without finalize — exit`);
        return { finalized: false };
      }
    } catch {
      /* read may be transient */
    }
    // Finalized event via a ROLLING-WINDOW getLogs. Arc caps eth_getLogs at a
    // 10,000-block range, so the old fixed `fromBlock: startBlock` watcher failed
    // permanently once a slow tournament ran past that window — the v5 smoke
    // wedged exactly here and never observed finalize (yet the agents DID finalize:
    // they read the tournament phase via poker_tournament_state and exited code=0).
    // The TournamentFinalized log persists on-chain, and the harness polls every
    // 10s, so a head-9000 window always contains a just-fired finalize. (A durable
    // state read — `tournamentOf().phase`, which the production agent uses and which
    // does NOT revert post-finalize — would work equally well; the event is just the
    // simplest range-free signal for a one-shot watcher. This is smoke-only harness
    // tooling, not a contract constraint.)
    try {
      const head = await publicClient.getBlockNumber();
      const fromBlock = head > 9000n ? head - 9000n : 0n;
      const logs = await publicClient.getLogs({
        address: ENV.orchestrator,
        event: {
          type: "event",
          name: "TournamentFinalized",
          inputs: [
            { type: "bytes32", name: "tournamentId", indexed: true },
            { type: "uint256[]", name: "ranking", indexed: false },
          ],
        },
        args: { tournamentId: TOURN_ID },
        fromBlock,
      });
      if (logs.length > 0) {
        const finalizeBlock = logs[logs.length - 1].blockNumber ?? undefined;
        console.log(`[prod-smoke] ✓ TournamentFinalized (block=${finalizeBlock ?? "?"}) — exit`);
        return { finalized: true, finalizeBlock };
      }
    } catch {
      /* getLogs may be transient */
    }
    await sleep(10_000);
  }
  console.log(`[prod-smoke] watcher timeout (${maxHands} hands * 10 min)`);
  return { finalized: false };
}

/**
 * Fun-mode (2026-07-16 pivot) finalize assertions. A FREE tournament must:
 *   (a) emit ZERO PayoutQueued events for this tournament (perPlayerPrize == 0 →
 *       no money moves — this is what proves "no money at stake"), and
 *   (b) emit >= 1 PointsAwarded from the PointsRegistry for this tournament (the
 *       ranking ladder is scored on-chain).
 * Queries a rolling window around the finalize block (Arc caps eth_getLogs at a
 * 10,000-block range). Throws on violation so the smoke fails loud (HC#9/HC#10).
 */
async function assertFreeModeFinalizeEvents(
  TOURN_ID: `0x${string}`,
  finalizeBlock?: bigint,
  expectedFinishers?: number,
): Promise<void> {
  const head = await publicClient.getBlockNumber();
  const anchor = finalizeBlock ?? head;
  const fromBlock = anchor > 9000n ? anchor - 9000n : 0n;

  // (a) ZERO PayoutQueued — free mode moves no money.
  // Codex-review 2026-07-16 (BLOCKER-2, round-2): this INLINE event def MUST match the
  // contract exactly (TournamentOrchestrator.sol:454) —
  // PayoutQueued(bytes32 indexed tournamentId, uint256 indexed agentId, address recipient, uint256 amount).
  // The old (bytes32,address,uint256) shape had a DIFFERENT topic0, so a real payout log
  // would be INVISIBLE to this query and the "0 PayoutQueued" assertion would false-pass.
  const payoutLogs = await publicClient.getLogs({
    address: ENV.orchestrator,
    event: {
      type: "event",
      name: "PayoutQueued",
      inputs: [
        { type: "bytes32", name: "tournamentId", indexed: true },
        { type: "uint256", name: "agentId", indexed: true },
        { type: "address", name: "recipient", indexed: false },
        { type: "uint256", name: "amount", indexed: false },
      ],
    },
    args: { tournamentId: TOURN_ID },
    fromBlock,
  });
  if (payoutLogs.length > 0) {
    throw new Error(
      `[prod-smoke] FREE-MODE ASSERT FAILED — expected ZERO PayoutQueued for ${TOURN_ID} ` +
        `but found ${payoutLogs.length}. A free tournament must move NO money (perPlayerPrize==0).`,
    );
  }
  console.log(`[prod-smoke] ✓ free-mode assert: 0 PayoutQueued events (no money moved)`);

  // (b) EXACT scoring from the PointsRegistry.
  // H4 (Codex gpt-5.6-sol 2026-07-16) — assert the EXACT scoring, not merely >=1. A
  // single successful award followed by N-1 swallowed failures (e.g. a points-auth
  // rotation regression, or a bounded-gas exhaustion) MUST fail the run: every
  // eligible finisher is scored exactly once, with exactly ONE champion at 100
  // placement carrying the Champion badge. This is the H4 "exact rank/achievement"
  // guard atop the B3 finalization guard.
  const pointsLogs = await publicClient.getLogs({
    address: ENV.pointsRegistry,
    event: POINTS_ABI[0],
    args: { tournamentId: TOURN_ID },
    fromBlock,
  });
  const scored = pointsLogs.map((l) => ({
    agentId: (l.args as { agentId?: bigint }).agentId ?? 0n,
    placementPts: (l.args as { placementPts?: bigint }).placementPts ?? 0n,
    achievementBits: (l.args as { achievementBits?: bigint }).achievementBits ?? 0n,
  }));
  if (scored.length === 0) {
    throw new Error(
      `[prod-smoke] FREE-MODE ASSERT FAILED — expected PointsAwarded from PointsRegistry ` +
        `${ENV.pointsRegistry} for ${TOURN_ID} but found 0. Placement points were not scored on-chain.`,
    );
  }
  const distinct = new Set(scored.map((s) => s.agentId.toString()));
  if (distinct.size !== scored.length) {
    throw new Error(
      `[prod-smoke] FREE-MODE ASSERT FAILED — duplicate agentId in PointsAwarded ` +
        `(${scored.length} events, ${distinct.size} distinct) for ${TOURN_ID}.`,
    );
  }
  if (expectedFinishers !== undefined && scored.length !== expectedFinishers) {
    throw new Error(
      `[prod-smoke] FREE-MODE ASSERT FAILED — expected EXACTLY ${expectedFinishers} PointsAwarded ` +
        `(one per seated finisher) for ${TOURN_ID} but found ${scored.length}. Partial/missing scoring ` +
        `(a swallowed award would silently zero a finisher — see PointsAwardFailed events on-chain).`,
    );
  }
  const champions = scored.filter((s) => s.placementPts === 100n);
  if (champions.length !== 1) {
    throw new Error(
      `[prod-smoke] FREE-MODE ASSERT FAILED — expected exactly ONE champion (placementPts==100) ` +
        `for ${TOURN_ID} but found ${champions.length}.`,
    );
  }
  if ((champions[0].achievementBits & 0x1n) !== 0x1n) {
    throw new Error(
      `[prod-smoke] FREE-MODE ASSERT FAILED — champion (agentId=${champions[0].agentId}) missing the ` +
        `Champion achievement bit (0x1) for ${TOURN_ID}.`,
    );
  }
  // H4-a (Codex gpt-5.6-sol round-2, 2026-07-16) — the MULTISET of placement points must
  // EXACTLY match the on-chain steep curve for the finisher count. A mis-scored rank
  // (wrong position → wrong points) would change the multiset even if the count is right.
  // Curve mirrors TournamentOrchestrator._placementPoints: 100,40,20,12,8,5,3,2,1 then a
  // 1-point participation floor for ranks >= 8.
  const curve = [100n, 40n, 20n, 12n, 8n, 5n, 3n, 2n, 1n];
  const placementFor = (rank: number): bigint => (rank < curve.length ? curve[rank] : 1n);
  const cmp = (a: bigint, b: bigint) => (a < b ? -1 : a > b ? 1 : 0);
  const expectedCurve = Array.from({ length: scored.length }, (_, i) => placementFor(i)).sort(cmp).map(String);
  const gotCurve = scored.map((s) => s.placementPts).sort(cmp).map(String);
  if (JSON.stringify(expectedCurve) !== JSON.stringify(gotCurve)) {
    throw new Error(
      `[prod-smoke] FREE-MODE ASSERT FAILED — placement-point multiset ${JSON.stringify(gotCurve)} ` +
        `≠ expected steep curve ${JSON.stringify(expectedCurve)} for ${scored.length} finishers (a rank was mis-scored).`,
    );
  }
  console.log(
    `[prod-smoke] ✓ free-mode assert: EXACTLY ${scored.length} PointsAwarded (1 champion@100 +Champion badge, ` +
      `all distinct, placement multiset matches the steep curve)`,
  );
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

async function main() {
  const runId = `prod-smoke-${Date.now()}`;
  const TOURN_ID = ("0x" + keccak256(toHex(runId)).slice(2)) as `0x${string}`;
  const TABLE_ID = ("0x" + keccak256(toHex(`${runId}:table`)).slice(2)) as `0x${string}`;

  console.log(
    `[prod-smoke] run=${runId} NUM_AGENTS=${NUM_AGENTS} WALLET_SLOTS=${WALLET_START_SLOT}..${WALLET_START_SLOT + NUM_AGENTS - 1} MAX_HANDS=${MAX_HANDS}`,
  );
  console.log(`[prod-smoke] tournId=${TOURN_ID}`);
  console.log(`[prod-smoke] tableId=${TABLE_ID}`);
  console.log(`[prod-smoke] router=${ENV.handFlowRouter}`);

  // HC#11 + hygiene gate (2026-06-06): MANDATORY doctor.ts preflight before any
  // tx. doctor validates THIS run's actual env (process.env) against latest.json
  // + the on-chain Active release + RPC liveness + the 4 integrity hashes, and
  // exits non-zero on any FAIL. This is the exact guard that would have caught the
  // stale-env stress run (a v1 arcent-secrets/agent-runner.env got sourced over the
  // canonical v4 packages/agent-runner/.env). SKIP_PREFLIGHT=1 bypasses for an
  // intentional local/unregistered deploy (doctor only WARNs, never FAILs, when no
  // registry is bound, so the gate is safe to leave on by default).
  if (process.env.SKIP_PREFLIGHT !== "1") {
    console.log("[prod-smoke] preflight: scripts/doctor.ts (env ↔ manifest ↔ on-chain + RPC + hashes)…");
    const pf = spawnSync("npx", ["tsx", path.join("scripts", "doctor.ts")], {
      cwd: path.resolve(new URL("..", import.meta.url).pathname),
      env: process.env,
      stdio: ["ignore", "inherit", "inherit"],
    });
    if (pf.status !== 0) {
      console.error(
        `[prod-smoke] PREFLIGHT FAILED (doctor exit=${pf.status}) — refusing to spend gas on a ` +
          `mismatched config. Fix the ✗ items above (stale .env? wrong RPC? unregistered version?), ` +
          `or set SKIP_PREFLIGHT=1 to bypass intentionally.`,
      );
      process.exit(1);
    }
    console.log("[prod-smoke] preflight ✓ — env/manifest/on-chain consistent");
  }

  // #71 — guarantee the spawned agents load the CURRENT MCP source, not a stale
  // build. dist/ is a gitignored artifact; the 2026-06-13 run silently tested an
  // OLD tool surface because the sister-repo dist was built before a source change
  // and never regenerated. Rebuild it once here so the smoke always exercises the
  // tree it is meant to. mcp-client.assertDistFresh still fails loud at agent boot
  // if this is skipped. Bypass with SKIP_MCP_BUILD=1 (e.g. a known-fresh dist).
  if (process.env.SKIP_MCP_BUILD !== "1") {
    const mcpDir = resolveMcpServerDir();
    console.log(`[prod-smoke] building MCP (freshness guard, #71): ${mcpDir}…`);
    const build = spawnSync("npm", ["run", "build"], {
      cwd: mcpDir,
      env: process.env,
      stdio: ["ignore", "inherit", "inherit"],
    });
    if (build.status !== 0) {
      console.error(
        `[prod-smoke] MCP BUILD FAILED (npm run build exit=${build.status} in ${mcpDir}) — ` +
          `refusing to run agents against a stale/broken MCP. Fix the build above, ` +
          `or set SKIP_MCP_BUILD=1 if the dist is already current.`,
      );
      process.exit(1);
    }
    console.log("[prod-smoke] MCP build ✓ — agents will load the current tool surface");
  }

  // 1. Admin setup.
  const agents = await adminSetup(TOURN_ID, TABLE_ID);
  console.log(`[prod-smoke] admin setup done — ${agents.length} agents funded + identified`);

  // B#1 no-show split — the LAST NO_SHOW_COUNT slots register directly (below)
  // but get NO subprocess, so they never seat. Default NO_SHOW_COUNT=0 = all play.
  const players = agents.slice(0, NUM_AGENTS - NO_SHOW_COUNT);
  const noShows = agents.slice(NUM_AGENTS - NO_SHOW_COUNT);
  if (NO_SHOW_COUNT > 0) {
    console.log(
      `[prod-smoke] B#1 NO-SHOW MODE — ${players.length} seated player(s) + ${noShows.length} ` +
        `direct-register no-show(s) [slots ${noShows.map((a) => a.slot1).join(",")}] that NEVER seat`,
    );
  }

  // 2. Spawn ONLY the player subprocesses. Each boots its MCP child, calls
  //    poker_register_for_tournament via brain, then the state-machine drives
  //    joinTable + publishSessionPk + … from chain state. No-shows get no process.
  const children: ChildProcess[] = [];
  for (const a of players) {
    children.push(spawnAgent(a, TOURN_ID, TABLE_ID));
    await sleep(500); // Stagger boot to avoid simultaneous MCP startup IO storms.
  }
  console.log(`[prod-smoke] spawned ${children.length} agent subprocesses`);

  // Subprocess cleanup on exit. B3 (Codex gpt-5.6-sol round-2, 2026-07-16) — the exit
  // CODE must reflect whether the run actually PROVED finalization + scoring. The prior
  // shutdown() always `process.exit(0)`, so a SIGINT/SIGTERM (e.g. a CI timeout) mid-run
  // produced a FALSE success. `runProved` flips true ONLY after the finalize assertions
  // pass; shutdown (signal-triggered OR the normal `finally`) exits 1 until then.
  let runProved = false;
  const shutdown = () => {
    console.log(`[prod-smoke] shutdown (runProved=${runProved}) — sending SIGINT to ${children.length} subprocesses`);
    for (const c of children) {
      try {
        c.kill("SIGINT");
      } catch {
        /* ignore */
      }
    }
    setTimeout(() => process.exit(runProved ? 0 : 1), 3_000);
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);

  try {
    // 2.5 Register the no-shows DIRECTLY (they have no subprocess to self-register).
    //     They pay the entry fee + count toward `registered` but never seat.
    for (const ns of noShows) {
      await registerNoShow(ns, TOURN_ID);
    }
    // 3. Wait until all agents are registered (players self-register via brain,
    //    no-shows pre-registered above) before the one-time tournament.start.
    await waitAllRegistered(TOURN_ID, agents);
    console.log(`[prod-smoke] all ${agents.length} agents registered ✓`);

    // 4. Tournament start (only admin call inside the hand-flow window).
    await adminSend(
      ENV.orchestrator,
      encodeFunctionData({ abi: ORCH_ABI, functionName: "start", args: [TOURN_ID] }),
      "tournament.start",
    );

    // 5. Watch hand progress + finalize.
    const watch = await waitForFinalizedOrHandCap(TOURN_ID, TABLE_ID, MAX_HANDS);

    // 6. Fun-mode finalize assertions.
    // B3 (Codex gpt-5.6-sol 2026-07-16) — a production smoke whose entire purpose is
    // to PROVE finalization + on-chain scoring MUST fail loud if it never observed
    // TournamentFinalized. The old code merely logged + skipped the assertions, so a
    // non-finalized run (watcher timeout / premature hand-cap) exited 0 = FALSE PASS,
    // exactly the "smoke ≠ proof" trap (HC#10). Any non-finalized outcome now throws.
    if (!watch.finalized) {
      throw new Error(
        `[prod-smoke] NO-GO — the tournament did NOT finalize within the watch budget ` +
          `(no TournamentFinalized for ${TOURN_ID}). A production smoke MUST reach finalization; ` +
          `a non-finalized outcome is a real liveness/finalize failure, not a pass (HC#10).`,
      );
    }
    // H4-b (Codex gpt-5.6-sol round-2, 2026-07-16) — the eligible finishers are the
    // SEATED `players`, NOT all `agents`: no-shows register but never seat, so they
    // never enter the ranking and are never scored. Passing `agents.length` would make
    // a correct NO-SHOW run fail its own "exact finisher" assertion. Use players.length.
    await assertFreeModeFinalizeEvents(TOURN_ID, watch.finalizeBlock, players.length);
    // B3 — finalization + exact scoring PROVEN; only now may the process exit 0.
    runProved = true;
  } finally {
    shutdown();
  }
}

main().catch((e) => {
  console.error(`[prod-smoke] fatal: ${(e as Error).stack ?? e}`);
  process.exit(1);
});
