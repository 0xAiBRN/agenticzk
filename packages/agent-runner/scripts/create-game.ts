// create-game.ts — "agenticzk oyna → KUR" tek-cüzdan, izinsiz oyun kurma.
//
// setup-tournament.ts'in operatör (DEPLOYER_PK + AGENT_SLOT + wallets/) varyantının
// AKSİNE: burada TEK cüzdan (PLAYER_PK) hem masayı kurar hem de oynar
// ("kuran kişi de oynar" — Sahip 2026-06-30 vizyonu). Kontrat erişim kontrolü bunu
// izinsiz kılar: createTournament/createTable `external` (owner-only DEĞİL, çağıran
// creator/admin olur), authorizeSystem/configureOrchestrator/bindTable masanın
// admin'ine (= kuran cüzdan) ve turnuva creator'ına açık. Yani normal bir kullanıcı
// kendi cüzdanıyla oyun kurar — merkezî operatör/deployer YOK (HC#3 sıfır-sunucu).
//
// Bu script SADECE masa-bringup zincirini yapar; identity NFT mint + oyuncu register
// + self-start hepsi play-hand.ts'e bırakılır (kuran kişi sonra `agenticzk oyna`
// akışında motoru boot eder — motor register-eip3009'u idempotent çağırır).
//
//   1. createTournament   (FREE — entry fee 0, full-field payout ladder over
//                          maxPlayers slots; fun-mode 2026-07-16 pivot)
//   2. createTable        (PLAYER admin olur; blinds/buy-in chip cinsinden sabit default)
//   3. setCommitReveal    (MS-5 K2 MEV koruması, mainnet-default ON)
//   4. configureOrchestrator
//   5. authorizeSystem ×6
//   6. bindTable          (turnuva ↔ masa iki-yönlü onay)
//   7. .env'e TOURNAMENT_ID + POKER_TABLE_ID yaz + ekranda göster
//
// Girdi (env — `kur.sh` doldurur):
//   GAME_MAX_PLAYERS      (2-9; default 6)
//   GAME_MIN_PLAYERS      (2..maxPlayers; default 2)
//   GAME_NAME             (default agenticzk-<ts>)
//   GAME_REG_WINDOW_SEC   (kayıt penceresi sn; MCP default 86400)
// PLAYER_PK .env'den okunur, ASLA CLI'a geçmez / basılmaz.

import "../src/load-env.js";
import * as fs from "node:fs";
import * as path from "node:path";
import * as crypto from "node:crypto";
import { spawnSync } from "node:child_process";
import { encodeFunctionData, parseAbi, type Address } from "viem";
import { McpClient } from "../src/mcp-client.js";
import { makeClients, sendUnsignedTx } from "../src/chain.js";
import { buildAllowedTargets, buildTokenTargets } from "../src/tx-whitelist.js";
import { fullFieldPayoutBps } from "../src/payout.js";
import { upsertEnvContent } from "../src/release-keyvalues.js";
import { resolveMcpServerDir } from "../src/paths.js";
import { runOneShotCli } from "../src/cli-runner.js";

