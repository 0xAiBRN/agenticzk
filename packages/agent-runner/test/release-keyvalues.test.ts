// release-keyvalues.test.ts — deploy-hygiene audit 2026-06-13 (rank3).
//
// The pure deployment-identity derivation shared by sync-examples.ts (templates)
// and sync-runtime-env.ts (the canonical runtime .env). These cover buildRuntimeEnv
// (addresses + registry + version triplet) and upsertEnvContent (the
// replace-in-place / append-when-machine-owned upsert that keeps the runtime .env
// in lock-step with latest.json without ever touching the surrounding secrets).

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  buildKeyValues,
  buildRuntimeEnv,
  upsertEnvContent,
} from "../src/release-keyvalues.js";

function makeLatest(): any {
  return {
    gitCommit: "deadbeefdeadbeef",
    protocolVersion: "0.6.5-testnet-pre-mainnet",
    protocolRegistry: "0xabcd0000000000000000000000000000000000aa",
    contracts: {
      POKER_ORCHESTRATOR: "0x1111111111111111111111111111111111111111",
      POKER_DEAL_SYSTEM: "0x2222222222222222222222222222222222222222",
      USDC_ADDRESS: "0x3600000000000000000000000000000000000000",
      _meta: "not-an-address",
    },
    protocolRelease: {
      version: 6,
      semver: "0.6.5-testnet-pre-mainnet",
    },
  };
}

test("buildRuntimeEnv: addresses + registry + POKER_PROTOCOL_VERSION_UINT + semver", () => {
  const kv = buildRuntimeEnv(makeLatest());
  assert.equal(kv.POKER_ORCHESTRATOR, "0x1111111111111111111111111111111111111111");
  assert.equal(kv.POKER_PROTOCOL_REGISTRY, "0xabcd0000000000000000000000000000000000aa");
  assert.equal(kv.POKER_PROTOCOL_VERSION_UINT, "6");
  assert.equal(kv.PROTOCOL_VERSION_SEMVER, "0.6.5-testnet-pre-mainnet");
  assert.ok(!("_meta" in kv), "non-address entries skipped");
});

test("buildRuntimeEnv: EXPECTED_PROTOCOL_VERSION_UINT is NOT auto-written (pre-deploy handoff input)", () => {
  // H1/R2 (deploy-hygiene verify 2026-06-13) — auto-writing EXPECTED = the
  // just-registered version makes it stale-by-one and trips the register-release
  // `EXPECTED == latestVersion()+1` assertion on the NEXT deploy cycle. It is an
  // operator-supplied pre-deploy input, never a post-deploy runtime identity.
  const kv = buildRuntimeEnv(makeLatest());
  assert.ok(!("EXPECTED_PROTOCOL_VERSION_UINT" in kv));
});

test("buildRuntimeEnv: no protocolRelease → version keys absent, addresses kept", () => {
  const l = makeLatest();
  delete l.protocolRelease;
  delete l.protocolVersion;
  const kv = buildRuntimeEnv(l);
  assert.ok(!("POKER_PROTOCOL_VERSION_UINT" in kv));
  assert.ok(!("EXPECTED_PROTOCOL_VERSION_UINT" in kv));
  assert.ok(!("PROTOCOL_VERSION_SEMVER" in kv));
  assert.equal(kv.POKER_ORCHESTRATOR, "0x1111111111111111111111111111111111111111");
});

test("buildRuntimeEnv: semver falls back to protocolVersion when release.semver missing", () => {
  const l = makeLatest();
  delete l.protocolRelease.semver;
  const kv = buildRuntimeEnv(l);
  assert.equal(kv.PROTOCOL_VERSION_SEMVER, "0.6.5-testnet-pre-mainnet");
});

test("buildRuntimeEnv: version 0 is not bound (registry InvalidRegistryBinding guard mirror)", () => {
  const l = makeLatest();
  l.protocolRelease.version = 0;
  const kv = buildRuntimeEnv(l);
  assert.ok(!("POKER_PROTOCOL_VERSION_UINT" in kv));
});

test("buildRuntimeEnv superset of buildKeyValues (addresses identical)", () => {
  const l = makeLatest();
  const base = buildKeyValues(l);
  const full = buildRuntimeEnv(l);
  for (const [k, v] of Object.entries(base)) assert.equal(full[k], v);
});

test("upsertEnvContent: replaces an existing key in place, reports it changed", () => {
  const before = "DEPLOYER_PK=0xSECRET\nPOKER_ORCHESTRATOR=0xOLD\nOPENROUTER_API_KEY=sk-xyz\n";
  const [after, changed] = upsertEnvContent(before, { POKER_ORCHESTRATOR: "0xNEW" }, { append: true });
  assert.match(after, /^POKER_ORCHESTRATOR=0xNEW$/m);
  assert.deepEqual(changed, ["POKER_ORCHESTRATOR"]);
  // surrounding secret lines untouched
  assert.match(after, /^DEPLOYER_PK=0xSECRET$/m);
  assert.match(after, /^OPENROUTER_API_KEY=sk-xyz$/m);
});

