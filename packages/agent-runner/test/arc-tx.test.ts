// arc-tx.test.ts — withReadRetry transient pattern regression
// (Smoke v2/v5 multicall fail teşhisi 2026-05-28).
//
// Pure-helper unit tests for the read-retry classifier inside arc-tx.ts.
// Lokal-only — no Arc RPC, no network. End-to-end canlı kanıt comes from
// scripts/smoke-production-path.ts; here we pin every retry-classification
// branch so future refactors can't silently regress the dRPC LB blip
// recovery (HttpRequestError + RpcRequestError shortMessage'larında).
//
// Bug history (do not delete these cases — they are smoking-gun regressions):
//   - 2026-05-28: viem `multicall` çağrısı RpcRequestError fırlattı
//     ("RPC Request failed." shortMessage); eski transient pattern listesi
//     yalnız "fetch failed" yakalıyordu → 1 attempt sonra pes ediyordu →
//     agent2/agent4 state-machine tick error #2-7 spam. Fix: pattern
//     listesine "rpc request failed" + "http request failed" eklendi.

import { test } from "node:test";
import assert from "node:assert/strict";

import {
  withReadRetry,
  sendUnsignedTx,
  KNOWN_REVERT_SELECTORS,
  extractRevertSelector,
} from "../src/arc-tx.js";

// Security review 2026-06-13 B1 — fail-closed signer boundary. In production
// agent runtime (ARC_AGENT_RUNTIME=1), sendUnsignedTx must REFUSE to sign when a
// caller omits allowedTargets, instead of the old warn-then-sign. The throw fires
// at the whitelist branch (right after the account check), before any network.
test("sendUnsignedTx — B1 fail-closed: throws in agent runtime without allowedTargets", async () => {
  const prev = process.env.ARC_AGENT_RUNTIME;
  process.env.ARC_AGENT_RUNTIME = "1";
  try {
    const fakeWallet = { account: { address: `0x${"11".repeat(20)}` } } as never;
    const fakePublic = {} as never;
    await assert.rejects(
      () =>
        sendUnsignedTx(
          fakeWallet,
          fakePublic,
          { to: `0x${"22".repeat(20)}`, data: "0x" },
          { label: "b1-test" },
        ),
      /ARC_AGENT_RUNTIME.*no allowedTargets/,
    );
  } finally {
    if (prev === undefined) delete process.env.ARC_AGENT_RUNTIME;
    else process.env.ARC_AGENT_RUNTIME = prev;
  }
});

// -------------------------------------------------------------------------
// Helpers
// -------------------------------------------------------------------------

function makeFlaky(messages: string[], finalValue: unknown = "ok") {
  let i = 0;
  return async () => {
    if (i < messages.length) {
      const msg = messages[i++];
      throw new Error(msg);
    }
    return finalValue;
  };
}

const fastOpts = {
  baseDelayMs: 1,
  maxDelayMs: 4,
  maxAttempts: 5,
  log: false,
};

// -------------------------------------------------------------------------
// Transient classification — viem error class shortMessage'ları
// -------------------------------------------------------------------------

test("withReadRetry — viem RpcRequestError ('RPC Request failed.') transient sayılır", async () => {
  // Smoke v2/v5 canlı kanıt: agent2/agent4 multicall fail bu mesajla
  // gelmişti, 1 attempt sonra pes edilmişti. Fix sonrası retry edilmeli.
  const fn = makeFlaky([
    "RPC Request failed.\n\nURL: https://lb.drpc.live/arc-testnet/X\nRequest body: {\"method\":\"eth_call\"}",
    "RPC Request failed.",
  ]);
  const result = await withReadRetry("multicall", fn, fastOpts);
  assert.equal(result, "ok");
});

test("withReadRetry — viem HttpRequestError ('HTTP request failed.') transient sayılır", async () => {
  // Defansif — eski listede "fetch failed" zaten yakalıyordu ama
  // HttpRequestError'un shortMessage'ı tek başına gelse de transient olmalı.
  const fn = makeFlaky(["HTTP request failed."]);
  const result = await withReadRetry("readContract", fn, fastOpts);
  assert.equal(result, "ok");
});

test("withReadRetry — eski 'fetch failed' pattern'ı korunur (regression)", async () => {
  // Bu test eskisi de geçiyordu — fix paketinde silinmediğinden emin ol.
  const fn = makeFlaky(["fetch failed"]);
  const result = await withReadRetry("getBlock", fn, fastOpts);
  assert.equal(result, "ok");
});

