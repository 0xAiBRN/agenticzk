// Spawns the agenticzk-mcp server as a stdio child, exposes a typed
// tools/list + callTool surface. Each agent owns one child process — keeps
// PK isolation clean (no shared MCP server) and matches the production
// "agent owner runs their own instance" deployment model.
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { CallToolResultSchema } from "@modelcontextprotocol/sdk/types.js";
import * as path from "node:path";
import * as fs from "node:fs";

/**
 * ZK proof / batch tools run a Groth16 prover INSIDE the MCP server before they
 * can return an unsigned transaction. On the DEFAULT snarkjs backend that is
 * ~20s/proof (rapidsnark ~3-4s), and a batch decrypt chains several. These four
 * are state-machine-driven AND LLM-forbidden (forbidden-tools.ts), so the 60s
 * think watchdog never races them — but they DO flow through `call()`.
 *
 * ROUND-5 B1 (Codex second-opinion) — the original ISSUE-1 fix applied a single
 * global 15s ceiling to EVERY call. With MCP_CALL_TIMEOUT_MS unset, a legitimate
 * ~20s shuffle proof was aborted at 15s → tryShuffle emitted no tx → the shuffle
 * deadline expired → the table entered the void/deadlock path this branch exists
 * to CLOSE. Timeout must be tool-aware: proof tools get a budget that clears the
 * documented worst case; read/decision/tx tools keep the tight freeze-detect ceiling.
 */
export const MCP_PROOF_TOOLS: ReadonlySet<string> = new Set([
  "poker_shuffle_prove",
  "poker_report_shuffle_da_fault",
  "poker_decrypt_share",
  "poker_decrypt_batch",
]);

/** Read / decision / tx-build tools: a hung one is a stalled RPC plane — fail
 *  fast so the state-machine tick proceeds and the agent stays alive (the ~10min
 *  agent3 freeze in the round-4 re-smoke). 15s ≫ a healthy state read (<1s). */
export const DEFAULT_MCP_CALL_TIMEOUT_MS = 15_000;
/** Groth16 proof / batch tools: snarkjs ~20s/proof worst case; 120s leaves a
 *  large margin (and a multi-proof batch decrypt) without ever false-aborting a
 *  legitimate proof. Still finite, so a genuinely wedged prover can't hang forever. */
export const DEFAULT_MCP_PROOF_TIMEOUT_MS = 120_000;
/** MCP child boot + stdio `initialize` handshake budget. A healthy spawn is 1-3s
 *  (node start + module import + handshake). connect() was the ONLY unbounded MCP
 *  await: with no ceiling, a child that spawns but never finishes the handshake
 *  makes connect() wait FOREVER — exactly the 2026-06-22 setup-tournament 20-minute
 *  silent hang (host saturated by leaked zombie agents starved the MCP boot). It is
 *  also the latent failure mode for a stray child stdout write corrupting the
 *  JSON-RPC stream or a wedged ZK-prover import. 60s ≫ a healthy boot, finite so a
 *  wedged child fails LOUD (HC#9) with an actionable error. Override with
 *  MCP_CONNECT_TIMEOUT_MS. */
export const DEFAULT_MCP_CONNECT_TIMEOUT_MS = 60_000;

function resolveEnvMs(raw: string | undefined, fallback: number): number {
  if (raw === undefined || raw === null || String(raw).trim() === "") return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n > 0 ? n : fallback;
}

/**
 * Tool-aware per-MCP-call timeout. Proof/batch tools (MCP_PROOF_TOOLS) get the
 * long proof budget (env `MCP_PROOF_CALL_TIMEOUT_MS`); everything else gets the
 * short read/tx budget (env `MCP_CALL_TIMEOUT_MS`). Splitting them is what closes
 * round-5 B1: a stuck read still trips in 15s while a real proof runs to completion.
 */
export function resolveMcpCallTimeoutMs(
  toolName?: string,
  env: NodeJS.ProcessEnv = process.env,
): number {
  if (toolName && MCP_PROOF_TOOLS.has(toolName)) {
    return resolveEnvMs(env.MCP_PROOF_CALL_TIMEOUT_MS, DEFAULT_MCP_PROOF_TIMEOUT_MS);
  }
  return resolveEnvMs(env.MCP_CALL_TIMEOUT_MS, DEFAULT_MCP_CALL_TIMEOUT_MS);
}

