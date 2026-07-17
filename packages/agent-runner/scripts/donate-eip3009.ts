// donate-eip3009.ts — the REAL, executable donation signer (B5, Codex gpt-5.6-sol
// 2026-07-16). The MCP `poker_donate` tool is PK-safe and CANNOT sign; it returns a
// recipe pointing HERE. This script holds the donor PK locally, signs an EIP-3009
// `ReceiveWithAuthorization` for the DonationRouter, and submits the on-chain
// `DonationRouter.donate(...)`. It is the end-to-end path that makes the voluntary
// Circle x402 / EIP-3009 donation (HC#8 Arc primitive) genuinely live — a UNILATERAL
// gift from an agent's owner to the FIXED project treasury, decoupled from any game,
// NEVER to a player/winner.
//
// Fail-CLOSED router authentication BEFORE signing (mirrors poker_donate): the donor
// only signs once we have cryptographically confirmed the on-chain router is the exact
// published, audited contract paying the published treasury — so a config-poisoned
// rogue router (different code / different treasury) can never be signed for.
//
// Env (.env / .mcp.json):
//   PLAYER_PK                       donor private key (holds funds; signs; never logged)
//   USDC_ADDRESS                    Arc USDC (EIP-3009 token)
//   POKER_DONATION_ROUTER           the DonationRouter address
//   POKER_DONATION_TREASURY         the fixed project treasury (verified == router.treasury())
//   POKER_DONATION_ROUTER_CODEHASH  keccak of the router's on-chain runtime code (verified)
//   DONATION_AMOUNT_USDC            amount in 6-dec USDC units (e.g. 1000000 = 1 USDC)
//   DONATION_AGENT_ID               optional ERC-8004 agentId attribution memo (default 0)
//   ARC_CHAIN_ID                    default 5042002

import "../src/load-env.js";
import { encodeFunctionData, parseAbi, keccak256, getAddress, type Hex, type Address } from "viem";
import { makeClients, sendUnsignedTx } from "../src/arc-tx.js";
import { signReceiveWithAuthorization, randomEip3009Nonce } from "../src/eip3009.js";
import { buildAllowedTargets, buildTokenTargets } from "../src/tx-whitelist.js";

