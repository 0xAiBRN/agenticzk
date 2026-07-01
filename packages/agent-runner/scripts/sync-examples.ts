// sync-examples.ts — regenerate .env.example + .mcp.json.example from latest.json
// (pre-mainnet hard audit 2026-05-30, DESIGN 2 / D2 §7, Codex HIGH-2 single-source).
//
// latest.json is the SINGLE SOURCE OF TRUTH for deployed addresses. This script
// rewrites the address lines in both example files from latest.json.contracts so
// they can never go stale again (the manual drift that produced the 0xc62bfb11
// (dead) vs 0xe9abd867 (live) mismatch). It ALSO upserts the two versioning
// fields (POKER_PROTOCOL_REGISTRY + POKER_PROTOCOL_VERSION_UINT).
//
// Idempotent: each key is upserted in place (existing line replaced, missing line
// appended). Run as the FINAL step of the redeploy runbook (D2 §6 step 6) so a
// redeploy that changes every address regenerates both examples automatically.
//
// Usage:
//   tsx scripts/sync-examples.ts            # rewrite both example files
//   tsx scripts/sync-examples.ts --check    # exit 1 if a rewrite WOULD change a file (CI drift guard)

import "../src/load-env.js";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
// buildKeyValues lives in the side-effect-free src/release-keyvalues.ts so the
// runtime-env writer can reuse it WITHOUT pulling load-env (rank3, deploy-hygiene
// audit 2026-06-13). Imported for local use + re-exported below for backward-compat.
import { buildKeyValues } from "../src/release-keyvalues.js";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const CHAIN_ID = Number(process.env.ARC_CHAIN_ID ?? 5042002);
const LATEST_PATH = path.resolve(REPO_ROOT, "packages/contracts/deployments", String(CHAIN_ID), "latest.json");
const ENV_EXAMPLE = path.resolve(REPO_ROOT, ".env.example");
const MCP_EXAMPLE = path.resolve(REPO_ROOT, ".mcp.json.example");
const DEPLOY_MD = path.resolve(REPO_ROOT, "docs/DEPLOYMENT.md");

const CHECK = process.argv.includes("--check");

// buildKeyValues — the contract-address + protocolRegistry key map. Definition
// moved to src/release-keyvalues.ts (rank3); re-exported here so the unit test
// and any existing importer that reads it from sync-examples keep working.
export { buildKeyValues };

/** Idempotent KEY=value upsert for a dotenv-style file. */
export function syncEnvExample(content: string, kv: Record<string, string>): string {
    let out = content;
    for (const [key, val] of Object.entries(kv)) {
        const re = new RegExp(`^${key}=.*$`, "m");
        if (re.test(out)) {
            out = out.replace(re, `${key}=${val}`);
        }
        // NOTE: do NOT append missing keys to .env.example — its layout is
        // hand-curated with section comments. A redeploy only CHANGES values of
        // keys that already exist; new keys are added to the template manually.
    }
    return out;
}

/** Idempotent "KEY": "value" upsert for the JSON example (string-level so the
 *  hand-written comments + structure survive — JSON.parse/stringify would drop
 *  the `_comment_` ordering and reflow the file). */
export function syncMcpExample(content: string, kv: Record<string, string>): string {
    let out = content;
    for (const [key, val] of Object.entries(kv)) {
        // matches  "KEY": "0x..."   (value is any non-quote run)
        const re = new RegExp(`("${key}"\\s*:\\s*")[^"]*(")`, "m");
        if (re.test(out)) {
            out = out.replace(re, `$1${val}$2`);
        }
    }
    return out;
}

/** Stable display order for the DEPLOYMENT.md autogen address table. Keeps the
 *  generated block deterministic regardless of latest.json key ordering, so the
 *  --check drift guard never false-fires on reordering alone. */
export const DEPLOYMENT_KEY_ORDER = [
    "POKER_ORCHESTRATOR", "POKER_TABLE_SYSTEM", "POKER_BET_SYSTEM",
    "POKER_SHOWDOWN_SYSTEM", "POKER_DEAL_SYSTEM", "POKER_DECRYPT_SYSTEM",
    "POKER_HAND_FLOW_ROUTER", "POKER_CARD_POINT_LOOKUP", "POKER_SHOWDOWN_INVOKER",
    "SHUFFLE_FIRST_VERIFIER", "SHUFFLE_MID_VERIFIER", "SHUFFLE_LAST_VERIFIER",
    "DECK_COMMIT_VERIFIER", "DECRYPT_VERIFIER",
    "IDENTITY_REGISTRY", "REPUTATION_REGISTRY", "VALIDATION_REGISTRY", "USDC_ADDRESS",
];

