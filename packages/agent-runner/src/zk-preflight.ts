// zk-preflight.ts — HIGH-3 (pre-mainnet hard audit 2026-05-30 D4-03).
//
// Boot-time guard for the single-agent clone-and-play path (`pnpm agent`). The
// MCP server eagerly imports the ZK prover and throws on the first missing
// artifact deep inside mcp.connect(), surfacing as an opaque child-process
// crash. This module resolves the 10 required artifacts up front and throws an
// actionable error naming each missing file + the fix command, mirroring the
// seed / state-machine boot hard-fail.
//
// The relpath list is the source of truth shared with start-all.sh
// (ZK_ARTIFACT_RELPATHS there) — keep the two lists in sync.

import * as path from "node:path";
import * as fs from "node:fs";

/** [envKey, relpath-under-ZK_ARTIFACTS_DIR] for the 10 artifacts the MCP prover requires. */
export const ZK_ARTIFACT_RELPATHS: readonly (readonly [string, string])[] = [
  ["ZK_SHUFFLE_FIRST_ZKEY", "shuffle_first_n52_final.zkey"],
  ["ZK_SHUFFLE_FIRST_WASM", "shuffle_first_n52_js/shuffle_first_n52.wasm"],
  ["ZK_SHUFFLE_MID_ZKEY", "shuffle_mid_n52_final.zkey"],
  ["ZK_SHUFFLE_MID_WASM", "shuffle_mid_n52_js/shuffle_mid_n52.wasm"],
  ["ZK_SHUFFLE_LAST_ZKEY", "shuffle_last_n52_final.zkey"],
  ["ZK_SHUFFLE_LAST_WASM", "shuffle_last_n52_js/shuffle_last_n52.wasm"],
  ["ZK_DECK_COMMIT_ZKEY", "deck_commit_n52_final.zkey"],
  ["ZK_DECK_COMMIT_WASM", "deck_commit_n52_js/deck_commit_n52.wasm"],
  ["ZK_DECRYPT_ZKEY", "elgamal_decrypt_final.zkey"],
  ["ZK_DECRYPT_WASM", "elgamal_decrypt_js/elgamal_decrypt.wasm"],
];

/**
 * Returns the missing artifacts as `ENVKEY=resolvedPath` strings. An explicit
 * env override for an artifact wins over the zkDir-relative path (mirrors
 * start-all.sh resolution order). Pure + injectable (env + existsSync) so the
 * resolution logic is unit-testable without touching disk.
 */
export function findMissingZkArtifacts(
  zkDir: string,
  env: Record<string, string | undefined> = process.env,
  existsSync: (p: string) => boolean = fs.existsSync,
): string[] {
  const missing: string[] = [];
  for (const [envKey, relpath] of ZK_ARTIFACT_RELPATHS) {
    const override = env[envKey];
    const resolved =
      override && override.length > 0
        ? path.resolve(override)
        : path.resolve(zkDir, relpath);
    if (!existsSync(resolved)) missing.push(`${envKey}=${resolved}`);
  }
  return missing;
}

/**
 * Throws an actionable error if any of the 10 ZK artifacts is missing. A no-op
 * when all are present, so smoke / start-all (which already export
 * ZK_ARTIFACTS_DIR + ship the artifacts) are unaffected.
 */
export function assertZkArtifacts(zkDir: string): void {
  const missing = findMissingZkArtifacts(zkDir);
  if (missing.length === 0) return;
  throw new Error(
    `ZK artifacts missing (${missing.length}/${ZK_ARTIFACT_RELPATHS.length}) — the agent ` +
      `cannot prove shuffles/decrypts without them:\n` +
      missing.map((m) => `  - ${m}`).join("\n") +
      `\n\nFetch them (checksum-verified against the on-chain circuitSetHash; ceremony-bound release) with:\n` +
      `  pnpm --filter @agenticzk/agent-runner fetch:zk\n` +
      `then set ZK_ARTIFACTS_DIR to packages/circuits/build (resolved: ${zkDir}).\n` +
      `For local-only circuit dev, build them with the per-circuit scripts in\n` +
      `packages/circuits/scripts/ (compile-*.sh).`,
  );
}
