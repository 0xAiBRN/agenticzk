// redact-secrets.ts — leaf module for secret redaction (audit 2026-05-30 D4-D).
//
// Moved out of brain.ts so the LOG and LEDGER paths (commit-reveal.ts,
// hand-state-machine.ts, agent.ts) can redact without importing brain.ts (and
// without the cyclic-import hazard that motivated forbidden-tools.ts). brain.ts
// re-exports these symbols so existing importers (`../src/brain.js`) stay green.
//
// Leaf module: imports nothing from the runtime graph → always init-safe.

/**
 * F-04 (Codex pre-mainnet audit, 2026-05-20) — defence-in-depth secret
 * redaction. MCP tool results are serialized into the LLM conversation and
 * therefore reach the remote model provider. This strips any secret-looking
 * key so a future tool change cannot silently leak one into a model prompt.
 *
 * Fix D (audit 2026-05-30) — widened to cover salt / pk / secretKey /
 * private_key / *Seed (agentSeed, sessionSeed) variants that the previous
 * anchored set missed. A key is redacted if it IS or ENDS WITH a sensitive
 * token. `pk` stays anchored `^pk$` so BabyJub PUBLIC keys `pkX`/`pkY` survive
 * (they are NOT secret); `.*pk.*` is FORBIDDEN here.
 *
 * Security review 2026-06-13 A6 — also redact key-names ENDING in `_pk` or
 * `_key`: DEPLOYER_PK / PLAYER_PK / AGENT_PK (`.*_pk`) and OPENROUTER_API_KEY /
 * ANTHROPIC_API_KEY / KIT_KEY (`.*_key`). BabyJub public keys (`pkX`/`pkY`/
 * `pubkey`/`sessionPk`) do NOT end in `_pk`/`_key`, so they stay visible.
 */
const SECRET_KEY_RE =
  /^(sk|sk_owner|secret|secretkey|privatekey|private_key|priv|pk|mnemonic|salt|.*seed|.*_pk|.*_key)$/i;

/**
 * Codex 2026-05-24 audit P2-8 — string-level sanitizer. Key-based redaction
 * misses secrets embedded inside a string VALUE (`note: "rpc=https://...dkey=
 * abc"`). Known secret patterns are caught here:
 *   - RPC query token (dkey=, api_key=, api-key=, access_token=, auth_token=)
 *   - HTTP `Authorization: Bearer <token>` style
 *   - BIP39-style 12-word mnemonic
 *   - Fix D (2026-05-30) — 65-byte ECDSA / EIP-3009 (v,r,s) signature blob
 * 64-hex (tx/block hash) is DELIBERATELY left intact — it is legitimate
 * telemetry and the 130-hex signature pattern does not match it.
 */
const STRING_SECRET_PATTERNS: Array<{ name: string; re: RegExp; keyValueForm: boolean }> = [
  {
    name: "rpc-token",
    re: /\b(dkey|api[_-]?key|access[_-]?token|auth[_-]?token)=([^\s&"'\\<>]+)/gi,
    keyValueForm: true,
  },
  {
    name: "bearer",
    re: /\bBearer\s+([A-Za-z0-9._\-+/=]{16,})/g,
    keyValueForm: false,
  },
  {
    // Security review 2026-06-13 A6 — provider API-key VALUE shapes, caught
    // regardless of the surrounding key name (e.g. a config object dumped on a
    // boot failure). OpenRouter `sk-or-v1-…`, Anthropic `sk-ant-…`.
    name: "provider-api-key",
    re: /\bsk-(?:or-v1|ant)-[A-Za-z0-9_-]{20,}/gi,
    keyValueForm: false,
  },
  {
    name: "mnemonic",
    re: /\b(?:[a-z]{3,12}\s+){11}[a-z]{3,12}\b/g,
    keyValueForm: false,
  },
  {
    // Fix D (2026-05-30) — 65-byte ECDSA signature / EIP-3009 (v,r,s) hex blob:
    // 0x + 130 hex chars. Distinct from 32-byte hashes (64 hex) which stay.
    // viem register-tx reverts can echo registerWithAuthorization(...,v,r,s)
    // calldata into the error message; this keeps it out of logs + the ledger.
    name: "signature",
    re: /\b0x[0-9a-fA-F]{130}\b/g,
    keyValueForm: false,
  },
];

export function redactStringInline(s: string): string {
  let out = s;
  for (const { name, re, keyValueForm } of STRING_SECRET_PATTERNS) {
    out = out.replace(re, (_match, p1) => {
      return keyValueForm
        ? `${p1}=[redacted-${name}]`
        : `[redacted-${name}]`;
    });
  }
  return out;
}

// Exported for F-12 unit tests.
export function redactSecrets(value: unknown): unknown {
  if (typeof value === "string") return redactStringInline(value);
  if (Array.isArray(value)) return value.map(redactSecrets);
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      out[k] = SECRET_KEY_RE.test(k) ? "[redacted]" : redactSecrets(v);
    }
    return out;
  }
  return value;
}
