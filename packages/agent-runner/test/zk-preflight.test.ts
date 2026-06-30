// zk-preflight.test.ts — HIGH-3 (pre-mainnet hard audit 2026-05-30 D4-03).

import { test } from "node:test";
import assert from "node:assert/strict";
import * as path from "node:path";

import {
  ZK_ARTIFACT_RELPATHS,
  findMissingZkArtifacts,
  assertZkArtifacts,
} from "../src/zk-preflight.js";
import { zkArtifactsDir } from "../src/paths.js";

test("ZK_ARTIFACT_RELPATHS lists exactly the 10 MCP prover artifacts", () => {
  assert.equal(ZK_ARTIFACT_RELPATHS.length, 10);
});

test("findMissingZkArtifacts: all present (existsSync=true) → empty", () => {
  assert.deepEqual(findMissingZkArtifacts("/zk", {}, () => true), []);
});

test("findMissingZkArtifacts: all absent (existsSync=false) → 10 ENVKEY=path entries", () => {
  const missing = findMissingZkArtifacts("/zk", {}, () => false);
  assert.equal(missing.length, 10);
  assert.ok(missing[0].startsWith("ZK_SHUFFLE_FIRST_ZKEY="), "entries are ENVKEY=path");
  assert.ok(missing.every((m) => m.includes("/zk/")), "default paths resolve under zkDir");
});

test("findMissingZkArtifacts: explicit env override wins over zkDir relpath", () => {
  const probed: string[] = [];
  const env = { ZK_DECRYPT_ZKEY: "/custom/decrypt.zkey" };
  findMissingZkArtifacts("/zk", env, (p) => {
    probed.push(p);
    return true;
  });
  assert.ok(probed.includes(path.resolve("/custom/decrypt.zkey")), "override path probed");
  assert.ok(
    !probed.some((p) => p.endsWith("elgamal_decrypt_final.zkey")),
    "default relpath skipped when overridden",
  );
});

test("assertZkArtifacts: throws actionable error listing missing + honest recovery hint", () => {
  assert.throws(
    () => assertZkArtifacts("/definitely/not/a/real/zk/dir/xyz"),
    // v4 audit 2026-06-11 (HC#9) — the recovery hint must point to REAL paths,
    // not the nonexistent `pnpm build:all`: ceremony-bound release bundle +
    // ZK_ARTIFACTS_DIR override + the actual per-circuit scripts dir.
    // 2026-06-22 (Path B FIX-2) — also lock the actionable `pnpm fetch:zk` hint.
    (e: Error) =>
      /ZK artifacts missing/.test(e.message) &&
      /ceremony-bound/.test(e.message) &&
      /fetch:zk/.test(e.message) &&
      /ZK_ARTIFACTS_DIR/.test(e.message) &&
      !/build:all/.test(e.message),
  );
});

test("assertZkArtifacts: passes against the real committed build dir (smoke is unaffected)", () => {
  // The dir smoke / start-all use. If it ever regresses the smoke would break
  // too, so pin it here as the no-false-fail guarantee for HIGH-3.
  assert.doesNotThrow(() => assertZkArtifacts(zkArtifactsDir()));
});
