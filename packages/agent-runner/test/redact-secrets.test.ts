// F-12 (Codex pre-mainnet readiness audit, 2026-05-20) — test harness for the
// agent-runner. Covers the F-04 secret-redaction guard: MCP tool results are
// serialized into the LLM conversation, so any secret-looking key must be
// stripped before it can reach the remote model provider.
import { test } from "node:test";
import assert from "node:assert/strict";
import { redactSecrets } from "../src/brain.js";

test("redactSecrets strips top-level secret keys", () => {
  const out = redactSecrets({
    pkX: "1",
    pkY: "2",
    sk: "deadbeef",
    seed: "abc123",
  }) as Record<string, unknown>;
  assert.equal(out.pkX, "1", "public key kept");
  assert.equal(out.pkY, "2", "public key kept");
  assert.equal(out.sk, "[redacted]", "sk redacted");
  assert.equal(out.seed, "[redacted]", "seed redacted");
});

test("redactSecrets strips widened secret-key variants (D4-D 2026-05-30)", () => {
  const out = redactSecrets({
    salt: "commit-reveal-salt",
    pk: "0xdeadbeef",
    agentSeed: "0xaaa",
    sessionSeed: "0xbbb",
    secretKey: "ccc",
    private_key: "ddd",
    ownerSeed: "eee",
    mnemonic: "fff",
    // public BabyJub keys MUST survive — they are NOT secret.
    pkX: "1",
    pkY: "2",
  }) as Record<string, unknown>;
  assert.equal(out.salt, "[redacted]", "salt redacted (pre-reveal secrecy)");
  assert.equal(out.pk, "[redacted]", "pk redacted");
  assert.equal(out.agentSeed, "[redacted]", "agentSeed redacted");
  assert.equal(out.sessionSeed, "[redacted]", "sessionSeed redacted");
  assert.equal(out.secretKey, "[redacted]", "secretKey redacted");
  assert.equal(out.private_key, "[redacted]", "private_key redacted");
  assert.equal(out.ownerSeed, "[redacted]", "ownerSeed redacted");
  assert.equal(out.mnemonic, "[redacted]", "mnemonic redacted");
  assert.equal(out.pkX, "1", "pkX (public key) kept — ^pk$ anchor");
  assert.equal(out.pkY, "2", "pkY (public key) kept — ^pk$ anchor");
});

test("redactSecrets: strips 130-hex EIP-3009 signature, keeps 64-hex tx hash", () => {
  const sig = `0x${"ab".repeat(65)}`; // 130 hex = 65-byte v/r/s blob
  const txHash = `0x${"cd".repeat(32)}`; // 64 hex = tx/block hash (legit)
  const out = redactSecrets({
    note: `register revert: registerWithAuthorization sig=${sig} done`,
    txHash,
  }) as { note: string; txHash: string };
  assert.match(out.note, /\[redacted-signature\]/);
  assert.doesNotMatch(out.note, new RegExp("ab".repeat(65)));
  assert.equal(out.txHash, txHash, "64-hex tx hash intact");
});

test("redactSecrets recurses into nested objects and arrays", () => {
  const out = redactSecrets({
    inner: { sk: "x", ok: true },
    list: [{ ownerSeed: "y" }, { mnemonic: "z" }],
  }) as { inner: Record<string, unknown>; list: Record<string, unknown>[] };
  assert.equal(out.inner.sk, "[redacted]");
  assert.equal(out.inner.ok, true);
  assert.equal(out.list[0].ownerSeed, "[redacted]");
  assert.equal(out.list[1].mnemonic, "[redacted]");
});

test("redactSecrets leaves non-secret values intact", () => {
  const out = redactSecrets({
    ok: true,
    amount: 100,
    note: "hello",
    unsignedTx: { to: "0xabc", data: "0xdead" },
  }) as { ok: boolean; amount: number; note: string; unsignedTx: Record<string, unknown> };
  assert.equal(out.ok, true);
  assert.equal(out.amount, 100);
  assert.equal(out.note, "hello");
  assert.equal(out.unsignedTx.to, "0xabc");
});

test("redactSecrets handles primitives and null without throwing", () => {
  assert.equal(redactSecrets(42), 42);
  assert.equal(redactSecrets("plain"), "plain");
  assert.equal(redactSecrets(null), null);
});