/** Connect-handshake budget (env `MCP_CONNECT_TIMEOUT_MS`, see the constant). */
export function resolveMcpConnectTimeoutMs(
  env: NodeJS.ProcessEnv = process.env,
): number {
  return resolveEnvMs(env.MCP_CONNECT_TIMEOUT_MS, DEFAULT_MCP_CONNECT_TIMEOUT_MS);
}

/**
 * Race a connect attempt against a deadline; on timeout (or connect failure) tear
 * the spawned child down so it cannot leak, then rethrow. Pure + injectable
 * (doConnect / teardown / timeoutMs) so the deadline logic is unit-testable
 * without a real stdio child. The losing `doConnect()` promise is explicitly
 * caught so a late rejection after the timeout wins can never surface as an
 * unhandled rejection.
 */
export async function connectWithDeadline(
  doConnect: () => Promise<unknown>,
  teardown: () => Promise<void>,
  timeoutMs: number,
  describe: string,
): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<never>((_, reject) => {
    timer = setTimeout(() => {
      reject(
        new Error(
          `MCP server connect timed out after ${timeoutMs}ms — ${describe}. ` +
            `Common causes: a saturated host (leaked agent/MCP processes — check \`ps\`), ` +
            `a stray child stdout write corrupting the JSON-RPC stream, or a wedged ` +
            `ZK-prover import. Override the budget with MCP_CONNECT_TIMEOUT_MS.`,
        ),
      );
    }, timeoutMs);
  });
  const connectP = doConnect();
  try {
    await Promise.race([connectP, deadline]);
  } catch (e) {
    connectP.catch(() => {}); // swallow a late rejection once the race has settled
    try {
      await teardown();
    } catch {
      /* best-effort child teardown */
    }
    throw e;
  } finally {
    if (timer) clearTimeout(timer);
  }
}

export type McpToolDef = {
  name: string;
  description?: string;
  inputSchema: Record<string, unknown>;
};

export type McpClientOpts = {
  /** Absolute path to agenticzk-mcp/mcp-server (with built dist/index.js). */
  mcpServerDir: string;
  /** Logical agent name for trace logs. */
  agentName: string;
  /** Optional env overrides (e.g. ARC_RPC). */
  env?: Record<string, string>;
};

/**
 * Parse an MCP `callTool` response into the tool's JSON result. Pure — exported
 * for F-12 unit tests. Throws on a tool error (`isError`) or non-JSON content
 * (F-11 — a malformed result must not flow on as a value).
 */
export function parseToolResult(name: string, res: unknown): unknown {
  const r = (res ?? {}) as { isError?: boolean; content?: Array<{ text?: string }> };
  if (r.isError) {
    const errBody = r.content?.[0]?.text ?? "unknown";
    throw new Error(`MCP tool ${name} failed: ${errBody}`);
  }
  const text = r.content?.[0]?.text;
  if (!text) return {};
  try {
    return JSON.parse(text);
  } catch {
    throw new Error(
      `MCP tool ${name} returned non-JSON content: ${text.slice(0, 200)}`,
    );
  }
}

/**
 * #71 stale-dist guard. Born from the 2026-06-13 finding: a production smoke
 * loaded `dist/index.js` that had been built BEFORE a source change (a money-tool
 * teardown), so the run silently exercised the OLD tool surface — the build was
 * never regenerated. `dist/` is a gitignored build artifact; whenever `src/`
 * changes but `npm run build` isn't re-run, the spawned MCP no longer matches the
 * source the operator believes they are testing.
 *
 * HC#9 fail-loud: refuse to spawn a stale MCP rather than silently load the wrong
 * surface. Compares the dist entry mtime against the newest source file. Bypass
 * with MCP_ALLOW_STALE_DIST=1 for deliberate cases (downgrades to a warning).
 * Pure except for fs reads — exported for unit tests.
 */
