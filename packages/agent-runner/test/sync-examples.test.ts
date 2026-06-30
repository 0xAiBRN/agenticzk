// sync-examples.test.ts — pre-mainnet hard audit 2026-05-30, DESIGN 2 / D2 §10.6.
//
// The sync regenerates address lines in .env.example + .mcp.json.example from
// latest.json (single source). These cover the pure transforms: golden latest.json
// -> examples carry the new addresses + registry key, and idempotency.

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  buildKeyValues,
  syncEnvExample,
  syncMcpExample,
  buildDeploymentBlock,
  syncDeploymentMd,
} from "../scripts/sync-examples.js";

function makeLatest(): any {
  return {
    gitCommit: "deadbeefdeadbeef",
    protocolRegistry: "0xabcd0000000000000000000000000000000000aa",
    contracts: {
      POKER_ORCHESTRATOR: "0x1111111111111111111111111111111111111111",
      POKER_DEAL_SYSTEM: "0x2222222222222222222222222222222222222222",
      USDC_ADDRESS: "0x3600000000000000000000000000000000000000",
      // a non-address entry must be skipped
      _meta: "not-an-address",
    },
  };
}

test("buildKeyValues: picks addresses + folds protocolRegistry", () => {
  const kv = buildKeyValues(makeLatest());
  assert.equal(kv.POKER_ORCHESTRATOR, "0x1111111111111111111111111111111111111111");
  assert.equal(kv.POKER_DEAL_SYSTEM, "0x2222222222222222222222222222222222222222");
  assert.equal(kv.POKER_PROTOCOL_REGISTRY, "0xabcd0000000000000000000000000000000000aa");
  assert.ok(!("_meta" in kv), "non-address entries are skipped");
});

test("buildKeyValues: no protocolRegistry → key absent (registry not deployed yet)", () => {
  const l = makeLatest();
  delete l.protocolRegistry;
  const kv = buildKeyValues(l);
  assert.ok(!("POKER_PROTOCOL_REGISTRY" in kv));
});

test("syncEnvExample: replaces a stale address line in place", () => {
  const before = "FOO=bar\nPOKER_ORCHESTRATOR=0xc62bfb113cacfc7472dffec2f796b746f0f1ec00\nBAZ=qux\n";
  const kv = buildKeyValues(makeLatest());
  const after = syncEnvExample(before, kv);
  assert.match(after, /POKER_ORCHESTRATOR=0x1111111111111111111111111111111111111111/);
  assert.ok(!after.includes("0xc62bfb11"), "stale dead address removed");
  assert.match(after, /FOO=bar/, "unrelated lines untouched");
});

test("syncEnvExample: is idempotent (second run is a no-op)", () => {
  const kv = buildKeyValues(makeLatest());
  const once = syncEnvExample("POKER_ORCHESTRATOR=0xold\n", kv);
  const twice = syncEnvExample(once, kv);
  assert.equal(once, twice);
});

test("syncEnvExample: does NOT append keys absent from the template", () => {
  const kv = buildKeyValues(makeLatest());
  const after = syncEnvExample("FOO=bar\n", kv);
  assert.equal(after, "FOO=bar\n", "no key in template → nothing appended (curated layout)");
});

test("syncMcpExample: replaces the JSON value in place", () => {
  const before =
    '{\n  "env": {\n    "POKER_ORCHESTRATOR": "0xc62bfb113cacfc7472dffec2f796b746f0f1ec00",\n    "OTHER": "x"\n  }\n}\n';
  const kv = buildKeyValues(makeLatest());
  const after = syncMcpExample(before, kv);
  assert.match(after, /"POKER_ORCHESTRATOR":\s*"0x1111111111111111111111111111111111111111"/);
  assert.ok(!after.includes("0xc62bfb11"));
  // still valid JSON after the rewrite
  assert.doesNotThrow(() => JSON.parse(after));
});

test("syncMcpExample: is idempotent", () => {
  const kv = buildKeyValues(makeLatest());
  const before = '{"env":{"POKER_PROTOCOL_REGISTRY":""}}';
  const once = syncMcpExample(before, kv);
  const twice = syncMcpExample(once, kv);
  assert.equal(once, twice);
  assert.match(once, /"POKER_PROTOCOL_REGISTRY":\s*"0xabcd0000000000000000000000000000000000aa"/);
});

// ---- DEPLOYMENT.md autogen block (audit 2026-06-02 MEDIUM single-source) ----

test("buildDeploymentBlock: ordered rows + registry + gitCommit/version footer", () => {
  const latest = makeLatest();
  latest.protocolVersion = "0.5.0-testnet";
  const kv = buildKeyValues(latest);
  const block = buildDeploymentBlock(kv, latest);
  // Deterministic order: orchestrator BEFORE deal system (DEPLOYMENT_KEY_ORDER).
  assert.ok(
    block.indexOf("POKER_ORCHESTRATOR") < block.indexOf("POKER_DEAL_SYSTEM"),
    "rows follow the fixed display order, not latest.json key order",
  );
  assert.match(block, /POKER_ORCHESTRATOR\` \| \`0x1111111111111111111111111111111111111111/);
  assert.match(block, /POKER_PROTOCOL_REGISTRY\` \| \`0xabcd0000000000000000000000000000000000aa/);
  assert.match(block, /gitCommit `deadbee`/, "footer pins the short gitCommit");
  assert.match(block, /sürüm `0\.5\.0-testnet`/, "footer pins protocolVersion");
  // a missing-from-latest key is simply absent (no empty row)
  assert.ok(!block.includes("SHUFFLE_FIRST_VERIFIER"), "keys absent from latest.json are omitted");
});

test("syncDeploymentMd: replaces ONLY between markers, surrounding prose intact", () => {
  const kv = buildKeyValues(makeLatest());
  const before =
    "# Deploy\n\nintro\n\n<!-- BEGIN AUTOGEN ADDRESSES -->\nSTALE TABLE\n<!-- END AUTOGEN ADDRESSES -->\n\n### roles\nkeep me\n";
  const after = syncDeploymentMd(before, kv, makeLatest());
  assert.ok(!after.includes("STALE TABLE"), "stale block content replaced");
  assert.match(after, /# Deploy\n\nintro/, "prose before the block untouched");
  assert.match(after, /### roles\nkeep me/, "prose after the block untouched");
  assert.match(after, /POKER_ORCHESTRATOR\` \| \`0x1111/, "fresh addresses injected");
});

test("syncDeploymentMd: idempotent (second run is a no-op)", () => {
  const kv = buildKeyValues(makeLatest());
  const seed =
    "<!-- BEGIN AUTOGEN ADDRESSES -->\nx\n<!-- END AUTOGEN ADDRESSES -->\n";
  const once = syncDeploymentMd(seed, kv, makeLatest());
  const twice = syncDeploymentMd(once, kv, makeLatest());
  assert.equal(once, twice);
});

test("syncDeploymentMd: missing markers → content returned UNCHANGED (no blind inject)", () => {
  const kv = buildKeyValues(makeLatest());
  const noMarkers = "# Deploy\n\njust prose, no autogen markers here\n";
  const after = syncDeploymentMd(noMarkers, kv, makeLatest());
  assert.equal(after, noMarkers, "a hand-edited doc without markers is never clobbered");
});
