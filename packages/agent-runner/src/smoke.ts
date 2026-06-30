// Smoke test — verifies the wiring without touching the chain:
//   1. Spawn MCP child, connect, listTools(); print the count + names.
//   2. Run one Brain turn with a trivial digest; assert that the model can
//      respond (either with text or by calling a read-only tool like balance).
//   3. Optionally call `balance` MCP tool with the agent address — pure read,
//      no tx. Confirms that MCP→viem→Arc RPC pipe is alive.
//
// Run:
//   AGENT_SLOT=1 OPENROUTER_API_KEY=… npx tsx src/smoke.ts
// audit 2026-05-22 K#4: load-env MUTLAKA ilk import. chain.ts RPC URL'lerini +
// CHAIN_ID'yi import-time process.env'den okur; ESM depth-first değerlendirme
// nedeniyle .env bu satırla yüklenmezse chain.ts public default RPC'ye düşer
// (F-05 kuralı: her entrypoint'in EN İLK importu './load-env.js').
import "./load-env.js";
import * as path from "node:path";
import { loadAgentEnv } from "./chain.js";
import { McpClient } from "./mcp-client.js";
import { Brain, DEFAULT_BRAIN_MODEL } from "./brain.js";
import { pickPersona } from "./personas/index.js";
import { buildSystemPrompt } from "./prompt.js";
import { resolveMcpServerDir } from "./paths.js";

async function main() {
  const slot = Number(process.env.AGENT_SLOT ?? "1");
  const walletsDir = process.env.WALLETS_DIR
    ? path.resolve(process.env.WALLETS_DIR)
    : path.resolve(process.cwd(), "wallets");
  const mcpServerDir = resolveMcpServerDir();

  const wallet = loadAgentEnv(slot, walletsDir);
  const persona = pickPersona(slot);
  console.log(
    `[smoke] slot=${slot} addr=${wallet.address} persona=${persona.name}`,
  );

  const mcp = new McpClient({
    mcpServerDir,
    agentName: `smoke-agent${slot}`,
  });

  console.log("[smoke] connecting MCP child…");
  await mcp.connect();
  const tools = await mcp.listTools();
  console.log(
    `[smoke] MCP listed ${tools.length} tools: ${tools
      .map((t) => t.name)
      .slice(0, 8)
      .join(", ")}${tools.length > 8 ? ", …" : ""}`,
  );

  // Optional: chain read via balance tool.
  try {
    const bal = await mcp.call("balance", { address: wallet.address });
    console.log(`[smoke] balance result:`, JSON.stringify(bal).slice(0, 200));
  } catch (e) {
    console.log(`[smoke] balance call failed (RPC?):`, (e as Error).message);
  }

  // Optional: Brain ping.
  if (process.env.OPENROUTER_API_KEY) {
    console.log("[smoke] calling Brain (one turn, trivial digest)…");
    const brain = new Brain({
      apiKey: process.env.OPENROUTER_API_KEY,
      model: process.env.BRAIN_MODEL ?? DEFAULT_BRAIN_MODEL, // audit #30
      maxIterations: 2,
    });
    const turn = await brain.runTurn(
      buildSystemPrompt(persona),
      [],
      JSON.stringify({
        agent: { id: "?", address: wallet.address },
        note: "smoke test — no tournament. Reply with a one-line readiness ack.",
      }),
      mcp,
      tools,
    );
    console.log(
      `[smoke] brain stopped=${turn.stoppedReason} iters=${turn.iterations} text=${(turn.finalText || "").slice(0, 200)}`,
    );
    console.log(
      `[smoke] tool invocations: ${turn.invocations.map((i) => i.name).join(", ") || "(none)"}`,
    );
  } else {
    console.log("[smoke] OPENROUTER_API_KEY missing — skip Brain test.");
  }

  await mcp.close();
  console.log("[smoke] done.");
}

main().catch((e) => {
  console.error("[smoke] fatal:", e);
  process.exit(1);
});
