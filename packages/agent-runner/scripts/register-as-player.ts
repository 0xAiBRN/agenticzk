// 2026-05-10 — clone-and-play tek-akış (yeni geliştirici için, USDC-only)
//
// Faz 3 vizyonu: "klone et + kendi PK'nı agent'ına ver + oyna". Bu script
// tek seferde aşağıdaki adımları idempotent çalıştırır (zaten yapılmış adım
// atlanır):
//
//   1. Identity NFT mint (ERC-8004) — eğer cüzdan henüz NFT'ye sahip değilse
//   2. Tournament register — EIP-3009 atomic `registerWithAuthorization`
//      (mainnet-safe path: msg.sender=orch enforce + from-bound signature +
//      one-shot nonce — operasyonel race window kapalı)
//
// 2026-05-10 vision change — CHIP entry token + ReputationMultiplier bind
// path'i kaldırıldı. Tek entry token = USDC. Eski CHIP-era script git
// history'de korunur (önceki sürümler).
//
// Önkoşullar:
//   - .env içinde PLAYER_PK + TOURNAMENT_ID + kontrat adresleri dolu
//   - PLAYER cüzdanı USDC fund'lı (faucet.circle.com'dan ≥1 USDC — entry fee
//     için. Rake finalize'da alınır (kayıt anında değil), buffer x5-10
//     yine önerilir Arc Bug 3 nedeniyle)
//
// Kullanım:
//   cd packages/agent-runner
//   pnpm exec tsx scripts/register-as-player.ts
//
// Sonra agent.ts ile oyna:
//   AGENT_SLOT=1 AGENT_ID=<print'ten> pnpm exec tsx src/agent.ts

import "../src/load-env.js"; // canonical-first env load (rank1) — handles all .env files
import {
  encodeFunctionData,
  parseAbi,
  decodeEventLog,
  type Hex,
} from "viem";
import { makeClients, ARC_TESTNET } from "../src/chain.js";
import { signReceiveWithAuthorization, randomEip3009Nonce } from "../src/eip3009.js";
import { runOneShotCli } from "../src/cli-runner.js";
import { assertRegistrationOpen } from "../src/tournament-phase.js";