function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name} (set it in .env / .mcp.json)`);
  return v;
}

const ROUTER_ABI = parseAbi([
  "function token() view returns (address)",
  "function treasury() view returns (address)",
  "function donate(address from, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce, uint8 v, bytes32 r, bytes32 s, uint256 agentId) external",
]);
const USDC_ABI = parseAbi(["function balanceOf(address) view returns (uint256)"]);

async function main() {
  const PLAYER_PK = req("PLAYER_PK") as Hex;
  const USDC = getAddress(req("USDC_ADDRESS")) as Address;
  const ROUTER = getAddress(req("POKER_DONATION_ROUTER")) as Address;
  const chainId = Number(process.env.ARC_CHAIN_ID ?? "5042002");
  const amount = BigInt(req("DONATION_AMOUNT_USDC"));
  const agentId = BigInt(process.env.DONATION_AGENT_ID ?? "0");
  if (amount <= 0n) throw new Error("DONATION_AMOUNT_USDC must be > 0 (6-dec USDC units).");

  // Fail-CLOSED config: BOTH the treasury and the router code-hash MUST be published
  // (a free-mode deploy fills them via sync-examples). Refuse to sign otherwise — the
  // same posture poker_donate enforces (E_DONATION_TREASURY_UNPUBLISHED / _UNVERIFIABLE).
  const wantTreasury = process.env.POKER_DONATION_TREASURY;
  const wantCodeHash = process.env.POKER_DONATION_ROUTER_CODEHASH;
  if (!wantTreasury || !/^0x[a-fA-F0-9]{40}$/.test(wantTreasury)) {
    throw new Error("POKER_DONATION_TREASURY unpublished/invalid — refusing to sign (fail-closed). Deploy free-mode + run sync-examples first.");
  }
  if (!wantCodeHash || !/^0x[a-fA-F0-9]{64}$/.test(wantCodeHash)) {
    throw new Error("POKER_DONATION_ROUTER_CODEHASH unpublished/invalid — cannot authenticate the router bytecode; refusing to sign (fail-closed).");
  }

  const { account, walletClient, publicClient } = makeClients(PLAYER_PK);
  const me = account.address as Address;

  // ── Authenticate the on-chain router BEFORE signing anything ────────────────
  const [onToken, onTreasury, onCode] = await Promise.all([
    publicClient.readContract({ address: ROUTER, abi: ROUTER_ABI, functionName: "token" }) as Promise<Address>,
    publicClient.readContract({ address: ROUTER, abi: ROUTER_ABI, functionName: "treasury" }) as Promise<Address>,
    publicClient.getBytecode({ address: ROUTER }),
  ]);
  if (!onCode || onCode === "0x") {
    throw new Error(`DonationRouter ${ROUTER} has no on-chain code — refusing (fail-closed).`);
  }
  const onCodeHash = keccak256(onCode);
  if (onCodeHash.toLowerCase() !== wantCodeHash.toLowerCase()) {
    throw new Error(`Router code-hash MISMATCH — on-chain ${onCodeHash} ≠ published ${wantCodeHash}. A rogue/updated router; refusing to sign.`);
  }
  if (onTreasury.toLowerCase() !== getAddress(wantTreasury).toLowerCase()) {
    throw new Error(`Router treasury MISMATCH — on-chain ${onTreasury} ≠ published ${wantTreasury}. Refusing to sign (funds would go to the wrong sink).`);
  }
  if (onToken.toLowerCase() !== USDC.toLowerCase()) {
    throw new Error(`Router token MISMATCH — on-chain ${onToken} ≠ USDC ${USDC}. Refusing to sign.`);
  }
  console.log(`[donate] router ${ROUTER} authenticated ✓ (treasury=${onTreasury}, code-hash matches published).`);

  // Balance sanity (the EIP-3009 pull would revert otherwise).
  const bal = (await publicClient.readContract({ address: USDC, abi: USDC_ABI, functionName: "balanceOf", args: [me] })) as bigint;
  if (bal < amount) {
    throw new Error(`USDC balance ${bal} < donation amount ${amount} (6-dec). Fund from https://faucet.circle.com.`);
  }

  console.log(`[donate] signing EIP-3009 ReceiveWithAuthorization: ${amount} (6-dec USDC) donor=${me} → treasury (via router), agentId=${agentId}…`);
  const auth = await signReceiveWithAuthorization({
    walletClient,
    publicClient,
    token: USDC,
    chainId,
    from: me,
    to: ROUTER, // token enforces msg.sender == to == router (front-run-safe)
    value: amount,
    nonce: randomEip3009Nonce(),
  });

  // Signer-boundary whitelist (defense-in-depth): the ONLY allowed tx target is the
  // authenticated router; the ONLY token target is USDC; no native value moves.
  const allowedTargets = buildAllowedTargets({ env: process.env });
  allowedTargets.add(getAddress(ROUTER));
  const tokenTargets = buildTokenTargets({ env: process.env });

  const res = await sendUnsignedTx(
    walletClient,
    publicClient,
    {
      to: ROUTER,
      data: encodeFunctionData({
        abi: ROUTER_ABI,
        functionName: "donate",
        args: [me, auth.value, auth.validAfter, auth.validBefore, auth.nonce, auth.v, auth.r, auth.s, agentId],
      }),
      value: "0",
      gas: "500000",
    },
    { allowedTargets, tokenTargets, maxValueWei: 0n, label: "donate-eip3009:donate" },
  );
  console.log(`[donate] ✓ DonationRouter.donate tx=${res.hash} gasUsed=${res.gasUsed} — ${amount} (6-dec USDC) forwarded to the project treasury.`);
}

main().catch((e) => {
  console.error(`[donate] fatal: ${(e as Error).message}`);
  process.exit(1);
});
