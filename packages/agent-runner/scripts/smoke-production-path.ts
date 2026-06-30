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
  ARC_TESTNET,
} from "../src/arc-chain-config.js";
import { sendUnsignedTx, makeClients } from "../src/arc-tx.js";
import {
  randomEip3009Nonce,
  signReceiveWithAuthorization,
} from "../src/eip3009.js";
import { encodeSetCommitReveal } from "../src/commit-reveal-setup.js";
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
const MAX_HANDS = Number(process.env.MAX_HANDS ?? 3);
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
  // B#1 no-show proof — direct EIP-3009 register of a registrant that never seats.
  "function registerWithAuthorization(bytes32 tournamentId, uint256 agentId, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce, uint8 v, bytes32 r, bytes32 s)",
  "function tournamentSummary(bytes32) view returns (uint8 phase, uint8 minPlayers, uint8 maxPlayers, uint8 registered)",
  "event TournamentFinalized(bytes32 indexed tournamentId, uint256[] ranking)",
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

// Brain MCP poker_register_for_tournament default = "1.00" USDC entryFeeUsdc
// when caller omits the arg. The production prompt doesn't teach the brain to
// pass a specific fee → setup MUST use the MCP default or the 3-step
// (transfer + depositFor + register) chain reverts on amount mismatch.
const ENTRY_FEE_USDC = parseUnits("1.0", 6);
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
// 1 USDC entry × 4 agents → 4 USDC. Default 10 USDC per agent buffer for gas +
// multiple retry attempts (smoke parity). Env-configurable (MIN_AGENT_USDC, in
// whole USDC) so resource-constrained runs — e.g. several CONCURRENT tournaments
// sharing the 8-wallet bankroll (stress test #47) — can lower the per-agent
// target. Arc gas is sub-cent, so 6 USDC (1 entry + ~5 gas) is ample for a run.
const MIN_AGENT_USDC = parseUnits(process.env.MIN_AGENT_USDC ?? "10", 6);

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
  // 0. USDC leak top-up (mirror smoke preflight).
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
  const requiredHeadroom = ENTRY_FEE_USDC * BigInt(NUM_AGENTS);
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
  // 2026-05-25 drift fix — kontrat kuralı line 441: `payoutBps.length == reputationDelta.length`.
  // Önceki kod NUM_AGENTS=8 için payoutBps=8 element üretiyor ama escalation hep 4 → InvalidPayout revert.
  // Payout MUST satisfy the contract: length <= maxPlayers (= NUM_AGENTS), sum ==
  // 10000, every slot > 0, and reputationDelta.length == payoutBps.length —
  // else createTournament reverts InvalidPayout. The old fixed top-4
  // [4000,3000,2000,1000] only worked for NUM_AGENTS>=4; NUM_AGENTS=2/3 reverted
  // (length 4 > maxPlayers). Stress test #47 (2026-06-14) caught this. Dynamic
  // top-min(N,4) split so the smoke supports the full 2..8 range it validates.
  const PAYOUT_TABLE: Record<number, number[]> = {
    2: [6000, 4000],
    3: [5000, 3000, 2000],
  };
  const payoutBps: number[] = PAYOUT_TABLE[NUM_AGENTS] ?? [4000, 3000, 2000, 1000];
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
  // 2026-05-24 (Codex verdict B): state-machine owns register via EIP-3009
  // registerWithAuthorization. Subprocess needs entry fee + chain id to build
  // the typed-data domain. ENTRY_FEE_USDC matches the createTournament value.
  env.AGENT_ENTRY_FEE_USDC = ENTRY_FEE_USDC.toString();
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
 * B#1 no-show proof — register an agent DIRECTLY (EIP-3009) without ever
 * spawning its subprocess, so it pays the entry fee + counts toward `registered`
 * but never takes a seat. Mirrors register-as-player.ts's atomic register path,
 * signed with the no-show's OWN wallet (parent holds the PK only for this setup
 * tx, exactly like the agent funding above).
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
  const auth = await signReceiveWithAuthorization({
    walletClient: ns.walletClient,
    publicClient,
    token: ENV.usdc,
    chainId: ARC_TESTNET.id,
    from: spec.addr,
    to: ENV.orchestrator,
    value: ENTRY_FEE_USDC,
    validBefore: BigInt(Math.floor(Date.now() / 1000) + 3600),
    nonce: randomEip3009Nonce(),
  });
  const tx = await ns.walletClient.sendTransaction({
    to: ENV.orchestrator,
    data: encodeFunctionData({
      abi: ORCH_ABI,
      functionName: "registerWithAuthorization",
      args: [
        TOURN_ID,
        spec.agentId,
        auth.value,
        auth.validAfter,
        auth.validBefore,
        auth.nonce,
        auth.v,
        auth.r,
        auth.s,
      ],
    }),
    gas: 600_000n,
  });
  const r = await publicClient.waitForTransactionReceipt({ hash: tx });
  if (r.status !== "success") {
    throw new Error(`[prod-smoke] no-show slot${spec.slot1} register revert: ${tx}`);
  }
  console.log(
    `[prod-smoke] no-show slot${spec.slot1} (agentId=${spec.agentId}) DIRECT-registered — NEVER seats (tx=${tx})`,
  );
}

async function waitForFinalizedOrHandCap(
  TOURN_ID: `0x${string}`,
  TABLE_ID: `0x${string}`,
  maxHands: number,
): Promise<void> {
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
      if (tbl.handNumber > BigInt(maxHands)) {
        console.log(`[prod-smoke] handNumber=${tbl.handNumber} exceeded MAX_HANDS=${maxHands} — exit`);
        return;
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
        console.log(`[prod-smoke] ✓ TournamentFinalized — exit`);
        return;
      }
    } catch {
      /* getLogs may be transient */
    }
    await sleep(10_000);
  }
  console.log(`[prod-smoke] watcher timeout (${maxHands} hands * 10 min)`);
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

  // Subprocess cleanup on exit.
  const shutdown = () => {
    console.log(`[prod-smoke] shutdown — sending SIGINT to ${children.length} subprocesses`);
    for (const c of children) {
      try {
        c.kill("SIGINT");
      } catch {
        /* ignore */
      }
    }
    setTimeout(() => process.exit(0), 3_000);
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
    await waitForFinalizedOrHandCap(TOURN_ID, TABLE_ID, MAX_HANDS);
  } finally {
    shutdown();
  }
}

main().catch((e) => {
  console.error(`[prod-smoke] fatal: ${(e as Error).stack ?? e}`);
  process.exit(1);
});