function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name} (.env veya .mcp.json)`);
  return v;
}

// ────────────────────────────────────────────────────────────────────────────
// ABIs
// ────────────────────────────────────────────────────────────────────────────

const IDENTITY_ABI = parseAbi([
  "function register(string metadataURI) returns (uint256)",
  "function ownerOf(uint256 tokenId) view returns (address)",
  "event Transfer(address indexed from, address indexed to, uint256 indexed tokenId)",
  "event AgentRegistered(uint256 indexed tokenId, address indexed owner, string metadataURI)",
]);

const USDC_ABI = parseAbi([
  "function balanceOf(address) view returns (uint256)",
]);

const ORCH_ABI = parseAbi([
  "function tournamentOf(bytes32) view returns (address creator, address token, uint256 entryFee, uint8 minPlayers, uint8 maxPlayers, uint8 registered, uint8 phase, uint64 registrationDeadline)",
  "function isOwnerRegistered(bytes32, address) view returns (bool)",
  "function registerWithAuthorization(bytes32 tournamentId, uint256 agentId, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce, uint8 v, bytes32 r, bytes32 s) external",
  // Fun-mode (2026-07-16 pivot): FREE tournament (entryFee==0) → plain
  // permissionless register (no EIP-3009, no USDC).
  "function register(bytes32 tournamentId, uint256 agentId) external",
]);

// ────────────────────────────────────────────────────────────────────────────
// Main
// ────────────────────────────────────────────────────────────────────────────

async function main() {
  const PLAYER_PK = req("PLAYER_PK") as Hex;
  const TOURNAMENT_ID = req("TOURNAMENT_ID") as `0x${string}`;
  const USDC = req("USDC_ADDRESS") as `0x${string}`;
  const ORCH = req("POKER_ORCHESTRATOR") as `0x${string}`;
  const IDENTITY = req("IDENTITY_REGISTRY") as `0x${string}`;
  const METADATA_URI = process.env.AGENT_METADATA_URI ?? `ipfs://agenticzk-agent/${Date.now()}`;

  const { account, walletClient, publicClient } = makeClients(PLAYER_PK);
  const me = account.address;

  console.log("================================================================");
  console.log(" agenticzk — register-as-player (clone-and-play, USDC-only)");
  console.log("================================================================");
  console.log(`  player addr   : ${me}`);
  console.log(`  tournamentId  : ${TOURNAMENT_ID}`);
  console.log("");

  // ── 0. Tournament info çek (token + entryFee + phase doğrula) ───────────
  const t = (await publicClient.readContract({
    address: ORCH,
    abi: ORCH_ABI,
    functionName: "tournamentOf",
    args: [TOURNAMENT_ID],
  })) as [`0x${string}`, `0x${string}`, bigint, number, number, number, number, bigint];
  const [creator, tokenAddr, entryFee, , maxPlayers, registered, phase] = t;
  if (creator === "0x0000000000000000000000000000000000000000") {
    throw new Error(
      `Tournament ${TOURNAMENT_ID} not found on orchestrator ${ORCH} (creator=0).\n` +
        `  Most common cause: a STALE contract address. After a redeploy the orchestrator\n` +
        `  moves; re-copy .env.example (it is regenerated from the live deployment) or check\n` +
        `  docs/DEPLOYMENT.md for the current POKER_ORCHESTRATOR. Second cause: a wrong/typo'd\n` +
        `  TOURNAMENT_ID, or the tournament was never created on THIS orchestrator.`,
    );
  }
  // Registering == 1 (NOT 0 — Draft is 0). See tournament-phase.ts.
  assertRegistrationOpen(phase, "kayıt");
  if (registered >= maxPlayers) {
    throw new Error(`Tournament dolu (${registered}/${maxPlayers}).`);
  }
  // Fun-mode (2026-07-16 pivot): FREE tournament (entryFee==0) → hiçbir token
  // hareket etmez, o yüzden USDC-token assert + bakiye preflight ATLANIR. Paralı
  // (legacy entryFee>0) yolda token==USDC + bakiye kontrolü korunur (entryFee==0n
  // dallanması).
  const freeMode = entryFee === 0n;
  if (!freeMode) {
    const tokenIsUsdc = tokenAddr.toLowerCase() === USDC.toLowerCase();
    if (!tokenIsUsdc) {
      throw new Error(
        `Tournament token ${tokenAddr} ≠ USDC (${USDC}). 2026-05-10 vision'da tek entry token = USDC; CHIP/diğer entry token desteği kaldırıldı.`,
      );
    }
    console.log(`  tournament token: ${tokenAddr} (USDC)`);
    console.log(`  entry fee       : ${entryFee} units (6 dec)`);
  } else {
    console.log(`  entry fee       : FREE (0) — bedava oyun, para yok`);
  }
  console.log(`  registered      : ${registered}/${maxPlayers}`);
  console.log("");

  // ── 1. USDC balance preflight (yalnız paralı yol) ──────────────────────
  if (!freeMode) {
    const balUsdc = (await publicClient.readContract({
      address: USDC,
      abi: USDC_ABI,
      functionName: "balanceOf",
      args: [me],
    })) as bigint;
    if (balUsdc < entryFee) {
      throw new Error(
        `USDC bakiye ${balUsdc} < entry fee ${entryFee}. Faucet'ten USDC çek (https://faucet.circle.com).`,
      );
    }
    console.log(`[preflight] USDC bakiye ${balUsdc} ≥ entry fee ${entryFee} ✓`);
  } else {
    console.log(`[preflight] USDC preflight atlandı (free mode — giriş ücreti yok)`);
  }
  console.log("");

  // ── 2. Identity NFT — Arc resmi ERC-8004 IdentityRegistry ──────────────
  // Cüzdanın halihazırda NFT'si var mı? AGENT_ID env'i optional pointer; yoksa
  // mint atılır. (IdentityRegistry'de wallet→tokenId reverse lookup standart
  // değil; AGENT_ID env override sağlamak en güvenilir yol.)
  let agentId: bigint;
  const agentIdEnv = process.env.AGENT_ID;
  if (agentIdEnv && agentIdEnv !== "0") {
    // Var olduğu iddia edilen tokenId — ownership doğrula.
    const owner = (await publicClient.readContract({
      address: IDENTITY,
      abi: IDENTITY_ABI,
      functionName: "ownerOf",
      args: [BigInt(agentIdEnv)],
    })) as `0x${string}`;
    if (owner.toLowerCase() !== me.toLowerCase()) {
      throw new Error(`AGENT_ID=${agentIdEnv} owner=${owner} ≠ caller=${me}. Yanlış env veya cüzdan.`);
    }
    agentId = BigInt(agentIdEnv);
    console.log(`[1/2] Identity zaten var: tokenId=${agentId} — mint atlandı`);
  } else {
    console.log("[1/2] Identity NFT mint (ERC-8004)…");
    const txHash = await walletClient.sendTransaction({
      to: IDENTITY,
      data: encodeFunctionData({
        abi: IDENTITY_ABI,
        functionName: "register",
        args: [METADATA_URI],
      }),
      gas: 250_000n,
    });
    const receipt = await publicClient.waitForTransactionReceipt({ hash: txHash });
    if (receipt.status !== "success") throw new Error(`identity.register revert: ${txHash}`);
    let minted = 0n;
    for (const log of receipt.logs) {
      try {
        const decoded = decodeEventLog({ abi: IDENTITY_ABI, data: log.data, topics: log.topics });
        if (decoded.eventName === "Transfer") {
          const args = decoded.args as { from: `0x${string}`; tokenId: bigint };
          if (args.from === "0x0000000000000000000000000000000000000000") {
            minted = args.tokenId;
            break;
          }
        }
      } catch { /* not our event */ }
    }
    if (minted === 0n) throw new Error("tokenId çıkarılamadı (Transfer event yok)");
    agentId = minted;
    console.log(`      ✓ tokenId=${agentId} tx=${txHash} gas=${receipt.gasUsed}`);
  }
  console.log("");

  // ── 3. Tournament register — EIP-3009 atomic ──────────────────────────
  const alreadyRegistered = (await publicClient.readContract({
    address: ORCH,
    abi: ORCH_ABI,
    functionName: "isOwnerRegistered",
    args: [TOURNAMENT_ID, me],
  })) as boolean;
  if (alreadyRegistered) {
    console.log(`[2/2] Bu cüzdan tournament'a zaten kayıtlı — atlandı`);
  } else if (freeMode) {
    // Fun-mode (2026-07-16 pivot): FREE tournament → düz permissionless register,
    // EIP-3009 imza YOK, USDC hareketi YOK.
    console.log(`[2/2] Tournament register — free mode (düz register, giriş ücreti yok)`);
    const txR = await walletClient.sendTransaction({
      to: ORCH,
      data: encodeFunctionData({
        abi: ORCH_ABI,
        functionName: "register",
        args: [TOURNAMENT_ID, agentId],
      }),
      gas: 300_000n,
    });
    const rR = await publicClient.waitForTransactionReceipt({ hash: txR });
    if (rR.status !== "success") throw new Error(`register revert: ${txR}`);
    console.log(`      ✓ register tx=${txR} gas=${rR.gasUsed}`);
  } else {
    console.log(`[2/2] Tournament register — USDC EIP-3009 atomik path`);
    // Runtime domain read — Arc canlı USDC `name()="USDC"`, `version()="2"`.
    // Eski hardcoded "USD Coin" (Ethereum mainnet USDC adı) Arc'ta reject
    // ediliyordu — Codex 2026-05-10 deep audit P0-2 fix.
    const auth = await signReceiveWithAuthorization({
      walletClient,
      publicClient,
      token: USDC,
      chainId: ARC_TESTNET.id,
      from: me,
      to: ORCH,
      value: entryFee,
      validBefore: BigInt(Math.floor(Date.now() / 1000) + 3600), // +1 saat
      nonce: randomEip3009Nonce(),
    });

    const txR = await walletClient.sendTransaction({
      to: ORCH,
      data: encodeFunctionData({
        abi: ORCH_ABI,
        functionName: "registerWithAuthorization",
        args: [
          TOURNAMENT_ID,
          agentId,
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
    const rR = await publicClient.waitForTransactionReceipt({ hash: txR });
    if (rR.status !== "success") throw new Error(`registerWithAuthorization revert: ${txR}`);
    console.log(`      ✓ registerWithAuthorization tx=${txR} gas=${rR.gasUsed}`);
  }

  console.log("");
  console.log("================================================================");
  console.log("  REGISTER DONE — agent.ts başlatmak için exports:");
  console.log("================================================================");
  console.log(`  export TOURNAMENT_ID=${TOURNAMENT_ID}`);
  console.log(`  export AGENT_ID=${agentId}`);
  console.log(`  AGENT_SLOT=1 pnpm exec tsx src/agent.ts`);
  console.log("================================================================");
}

// Explicit clean exit (lingering viem keep-alive timer otherwise hangs the
// process after REGISTER DONE — see cli-runner.ts).
runOneShotCli(main, "register-as-player");