export function assertDistFresh(
  mcpServerDir: string,
  opts: { allowStale?: boolean; warn?: (msg: string) => void } = {},
): void {
  const entry = path.join(mcpServerDir, "dist", "index.js");
  const srcDir = path.join(mcpServerDir, "src");
  // Existence of the entry is asserted by the caller; if either side is missing
  // there is nothing to compare (e.g. a packaged dist with no src checked out).
  if (!fs.existsSync(entry) || !fs.existsSync(srcDir)) return;

  const distMtime = fs.statSync(entry).mtimeMs;
  let newestSrc = 0;
  let newestSrcFile = "";
  const stack = [srcDir];
  while (stack.length > 0) {
    const dir = stack.pop() as string;
    for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) {
        stack.push(full);
      } else if (/\.(ts|tsx|mts|cts|json)$/.test(ent.name)) {
        const m = fs.statSync(full).mtimeMs;
        if (m > newestSrc) {
          newestSrc = m;
          newestSrcFile = full;
        }
      }
    }
  }

  if (newestSrc > distMtime) {
    const msg =
      `agenticzk-mcp dist is STALE — a source file is newer than the build:\n` +
      `  dist: ${entry}\n` +
      `        built  ${new Date(distMtime).toISOString()}\n` +
      `  src:  ${newestSrcFile}\n` +
      `        changed ${new Date(newestSrc).toISOString()}\n` +
      `The spawned MCP would NOT match the current source (e.g. a removed/added\n` +
      `tool), so the run would test the wrong surface.\n` +
      `Fix: cd ${mcpServerDir} && npm run build\n` +
      `(deliberate override: set MCP_ALLOW_STALE_DIST=1)`;
    if (opts.allowStale) {
      const warn = opts.warn ?? ((m: string) => console.warn(m));
      warn(`[mcp] WARNING — stale dist allowed via MCP_ALLOW_STALE_DIST:\n${msg}`);
      return;
    }
    throw new Error(msg);
  }
}

export class McpClient {
  private client: Client;
  private transport: StdioClientTransport;
  private connected = false;
  private readonly entry: string;

  constructor(opts: McpClientOpts) {
    const entry = path.join(opts.mcpServerDir, "dist", "index.js");
    this.entry = entry;
    // AGB / clone-and-play fix (Claude audit 2026-05-26 + Codex Medium
    // "ZK artifact / mcp build path"): when the MCP server hasn't been
    // built, StdioClientTransport spawns `node` with a non-existent path
    // and the user sees an opaque "spawn node ENOENT" deep in a child
    // process exit. Surface the missing build artifact as a clear,
    // actionable error AT CONSTRUCTION time so the operator knows
    // exactly which directory to `npm run build` in.
    if (!fs.existsSync(entry)) {
      throw new Error(
        `agenticzk-mcp build artifact not found at:\n` +
          `  ${entry}\n` +
          `Fix: in the agenticzk-mcp checkout run\n` +
          `  cd ${opts.mcpServerDir}\n` +
          `  npm install\n` +
          `  npm run build\n` +
          `or clone the repo if MCP_SERVER_DIR is wrong:\n` +
          `  https://github.com/0xAiBRN/agenticzk-mcp`,
      );
    }
    // #71 — refuse to spawn a stale build (fail-loud, see assertDistFresh).
    assertDistFresh(opts.mcpServerDir, {
      allowStale: process.env.MCP_ALLOW_STALE_DIST === "1",
    });
    const env: Record<string, string> = {};
    for (const [k, v] of Object.entries(process.env)) {
      if (typeof v === "string") env[k] = v;
    }
    Object.assign(env, opts.env ?? {});
    // 2026-06-09 secret-minimization (wallet-drain hardening + audit secret-
    // propagation finding) — the poker MCP child only ever returns UNSIGNED tx
    // (this parent process signs them with PLAYER_PK in arc-tx.ts / eip3009.ts),
    // reads on-chain state, and derives ZK shares from PLAYER_SESSION_SEED. It
    // calls NO LLM and signs NOTHING, so it has no business holding the wallet
    // key or the model-provider key. Strip those secrets from the child env AFTER
    // merging overrides so they never enter the MCP process at all — the wallet
    // key can't drain (defense-in-depth behind the MCP's ARCENT_ENABLE_MONEY_TOOLS
    // gate, off by default) and the LLM key can't leak from a process that never
    // uses it. PLAYER_SESSION_SEED (ZK session key, cannot move funds) is kept —
    // the ZK share/decrypt tools need it. RPC URLs + POKER_* addresses are kept.
    for (const k of [
      "PLAYER_PK",
      "AGENT_PK",
      "DEPLOYER_PK",
      "OPENROUTER_API_KEY",
      "ANTHROPIC_API_KEY",
    ]) {
      delete env[k];
    }
    this.transport = new StdioClientTransport({
      command: "node",
      args: [entry],
      env,
    });
    this.client = new Client({ name: opts.agentName, version: "0.1.0" });
  }

