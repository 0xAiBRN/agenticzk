// arc-wallet.test.ts — Codex 2026-05-24 audit P1-2 per-agent session seed
// parsing. Verifies that loadAgentEnv extracts PLAYER_SESSION_SEED /
// AGENT_SESSION_SEED from the wallet .env, normalizes 0x prefix, rejects
// malformed/zero seeds, and preserves backward-compat (seed absent → undefined).

import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { assertUsableSessionSeed, loadAgentEnv } from "../src/arc-wallet.js";

function writeWallet(dir: string, slot: number, contents: string): void {
  fs.writeFileSync(path.join(dir, `agent${slot}.env`), contents);
}

function tmpWalletDir(): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), "arc-wallet-test-"));
}

const PK = `0x${"11".repeat(32)}`;
const ADDR = `0x${"22".repeat(20)}`;

test("loadAgentEnv: address + pk required, seed optional (backward compat)", () => {
  const dir = tmpWalletDir();
  writeWallet(dir, 1, `AGENT_ADDRESS=${ADDR}\nAGENT_PK=${PK}\n`);
  const wallet = loadAgentEnv(1, dir);
  assert.equal(wallet.address, ADDR);
  assert.equal(wallet.pk, PK);
  assert.equal(wallet.sessionSeed, undefined, "seed absent → undefined, not throwing");
});

test("loadAgentEnv: PLAYER_SESSION_SEED normalizes 0x prefix", () => {
  const dir = tmpWalletDir();
  const seedHex = "ab".repeat(32); // no 0x prefix
  writeWallet(
    dir,
    1,
    `AGENT_ADDRESS=${ADDR}\nAGENT_PK=${PK}\nPLAYER_SESSION_SEED=${seedHex}\n`,
  );
  const wallet = loadAgentEnv(1, dir);
  assert.equal(wallet.sessionSeed, `0x${seedHex}`);
});

test("loadAgentEnv: PLAYER_SESSION_SEED preferred over AGENT_SESSION_SEED", () => {
  const dir = tmpWalletDir();
  const preferred = `0x${"cd".repeat(32)}`;
  const legacy = `0x${"ef".repeat(32)}`;
  writeWallet(
    dir,
    1,
    `AGENT_ADDRESS=${ADDR}\nAGENT_PK=${PK}\nPLAYER_SESSION_SEED=${preferred}\nAGENT_SESSION_SEED=${legacy}\n`,
  );
  const wallet = loadAgentEnv(1, dir);
  assert.equal(wallet.sessionSeed, preferred);
});

test("loadAgentEnv: AGENT_SESSION_SEED accepted when PLAYER_SESSION_SEED absent", () => {
  const dir = tmpWalletDir();
  const legacy = `0x${"55".repeat(32)}`;
  writeWallet(
    dir,
    2,
    `AGENT_ADDRESS=${ADDR}\nAGENT_PK=${PK}\nAGENT_SESSION_SEED=${legacy}\n`,
  );
  const wallet = loadAgentEnv(2, dir);
  assert.equal(wallet.sessionSeed, legacy);
});

test("loadAgentEnv: malformed seed (wrong length) throws", () => {
  const dir = tmpWalletDir();
  writeWallet(
    dir,
    1,
    `AGENT_ADDRESS=${ADDR}\nAGENT_PK=${PK}\nPLAYER_SESSION_SEED=0xdeadbeef\n`,
  );
  assert.throws(
    () => loadAgentEnv(1, dir),
    /32-byte hex/,
  );
});

test("loadAgentEnv: all-zero seed rejected", () => {
  const dir = tmpWalletDir();
  writeWallet(
    dir,
    1,
    `AGENT_ADDRESS=${ADDR}\nAGENT_PK=${PK}\nPLAYER_SESSION_SEED=0x${"00".repeat(32)}\n`,
  );
  assert.throws(
    () => loadAgentEnv(1, dir),
    /non-zero/,
  );
});

test("loadAgentEnv: missing AGENT_ADDRESS throws with helpful message", () => {
  const dir = tmpWalletDir();
  writeWallet(dir, 1, `AGENT_PK=${PK}\n`);
  assert.throws(() => loadAgentEnv(1, dir), /AGENT_ADDRESS or AGENT_PK/);
});

// assertUsableSessionSeed — the boot-time UNIFORM guard agent.ts applies to the
// resolved seed regardless of source. The real zero-seed trap (hard-audit
// 2026-06-12 / Fable 4d) is the process.env fallback path, which never passes
// through loadAgentEnv's normalizeHex32 — so this predicate is the actual fix.
test("assertUsableSessionSeed: valid 0x+64hex passes through unchanged", () => {
  const seed = `0x${"ab".repeat(32)}`;
  assert.equal(assertUsableSessionSeed(seed, 1), seed);
});

test("assertUsableSessionSeed: bare 64hex (no 0x) is normalized", () => {
  const bare = "cd".repeat(32);
  assert.equal(assertUsableSessionSeed(bare, 1), `0x${bare}`);
});

test("assertUsableSessionSeed: all-zeros placeholder rejected with mental-poker guidance", () => {
  const zero = `0x${"00".repeat(32)}`;
  assert.throws(
    () => assertUsableSessionSeed(zero, 3),
    (e: Error) =>
      /non-zero/.test(e.message) &&
      /mental poker/i.test(e.message) &&
      /agent3/.test(e.message),
    "all-zeros must throw and name the agent slot + mental-poker risk",
  );
});

test("assertUsableSessionSeed: wrong length rejected", () => {
  assert.throws(() => assertUsableSessionSeed("0xdeadbeef", 1), /32-byte hex/);
});

test("assertUsableSessionSeed: non-hex rejected", () => {
  assert.throws(
    () => assertUsableSessionSeed(`0x${"zz".repeat(32)}`, 1),
    /32-byte hex/,
  );
});
