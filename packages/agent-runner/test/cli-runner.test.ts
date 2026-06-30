// cli-runner.test.ts — one-shot CLI clean-termination contract (2026-06-22).
// A one-shot operator script must exit explicitly (lingering viem/MCP handles
// keep the loop alive otherwise) — 0 on success after flushing stdout, 1 on
// failure after logging. Verified with injected exit/flush/error so the test
// process is never actually terminated.

import { test } from "node:test";
import assert from "node:assert/strict";
import { runOneShotCli } from "../src/cli-runner.js";

test("runOneShotCli: success → flush stdout, then exit(0)", async () => {
  const calls: string[] = [];
  let exitCode: number | undefined;
  await runOneShotCli(async () => {}, "demo", {
    exit: (c) => {
      exitCode = c;
      calls.push(`exit:${c}`);
    },
    flush: (cb) => {
      calls.push("flush");
      cb();
    },
    error: () => calls.push("error"),
  });
  assert.equal(exitCode, 0);
  assert.deepEqual(calls, ["flush", "exit:0"], "flush MUST precede exit (no truncation)");
});

test("runOneShotCli: failure → log fatal, then exit(1), no flush", async () => {
  const calls: string[] = [];
  let exitCode: number | undefined;
  let logged = "";
  await runOneShotCli(async () => {
    throw new Error("boom-detail");
  }, "myscript", {
    exit: (c) => {
      exitCode = c;
      calls.push(`exit:${c}`);
    },
    flush: () => calls.push("flush"),
    error: (...a) => {
      logged = a.map(String).join(" ");
      calls.push("error");
    },
  });
  assert.equal(exitCode, 1);
  assert.deepEqual(calls, ["error", "exit:1"]);
  assert.match(logged, /\[myscript\] fatal:/, "label-prefixed fatal line");
  assert.match(logged, /boom-detail/, "underlying error surfaced");
});

test("runOneShotCli: a non-Error rejection is still surfaced + exits 1", async () => {
  let exitCode: number | undefined;
  let logged = "";
  await runOneShotCli(async () => {
    throw "string-failure";
  }, "s", {
    exit: (c) => (exitCode = c),
    flush: (cb) => cb(),
    error: (...a) => (logged = a.map(String).join(" ")),
  });
  assert.equal(exitCode, 1);
  assert.match(logged, /string-failure/);
});
