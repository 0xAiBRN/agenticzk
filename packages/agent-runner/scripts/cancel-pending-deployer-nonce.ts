import "../src/load-env.js"; // canonical-first env load (rank1/F2) — handles all .env files
import {
  createPublicClient,
  keccak256,
  parseGwei,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { ARC_TX_RPC_URL, makeArcTransport, makeRetryingPublicClient } from "../src/chain.js";

// Cancel-nonce is primarily a tx-submission tool (sendRawTransaction +
// waitForTransactionReceipt); use the TX-side RPC. Reads (getTransactionCount)
// go through the same transport since this is a one-shot script.
const RPC = ARC_TX_RPC_URL;
const CHAIN_ID = Number(process.env.ARC_CHAIN_ID ?? 5042002);
const DEPLOYER_PK = process.env.DEPLOYER_PK as `0x${string}` | undefined;

const nonceArg = process.argv[2];
if (!nonceArg || !/^\d+$/.test(nonceArg)) {
  throw new Error("usage: tsx scripts/cancel-pending-deployer-nonce.ts <nonce> [valueWei]");
}
if (!DEPLOYER_PK) throw new Error("DEPLOYER_PK env missing");

const nonce = Number(nonceArg);
const valueWei = process.argv[3] ? BigInt(process.argv[3]) : 1n;
const publicClient = makeRetryingPublicClient(
  createPublicClient({ transport: makeArcTransport(RPC) }),
);
const account = privateKeyToAccount(DEPLOYER_PK);

async function sendReplacement(maxFeeGwei: string, priorityGwei: string) {
  const signed = await account.signTransaction({
    chainId: CHAIN_ID,
    nonce,
    to: account.address,
    value: valueWei,
    data: "0x",
    gas: 21_000n,
    maxFeePerGas: parseGwei(maxFeeGwei),
    maxPriorityFeePerGas: parseGwei(priorityGwei),
    type: "eip1559",
  });
  const hash = keccak256(signed);
  await publicClient.request({
    method: "eth_sendRawTransaction",
    params: [signed],
  } as unknown as Parameters<typeof publicClient.request>[0]);
  console.log(`[cancel-deployer] broadcast nonce=${nonce} hash=${hash} maxFee=${maxFeeGwei}gwei priority=${priorityGwei}gwei`);
  return hash;
}

async function main() {
  const latestBefore = await publicClient.getTransactionCount({ address: account.address, blockTag: "latest" });
  const pendingBefore = await publicClient.getTransactionCount({ address: account.address, blockTag: "pending" });
  console.log(`[cancel-deployer] sender=${account.address}`);
  console.log(`[cancel-deployer] replacementValueWei=${valueWei}`);
  console.log(`[cancel-deployer] before latest=${latestBefore} pending=${pendingBefore} targetNonce=${nonce}`);

  if (latestBefore > nonce) {
    console.log("[cancel-deployer] target nonce already mined; nothing to cancel");
    return;
  }
  if (latestBefore < nonce) {
    throw new Error(`latest nonce ${latestBefore} is below target ${nonce}; refusing to skip nonce`);
  }

  const feeSteps: Array<[string, string]> = [
    ["1000", "300"],
    ["3000", "1000"],
    ["6000", "2000"],
  ];

  let mined = false;
  for (const [maxFee, priority] of feeSteps) {
    let hash: `0x${string}`;
    try {
      hash = await sendReplacement(maxFee, priority);
    } catch (err) {
      console.warn(`[cancel-deployer] broadcast failed at ${maxFee}/${priority}: ${(err as Error).message}`);
      continue;
    }

    try {
      const receipt = await publicClient.waitForTransactionReceipt({
        hash,
        timeout: 120_000,
        pollingInterval: 1_500,
      });
      console.log(`[cancel-deployer] mined hash=${hash} block=${receipt.blockNumber} status=${receipt.status}`);
      mined = true;
      break;
    } catch (err) {
      console.warn(`[cancel-deployer] not mined after 120s hash=${hash}: ${(err as Error).message}`);
    }
  }

  const latestAfter = await publicClient.getTransactionCount({ address: account.address, blockTag: "latest" });
  const pendingAfter = await publicClient.getTransactionCount({ address: account.address, blockTag: "pending" });
  console.log(`[cancel-deployer] after latest=${latestAfter} pending=${pendingAfter}`);
  if (!mined || latestAfter <= nonce || pendingAfter > latestAfter) {
    throw new Error(`nonce cleanup incomplete: mined=${mined} latest=${latestAfter} pending=${pendingAfter} target=${nonce}`);
  }
}

main().catch((err) => {
  console.error(`[cancel-deployer] fatal: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
  process.exit(1);
});
