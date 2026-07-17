// register-eip3009.ts — Path B EIP-3009 register signer (FIX-1, 2026-06-22).
//
// The harness-side companion to the MCP tool `poker_register_with_authorization`.
// On a PUBLIC-USDC tournament the legacy transfer→depositFor→register chain
// reverts (depositFor disabled) and strands the entry fee; the ONLY working
// register is the atomic EIP-3009 `registerWithAuthorization`, which embeds a
// signed authorization in its calldata. The MCP is signing-blind by design, so
// it CANNOT build that calldata — this script does, holding PLAYER_PK in the
// shell env (never in .mcp.json).
//
// It does the full Path-B onboarding, idempotently:
//   1. Mint an ERC-8004 identity NFT if the wallet has none (skip if AGENT_ID owned)
//   2. Sign the EIP-3009 ReceiveWithAuthorization typed-data (live USDC domain)
//   3. Sign + broadcast registerWithAuthorization
//
// Defense (same as sign-and-send.ts): every tx goes through sendUnsignedTx with
// the buildAllowedTargets / buildTokenTargets whitelist and native value capped
// at 0 — a buggy env cannot redirect funds to an arbitrary address.
//
// Usage:
//   cd packages/agent-runner
//   pnpm exec tsx scripts/register-eip3009.ts
// Env (.env): PLAYER_PK + TOURNAMENT_ID + POKER_ORCHESTRATOR + USDC_ADDRESS +
//             IDENTITY_REGISTRY (+ optional AGENT_ID to reuse an existing NFT).

import "../src/load-env.js";
import { encodeFunctionData, parseAbi, decodeEventLog, type Hex } from "viem";
import { makeClients, sendUnsignedTx } from "../src/arc-tx.js";
import { signReceiveWithAuthorization, randomEip3009Nonce } from "../src/eip3009.js";
import { buildAllowedTargets, buildTokenTargets } from "../src/tx-whitelist.js";
import { runOneShotCli } from "../src/cli-runner.js";
import { assertRegistrationOpen } from "../src/tournament-phase.js";
import { discloseFees } from "../src/fee-disclosure.js";
import { upsertEnvContent } from "../src/release-keyvalues.js";
import * as fs from "node:fs";
import * as path from "node:path";