test("withReadRetry — viem TransactionReceiptNotFoundError transient sayılır", async () => {
  // Smoke v5 canlı kanıt: getTransactionReceipt 100+ kez bu mesajla
  // pes etmişti. TX broadcast OK ama RPC LB henüz görmemiş (eventual
  // consistency). Retry zorunlu — eventually mined oluyor.
  const fn = makeFlaky([
    'Transaction receipt with hash "0xabc123" could not be found. The Transaction may not be processed on a block yet.',
    'Transaction receipt with hash "0xabc123" could not be found. The Transaction may not be processed on a block yet.',
  ]);
  const result = await withReadRetry("getTransactionReceipt", fn, fastOpts);
  assert.equal(result, "ok");
});

// 2026-06-25 (deep-recheck HIGH) — providers (dRPC) signal load-shed with a NUMERIC
// JSON-RPC `code` (-32005/-32002/-32603), NOT always a "429"/"rate limit" MESSAGE.
// Before the numeric-code check the FIRST such blip fell through as FATAL and killed
// the agent. The messages below deliberately lack any transient/permanent substring,
// so ONLY the numeric code can make them retryable.
test("withReadRetry — JSON-RPC overload code (-32005) transient (no message string)", async () => {
  let i = 0;
  const fn = async () => {
    if (i++ < 1) {
      const e = new Error("the upstream is at capacity, try again") as Error & { code?: number };
      e.code = -32005;
      throw e;
    }
    return "ok";
  };
  assert.equal(await withReadRetry("readContract", fn, fastOpts), "ok");
});

test("withReadRetry — nested overload code (.cause.code=-32002) transient", async () => {
  // viem wraps the provider error under .cause; the walker must descend.
  let i = 0;
  const fn = async () => {
    if (i++ < 1) {
      const inner = new Error("server overloaded") as Error & { code?: number };
      inner.code = -32002;
      const outer = new Error("RPC error") as Error & { cause?: unknown };
      outer.cause = inner;
      throw outer;
    }
    return "ok";
  };
  assert.equal(await withReadRetry("readContract", fn, fastOpts), "ok");
});

test("withReadRetry — code OUTSIDE the overload set is NOT force-transient (scope)", async () => {
  // A neutral message + a non-overload code must throw (not be silently retried) —
  // the code path only rescues genuine load-shed codes, not every numeric error.
  const fn = async () => {
    const e = new Error("some unexpected provider error") as Error & { code?: number };
    e.code = -32099;
    throw e;
  };
  await assert.rejects(() => withReadRetry("readContract", fn, fastOpts), /unexpected provider error/);
});

test("withReadRetry — case-insensitive pattern matching", async () => {
  // viem mesajları farklı case kullanır ("RPC Request failed." vs olası
  // alt varyantlar). Lowercase normalize zorunlu.
  const fn = makeFlaky(["RPC REQUEST FAILED."]);
  const result = await withReadRetry("multicall", fn, fastOpts);
  assert.equal(result, "ok");
});

// -------------------------------------------------------------------------
// Permanent classification — kontrat revert'leri retry edilmez
// -------------------------------------------------------------------------

test("withReadRetry — 'execution reverted' permanent, revert defense bütçesi bitince fırlatır", async () => {
  // Revert defense 2 retry × revertDelay; sonra throw. Default'tan agresif
  // küçültelim ki test ms cinsinden bitsin.
  let calls = 0;
  const fn = async () => {
    calls++;
    throw new Error("execution reverted: E_NOT_CURRENT_ACTOR");
  };
  await assert.rejects(
    withReadRetry("readContract", fn, {
      ...fastOpts,
      // @ts-expect-error — opts type açıklamasında yok ama runtime'da env'den
      // okuyor, biz override edemiyoruz. Yine de revertRetries env=2 default
      // ile çalışacak, ~3-7ms gecikir.
    }),
    /execution reverted/,
  );
  // 1 ilk attempt + revertRetries (default 2) = 3 total call beklenir
  assert.ok(calls >= 1 && calls <= 4, `revert defense call count out of range: ${calls}`);
});

test("withReadRetry — pre-start void / gate revert deterministik, revert defense bütçesini TÜKETMEDEN 1 attempt'te fırlatır", async () => {
  // SHOULD-FIX (adversarial verify round-2 2026-05-30): isPreStartVoidOrGateError
  // arc-tx revert sınıflandırma path'ine bağlandı. NotPreStartWindow /
  // PreStartEliminateNotSubset / NoHonestSurvivor / NewGamesDisabled reverts'leri
  // kanonik state'in deterministik sonucu — RPC-plane lag DEĞİL. Generic
  // "execution reverted" permanent sayar AMA revert defense (2×1.5s) bütçesini
  // boşa harcar. Named classifier bu bütçeyi atlayıp anında throw eder.
  for (const name of [
    "NotPreStartWindow",
    "PreStartEliminateNotSubset",
    "NoHonestSurvivor",
    "NewGamesDisabled",
  ]) {
    let calls = 0;
    const fn = async () => {
      calls++;
      throw new Error(`execution reverted: ${name}()`);
    };
    await assert.rejects(withReadRetry("readContract", fn, fastOpts), new RegExp(name));
    // Tam olarak 1 — revert defense retry budget (default 2) tüketilmedi.
    assert.equal(calls, 1, `${name} should throw on first call (no revert-retry budget)`);
  }
});

