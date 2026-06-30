// F-12 — MCP error-propagation tests. parseToolResult is the boundary where a
// tool's response becomes a value the orchestrator acts on; a malformed result
// (tool error, non-JSON) must fail loudly, never flow on as data (F-11).
import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  parseToolResult,
  assertDistFresh,
  resolveMcpConnectTimeoutMs,
  connectWithDeadline,
  DEFAULT_MCP_CONNECT_TIMEOUT_MS,
} from "../src/mcp-client.js";

test("parseToolResult returns the parsed JSON of a valid tool result", () => {
  const res = { content: [{ type: "text", text: '{"ok":true,"pkX":"7"}' }] };
  const out = parseToolResult("poker_x", res) as Record<string, unknown>;
  assert.equal(out.ok, true);
  assert.equal(out.pkX, "7");
});

test("parseToolResult throws on a tool error (isError)", () => {
  const res = { isError: true, content: [{ type: "text", text: "E_BAD: nope" }] };
  assert.throws(() => parseToolResult("poker_register", res), /poker_register failed: E_BAD/);
});

test("parseToolResult throws on non-JSON content — F-11 (no { raw } fallthrough)", () => {
  const res = { content: [{ type: "text", text: "Request timeout on the free tier" }] };
  assert.throws(() => parseToolResult("poker_x", res), /returned non-JSON content/);
});

test("parseToolResult returns {} for an empty/absent content block", () => {
  assert.deepEqual(parseToolResult("poker_x", { content: [] }), {});
  assert.deepEqual(parseToolResult("poker_x", {}), {});
});

test("parseToolResult surfaces a generic message when an errored tool has no body", () => {
  assert.throws(() => parseToolResult("poker_x", { isError: true }), /failed: unknown/);
});

// ---------------------------------------------------------------------------
// #71 — assertDistFresh stale-build guard. The 2026-06-13 production smoke loaded
// a dist/index.js built BEFORE a money-tool teardown, so it silently tested the
// OLD surface. HC#9 fail-loud: a stale dist must refuse to spawn, not run quietly.
// ---------------------------------------------------------------------------

/** Build a fake mcp-server dir with dist/index.js + src/index.ts at chosen mtimes. */
function makeMcpDir(distMs: number, srcMs: number): string {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-fresh-test-"));
  fs.mkdirSync(path.join(base, "dist"), { recursive: true });
  fs.mkdirSync(path.join(base, "src"), { recursive: true });
  const distFile = path.join(base, "dist", "index.js");
  const srcFile = path.join(base, "src", "index.ts");
  fs.writeFileSync(distFile, "// built\n");
  fs.writeFileSync(srcFile, "// source\n");
  // utimes takes seconds; convert ms.
  fs.utimesSync(distFile, distMs / 1000, distMs / 1000);
  fs.utimesSync(srcFile, srcMs / 1000, srcMs / 1000);
  return base;
}

test("assertDistFresh passes when dist is newer than src (fresh build)", () => {
  const dir = makeMcpDir(2_000_000, 1_000_000); // dist newer
  assert.doesNotThrow(() => assertDistFresh(dir));
});

test("assertDistFresh throws when a src file is newer than dist (stale build) — #71", () => {
  const dir = makeMcpDir(1_000_000, 2_000_000); // src newer = stale
  assert.throws(() => assertDistFresh(dir), /dist is STALE/);
});

test("assertDistFresh downgrades to a warning when allowStale is set", () => {
  const dir = makeMcpDir(1_000_000, 2_000_000); // stale
  let warned = "";
  assert.doesNotThrow(() =>
    assertDistFresh(dir, { allowStale: true, warn: (m) => (warned = m) }),
  );
  assert.match(warned, /stale dist allowed/i);
});

test("assertDistFresh is a no-op when dist or src is missing (nothing to compare)", () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-fresh-test-"));
  // no dist/ and no src/ → returns silently (existence is the caller's concern)
  assert.doesNotThrow(() => assertDistFresh(base));
});