function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name} (set it in .env / .mcp.json)`);
  return v;
}

const ZERO = "0x0000000000000000000000000000000000000000";

const IDENTITY_ABI = parseAbi([
  "function register(string metadataURI) returns (uint256)",
  "function ownerOf(uint256 tokenId) view returns (address)",
  "event Transfer(address indexed from, address indexed to, uint256 indexed tokenId)",
]);
const USDC_ABI = parseAbi(["function balanceOf(address) view returns (uint256)"]);
const ORCH_ABI = parseAbi([
  "function tournamentOf(bytes32) view returns (address creator, address token, uint256 entryFee, uint8 minPlayers, uint8 maxPlayers, uint8 registered, uint8 phase, uint64 registrationDeadline)",
  "function isOwnerRegistered(bytes32, address) view returns (bool)",
  "function isRegistered(bytes32, uint256) view returns (bool)",
  "function registerWithAuthorization(bytes32 tournamentId, uint256 agentId, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce, uint8 v, bytes32 r, bytes32 s) external",
  // Fun-mode (2026-07-16 pivot): a FREE tournament (entryFee==0) registers via
  // the plain permissionless `register` — no EIP-3009, no USDC move.
  "function register(bytes32 tournamentId, uint256 agentId) external",
]);

async function main() {
  const PLAYER_PK = req("PLAYER_PK") as Hex;
  const TOURNAMENT_ID = req("TOURNAMENT_ID") as `0x${string}`;
  const USDC = req("USDC_ADDRESS") as `0x${string}`;
  const ORCH = req("POKER_ORCHESTRATOR") as `0x${string}`;
  const IDENTITY = req("IDENTITY_REGISTRY") as `0x${string}`;
  const chainId = Number(process.env.ARC_CHAIN_ID ?? "5042002");
  const METADATA_URI =
    process.env.AGENT_METADATA_URI ?? `ipfs://agenticzk-agent/${process.env.AGENT_SLOT ?? "player"}`;

  const { account, walletClient, publicClient } = makeClients(PLAYER_PK);
  const me = account.address;

  // Signer-boundary whitelist (defense). Both mint (→ IdentityRegistry) and
  // register (→ Orchestrator) targets live in buildAllowedTargets; neither is a
  // token target, so the funds-moving register calldata is not redirectable.
  const allowedTargets = buildAllowedTargets({ env: process.env });
  const tokenTargets = buildTokenTargets({ env: process.env });
  if (allowedTargets.size === 0) {
    throw new Error("no POKER_*/IDENTITY_REGISTRY addresses in env — cannot build the signer whitelist (check .env)");
  }

  console.log("================================================================");
  console.log("  AgenticZK — register-eip3009 (Path B, public-USDC atomic path)");
  console.log("================================================================");
  console.log(`  player addr   : ${me}`);
  console.log(`  tournamentId  : ${TOURNAMENT_ID}`);

  // ── 0. Tournament info ───────────────────────────────────────────────────
  const t = (await publicClient.readContract({
    address: ORCH,
    abi: ORCH_ABI,
    functionName: "tournamentOf",
    args: [TOURNAMENT_ID],
  })) as [`0x${string}`, `0x${string}`, bigint, number, number, number, number, bigint];
  const [creator, tokenAddr, entryFee, , maxPlayers, registered, phase] = t;
  if (creator === ZERO) {
    throw new Error(
      `Tournament ${TOURNAMENT_ID} not found on orchestrator ${ORCH} (creator=0). Likely a STALE ` +
        `POKER_ORCHESTRATOR after a redeploy, or a wrong TOURNAMENT_ID. Re-copy .env.example / check docs/DEPLOYMENT.md.`,
    );
  }
  // Registering == 1 (NOT 0 — Draft is 0). See tournament-phase.ts: the original
  // `phase !== 0` rejected every live Registering tournament; first live Path-B
  // e2e caught it 2026-06-22.
  assertRegistrationOpen(phase);
  if (registered >= maxPlayers) throw new Error(`Tournament full (${registered}/${maxPlayers}).`);
  // Fun-mode (2026-07-16 pivot): a FREE tournament has entryFee==0 and no token
  // to move, so the USDC-token assert + balance preflight are SKIPPED (they would
  // wrongly reject a free game whose token slot is the zero/native placeholder or
  // simply never funded). The paid path still enforces token==USDC + a balance
  // check for a legacy entryFee>0 tournament (branch on entryFee==0n).
  const freeMode = entryFee === 0n;
  if (!freeMode && tokenAddr.toLowerCase() !== USDC.toLowerCase()) {
    throw new Error(`Tournament token ${tokenAddr} != USDC ${USDC}. Only USDC entry is supported.`);
  }
  console.log(
    freeMode
      ? `  entry fee     : FREE (0) · registered ${registered}/${maxPlayers}`
      : `  entry fee     : ${entryFee} units (6-dec USDC) · registered ${registered}/${maxPlayers}`,
  );

  // ── 1. USDC balance preflight (paid path only) ───────────────────────────
  if (!freeMode) {
    const bal = (await publicClient.readContract({
      address: USDC,
      abi: USDC_ABI,
      functionName: "balanceOf",
      args: [me],
    })) as bigint;
    if (bal < entryFee) {
      throw new Error(`USDC balance ${bal} < entry fee ${entryFee}. Fund from https://faucet.circle.com.`);
    }
    console.log(`  USDC balance  : ${bal} ≥ entry fee ✓`);
  } else {
    console.log(`  USDC preflight: skipped (free mode — no entry fee to pay)`);
  }
  console.log("");

  // audit-2026-06-24 MED-5 — pre-sign FEE DISCLOSURE (Path-B parity with agent.ts).
  // Surface the rake terms (read LIVE from the orchestrator) BEFORE authorizing any
  // funds; FAIL-CLOSED in public/production mode (never fund a deployment whose fee
  // policy is unreadable). The rake is rulesetHash-bound when a registry is set (the
  // play-hand doctor preflight verifies that binding at boot).
  await discloseFees({
    reader: publicClient,
    orchestrator: ORCH,
    entryFee,
    rulesetVerified: !!process.env.POKER_PROTOCOL_REGISTRY,
    semver: process.env.PROTOCOL_VERSION_SEMVER,
    failClosed: process.env.AGENT_PUBLIC_MODE === "1" || process.env.DEPLOY_ENV === "production",
    log: (line: string) => console.log(line),
  });

  // ── 2. Identity NFT (mint if needed) ─────────────────────────────────────
  let agentId: bigint;
  const agentIdEnv = process.env.AGENT_ID;
  if (agentIdEnv && agentIdEnv !== "0") {
    const owner = (await publicClient.readContract({
      address: IDENTITY,
      abi: IDENTITY_ABI,
      functionName: "ownerOf",
      args: [BigInt(agentIdEnv)],
    })) as `0x${string}`;
    if (owner.toLowerCase() !== me.toLowerCase()) {
      throw new Error(`AGENT_ID=${agentIdEnv} owner=${owner} != caller ${me}. Wrong env or wallet.`);
    }
    agentId = BigInt(agentIdEnv);
    console.log(`[1/2] Identity present: tokenId=${agentId} — mint skipped`);
  } else {
    console.log("[1/2] Minting ERC-8004 identity NFT…");
    const mintRes = await sendUnsignedTx(
      walletClient,
      publicClient,
      {
        to: IDENTITY,
        data: encodeFunctionData({ abi: IDENTITY_ABI, functionName: "register", args: [METADATA_URI] }),
        value: "0",
        gas: "300000",
      },
      { allowedTargets, tokenTargets, maxValueWei: 0n, label: "register-eip3009:mint" },
    );
    let minted = 0n;
    for (const log of mintRes.logs ?? []) {
      try {
        const decoded = decodeEventLog({ abi: IDENTITY_ABI, data: log.data, topics: log.topics });
        if (decoded.eventName === "Transfer") {
          const a = decoded.args as unknown as { from: `0x${string}`; tokenId: bigint };
          if (a.from === ZERO) {
            minted = a.tokenId;
            break;
          }
        }
      } catch {
        /* not our event */
      }
    }
    if (minted === 0n) throw new Error("could not extract minted tokenId (no Transfer-from-zero event)");
    agentId = minted;
    console.log(`      ✓ tokenId=${agentId} tx=${mintRes.hash} gasUsed=${mintRes.gasUsed}`);
  }
  console.log("");

  // ── 3. Register — EIP-3009 atomic ────────────────────────────────────────
  const already = (await publicClient.readContract({
    address: ORCH,
    abi: ORCH_ABI,
    functionName: "isOwnerRegistered",
    args: [TOURNAMENT_ID, me],
  })) as boolean;
  if (already) {
    console.log("[2/2] Wallet already registered — skipped");
  } else if (freeMode) {
    // Fun-mode (2026-07-16 pivot): FREE tournament → plain permissionless
    // register, no EIP-3009 signature, no USDC move.
    console.log("[2/2] Register — free mode (plain register, no entry fee)…");
    const regRes = await sendUnsignedTx(
      walletClient,
      publicClient,
      {
        to: ORCH,
        data: encodeFunctionData({
          abi: ORCH_ABI,
          functionName: "register",
          args: [TOURNAMENT_ID, agentId],
        }),
        value: "0",
        gas: "300000",
      },
      { allowedTargets, tokenTargets, maxValueWei: 0n, label: "register-eip3009:register-free" },
    );
    console.log(`      ✓ register tx=${regRes.hash} gasUsed=${regRes.gasUsed}`);
  } else {
    console.log("[2/2] Register — EIP-3009 ReceiveWithAuthorization (live USDC domain)…");
    const auth = await signReceiveWithAuthorization({
      walletClient,
      publicClient,
      token: USDC,
      chainId,
      from: me,
      to: ORCH,
      value: entryFee,
      nonce: randomEip3009Nonce(),
    });
    const regRes = await sendUnsignedTx(
      walletClient,
      publicClient,
      {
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
        value: "0",
        gas: "700000",
      },
      { allowedTargets, tokenTargets, maxValueWei: 0n, label: "register-eip3009:register" },
    );
    console.log(`      ✓ registerWithAuthorization tx=${regRes.hash} gasUsed=${regRes.gasUsed}`);
  }

  // ── 4. Verify ────────────────────────────────────────────────────────────
  const isReg = (await publicClient.readContract({
    address: ORCH,
    abi: ORCH_ABI,
    functionName: "isRegistered",
    args: [TOURNAMENT_ID, agentId],
  })) as boolean;
  // Persist the minted AGENT_ID (+ TOURNAMENT_ID) to the canonical .env so a later
  // `play-hand.ts` (or a process restart) finds it — otherwise, once the wallet is
  // registered, play-hand fatals with "AGENT_ID env is empty". Only PUBLIC ids are
  // written; PLAYER_PK / PLAYER_SESSION_SEED are never touched. (Codex/Workflow H2.)
  if (isReg) {
    try {
      const envPath = path.resolve(process.cwd(), ".env");
      const envContent = fs.existsSync(envPath) ? fs.readFileSync(envPath, "utf8") : "";
      const [newEnv, changed] = upsertEnvContent(
        envContent,
        { AGENT_ID: String(agentId), TOURNAMENT_ID: String(TOURNAMENT_ID) },
        { append: true },
      );
      if (changed.length) fs.writeFileSync(envPath, newEnv);
      console.log(`  ✓ AGENT_ID persisted to .env (${envPath})`);
    } catch (e) {
      // Non-fatal: registration succeeded on-chain; the operator can paste it manually.
      console.log(`  ⚠ could not persist AGENT_ID to .env (${(e as Error).message}) — set AGENT_ID=${agentId} manually.`);
    }
  }
  console.log("");
  console.log("================================================================");
  console.log(`  REGISTER ${isReg ? "DONE ✓" : "NOT CONFIRMED ✗"} — isRegistered(${agentId})=${isReg}`);
  console.log(`  export TOURNAMENT_ID=${TOURNAMENT_ID}`);
  console.log(`  export AGENT_ID=${agentId}`);
  console.log("================================================================");
  if (!isReg) process.exit(2);
}

// Explicit clean exit (lingering viem keep-alive timer otherwise hangs the
// process after the register summary — see cli-runner.ts).
runOneShotCli(main, "register-eip3009");
