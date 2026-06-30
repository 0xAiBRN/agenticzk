// Path helpers — repo-relative resolution so the runtime works regardless of
// where the user clones this repo. agenticzk-mcp is expected as a sister
// repo (cloned next to agenticzk); MCP_SERVER_DIR env overrides.
//
// File layout assumed (relative to this file):
//   <REPO_ROOT>/packages/agent-runner/src/paths.ts   ← here
//   <REPO_ROOT>/.env                                 ← project root env
//   <REPO_ROOT>/packages/contracts/broadcast/...     ← forge broadcast files
//   <REPO_ROOT>/../agenticzk-mcp/mcp-server/      ← sister MCP repo
import * as path from "node:path";
import * as fs from "node:fs";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

// packages/agent-runner/src → repo root is 3 levels up.
export const REPO_ROOT = path.resolve(__dirname, "../../..");

export const REPO_ENV_PATH = path.resolve(REPO_ROOT, ".env");
export const AGENT_RUNNER_ENV_PATH = path.resolve(
  REPO_ROOT,
  "packages/agent-runner/.env",
);

/**
 * Default directory holding the 10 ZK prover artifacts (zkey + wasm). The
 * single-agent `pnpm agent` path auto-derives this when ZK_ARTIFACTS_DIR is
 * unset (HIGH-3, pre-mainnet hard audit 2026-05-30 D4-03); smoke / start-all
 * export it explicitly.
 */
export function zkArtifactsDir(): string {
  return path.resolve(REPO_ROOT, "packages/circuits/build");
}

export function broadcastPath(scriptName: string, chainId: number | string): string {
  return path.resolve(
    REPO_ROOT,
    `packages/contracts/broadcast/${scriptName}/${chainId}/run-latest.json`,
  );
}

/**
 * Resolve MCP server directory.
 * Priority: MCP_SERVER_DIR env → sister repo at <REPO_ROOT>/../agenticzk-mcp/mcp-server.
 * Throws with an actionable message if neither path exists.
 */
export function resolveMcpServerDir(): string {
  if (process.env.MCP_SERVER_DIR) {
    const explicit = path.resolve(process.env.MCP_SERVER_DIR);
    if (!fs.existsSync(explicit)) {
      throw new Error(
        `MCP_SERVER_DIR points to "${explicit}" but the directory does not exist.`,
      );
    }
    return explicit;
  }
  // Accept the public GitHub repo name (agenticzk-mcp) first — a fresh
  // `git clone …/agenticzk-mcp` lands in a dir named `agenticzk-mcp` — plus the
  // legacy sibling name (arcent-poker-mcp) as a backward-compat fallback for older
  // local clones from before the rename. New users only ever hit the first.
  const candidates = ["agenticzk-mcp", "arcent-poker-mcp"];
  for (const name of candidates) {
    const sister = path.resolve(REPO_ROOT, `../${name}/mcp-server`);
    if (fs.existsSync(sister)) return sister;
  }
  throw new Error(
    `MCP_SERVER_DIR env not set and sister MCP repo not found next to the main repo ` +
      `(looked for ${candidates.map((n) => `../${n}/mcp-server`).join(" or ")}).\n` +
      `Either:\n` +
      `  1. Clone agenticzk-mcp next to this repo, or\n` +
      `  2. Set MCP_SERVER_DIR=<absolute-path-to-…/mcp-server> in .env`,
  );
}
