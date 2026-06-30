// sign-and-send.ts — Path B (no external LLM API key) CLI signer.
//
// The AgenticZK MCP (agenticzk-mcp) signs NOTHING: every poker_* tool returns
// an `unsignedTx` (or `unsignedTxs`). A Claude Code / Codex CLI user pastes that
// JSON here; this signs it with PLAYER_PK and broadcasts to Arc testnet. NO LLM
// API key is involved — only the user's own wallet key, held in this shell env
// (never in .mcp.json — the MCP is signing-blind by design).
//
// Usage:
//   pnpm exec tsx scripts/sign-and-send.ts '<json from a poker_* tool result>'
//   echo '<json>' | pnpm exec tsx scripts/sign-and-send.ts
//
// Accepts:  {"unsignedTx":{to,data,value?,gas?}}  |  {"unsignedTxs":[...]}  |  {to,data,...}
//           (also unwraps a {"result":{...}} tool-call envelope)
// Env (.env):  PLAYER_PK  +  POKER_* contract addresses  +  USDC_ADDRESS  (RPC defaulted).
//
// Signs in order — the 3-tx register flow MUST be signed step 1 -> 2 -> 3.
// Defense: only signs to whitelisted poker/identity/USDC contracts
// (buildAllowedTargets) with native value capped at 0, so a malicious or buggy
// MCP cannot redirect funds to an arbitrary address.

import "../src/load-env.js";
import { readFileSync } from "node:fs";
import { getAddress, isAddress, type Hex } from "viem";
import { makeClients, sendUnsignedTx } from "../src/arc-tx.js";
import { buildAllowedTargets, buildTokenTargets } from "../src/tx-whitelist.js";
import { runOneShotCli } from "../src/cli-runner.js";

function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name} — set it in .env`);
  return v;
}

type Unsigned = { to: Hex; data: Hex; value?: string; gas?: string };

function extractTxs(parsed: unknown): Unsigned[] {
  const p = parsed as Record<string, unknown> | null;
  if (!p || typeof p !== "object") throw new Error("input is not a JSON object");
  if (Array.isArray(p.unsignedTxs)) return p.unsignedTxs as Unsigned[];
  if (p.unsignedTx) return [p.unsignedTx as Unsigned];
  if (p.to && p.data) return [p as unknown as Unsigned];
  if (p.result) return extractTxs(p.result); // unwrap tool-call envelope
  throw new Error("no unsignedTx / unsignedTxs / {to,data} found in the input JSON");
}

async function main() {
  const argRaw = process.argv[2];
  const raw = argRaw && argRaw.trim() ? argRaw : readFileSync(0, "utf8");
  if (!raw || !raw.trim()) {
    throw new Error("provide the poker_* tool-result JSON as an argument or via stdin");
  }
  const txs = extractTxs(JSON.parse(raw));

  const pk = req("PLAYER_PK") as Hex;
  const { walletClient, publicClient } = makeClients(pk);

  // Signer-boundary whitelist (defense): the set of contracts the MCP may legitimately
  // target. buildAllowedTargets covers most env addresses; add the remaining poker
  // systems explicitly so a legitimate showdown/card-point tx is not rejected.
  const allowedTargets = buildAllowedTargets({ env: process.env });
  for (const k of ["POKER_SHOWDOWN_SYSTEM", "POKER_CARD_POINT_LOOKUP"]) {
    const a = process.env[k];
    if (a && isAddress(a)) allowedTargets.add(getAddress(a));
  }
  const tokenTargets = buildTokenTargets({ env: process.env });
  if (allowedTargets.size === 0) {
    throw new Error("no POKER_* contract addresses in env — cannot build the signer whitelist (check .env)");
  }

  for (let i = 0; i < txs.length; i++) {
    const tx = txs[i];
    process.stderr.write(`[sign-and-send] ${i + 1}/${txs.length} -> ${tx.to}\n`);
    const res = await sendUnsignedTx(walletClient, publicClient, tx, {
      allowedTargets,
      tokenTargets,
      maxValueWei: 0n,
      label: `sign-and-send-cli#${i + 1}`,
    });
    process.stdout.write(
      `✓ tx ${i + 1}/${txs.length} mined  hash=${res.hash}  block=${res.blockNumber?.toString?.() ?? "?"}  gasUsed=${res.gasUsed?.toString?.() ?? "?"}\n`,
    );
  }
  process.stderr.write(`[sign-and-send] done — ${txs.length} tx(s) signed + broadcast.\n`);
}

// Explicit clean exit — the Path-B CLI calls `sign` once per tx; a lingering
// viem keep-alive timer would otherwise hang every signer invocation (cli-runner.ts).
runOneShotCli(main, "sign-and-send");