  async connect(): Promise<void> {
    if (this.connected) return;
    // Bounded boot handshake — connect() must never wait forever (see
    // DEFAULT_MCP_CONNECT_TIMEOUT_MS). On timeout/failure the spawned child is
    // torn down so it cannot leak and become the next run's saturating zombie.
    await connectWithDeadline(
      () => this.client.connect(this.transport),
      async () => {
        try {
          await this.transport.close();
        } catch {
          /* ignore */
        }
        try {
          await this.client.close();
        } catch {
          /* ignore */
        }
      },
      resolveMcpConnectTimeoutMs(),
      `the MCP child (${this.entry}) spawned but never completed the stdio initialize handshake`,
    );
    this.connected = true;
  }

  async listTools(): Promise<McpToolDef[]> {
    await this.connect();
    const { tools } = await this.client.listTools();
    return tools.map((t) => ({
      name: t.name,
      description: t.description,
      inputSchema: t.inputSchema as Record<string, unknown>,
    }));
  }

  /**
   * Call a tool. Returns the parsed JSON result from the first content block.
   *
   * ISSUE-1 fix — hard per-call timeout + abort. An internal AbortController fires
   * on a timer (resolveMcpCallTimeoutMs) OR when an external watchdog `signal`
   * (per-think timeout in Orchestrator) aborts, so a stalled RPC read inside the
   * MCP server can never hang the turn: the call rejects fast and the next tick
   * retries. The signal is also passed to the SDK so the in-flight request is
   * actually cancelled (not merely abandoned).
   */
  async call(
    name: string,
    args: Record<string, unknown>,
    externalSignal?: AbortSignal,
  ): Promise<unknown> {
    await this.connect();
    // Tool-aware: proof tools get the long budget, reads the short one (B1).
    const timeoutMs = resolveMcpCallTimeoutMs(name);
    const ac = new AbortController();
    const onExternalAbort = () => ac.abort();
    if (externalSignal) {
      if (externalSignal.aborted) ac.abort();
      else externalSignal.addEventListener("abort", onExternalAbort, { once: true });
    }
    const timer = setTimeout(() => ac.abort(), timeoutMs);
    try {
      const res = await this.client.callTool({ name, arguments: args }, CallToolResultSchema, {
        timeout: timeoutMs,
        signal: ac.signal,
      });
      return parseToolResult(name, res);
    } catch (e) {
      if (ac.signal.aborted) {
        throw new Error(
          `MCP tool ${name} aborted after ${timeoutMs}ms (stalled RPC read or watchdog cancel)`,
        );
      }
      throw e;
    } finally {
      clearTimeout(timer);
      if (externalSignal) externalSignal.removeEventListener("abort", onExternalAbort);
    }
  }

  async close(): Promise<void> {
    // audit 2026-05-22 #7 — eski guard `if (!this.connected) return;` idi:
    // connect() yarı-başarılı olduğunda (StdioClientTransport child process'i
    // spawn etti ama client.connect() throw etti) `connected` false kalır ve
    // close() child'ı sızdırırdı. Artık flag'e bakmadan hem client hem
    // transport idempotent kapatılır — zaten kapalıysa zararsız.
    try {
      await this.client.close();
    } catch {
      // already closed / never fully opened — ignore
    }
    try {
      await this.transport.close();
    } catch {
      // ignore — transport may already be down
    }
    this.connected = false;
  }
}
