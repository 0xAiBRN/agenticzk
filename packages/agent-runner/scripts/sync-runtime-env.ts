// sync-runtime-env.ts — regenerate the CANONICAL runtime env
// (packages/agent-runner/.env) deployment identity from latest.json.
//
// rank3 (deploy-hygiene audit 2026-06-13). latest.json is the SINGLE SOURCE OF
// TRUTH for deployed addresses + the registered release. sync-examples.ts keeps
// the *.example + DEPLOYMENT.md in sync, but the file the runtime ACTUALLY reads
// (packages/agent-runner/.env) had NO auto-writer — every redeploy needed a
// manual 14-address + version-triplet copy, and a forgotten copy produced the v6
// doctor 12-fail (env ≠ manifest). This writer closes that gap so a redeploy can
// NEVER leave the runtime env stale.
//
// Deliberately does NOT `import "../src/load-env.js"`: it runs during
// register-release BEFORE the runtime env is fresh, and the load-env split-brain
// guard reads these very files (importing it here would recurse). It needs no env
// beyond ARC_CHAIN_ID (defaulted). The identity logic is the SAME pure module
// (release-keyvalues.ts) sync-examples uses.
//
// Usage:
//   tsx scripts/sync-runtime-env.ts           # upsert identity keys into the canonical .env
//   tsx scripts/sync-runtime-env.ts --check    # exit 1 if a write WOULD change it (drift guard)

import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { buildRuntimeEnv, upsertEnvContent } from "../src/release-keyvalues.js";
import { AGENT_RUNNER_ENV_PATH, REPO_ROOT } from "../src/paths.js";

// rec #5 (Codex round-3, 2026-06-13) — resolve the chain id explicitly and NEVER
// fall back to the testnet default silently: a sync run against the wrong
// deployment file (wrong latest.json) would otherwise be invisible. Order:
// --chain-id=N / --chain-id N → ARC_CHAIN_ID → announced default.
function resolveChainId(): number {
    const inline = process.argv.find((a) => a.startsWith("--chain-id="));
    const flagIdx = process.argv.indexOf("--chain-id");
    const raw = inline
        ? inline.slice("--chain-id=".length)
        : flagIdx >= 0
          ? process.argv[flagIdx + 1]
          : process.env.ARC_CHAIN_ID;
    if (raw !== undefined && raw.trim() !== "") {
        // An explicit-but-INVALID chain id is an operator error — fail loudly
        // rather than silently falling back to testnet (Codex round-4 follow-up #2).
        const n = Number(raw);
        if (!Number.isInteger(n) || n <= 0) {
            console.error(
                `[sync-runtime-env] invalid chain id ${JSON.stringify(raw)} ` +
                "(from --chain-id / ARC_CHAIN_ID) — refusing to guess. Pass a positive integer.",
            );
            process.exit(1);
        }
        return n;
    }
    console.warn(
        "[sync-runtime-env] no --chain-id / ARC_CHAIN_ID set — defaulting to 5042002 (Arc testnet). " +
        "Pass --chain-id=<id> to target another deployment.",
    );
    return 5042002;
}
const CHAIN_ID = resolveChainId();
const LATEST_PATH = path.resolve(
    REPO_ROOT,
    "packages/contracts/deployments",
    String(CHAIN_ID),
    "latest.json",
);
const CHECK = process.argv.includes("--check");

function main(): void {
    if (!fs.existsSync(LATEST_PATH)) {
        console.error(`[sync-runtime-env] latest.json yok: ${LATEST_PATH}`);
        process.exit(1);
    }
    const latest = JSON.parse(fs.readFileSync(LATEST_PATH, "utf8"));
    const kv = buildRuntimeEnv(latest);
    const target = AGENT_RUNNER_ENV_PATH;

    if (!fs.existsSync(target)) {
        // No canonical runtime env yet. A fresh clone creates it from .env.example
        // first (that carries the secret placeholders); we never fabricate a
        // secret-less .env that would boot an agent with no signing key.
        console.error(
            `[sync-runtime-env] canonical runtime env not found: ${target}\n` +
            `  Create it first (cp .env.example ${path.relative(REPO_ROOT, target)}, fill secrets), then re-run.`,
        );
        process.exit(1);
    }

    const before = fs.readFileSync(target, "utf8");
    const [after, changed] = upsertEnvContent(before, kv, { append: true });
    const commit = String(latest.gitCommit ?? "?").slice(0, 7);

    if (changed.length === 0) {
        console.log(`[sync-runtime-env] already in sync (${Object.keys(kv).length} identity keys, gitCommit=${commit})`);
        return;
    }
    if (CHECK) {
        console.error(
            `[sync-runtime-env] OUT OF SYNC with latest.json — ${changed.length} keys would change: ` +
            `${changed.join(", ")} (run: pnpm --filter @agenticzk/agent-runner sync:runtime-env)`,
        );
        process.exit(1);
    }
    // F3 (deploy-hygiene verify 2026-06-13) — defense-in-depth: never write THROUGH
    // a symlink that points outside the repo (e.g. an owner-controlled secrets
    // file). The canonical runtime env must be a real in-repo file; refuse rather
    // than clobber secrets.
    try {
        if (fs.lstatSync(target).isSymbolicLink() && !fs.realpathSync(target).startsWith(REPO_ROOT + path.sep)) {
            console.error(
                `[sync-runtime-env] REFUSING to write — ${target} is a symlink to an out-of-repo target ` +
                `(${fs.realpathSync(target)}). The canonical runtime env must be a real in-repo file.`,
            );
            process.exit(1);
        }
    } catch { /* lstat failed / not a symlink — proceed */ }
    fs.writeFileSync(target, after);
    console.log(
        `[sync-runtime-env] ${path.basename(target)} synced from latest.json (gitCommit=${commit}) — ` +
        `changed ${changed.length}: ${changed.join(", ")}`,
    );
}

// Run only when executed directly (not when imported).
if (import.meta.url === `file://${process.argv[1]}`) {
    main();
}