test("upsertEnvContent: identical value → no change, empty changed list", () => {
  const before = "POKER_ORCHESTRATOR=0xSAME\n";
  const [after, changed] = upsertEnvContent(before, { POKER_ORCHESTRATOR: "0xSAME" }, { append: true });
  assert.equal(after, before);
  assert.deepEqual(changed, []);
});

test("upsertEnvContent: append:true APPENDS a missing key", () => {
  const before = "DEPLOYER_PK=0xSECRET\n";
  const [after, changed] = upsertEnvContent(before, { EXPECTED_PROTOCOL_VERSION_UINT: "6" }, { append: true });
  assert.match(after, /^EXPECTED_PROTOCOL_VERSION_UINT=6$/m);
  assert.deepEqual(changed, ["EXPECTED_PROTOCOL_VERSION_UINT"]);
  assert.match(after, /^DEPLOYER_PK=0xSECRET$/m);
});

test("upsertEnvContent: append:false leaves a missing key alone (hand-curated .env.example)", () => {
  const before = "POKER_ORCHESTRATOR=0xOLD\n";
  const [after, changed] = upsertEnvContent(before, { NEW_KEY: "x" }, { append: false });
  assert.equal(after, before);
  assert.deepEqual(changed, []);
});

test("upsertEnvContent: appends a trailing newline before adding when file lacks one", () => {
  const before = "DEPLOYER_PK=0xSECRET"; // no trailing newline
  const [after] = upsertEnvContent(before, { POKER_PROTOCOL_VERSION_UINT: "6" }, { append: true });
  assert.equal(after, "DEPLOYER_PK=0xSECRET\nPOKER_PROTOCOL_VERSION_UINT=6\n");
});

test("upsertEnvContent: a value containing $ is written literally (no String.replace pattern)", () => {
  const before = "KEY=old\n";
  const [after, changed] = upsertEnvContent(before, { KEY: "a$1b$&c" }, { append: true });
  assert.match(after, /^KEY=a\$1b\$&c$/m);
  assert.deepEqual(changed, ["KEY"]);
});

test("upsertEnvContent: mixed replace + append in one pass", () => {
  const before = "POKER_ORCHESTRATOR=0xOLD\nDEPLOYER_PK=0xSECRET\n";
  const [after, changed] = upsertEnvContent(
    before,
    { POKER_ORCHESTRATOR: "0xNEW", POKER_PROTOCOL_VERSION_UINT: "6" },
    { append: true },
  );
  assert.match(after, /^POKER_ORCHESTRATOR=0xNEW$/m);
  assert.match(after, /^POKER_PROTOCOL_VERSION_UINT=6$/m);
  assert.match(after, /^DEPLOYER_PK=0xSECRET$/m);
  assert.equal(changed.length, 2);
});

// ─── B2 (Codex round-3, 2026-06-13) — duplicate-key reconciliation ────────────
// dotenv.parse keeps the LAST occurrence of a key. A first-only replace would
// leave a stale trailing duplicate that silently wins at load AND makes the
// drift --check false-pass. upsertEnvContent must replace EVERY occurrence.

test("upsertEnvContent: B2 — a stale trailing duplicate is fully reconciled (no stale survivor)", () => {
  const before = "POKER_ORCHESTRATOR=0xOLD\nFOO=bar\nPOKER_ORCHESTRATOR=0xSTALE\n";
  const [after, changed] = upsertEnvContent(before, { POKER_ORCHESTRATOR: "0xNEW" }, { append: true });
  const occurrences = after.match(/^POKER_ORCHESTRATOR=.*$/gm) || [];
  assert.equal(occurrences.length, 2);
  assert.ok(occurrences.every((l) => l === "POKER_ORCHESTRATOR=0xNEW"), "all duplicates reconciled");
  assert.ok(!after.includes("0xSTALE"), "no stale duplicate survives (dotenv-last would have loaded it)");
  assert.deepEqual(changed, ["POKER_ORCHESTRATOR"]);
});

test("upsertEnvContent: B2 — first line already correct but LAST duplicate stale → drift STILL detected", () => {
  // The exact Codex PoC: a first-only matcher sees the first line correct and
  // reports changed=[] (false-pass) while the loaded (last) value is stale.
  const before = "POKER_ORCHESTRATOR=0xNEW\nPOKER_ORCHESTRATOR=0xSTALE\n";
  const [after, changed] = upsertEnvContent(before, { POKER_ORCHESTRATOR: "0xNEW" }, { append: true });
  assert.deepEqual(changed, ["POKER_ORCHESTRATOR"], "drift detected even though the FIRST line matched");
  const occurrences = after.match(/^POKER_ORCHESTRATOR=.*$/gm) || [];
  assert.ok(occurrences.every((l) => l === "POKER_ORCHESTRATOR=0xNEW"));
});

test("upsertEnvContent: B2 — re-run after reconciliation is a true no-op (genuine no-drift)", () => {
  const reconciled = "POKER_ORCHESTRATOR=0xNEW\nFOO=bar\nPOKER_ORCHESTRATOR=0xNEW\n";
  const [after, changed] = upsertEnvContent(reconciled, { POKER_ORCHESTRATOR: "0xNEW" }, { append: true });
  assert.equal(after, reconciled);
  assert.deepEqual(changed, []);
});