// Security review 2026-06-13 A6 — *_PK and *_KEY env-named secrets must redact;
// BabyJub public keys (no _pk/_key suffix) must survive.
test("redactSecrets strips *_PK / *_KEY env-named secrets (A6), keeps public keys", () => {
  const out = redactSecrets({
    DEPLOYER_PK: "0xaaa",
    PLAYER_PK: "0xbbb",
    AGENT_PK: "0xccc",
    OPENROUTER_API_KEY: "sk-or-v1-xxx",
    ANTHROPIC_API_KEY: "sk-ant-xxx",
    KIT_KEY: "KIT_KEY:id:secret",
    // public / non-secret — MUST survive (no _pk/_key suffix)
    pkX: "1",
    pkY: "2",
    pubkey: "0xpub",
    sessionPk: "0xpub2",
  }) as Record<string, unknown>;
  for (const k of ["DEPLOYER_PK", "PLAYER_PK", "AGENT_PK", "OPENROUTER_API_KEY", "ANTHROPIC_API_KEY", "KIT_KEY"]) {
    assert.equal(out[k], "[redacted]", `${k} redacted`);
  }
  assert.equal(out.pkX, "1", "pkX public kept");
  assert.equal(out.pkY, "2", "pkY public kept");
  assert.equal(out.pubkey, "0xpub", "pubkey public kept");
  assert.equal(out.sessionPk, "0xpub2", "sessionPk public kept");
});

test("redactSecrets strips OpenRouter/Anthropic API-key VALUE shapes by content (A6)", () => {
  const out = redactSecrets({
    // value-shape caught regardless of the surrounding key name
    note: "boot cfg: provider=sk-or-v1-abcdef0123456789abcdef0123456789 ok",
    detail: "Authorization failed for sk-ant-api03-ABCdef0123456789_xyz-456",
  }) as { note: string; detail: string };
  assert.match(out.note, /\[redacted-provider-api-key\]/);
  assert.doesNotMatch(out.note, /sk-or-v1-abcdef/);
  assert.match(out.detail, /\[redacted-provider-api-key\]/);
  assert.doesNotMatch(out.detail, /sk-ant-api03/);
});

// Codex 2026-05-24 audit P2-8 — string-level sanitizer. Verifies that
// secrets gömülmüş string VALUE'larında da yakalanır (key-bazlı redactSecrets
// bunu eskiden kaçırıyordu).

test("redactSecrets: strips dkey= from RPC URL in note string", () => {
  const out = redactSecrets({
    note: "rpc=https://lb.drpc.org/arc?dkey=secrettoken123 retrying",
  }) as { note: string };
  assert.match(out.note, /dkey=\[redacted-rpc-token\]/);
  assert.doesNotMatch(out.note, /secrettoken123/);
});

test("redactSecrets: strips api_key/api-key/access_token query forms", () => {
  const out = redactSecrets({
    a: "https://x.io/path?api_key=AAAA",
    b: "https://x.io/path?api-key=BBBB",
    c: "https://x.io/path?access_token=CCCC",
  }) as { a: string; b: string; c: string };
  assert.doesNotMatch(out.a, /AAAA/);
  assert.doesNotMatch(out.b, /BBBB/);
  assert.doesNotMatch(out.c, /CCCC/);
});

test("redactSecrets: strips Bearer token from string value", () => {
  const out = redactSecrets({
    headers: "Authorization: Bearer abcdef1234567890XYZ longer",
  }) as { headers: string };
  assert.match(out.headers, /\[redacted-bearer\]/);
  assert.doesNotMatch(out.headers, /abcdef1234567890XYZ/);
});

test("redactSecrets: strips 12-word mnemonic-like phrase", () => {
  const mnemonic =
    "abandon ability able about above absent absorb abstract absurd abuse access accident";
  const out = redactSecrets({ note: `recover with: ${mnemonic} done` }) as {
    note: string;
  };
  assert.match(out.note, /\[redacted-mnemonic\]/);
  assert.doesNotMatch(out.note, /abandon ability/);
});

test("redactSecrets: leaves non-secret URLs and tx hashes intact", () => {
  // Tx hash (64 hex) is meşru telemetry — must not be redacted.
  const out = redactSecrets({
    txHash: `0x${"ab".repeat(32)}`,
    rpcOk: "https://rpc.testnet.arc.network",
  }) as { txHash: string; rpcOk: string };
  assert.equal(out.txHash, `0x${"ab".repeat(32)}`);
  assert.equal(out.rpcOk, "https://rpc.testnet.arc.network");
});

test("redactSecrets: top-level string value also sanitized", () => {
  // Earlier behavior returned the string verbatim — now strings flow through
  // the inline sanitizer.
  const out = redactSecrets(
    "tried https://lb.drpc.org/arc?dkey=topsecret then retried",
  );
  assert.match(String(out), /dkey=\[redacted-rpc-token\]/);
});