function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name}`);
  return v;
}
function reqAddress(name: string): Address {
  const v = process.env[name];
  if (!v || !/^0x[a-fA-F0-9]{40}$/.test(v)) {
    throw new Error(`${name} env eksik veya geçersiz adres: "${v ?? ""}"`);
  }
  return v as Address;
}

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

// .env upsert: reuse the CANONICAL helper (src/release-keyvalues.ts) instead of a
// local copy — it matches EVERY occurrence (mg flag), because dotenv keeps the LAST
// duplicate, so a first-only replace would leave a stale trailing duplicate that
// silently wins at load (Codex/workflow review 2026-06-30; the host/join flow has
// users paste ids into .env, so a manual-edit duplicate is plausible). Only PUBLIC
// ids are written — PK is never touched.

async function main() {
  // ─── wallet + config ───────────────────────────────────────────────────────
  const playerPk = req("PLAYER_PK") as `0x${string}`;
  const mcpServerDir = resolveMcpServerDir();
  const envPath = path.resolve(process.cwd(), ".env");

  // Fun-mode (2026-07-16 pivot): oyun BEDAVA — giriş ücreti HER ZAMAN 0. Para yok,
  // rake yok; oyuncular on-chain sıralama puanı kazanır. Free-mode kontratı
  // entryFee==0 (EntryFeeMustBeZeroInFreeMode) VE payoutBps.length == maxPlayers
  // zorunlu kılar.
  const entryFeeStr = "0";
  const maxPlayers = Number(process.env.GAME_MAX_PLAYERS ?? "6");
  const minPlayers = Number(process.env.GAME_MIN_PLAYERS ?? "2");
  const gameName = process.env.GAME_NAME ?? `agenticzk-${Date.now()}`;
  const regWindowSec = process.env.GAME_REG_WINDOW_SEC
    ? Number(process.env.GAME_REG_WINDOW_SEC)
    : undefined;

  if (!Number.isInteger(maxPlayers) || maxPlayers < 2 || maxPlayers > 9)
    throw new Error(`GAME_MAX_PLAYERS 2-9 olmalı (geldi: ${process.env.GAME_MAX_PLAYERS})`);
  if (!Number.isInteger(minPlayers) || minPlayers < 2 || minPlayers > maxPlayers)
    throw new Error(`GAME_MIN_PLAYERS 2..maxPlayers olmalı (geldi: ${process.env.GAME_MIN_PLAYERS})`);

  // Free-mode payout: length == maxPlayers ZORUNLU (top-N tablo InvalidPayout ile
  // revert eder). Azalan tam-alan split (toplam 10000, her slot > 0) — böylece TÜM
  // bitirenler sıralama merdiveninde kalır (para değil, sadece ranking şekli).
  // reputationDelta uzunluğu payoutBps ile EŞİT olmalı.
  const payoutBps = fullFieldPayoutBps(maxPlayers);
  const reputationDelta = payoutBps.map((_, i) => (i < payoutBps.length - 1 ? 10 : 0));

  // Table — chip cinsinden (USDC değil); Hold'em standardı, setup-tournament ile aynı.
  const startingStack = BigInt(process.env.AGENT_STARTING_CHIPS ?? "1000");
  const smallBlind = BigInt(process.env.SMALL_BLIND ?? "50");
  const bigBlind = BigInt(process.env.BIG_BLIND ?? "100");
  const minBuyIn = startingStack;
  const maxBuyIn = BigInt(process.env.MAX_BUY_IN ?? "50000");
  const commitRevealEnabled = (process.env.COMMIT_REVEAL_ENABLED ?? "1").toLowerCase() !== "0";

  const ORCH = reqAddress("POKER_ORCHESTRATOR");
  const TABLE_SYS = reqAddress("POKER_TABLE_SYSTEM");
  const BET_SYS = reqAddress("POKER_BET_SYSTEM");
  const DEAL_SYS = reqAddress("POKER_DEAL_SYSTEM");
  const DECRYPT_SYS = reqAddress("POKER_DECRYPT_SYSTEM");
  const SHOWDOWN_SYS = reqAddress("POKER_SHOWDOWN_SYSTEM");
  const SHOWDOWN_INV = reqAddress("POKER_SHOWDOWN_INVOKER");
  const ROUTER = reqAddress("POKER_HAND_FLOW_ROUTER");

  const tableId = `0x${crypto.randomBytes(32).toString("hex")}` as `0x${string}`;

  // #106-4 — HOST-path boot PREFLIGHT (parity with play-hand.ts / agent.ts). Without it,
  // a RETURNING host on a STALE .env (addresses from before a redeploy) hits a cryptic
  // createTournament estimateGas revert instead of doctor's clear "env ≠ manifest → run
  // pnpm sync:runtime-env" guidance. doctor is read-only (idempotent) + fail-loud; it runs
  // env↔latest.json↔on-chain + RPC + integrity hashes. SKIP_PREFLIGHT=1 bypasses for an
  // intentional local/unregistered deploy. Local tsx binary, not `npx` (no network fetch).
  if (process.env.SKIP_PREFLIGHT !== "1") {
    const tsxBin = fs.existsSync("node_modules/.bin/tsx") ? "node_modules/.bin/tsx"
      : fs.existsSync("../../node_modules/.bin/tsx") ? "../../node_modules/.bin/tsx" : "npx";
    const tsxArgs = tsxBin === "npx" ? ["tsx", "scripts/doctor.ts"] : ["scripts/doctor.ts"];
    const pf = spawnSync(tsxBin, tsxArgs, { cwd: process.cwd(), env: process.env, stdio: ["ignore", "inherit", "inherit"] });
    if (pf.status !== 0) {
      throw new Error(
        `create-game PREFLIGHT FAILED (doctor exit=${pf.status}) — refusing to host against a ` +
          `stale / mismatched deploy. Fix the ✗ items above (stale .env? run pnpm sync:runtime-env; ` +
          `stale MCP? run scripts/onboard.sh), or set SKIP_PREFLIGHT=1 to bypass intentionally.`,
      );
    }
  }

  const me = makeClients(playerPk);

  // Signer-boundary (HC#11 tx-whitelist): every tx we sign must target a canonical
  // POKER_* contract with zero native value AND, if that target is the USDC token,
  // pass the ERC-20 calldata guard. buildAllowedTargets() INCLUDES USDC_ADDRESS, so
  // allowedTargets alone does NOT stop a poisoned MCP result of the form
  // {to: USDC, data: transfer(attacker, balance)} — it would be a whitelisted target
  // with value 0 (Codex NO-GO blocker, 2026-06-30). tokenTargets + maxTokenAmount:0n
  // close that: any tx whose `to` is USDC must pass assertSafeTokenCalldata, and a
  // 0 ceiling rejects every transfer/approve. create-game never legitimately moves a
  // token (it only wires contracts), so 0 is correct — same guard play-hand uses.
  const allowedTargets = buildAllowedTargets({ env: process.env });
  if (allowedTargets.size === 0) throw new Error("no POKER_* addresses in env — check .env / onboard.sh");
  const tokenTargets = buildTokenTargets({ env: process.env });
  const send = (u: { to: `0x${string}`; data: `0x${string}`; value?: string }) =>
    sendUnsignedTx(me.walletClient, me.publicClient, u, {
      allowedTargets, tokenTargets, maxValueWei: 0n, maxTokenAmount: 0n,
    });

  console.log(`[kur] creator+player = ${me.account.address}  (tek cüzdan — kuran kişi de oynar)`);
  console.log(`[kur] "${gameName}"  BEDAVA (giriş ücreti yok, rake yok)  oyuncu=${minPlayers}-${maxPlayers}`);
  console.log(`[kur] masa id=${tableId.slice(0, 12)}…  blinds=${smallBlind}/${bigBlind}  buy-in=${minBuyIn}-${maxBuyIn}  commit-reveal=${commitRevealEnabled ? "ON" : "OFF"}`);

  const mcp = new McpClient({ mcpServerDir, agentName: "create-game" });
  await mcp.connect();
  try {
    // ─── 1. createTournament (token=USDC MCP default) ─────────────────────────
    console.log(`\n[1/6] createTournament…`);
    const ct = (await mcp.call("poker_create_tournament", {
      admin: me.account.address,
      name: gameName,
      entryFeeUsdc: entryFeeStr, // "0" — free mode
      minPlayers,
      maxPlayers,
      payoutBps,
      reputationDelta,
      ...(regWindowSec ? { registrationWindowSec: regWindowSec } : {}),
    })) as { unsignedTx: { to: `0x${string}`; data: `0x${string}`; value?: string }; tournamentId: `0x${string}` };
    // This MCP-returned calldata is the ONLY externally-sourced tx — pin it to the
    // orchestrator + zero value before signing (defense-in-depth on top of the token
    // guard above; a poisoned result can't redirect the signature).
    if (ct.unsignedTx.to.toLowerCase() !== ORCH.toLowerCase())
      throw new Error(`createTournament tx target ${ct.unsignedTx.to} != orchestrator ${ORCH} — refusing to sign (poisoned MCP result?)`);
    if (ct.unsignedTx.value && BigInt(ct.unsignedTx.value) !== 0n)
      throw new Error(`createTournament tx carries value ${ct.unsignedTx.value} — refusing to sign`);
    const ctR = await send(ct.unsignedTx);
    console.log(`      ✓ id=${ct.tournamentId.slice(0, 12)}…  tx=${ctR.hash.slice(0, 10)}…  gas=${ctR.gasUsed}`);
    // Print the FULL ids now (Codex #3): the tournament already exists on-chain — if a
    // later wiring tx reverts, the user still has both ids in the log to recover with.
    console.log(`      TOURNAMENT_ID=${ct.tournamentId}`);
    console.log(`      POKER_TABLE_ID=${tableId}`);

    // ─── 2. createTable (PLAYER admin olur) ──────────────────────────────────
    console.log(`\n[2/6] createTable…`);
    const ctableR = await send({
      to: TABLE_SYS,
      data: encodeFunctionData({ abi: TABLE_ABI, functionName: "createTable", args: [tableId, maxPlayers, smallBlind, bigBlind, minBuyIn, maxBuyIn] }),
      value: "0",
    });
    console.log(`      ✓ tx=${ctableR.hash.slice(0, 10)}…  gas=${ctableR.gasUsed}`);

    // ─── 3. setCommitReveal(true) ────────────────────────────────────────────
    if (commitRevealEnabled) {
      console.log(`\n[3/6] setCommitReveal(true)`);
      const crR = await send({
        to: BET_SYS,
        data: encodeFunctionData({ abi: BET_SET_COMMIT_REVEAL_ABI, functionName: "setCommitReveal", args: [tableId, true] }),
        value: "0",
      });
      console.log(`      ✓ tx=${crR.hash.slice(0, 10)}…  gas=${crR.gasUsed}`);
    } else {
      console.log(`\n[3/6] setCommitReveal — SKIP (COMMIT_REVEAL_ENABLED=0)`);
    }

    // ─── 4. configureOrchestrator ────────────────────────────────────────────
    console.log(`\n[4/6] configureOrchestrator`);
    const cfgR = await send({
      to: TABLE_SYS,
      data: encodeFunctionData({ abi: TABLE_ABI, functionName: "configureOrchestrator", args: [tableId, ORCH] }),
      value: "0",
    });
    console.log(`      ✓ tx=${cfgR.hash.slice(0, 10)}…  gas=${cfgR.gasUsed}`);

    // ─── 5. authorizeSystem ×6 ───────────────────────────────────────────────
    const systems: Array<{ name: string; addr: Address }> = [
      { name: "BetSystem", addr: BET_SYS },
      { name: "DealSystem", addr: DEAL_SYS },
      { name: "ShowdownSystem", addr: SHOWDOWN_SYS },
      { name: "DecryptSystem", addr: DECRYPT_SYS },
      { name: "ShowdownInvoker", addr: SHOWDOWN_INV },
      { name: "HandFlowRouter", addr: ROUTER },
    ];
    console.log(`\n[5/6] authorizeSystem ×${systems.length}`);
    for (const sys of systems) {
      const r = await send({
        to: TABLE_SYS,
        data: encodeFunctionData({ abi: TABLE_ABI, functionName: "authorizeSystem", args: [tableId, sys.addr] }),
        value: "0",
      });
      console.log(`      ✓ ${sys.name.padEnd(16)} tx=${r.hash.slice(0, 10)}…  gas=${r.gasUsed}`);
    }

    // ─── 6. bindTable ────────────────────────────────────────────────────────
    console.log(`\n[6/6] bindTable (turnuva ↔ masa)`);
    const bindR = await send({
      to: ORCH,
      data: encodeFunctionData({ abi: ORCH_BIND_ABI, functionName: "bindTable", args: [ct.tournamentId, TABLE_SYS, tableId] }),
      value: "0",
    });
    console.log(`      ✓ tx=${bindR.hash.slice(0, 10)}…  gas=${bindR.gasUsed}`);

    // ─── .env'e yaz (PUBLIC ID'ler) — kanonik helper, mg-flag, $-safe ─────────
    const envContent = fs.existsSync(envPath) ? fs.readFileSync(envPath, "utf8") : "";
    const [newEnv] = upsertEnvContent(
      envContent,
      { TOURNAMENT_ID: ct.tournamentId, POKER_TABLE_ID: tableId, TABLE_ID: tableId },
      { append: true },
    );
    fs.writeFileSync(envPath, newEnv);

    console.log("");
    console.log("===========================================================");
    console.log("  OYUN KURULDU ✓  (.env güncellendi)");
    console.log("===========================================================");
    console.log(`  TOURNAMENT_ID = ${ct.tournamentId}`);
    console.log(`  POKER_TABLE_ID = ${tableId}`);
    console.log(`  BEDAVA (giriş ücreti yok, rake yok) · oyuncu=${minPlayers}-${maxPlayers}`);
    console.log("");
    console.log("  Arkadaşların bu TOURNAMENT_ID ile katılabilir (açık oyun olarak da taranır).");
    console.log("  Sen de bu masada oynayacaksın. 'agenticzk oyna' akışı motoru SENİN için");
    console.log("  başlatır (Claude beyin olur). Elle başlatmak istersen — beyin modunu açan");
    console.log("  wrapper'ı kullan (düz play-hand.ts beyni bağlamaz):");
    console.log("    bash packages/agent-runner/scripts/poker-brain.sh   # POKER_BRAIN=external + self-start");
    console.log("===========================================================");

    // Makine-okunur özet (skill bunu parse eder) — PK/secret YOK.
    console.log(`AGENTICZK_TOURNAMENT_ID=${ct.tournamentId}`);
    console.log(`AGENTICZK_TABLE_ID=${tableId}`);
  } catch (e) {
    // Partial-failure (Codex #3): a mid-chain tx reverted. The tournament may already
    // exist on-chain (TOURNAMENT_ID/POKER_TABLE_ID printed above) but the table is not
    // fully wired, so it is UNPLAYABLE. No entry fee was deposited — only gas was spent —
    // and the half-made tournament is permissionlessly cancellable after its registration
    // deadline (full refund). Recovery = host a fresh one. Fail loud (HC#9), then re-throw.
    console.error(`\n✗ Oyun kurma yarıda kesildi: ${e instanceof Error ? e.message : String(e)}`);
    console.error(`  Yukarıdaki TOURNAMENT_ID oluşmuş olabilir ama masa wiring'i tamamlanmadı → oynanamaz.`);
    console.error(`  Sadece gas harcandı; giriş ücreti yatmadı. Bu turnuva kayıt süresi dolunca izinsiz iptal + iade edilir.`);
    console.error(`  Çözüm: 'agenticzk oyna' → kur ile yeni temiz bir oyun kur.`);
    throw e;
  } finally {
    await mcp.close();
  }
}

runOneShotCli(main, "create-game");
