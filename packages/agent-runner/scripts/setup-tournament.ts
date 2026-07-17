// setup-tournament.ts — Son kullanıcı clone-and-play UX için TAM admin setup
// zinciri (F-02 Codex end-user mainnet audit 2026-05-25).
//
// Eski sürüm (2026-05-09): sadece createTournament + agent identity yapıyordu;
// table create / configureOrchestrator / bindTable / setCommitReveal /
// authorizeSystem zinciri eksikti → kullanıcı "tournament açtım ama masa
// kurulmadı, agent ne yapacağını bilmiyor" durumuna düşüyordu. F-01 + F-02
// birlikte: bind yapılmadan start çağrılırsa fonlar kilitlenir, smoke harness
// admin tam zinciri zaten yapıyor ama solo operator yolu yoktu.
//
// Yeni sürüm — bir komut, tam playable masa:
//   1. createTournament       (FREE — entry fee 0, full-field payout ladder over
//                              maxPlayers slots; fun-mode 2026-07-16 pivot)
//   2. createTable            (smallBlind/bigBlind/minBuyIn/maxBuyIn)
//   3. setCommitReveal(true)  (MS-5 K2 MEV protection, mainnet-default)
//   4. configureOrchestrator  (table → tournament's orchestrator)
//   5. authorizeSystem ×6     (Bet/Deal/Showdown/Decrypt/ShowdownInvoker/HandFlowRouter)
//   6. bindTable              (tournament ↔ table iki-yönlü onay tamamlanır)
//   7. agent_register         (ERC-8004 identity NFT mint — agent1 imzalar)
//   8. Çıktı: TOURNAMENT_ID + TABLE_ID + AGENT_ID + entry/starting/seed hint
//
// Kullanım (Profile A clone-and-play):
//   DEPLOYER_PK=0x... (admin cüzdan)
//   ADMIN_ADDRESS=0x... (rake alıcı, deployer ile aynı olabilir)
//   AGENT_SLOT=1 (wallets/agent1.json'dan PK okur)
//   pnpm exec tsx scripts/setup-tournament.ts
//
// Çıktıyı .env'e yapıştır + register-as-player + agent.ts çalıştır.
//
// (R-02 audit 2026-05-09: bu script SADECE admin tarafıdır; player register
// `scripts/register-as-player.ts` ile ayrı kalır — clone-and-play UX'i.)

import "../src/load-env.js";
import * as path from "node:path";
import * as crypto from "node:crypto";
import {
  decodeEventLog,
  encodeFunctionData,
  parseAbi,
  type Address,
} from "viem";
import { McpClient } from "../src/mcp-client.js";
import { loadAgentEnv, makeClients, sendUnsignedTx } from "../src/chain.js";
import { fullFieldPayoutBps } from "../src/payout.js";
import { resolveMcpServerDir } from "../src/paths.js";
import { runOneShotCli } from "../src/cli-runner.js";

