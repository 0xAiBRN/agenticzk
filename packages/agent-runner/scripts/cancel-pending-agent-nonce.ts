import "../src/load-env.js"; // canonical-first env load (rank1/F2) — handles all .env files
import * as fs from "node:fs";
import * as os from "node:os";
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
const WALLETS_DIR = process.env.WALLETS_DIR ?? `${os.homedir()}/arcent-test-archive/wallets`;

const slotArg = process.argv[2];
const nonceArg = process.argv[3];
if (!slotArg || !/^\d+$/.test(slotArg) || !nonceArg || !/^\d+$/.test(nonceArg)) {
  throw new Error("usage: tsx scripts/cancel-pending-agent-nonce.ts <slot> <nonce> [valueWei]");
}

const slot = Number(slotArg);
const nonce = Number(nonceArg);
const valueWei = process.argv[4] ? BigInt(process.argv[4]) : 1n;
const walletFile = `${WALLETS_DIR}/agent${slot + 1}.env`;
const content = fs.readFileSync(walletFile, "utf8");
const match = content.match(/^AGENT_PK=(0x[0-9a-fA-F]{64})/m);
if (!match) throw new Error(`AGENT_PK missing in ${walletFile}`);

const publicClient = makeRetryingPublicClient(
  createPublicClient({ transport: makeArcTransport(RPC) }),
);
const account = privateKeyToAccount(match[1] as `0x${string}`);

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
  console.log(`[cancel-agent] broadcast slot=${slot} nonce=${nonce} hash=${hash} maxFee=${maxFeeGwei}gwei priority=${priorityGwei}gwei`);
  return hash;
}

async function main() {
  const latestBefore = await publicClient.getTransactionCount({ address: account.address, blockTag: "latest" });
  const pendingBefore = await publicClient.getTransactionCount({ address: account.address, blockTag: "pending" });
  console.log(`[cancel-agent] sender=${account.address}`);
  console.log(`[cancel-agent] replacementValueWei=${valueWei}`);
  console.log(`[cancel-agent] before latest=${latestBefore} pending=${pendingBefore} targetNonce=${nonce}`);

  if (latestBefore > nonce) {
    console.log("[cancel-agent] target nonce already mined; nothing to cancel");
    return;
  }
  if (latestBefore < nonce) {
    throw new Error(`latest nonce ${latestBefore} is below target ${nonce}; refusing to skip nonce`);
  }

  const feeSteps: Array<[string, string]> = [
    ["500", "150"],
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
      console.warn(`[cancel-agent] broadcast failed at ${maxFee}/${priority}: ${(err as Error).message}`);
      continue;
    }

    try {
      const receipt = await publicClient.waitForTransactionReceipt({
        hash,
        timeout: 120_000,
        pollingInterval: 1_500,
      });
      console.log(`[cancel-agent] mined hash=${hash} block=${receipt.blockNumber} status=${receipt.status}`);
      mined = true;
      break;
    } catch (err) {
      console.warn(`[cancel-agent] not mined after 120s hash=${hash}: ${(err as Error).message}`);
    }
  }

  const latestAfter = await publicClient.getTransactionCount({ address: account.address, blockTag: "latest" });
  const pendingAfter = await publicClient.getTransactionCount({ address: account.address, blockTag: "pending" });
  console.log(`[cancel-agent] after latest=${latestAfter} pending=${pendingAfter}`);
  if (!mined || latestAfter <= nonce || pendingAfter > latestAfter) {
    throw new Error(`nonce cleanup incomplete: mined=${mined} latest=${latestAfter} pending=${pendingAfter} target=${nonce}`);
  }
}

main().catch((err) => {
  console.error(`[cancel-agent] fatal: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
  process.exit(1);
});