// -------------------------------------------------------------------------
// Max attempts boundary — transient olsa bile bütçe biterse pes etmeli
// -------------------------------------------------------------------------

test("withReadRetry — transient olsa bile maxAttempts'a ulaşınca pes eder", async () => {
  // Sonsuz transient → maxAttempts=3 limit'inde throw beklenir.
  let calls = 0;
  const fn = async () => {
    calls++;
    throw new Error("RPC Request failed.");
  };
  await assert.rejects(
    withReadRetry("multicall", fn, { ...fastOpts, maxAttempts: 3 }),
    /RPC Request failed/,
  );
  assert.equal(calls, 3);
});

// -------------------------------------------------------------------------
// Unknown error — transient pattern yoksa permanent kabul et (1 attempt)
// -------------------------------------------------------------------------

test("withReadRetry — bilinmeyen hata mesajı non-transient sayılır (1 attempt)", async () => {
  let calls = 0;
  const fn = async () => {
    calls++;
    throw new Error("Some weird message we have never seen before xyz123");
  };
  await assert.rejects(withReadRetry("readContract", fn, fastOpts), /Some weird message/);
  assert.equal(calls, 1);
});

// ─────────────────────── G3 mined-revert selector decode ───────────────────────
// (resume audit 2026-06-29). A mined custom-error revert carries no decoded name, so
// the harness's name-based benign-revert classification silently fails — the live
// "4mkT × 200" restart brick + every gas-carrying showdown/reveal/expire. arc-tx now
// re-attaches the contract error NAME from the 4-byte selector. Pin both halves so a
// future refactor can't drop the selector→name map or the extractor.
//
// Bug history (do not delete): 2026-06-29 — a mid-tournament restart re-ran publish-pk;
// DealSystem.publishSessionPk reverts SessionPkAfterInit (selector 0x346d6b54, rendered
// latin1 "4mkT"); the publish catch only matched /AlreadyPublished/ → looped forever.

test("G3: KNOWN_REVERT_SELECTORS maps the live 4mkT brick selector to SessionPkAfterInit", () => {
  // cast sig "SessionPkAfterInit()" == 0x346d6b54 == latin1 "4mkT".
  assert.equal(KNOWN_REVERT_SELECTORS["0x346d6b54"], "SessionPkAfterInit");
});

test("G3: KNOWN_REVERT_SELECTORS covers the resume-relevant already-done reverts", () => {
  const expected: Record<string, string> = {
    "0xa06e8c57": "SessionPkAlreadyPublished",
    "0xc7e0352d": "DealAlreadyInitialized",
    "0xfde8e277": "DealAlreadyAdvanced",
    "0x3a6632ae": "NotInShowdown",
    "0xa89ac151": "AlreadyRevealed",
    "0xddd5602a": "RoundAlreadyComplete",
    "0x319bfd1a": "HandAlreadyInProgress",
  };
  for (const [sel, name] of Object.entries(expected)) {
    assert.equal(KNOWN_REVERT_SELECTORS[sel], name, `${sel} should map to ${name}`);
  }
});

test("G3: extractRevertSelector reads the selector from viem error .data", () => {
  assert.equal(extractRevertSelector({ data: "0x346d6b54" }), "0x346d6b54");
});

test("G3: extractRevertSelector reads it from a nested .cause.data (with trailing args)", () => {
  assert.equal(extractRevertSelector({ cause: { data: "0x346d6b54deadbeef" } }), "0x346d6b54");
});

test("G3: extractRevertSelector falls back to scanning the error message string", () => {
  assert.equal(
    extractRevertSelector(new Error("execution reverted, data: 0x346d6b54")),
    "0x346d6b54",
  );
});

test("G3: extractRevertSelector lowercases the selector", () => {
  assert.equal(extractRevertSelector({ data: "0x346D6B54" }), "0x346d6b54");
});

test("G3: extractRevertSelector returns undefined when there is no selector", () => {
  assert.equal(extractRevertSelector(new Error("tx 0xabc reverted [mined-revert]")), undefined);
  assert.equal(extractRevertSelector({}), undefined);
  assert.equal(extractRevertSelector(undefined), undefined);
});

test("G3: extractRevertSelector ignores a stray address/hash in the message (no false selector)", () => {
  // a 40-hex contract address or 64-hex tx hash must NOT be misread as a 4-byte selector
  // (the message fallback is anchored to an explicit "data:" payload, see arc-tx.ts).
  assert.equal(
    extractRevertSelector(new Error("call to 0x7f3cd2b275d5cb32b6c8e8a208117d8b9e3a4220 failed")),
    undefined,
  );
});