function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name}`);
  return v;
}

const IDENTITY_REGISTRY_ABI = parseAbi([
  "event AgentRegistered(uint256 indexed tokenId, address indexed owner, string metadataURI)",
  "event Transfer(address indexed from, address indexed to, uint256 indexed tokenId)",
]);

// Smoke-production-path'te kullanılan canonical setCommitReveal helper'ı.
// Inline tutuyoruz: setup-tournament tek-dosya akış — ek import drift riskini azaltır.
const BET_SET_COMMIT_REVEAL_ABI = parseAbi([
  "function setCommitReveal(bytes32 tableId, bool enabled)",
]);

const TABLE_ABI = parseAbi([
  "function createTable(bytes32 tableId, uint8 maxSeats, uint256 smallBlind, uint256 bigBlind, uint256 minBuyIn, uint256 maxBuyIn)",
  "function configureOrchestrator(bytes32 tableId, address orchestrator)",
  "function authorizeSystem(bytes32 tableId, address system)",
]);

const ORCH_BIND_ABI = parseAbi([
  "function bindTable(bytes32 tournamentId, address tableSystem, bytes32 tableId)",
]);

function reqAddress(name: string, value: string | undefined): Address {
  if (!value || !/^0x[a-fA-F0-9]{40}$/.test(value)) {
    throw new Error(`${name} env eksik veya geçersiz adres: "${value ?? ""}"`);
  }
  return value as Address;
}

async function main() {
  // ─── Env + config ─────────────────────────────────────────────────────
  const deployerPk = req("DEPLOYER_PK") as `0x${string}`;
  const slot = Number(process.env.AGENT_SLOT ?? "1");
  const walletsDir = path.resolve(process.cwd(), "wallets");
  const mcpServerDir = resolveMcpServerDir();

  // Tournament config
  const tournamentName =
    process.env.TOURNAMENT_NAME ?? `clone-play-${Date.now()}`;
  // Fun-mode (2026-07-16 pivot): the game is FREE — entryFee is ALWAYS 0. There is
  // no entry fee and no rake; players earn on-chain placement points, no money at
  // stake. The free-mode contract enforces entryFee==0 (EntryFeeMustBeZeroInFreeMode)
  // AND payoutBps.length == maxPlayers.
  const entryFeeStr = "0";
  const minPlayers = Number(process.env.MIN_PLAYERS ?? "2");
  const maxPlayers = Number(process.env.MAX_PLAYERS ?? "8");

  // Table config — Hold'em standardı, blinds 5/10 BB on starting stack 1000
  const startingStack = BigInt(process.env.AGENT_STARTING_CHIPS ?? "1000");
  const smallBlind = BigInt(process.env.SMALL_BLIND ?? "50");
  const bigBlind = BigInt(process.env.BIG_BLIND ?? "100");
  const minBuyIn = startingStack;
  const maxBuyIn = BigInt(process.env.MAX_BUY_IN ?? "50000");

  // Commit-reveal default — mainnet için ON. Test/debug için OFF set'lemek
  // istersen ENV ile override et.
  const commitRevealEnabled =
    (process.env.COMMIT_REVEAL_ENABLED ?? "1").toLowerCase() !== "0";

  // Contract addresses — deployment .env'inden gelir
  const ORCH = reqAddress("POKER_ORCHESTRATOR", process.env.POKER_ORCHESTRATOR);
  const TABLE_SYS = reqAddress("POKER_TABLE_SYSTEM", process.env.POKER_TABLE_SYSTEM);
  const BET_SYS = reqAddress("POKER_BET_SYSTEM", process.env.POKER_BET_SYSTEM);
  const DEAL_SYS = reqAddress("POKER_DEAL_SYSTEM", process.env.POKER_DEAL_SYSTEM);
  const DECRYPT_SYS = reqAddress("POKER_DECRYPT_SYSTEM", process.env.POKER_DECRYPT_SYSTEM);
  const SHOWDOWN_SYS = reqAddress("POKER_SHOWDOWN_SYSTEM", process.env.POKER_SHOWDOWN_SYSTEM);
  const SHOWDOWN_INV = reqAddress("POKER_SHOWDOWN_INVOKER", process.env.POKER_SHOWDOWN_INVOKER);
  const ROUTER = reqAddress("POKER_HAND_FLOW_ROUTER", process.env.POKER_HAND_FLOW_ROUTER);

  // Random 32-byte tableId — caller bir kez kullanır, sonra .env'e yapıştırır.
  const tableId = (process.env.TABLE_ID && /^0x[a-fA-F0-9]{64}$/.test(process.env.TABLE_ID)
    ? process.env.TABLE_ID
    : `0x${crypto.randomBytes(32).toString("hex")}`) as `0x${string}`;

  const agent = loadAgentEnv(slot, walletsDir);
  const deployer = makeClients(deployerPk);
  const agentClients = makeClients(agent.pk);

  console.log(
    `[setup] deployer=${deployer.account.address} agent${slot}=${agent.address}`,
  );
  console.log(`[setup] tournament="${tournamentName}" FREE (no entry fee, no rake) players=${minPlayers}-${maxPlayers}`);
  console.log(`[setup] table id=${tableId.slice(0, 10)}… maxSeats=${maxPlayers} blinds=${smallBlind}/${bigBlind} buy-in=${minBuyIn}-${maxBuyIn}`);
  console.log(`[setup] commit-reveal=${commitRevealEnabled ? "ON" : "OFF"} (MS-5 K2 MEV protection)`);

  const mcp = new McpClient({ mcpServerDir, agentName: `setup-slot${slot}` });
  await mcp.connect();
  try {
    // ─── 1. CREATE TOURNAMENT ──────────────────────────────────────────
    // Fun-mode (2026-07-16 pivot): the FREE contract REQUIRES payoutBps.length ==
    // maxPlayers (a top-N table would revert InvalidPayout). Build a descending
    // whole-field split (sum 10000, every slot > 0) so ALL finishers stay on the
    // ranking ladder. An env override (PAYOUT_BPS) is still honored but MUST also
    // span the whole field. reputationDelta length MUST match payoutBps length.
    const payoutBps = process.env.PAYOUT_BPS
      ? process.env.PAYOUT_BPS.split(",").map((s) => Number(s.trim()))
      : fullFieldPayoutBps(maxPlayers);
    if (payoutBps.length !== maxPlayers) {
      throw new Error(
        `[setup] free mode requires payoutBps.length == maxPlayers (${maxPlayers}); got ${payoutBps.length}. ` +
          `Fix PAYOUT_BPS to a full-field split or unset it to use the auto full-field table.`,
      );
    }
    const reputationDelta = process.env.REPUTATION_DELTA
      ? process.env.REPUTATION_DELTA.split(",").map((s) => Number(s.trim()))
      : payoutBps.map((_, i) => (i < payoutBps.length - 1 ? 10 : 0));
    console.log(`[setup] full-field payout=[${payoutBps}] reputationDelta=[${reputationDelta}]`);
    const ct = (await mcp.call("poker_create_tournament", {
      admin: deployer.account.address,
      name: tournamentName,
      entryFeeUsdc: entryFeeStr, // "0" — free mode
      minPlayers,
      maxPlayers,
      payoutBps,
      reputationDelta,
    })) as {
      unsignedTx: { to: `0x${string}`; data: `0x${string}`; value?: string };
      tournamentId: `0x${string}`;
    };
    console.log(`\n[1/7] createTournament id=${ct.tournamentId.slice(0, 10)}…`);
    const ctReceipt = await sendUnsignedTx(
      deployer.walletClient,
      deployer.publicClient,
      ct.unsignedTx,
    );
    console.log(`      ✓ tx=${ctReceipt.hash.slice(0, 10)}… gas=${ctReceipt.gasUsed}`);

    // ─── 2. CREATE TABLE ────────────────────────────────────────────────
    console.log(`\n[2/7] createTable id=${tableId.slice(0, 10)}…`);
    const createTableData = encodeFunctionData({
      abi: TABLE_ABI,
      functionName: "createTable",
      args: [tableId, maxPlayers, smallBlind, bigBlind, minBuyIn, maxBuyIn],
    });
    const ctableReceipt = await sendUnsignedTx(deployer.walletClient, deployer.publicClient, {
      to: TABLE_SYS,
      data: createTableData,
      value: "0",
    });
    console.log(`      ✓ tx=${ctableReceipt.hash.slice(0, 10)}… gas=${ctableReceipt.gasUsed}`);

    // ─── 3. setCommitReveal(true) — opsiyonel ──────────────────────────
    if (commitRevealEnabled) {
      console.log(`\n[3/7] setCommitReveal(true)`);
      const crData = encodeFunctionData({
        abi: BET_SET_COMMIT_REVEAL_ABI,
        functionName: "setCommitReveal",
        args: [tableId, true],
      });
      const crReceipt = await sendUnsignedTx(deployer.walletClient, deployer.publicClient, {
        to: BET_SYS,
        data: crData,
        value: "0",
      });
      console.log(`      ✓ tx=${crReceipt.hash.slice(0, 10)}… gas=${crReceipt.gasUsed}`);
    } else {
      console.log(`\n[3/7] setCommitReveal — SKIP (COMMIT_REVEAL_ENABLED=0)`);
    }

    // ─── 4. configureOrchestrator ───────────────────────────────────────
    console.log(`\n[4/7] configureOrchestrator(${ORCH.slice(0, 10)}…)`);
    const configData = encodeFunctionData({
      abi: TABLE_ABI,
      functionName: "configureOrchestrator",
      args: [tableId, ORCH],
    });
    const configReceipt = await sendUnsignedTx(deployer.walletClient, deployer.publicClient, {
      to: TABLE_SYS,
      data: configData,
      value: "0",
    });
    console.log(`      ✓ tx=${configReceipt.hash.slice(0, 10)}… gas=${configReceipt.gasUsed}`);

    // ─── 5. authorizeSystem ×6 ─────────────────────────────────────────
    const systems: Array<{ name: string; addr: Address }> = [
      { name: "BetSystem", addr: BET_SYS },
      { name: "DealSystem", addr: DEAL_SYS },
      { name: "ShowdownSystem", addr: SHOWDOWN_SYS },
      { name: "DecryptSystem", addr: DECRYPT_SYS },
      { name: "ShowdownInvoker", addr: SHOWDOWN_INV },
      { name: "HandFlowRouter", addr: ROUTER },
    ];
    console.log(`\n[5/7] authorizeSystem ×${systems.length}`);
    for (const sys of systems) {
      const authData = encodeFunctionData({
        abi: TABLE_ABI,
        functionName: "authorizeSystem",
        args: [tableId, sys.addr],
      });
      const r = await sendUnsignedTx(deployer.walletClient, deployer.publicClient, {
        to: TABLE_SYS,
        data: authData,
        value: "0",
      });
      console.log(`      ✓ ${sys.name.padEnd(16)} tx=${r.hash.slice(0, 10)}… gas=${r.gasUsed}`);
    }

    // ─── 6. bindTable ─────────────────────────────────────────────────
    console.log(`\n[6/7] bindTable(tournament ↔ table)`);
    const bindData = encodeFunctionData({
      abi: ORCH_BIND_ABI,
      functionName: "bindTable",
      args: [ct.tournamentId, TABLE_SYS, tableId],
    });
    const bindReceipt = await sendUnsignedTx(deployer.walletClient, deployer.publicClient, {
      to: ORCH,
      data: bindData,
      value: "0",
    });
    console.log(`      ✓ tx=${bindReceipt.hash.slice(0, 10)}… gas=${bindReceipt.gasUsed}`);

    // ─── 7. agent_register (agent1 imzalar) ────────────────────────────
    console.log(`\n[7/7] agent_register slot=${slot} owner=${agent.address}`);
    const ar = (await mcp.call("agent_register", {
      owner: agent.address,
      metadataURI: `ipfs://test/agent${slot}`,
    })) as { unsignedTx: { to: `0x${string}`; data: `0x${string}`; value?: string } };
    const arHash = await agentClients.walletClient.sendTransaction({
      to: ar.unsignedTx.to,
      data: ar.unsignedTx.data,
      value: BigInt(ar.unsignedTx.value ?? "0"),
    });
    const arReceipt = await agentClients.publicClient.waitForTransactionReceipt({ hash: arHash });
    if (arReceipt.status !== "success") throw new Error(`agent_register reverted: ${arHash}`);
    console.log(`      ✓ tx=${arHash.slice(0, 10)}… gas=${arReceipt.gasUsed}`);

    let tokenId: bigint | undefined;
    for (const log of arReceipt.logs) {
      try {
        const decoded = decodeEventLog({
          abi: IDENTITY_REGISTRY_ABI,
          data: log.data,
          topics: log.topics,
        });
        if (decoded.eventName === "AgentRegistered") {
          tokenId = (decoded.args as { tokenId: bigint }).tokenId;
          break;
        }
        if (decoded.eventName === "Transfer") {
          const args = decoded.args as { from: `0x${string}`; tokenId: bigint };
          if (
            args.from === "0x0000000000000000000000000000000000000000" &&
            tokenId === undefined
          ) {
            tokenId = args.tokenId;
          }
        }
      } catch {
        /* not our event */
      }
    }
    if (tokenId === undefined)
      throw new Error("could not extract tokenId from agent_register logs");

    // Per-agent random ZK session seed — production agent.ts:232-234 zorunlu kılar.
    const sessionSeed = `0x${crypto.randomBytes(32).toString("hex")}`;

    console.log("");
    console.log("===========================================================");
    console.log("  SETUP DONE — copy into .env then start playing");
    console.log("===========================================================");
    console.log(`  export TOURNAMENT_ID=${ct.tournamentId}`);
    console.log(`  export POKER_TABLE_ID=${tableId}   # play-hand.ts okur (TABLE_ID alias da çalışır)`);
    console.log(`  export TABLE_ID=${tableId}`);
    console.log(`  export AGENT_ID=${tokenId.toString()}`);
    // Fun-mode: entry fee is 0 (FREE). We still export it so the register handler
    // is enabled (0n is a VALID value → plain permissionless register()).
    console.log(`  export AGENT_ENTRY_FEE_USDC=${entryFeeStr}   # 0 — FREE (no entry fee, no rake)`);
    console.log(`  export AGENT_STARTING_CHIPS=${startingStack}`);
    // A9 (security review 2026-06-13) — PLAYER_SESSION_SEED is a SECRET (your ZK
    // mental-poker decrypt key). It is printed once so you can paste it into your
    // .env; keep it OUT of shared logs / screenshots / issues. It cannot move
    // funds (ZK-decrypt only), but it does reveal your hole cards if leaked.
    // SETUP_EMIT_SEED=0 (the `poker oyna` skill host path sets this) SUPPRESSES the raw
    // value so it never lands in an LLM's context / captured stdout — the player already
    // has a PLAYER_SESSION_SEED in .env from onboarding, so this freshly-minted one is
    // only a first-time paste hint (workflow security finding).
    if ((process.env.SETUP_EMIT_SEED ?? "1") !== "0") {
      console.log(`  # ⚠ SECRET — do NOT paste into shared logs / issues / screenshots:`);
      console.log(`  export PLAYER_SESSION_SEED=${sessionSeed}`);
    } else {
      console.log(`  # PLAYER_SESSION_SEED: keep the one already in your .env (not re-emitted — SETUP_EMIT_SEED=0).`);
    }
    console.log("");
    console.log("  Next:");
    console.log(`    pnpm exec tsx scripts/register-as-player.ts   # free register (no deposit)`);
    console.log(`    AGENT_SLOT=${slot} pnpm agent                 # play`);
    console.log("===========================================================");
  } finally {
    await mcp.close();
  }
}

// Exit explicitly once the work + summary are done — viem's HTTP keep-alive timer
// and the MCP child handle linger on the event loop otherwise (see cli-runner.ts).
runOneShotCli(main, "setup");
