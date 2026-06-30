// F-05 (Codex pre-mainnet readiness audit, 2026-05-20) — eager .env loader.
//
// chain.ts reads process.env into module-level constants AT IMPORT TIME — the
// RPC URLs, ARC_CHAIN_ID, and the ARC_TESTNET chain object. ES modules evaluate
// imports depth-first in source order, so if an entrypoint imports chain.ts
// before it calls dotenv.config(), those constants capture stale public
// defaults and a production agent silently talks to the public Arc RPC / the
// wrong chain id.
//
// Fix: this module runs dotenv.config() as an import-time side effect. Every
// entrypoint MUST list `import "./load-env.js";` as its VERY FIRST import —
// that guarantees .env is loaded before any env-reading module evaluates.
//
// rank1 (deploy-hygiene audit 2026-06-13) — CWD-INDEPENDENT load order. The
// canonical runtime env is packages/agent-runner/.env (it holds the deployed
// addresses + version triplet + secrets). The OLD loader only picked it up via
// the bare dotenv.config() when CWD happened to be packages/agent-runner; from
// any other CWD the stale repo-root .env won — the silent-misbind footgun the
// v6 deploy nearly hit (a fresh orchestrator bound to a stale registry/version
// with zero signal). Load the canonical env FIRST (resolved repo-relative, not
// CWD-relative) so it ALWAYS wins, then the repo-root .env as a fallback, then
// the CWD .env last. dotenv never overrides an already-set key, so load order IS
// precedence: shell env > canonical > repo-root > CWD.
import * as dotenv from "dotenv";
import * as fs from "node:fs";
import * as path from "node:path";
import { AGENT_RUNNER_ENV_PATH, REPO_ENV_PATH, REPO_ROOT } from "./paths.js";

dotenv.config({ path: AGENT_RUNNER_ENV_PATH, override: false }); // canonical runtime env (wins)
dotenv.config({ path: REPO_ENV_PATH, override: false }); // repo-root template / operator secrets
dotenv.config({ override: false }); // ./.env in CWD — lowest-priority fallback

// ── Split-brain guard (rank1) ───────────────────────────────────────────────
// The canonical runtime env and the repo-root env MUST agree on every
// deployment-IDENTITY key they BOTH define — those keys describe ONE on-chain
// deployment, so a divergence means one file is STALE (e.g. a redeploy synced
// agent-runner/.env to v6 but left the repo-root .env on v2). After the
// load-order fix above the canonical value always wins, so this can no longer
// silently misbind — but a stale identity file is still rot that WILL bite any
// tool that reads the other file (the exact deploy-arc.ts:82 footgun), so
// surface it instead of letting it sit.
//   - repo-root .env is a REAL in-repo file (clone-user): a conflict is a hard
//     misconfiguration → THROW (a clone must never split-brain).
//   - repo-root .env is a SYMLINK to an out-of-repo secrets file (dev box): the
//     canonical already wins + the secrets file is owner-controlled (cleanup is
//     a gated decision), so WARN loudly instead of bricking the runtime. The
//     WARN upgrades to a throw automatically once the stale deployment keys are
//     removed from the secrets file (no conflict → silent).
const SPLIT_BRAIN_KEYS = [
  "POKER_ORCHESTRATOR", "POKER_TABLE_SYSTEM", "POKER_BET_SYSTEM",
  "POKER_DEAL_SYSTEM", "POKER_DECRYPT_SYSTEM", "POKER_SHOWDOWN_SYSTEM",
  "POKER_SHOWDOWN_INVOKER", "POKER_HAND_FLOW_ROUTER", "POKER_CARD_POINT_LOOKUP",
  "SHUFFLE_FIRST_VERIFIER", "SHUFFLE_MID_VERIFIER", "SHUFFLE_LAST_VERIFIER",
  "DECK_COMMIT_VERIFIER", "DECRYPT_VERIFIER",
  "IDENTITY_REGISTRY", "VALIDATION_REGISTRY", "USDC_ADDRESS",
  "POKER_PROTOCOL_REGISTRY",
  "POKER_PROTOCOL_VERSION_UINT", "EXPECTED_PROTOCOL_VERSION_UINT",
  "PROTOCOL_VERSION_SEMVER",
];

function assertNoSplitBrainEnv(): void {
  // Tests stub env via fixtures, not these real files — skip to avoid noise.
  if (process.env.VITEST || process.env.NODE_ENV === "test") return;
  let canon: Record<string, string>;
  let root: Record<string, string>;
  try { canon = dotenv.parse(fs.readFileSync(AGENT_RUNNER_ENV_PATH)); } catch { return; }
  try { root = dotenv.parse(fs.readFileSync(REPO_ENV_PATH)); } catch { return; }
  const conflicts: string[] = [];
  for (const k of SPLIT_BRAIN_KEYS) {
    const a = (canon[k] ?? "").trim();
    const b = (root[k] ?? "").trim();
    if (a && b && a.toLowerCase() !== b.toLowerCase()) {
      conflicts.push(`  ${k}: agent-runner/.env=${a}  ≠  repo-root .env=${b}`);
    }
  }
  if (conflicts.length === 0) return;

  let rootIsExternalSymlink = false;
  try {
    if (fs.lstatSync(REPO_ENV_PATH).isSymbolicLink()) {
      rootIsExternalSymlink = !fs.realpathSync(REPO_ENV_PATH).startsWith(REPO_ROOT + path.sep);
    }
  } catch { /* not a symlink / unreadable — treat as real file */ }

  const msg =
    "[load-env] SPLIT-BRAIN .env — the canonical runtime env (packages/agent-runner/.env) " +
    "and the repo-root .env disagree on deployment-identity keys (one is STALE):\n" +
    conflicts.join("\n") +
    "\nThe canonical value WINS at runtime. Resync from latest.json " +
    "(`pnpm --filter @agenticzk/agent-runner sync:runtime-env`) and keep the " +
    "repo-root env to SECRETS only.";

  if (rootIsExternalSymlink) {
    console.error(
      "⚠ " + msg +
      "\n  (repo-root .env is an out-of-repo secrets symlink — canonical already wins; " +
      "this WARN becomes a hard error once the stale deployment keys are stripped from it.)",
    );
  } else {
    throw new Error(msg);
  }
}
assertNoSplitBrainEnv();