const DEPLOY_BEGIN = "<!-- BEGIN AUTOGEN ADDRESSES";
const DEPLOY_END = "<!-- END AUTOGEN ADDRESSES -->";

/** Build the machine-owned address block for DEPLOYMENT.md from latest.json.
 *  Addresses are the ONLY version-specific data kept in the doc; per-deploy
 *  feature history lives in CHANGELOG + git (a "current state" doc must not
 *  hand-maintain snapshot data — that is exactly what went stale, audit
 *  2026-06-02 MEDIUM). Keyed by the env-key names latest.json already uses, so
 *  no fragile contract-name↔env-key mapping is needed. */
export function buildDeploymentBlock(kv: Record<string, string>, latest: any): string {
    const rows = DEPLOYMENT_KEY_ORDER
        .filter((k) => kv[k])
        .map((k) => `| \`${k}\` | \`${kv[k]}\` |`);
    if (latest?.protocolRegistry && /^0x[a-fA-F0-9]{40}$/.test(latest.protocolRegistry)) {
        rows.push(`| \`POKER_PROTOCOL_REGISTRY\` | \`${latest.protocolRegistry}\` |`);
    }
    const commit = String(latest?.gitCommit ?? "?").slice(0, 7);
    const ver = latest?.protocolVersion ?? latest?.version ?? "?";
    return [
        `${DEPLOY_BEGIN} — scripts/sync-examples.ts latest.json'dan üretir, ELLE DÜZENLEME -->`,
        `<!-- kaynak: packages/contracts/deployments/${CHAIN_ID}/latest.json -->`,
        ``,
        `| Env key | Adres |`,
        `|---|---|`,
        ...rows,
        ``,
        `_gitCommit \`${commit}\` · sürüm \`${ver}\` · \`sync-examples.ts\` üretti — drift olursa \`latest.json\` tek otorite._`,
        DEPLOY_END,
    ].join("\n");
}

/** Replace the autogen-delimited address block in DEPLOYMENT.md. The markers
 *  MUST already exist (we never inject blindly into prose); if absent, skip with
 *  a warning so a hand-edited doc is never clobbered. */
export function syncDeploymentMd(content: string, kv: Record<string, string>, latest: any): string {
    const beginIdx = content.indexOf(DEPLOY_BEGIN);
    const endIdx = content.indexOf(DEPLOY_END);
    if (beginIdx === -1 || endIdx === -1 || endIdx < beginIdx) {
        console.warn("[sync-examples] DEPLOYMENT.md autogen markers not found — skipped");
        return content;
    }
    return content.slice(0, beginIdx) + buildDeploymentBlock(kv, latest) + content.slice(endIdx + DEPLOY_END.length);
}

function processFile(
    file: string,
    kind: "env" | "mcp" | "deploy",
    kv: Record<string, string>,
    latest?: any,
): boolean {
    if (!fs.existsSync(file)) {
        console.warn(`[sync-examples] ${file} not found — skipped`);
        return false;
    }
    const before = fs.readFileSync(file, "utf8");
    const after =
        kind === "env" ? syncEnvExample(before, kv)
        : kind === "mcp" ? syncMcpExample(before, kv)
        : syncDeploymentMd(before, kv, latest);
    if (before === after) {
        console.log(`[sync-examples] ${path.basename(file)} — already in sync`);
        return false;
    }
    if (CHECK) {
        console.error(`[sync-examples] ${path.basename(file)} is OUT OF SYNC with latest.json (run sync-examples.ts)`);
        return true; // signals drift
    }
    fs.writeFileSync(file, after);
    console.log(`[sync-examples] ${path.basename(file)} — regenerated from latest.json`);
    return true;
}

function main() {
    if (!fs.existsSync(LATEST_PATH)) {
        throw new Error(`[sync-examples] latest.json yok: ${LATEST_PATH}`);
    }
    const latest = JSON.parse(fs.readFileSync(LATEST_PATH, "utf8"));
    const kv = buildKeyValues(latest);
    console.log(`[sync-examples] source: ${LATEST_PATH} (gitCommit=${(latest.gitCommit ?? "?").slice(0, 7)}, ${Object.keys(kv).length} keys)`);

    const envDrift = processFile(ENV_EXAMPLE, "env", kv);
    const mcpDrift = processFile(MCP_EXAMPLE, "mcp", kv);
    const deployDrift = processFile(DEPLOY_MD, "deploy", kv, latest);

    if (CHECK && (envDrift || mcpDrift || deployDrift)) {
        process.exit(1); // CI drift guard
    }
    console.log("[sync-examples] DONE");
}

// Run only when executed directly (not when imported by the unit test, which
// exercises the pure transform functions against in-memory fixtures).
if (import.meta.url === `file://${process.argv[1]}`) {
    main();
}