test("assertDistFresh detects a stale dist via a NESTED src file (deep walk)", () => {
  const dir = makeMcpDir(1_000_000, 1_000_000); // equal so far
  const nested = path.join(dir, "src", "tools");
  fs.mkdirSync(nested, { recursive: true });
  const deep = path.join(nested, "send.ts");
  fs.writeFileSync(deep, "// deep tool\n");
  fs.utimesSync(deep, 5_000_000 / 1000, 5_000_000 / 1000); // nested file is newest
  assert.throws(() => assertDistFresh(dir), /dist is STALE/);
});

// ---------------------------------------------------------------------------
// connect() deadline — the 2026-06-22 setup-tournament 20-minute silent hang.
// connect() was the only unbounded MCP await; a saturated host (leaked zombie
// agents) stalled the MCP child boot indefinitely. connectWithDeadline bounds it
// and tears the child down on timeout (HC#9 fail-loud, no leak).
// ---------------------------------------------------------------------------

test("resolveMcpConnectTimeoutMs: default when env unset/blank/invalid", () => {
  assert.equal(resolveMcpConnectTimeoutMs({}), DEFAULT_MCP_CONNECT_TIMEOUT_MS);
  assert.equal(resolveMcpConnectTimeoutMs({ MCP_CONNECT_TIMEOUT_MS: "" }), DEFAULT_MCP_CONNECT_TIMEOUT_MS);
  assert.equal(resolveMcpConnectTimeoutMs({ MCP_CONNECT_TIMEOUT_MS: "nope" }), DEFAULT_MCP_CONNECT_TIMEOUT_MS);
  assert.equal(resolveMcpConnectTimeoutMs({ MCP_CONNECT_TIMEOUT_MS: "-5" }), DEFAULT_MCP_CONNECT_TIMEOUT_MS);
});

test("resolveMcpConnectTimeoutMs: positive env override wins", () => {
  assert.equal(resolveMcpConnectTimeoutMs({ MCP_CONNECT_TIMEOUT_MS: "1500" }), 1500);
});

test("connectWithDeadline: fast connect resolves, teardown NOT called", async () => {
  let torn = false;
  await connectWithDeadline(
    async () => "ok",
    async () => {
      torn = true;
    },
    5_000,
    "fast",
  );
  assert.equal(torn, false, "teardown must not run on a successful connect");
});

test("connectWithDeadline: a hung connect rejects after the deadline + tears the child down", async () => {
  let torn = false;
  // doConnect never settles → only the deadline can resolve the race.
  await assert.rejects(
    () =>
      connectWithDeadline(
        () => new Promise<void>(() => {}),
        async () => {
          torn = true;
        },
        30,
        "the MCP child (/fake/dist/index.js) never completed the handshake",
      ),
    (e: Error) =>
      /connect timed out after 30ms/.test(e.message) &&
      /MCP_CONNECT_TIMEOUT_MS/.test(e.message) &&
      /fake\/dist\/index\.js/.test(e.message),
  );
  assert.equal(torn, true, "a timed-out connect must tear the spawned child down (no leak)");
});

test("connectWithDeadline: a fast connect FAILURE rethrows the original error + tears down", async () => {
  let torn = false;
  await assert.rejects(
    () =>
      connectWithDeadline(
        async () => {
          throw new Error("spawn node ENOENT");
        },
        async () => {
          torn = true;
        },
        5_000,
        "fast-fail",
      ),
    /spawn node ENOENT/,
  );
  assert.equal(torn, true, "a failed connect must also tear the child down");
});

test("connectWithDeadline: a late connect rejection after timeout does not throw out-of-band", async () => {
  // doConnect rejects AFTER the deadline already won — connectWithDeadline must
  // swallow it (connectP.catch) so it never becomes an unhandled rejection.
  let unhandled: unknown;
  const onUnhandled = (e: unknown) => (unhandled = e);
  process.on("unhandledRejection", onUnhandled);
  try {
    await assert.rejects(
      () =>
        connectWithDeadline(
          () => new Promise<void>((_, reject) => setTimeout(() => reject(new Error("late boom")), 40)),
          async () => {},
          10,
          "late",
        ),
      /connect timed out after 10ms/,
    );
    // Give the late rejection time to fire (it would land ~40ms in).
    await new Promise((r) => setTimeout(r, 80));
    assert.equal(unhandled, undefined, "late connect rejection must be swallowed");
  } finally {
    process.removeListener("unhandledRejection", onUnhandled);
  }
});
