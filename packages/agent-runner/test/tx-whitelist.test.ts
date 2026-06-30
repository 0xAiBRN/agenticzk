// tx-whitelist.test.ts — signer-boundary allow-list (audit 2026-05-30 D3,
// Audit Kritik #1 fund-drain shield). Covers builder source-merge + the
// shape/whitelist/value guard. Brick-risk landmines IDENTITY_REGISTRY +
// USDC_ADDRESS are asserted specifically (D3 MUST-FIX #5).
import { test } from "node:test";
import assert from "node:assert/strict";
import { getAddress, encodeFunctionData } from "viem";
import {
  buildAllowedTargets,
  buildTokenTargets,
  assertAllowedTx,
  UnsignedTxWhitelistError,
} from "../src/tx-whitelist.js";
import type { FullActiveRelease } from "../src/registry-verify.js";

// ERC-20-ish encoders for the token-calldata guard tests (Round-3 Codex blocker).
const ERC20_ABI = [
  {
    type: "function",
    name: "transfer",
    stateMutability: "nonpayable",
    inputs: [
      { name: "to", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ type: "bool" }],
  },
  {
    type: "function",
    name: "approve",
    stateMutability: "nonpayable",
    inputs: [
      { name: "spender", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ type: "bool" }],
  },
  {
    type: "function",
    name: "depositFor",
    stateMutability: "nonpayable",
    inputs: [
      { name: "account", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "transferFrom",
    stateMutability: "nonpayable",
    inputs: [
      { name: "from", type: "address" },
      { name: "to", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ type: "bool" }],
  },
] as const;
const erc20 = (fn: "transfer" | "approve" | "depositFor", dest: `0x${string}`, amt: bigint) =>
  encodeFunctionData({ abi: ERC20_ABI, functionName: fn, args: [dest, amt] });

const A = (n: number) =>
  getAddress(`0x${n.toString(16).padStart(40, "0")}`);
const ORCH = A(0xa1);
const TABLE = A(0xa2);
const BET = A(0xa3);
const DEAL = A(0xa4);
const DECRYPT = A(0xa5);
const SHOWDOWN_INV = A(0xa6);
const HFR = A(0xa7);
const IDENTITY = A(0xb1);
const USDC = A(0xb2);
const ATTACKER = A(0xdead);

function fullRelease(): FullActiveRelease {
  return {
    version: 1n,
    semver: "0.4.4",
    circuitSetHash: ("0x" + "ab".repeat(32)) as `0x${string}`,
    tournamentOrchestrator: ORCH,
    tableSystem: TABLE,
    betSystem: BET,
    dealSystem: DEAL,
    decryptSystem: DECRYPT,
    showdownSystem: A(0xa8),
    showdownInvoker: SHOWDOWN_INV,
    handFlowRouter: HFR,
    cardPointLookup: A(0xa9),
    shuffleFirstVerifier: A(0xc1),
    shuffleMidVerifier: A(0xc2),
    shuffleLastVerifier: A(0xc3),
    deckCommitVerifier: A(0xc4),
    decryptVerifier: A(0xc5),
    feePolicy: A(0xc6),
    rulesetRegistry: A(0xc7),
  };
}

// ---------------------------------------------------------- builder

test("buildAllowedTargets: registry release present → all release addresses", () => {
  const set = buildAllowedTargets({ registryRelease: fullRelease(), env: {} });
  assert.ok(set.has(ORCH));
  assert.ok(set.has(TABLE));
  assert.ok(set.has(BET));
  assert.ok(set.has(HFR));
  assert.ok(set.has(A(0xc1)), "verifier folded in (harmless projection)");
});

test("buildAllowedTargets: no registry + env set → all POKER_* + IDENTITY + USDC", () => {
  const set = buildAllowedTargets({
    env: {
      POKER_ORCHESTRATOR: ORCH,
      POKER_TABLE_SYSTEM: TABLE,
      POKER_BET_SYSTEM: BET,
      POKER_DEAL_SYSTEM: DEAL,
      POKER_DECRYPT_SYSTEM: DECRYPT,
      POKER_SHOWDOWN_INVOKER: SHOWDOWN_INV,
      POKER_HAND_FLOW_ROUTER: HFR,
      IDENTITY_REGISTRY: IDENTITY,
      USDC_ADDRESS: USDC,
    } as NodeJS.ProcessEnv,
  });
  assert.ok(set.has(ORCH));
  assert.ok(set.has(HFR));
});

test("buildAllowedTargets: IDENTITY_REGISTRY present when only env (brick-risk #5)", () => {
  const set = buildAllowedTargets({
    env: { IDENTITY_REGISTRY: IDENTITY } as NodeJS.ProcessEnv,
  });
  assert.ok(set.has(IDENTITY), "identity.register would brick without this");
});

test("buildAllowedTargets: USDC_ADDRESS present (legacy clone register brick-risk)", () => {
  const set = buildAllowedTargets({
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  assert.ok(set.has(USDC), "legacy transfer/depositFor would brick without this");
});

test("buildAllowedTargets: zero-address slots skipped, mixed-case env still matches", () => {
  const set = buildAllowedTargets({
    registryRelease: {
      ...fullRelease(),
      tableSystem: "0x0000000000000000000000000000000000000000",
    },
    env: { POKER_BET_SYSTEM: BET.toLowerCase() } as NodeJS.ProcessEnv,
  });
  assert.ok(!set.has("0x0000000000000000000000000000000000000000" as `0x${string}`));
  assert.ok(set.has(BET), "checksum-normalized membership for lowercase env");
});

test("buildAllowedTargets: registry + env union, no duplicates", () => {
  const set = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { POKER_ORCHESTRATOR: ORCH.toLowerCase(), USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  // ORCH from both sources → still one entry; USDC only from env.
  assert.ok(set.has(ORCH));
  assert.ok(set.has(USDC));
  const orchCount = [...set].filter((a) => a === ORCH).length;
  assert.equal(orchCount, 1, "no duplicate orchestrator entry");
});

// ---------------------------------------------------------- guard

test("assertAllowedTx: legit targets value=0 pass", () => {
  const allowed = buildAllowedTargets({ registryRelease: fullRelease(), env: {} });
  for (const to of [ORCH, BET, DEAL, DECRYPT, SHOWDOWN_INV, HFR]) {
    const out = assertAllowedTx({ to, data: "0x1234", value: "0" }, allowed);
    assert.equal(out.to, to);
    assert.equal(out.value, 0n);
  }
});

test("assertAllowedTx: identity + usdc (env-only targets) pass", () => {
  const allowed = buildAllowedTargets({
    env: { IDENTITY_REGISTRY: IDENTITY, USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  assert.doesNotThrow(() => assertAllowedTx({ to: IDENTITY, data: "0x", value: "0" }, allowed));
  assert.doesNotThrow(() => assertAllowedTx({ to: USDC, data: "0x", value: "0" }, allowed));
});

test("assertAllowedTx: attacker `to` throws (not in allowed set)", () => {
  const allowed = buildAllowedTargets({ registryRelease: fullRelease(), env: {} });
  assert.throws(
    () => assertAllowedTx({ to: ATTACKER, data: "0x", value: "0" }, allowed),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError && /not in allowed/.test((e as Error).message),
  );
});

test("assertAllowedTx: whitelisted `to` but non-zero value > default 0 throws", () => {
  const allowed = buildAllowedTargets({ registryRelease: fullRelease(), env: {} });
  assert.throws(
    () => assertAllowedTx({ to: ORCH, data: "0x", value: "1000000000000000000" }, allowed),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError && /exceeds maxValueWei/.test((e as Error).message),
  );
});

test("assertAllowedTx: malformed to / negative value / non-hex data each throw", () => {
  const allowed = buildAllowedTargets({ registryRelease: fullRelease(), env: {} });
  assert.throws(() => assertAllowedTx({ to: "0xnotanaddress", data: "0x" }, allowed));
  assert.throws(() => assertAllowedTx({ to: ORCH, data: "0x", value: "-5" }, allowed));
  assert.throws(() => assertAllowedTx({ to: ORCH, data: "0xZZ" }, allowed));
});

test("assertAllowedTx: maxValueWei env override allows bounded value", () => {
  const allowed = buildAllowedTargets({ registryRelease: fullRelease(), env: {} });
  const out = assertAllowedTx(
    { to: ORCH, data: "0x", value: "500" },
    allowed,
    { maxValueWei: 1000n },
  );
  assert.equal(out.value, 500n);
  assert.throws(() =>
    assertAllowedTx({ to: ORCH, data: "0x", value: "2000" }, allowed, { maxValueWei: 1000n }),
  );
});

// -------------------------------------------------- token-calldata guard (Round-3)
// Codex 2026-05-30 BLOCKER: whitelisting `to=USDC` is not enough — a poisoned MCP
// could return `{ to: USDC, data: transfer(attacker, balance) }`. The token guard
// decodes the selector + recipient and binds it to a whitelisted contract.

test("buildTokenTargets: USDC + CHIP from env, zero/missing skipped", () => {
  const set = buildTokenTargets({
    env: { USDC_ADDRESS: USDC, CHIP_ADDRESS: A(0xcc) } as NodeJS.ProcessEnv,
  });
  assert.ok(set.has(USDC));
  assert.ok(set.has(A(0xcc)));
  const empty = buildTokenTargets({
    env: { USDC_ADDRESS: "0x0000000000000000000000000000000000000000" } as NodeJS.ProcessEnv,
  });
  assert.equal(empty.size, 0, "zero-address token skipped");
});

test("token guard: THE DRAIN — transfer(attacker) to whitelisted USDC is REJECTED", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  assert.throws(
    () =>
      assertAllowedTx(
        { to: USDC, data: erc20("transfer", ATTACKER, 10_000_000n), value: "0" },
        allowed,
        { tokenTargets },
      ),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError &&
      /recipient\/spender .* not in allowed/.test((e as Error).message),
    "the exact Codex fund-drain calldata must be rejected",
  );
});

test("token guard: approve(attacker) to USDC is REJECTED", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  assert.throws(
    () =>
      assertAllowedTx(
        { to: USDC, data: erc20("approve", ATTACKER, 2n ** 256n - 1n), value: "0" },
        allowed,
        { tokenTargets },
      ),
    UnsignedTxWhitelistError,
  );
});

test("token guard: transfer/approve to a WHITELISTED contract within the cap pass", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  // ORCH is a whitelisted project contract → a legit pull-payment recipient.
  // A direct token transfer is legacy/clone-only and must opt in to a ceiling;
  // amount == cap is allowed (boundary inclusive).
  for (const fn of ["transfer", "approve"] as const) {
    assert.doesNotThrow(() =>
      assertAllowedTx(
        { to: USDC, data: erc20(fn, ORCH, 1_000_000n), value: "0" },
        allowed,
        { tokenTargets, maxTokenAmount: 1_000_000n },
      ),
    );
  }
});

// NEW-HIGH-01 (derin-audit 2026-06-10) — the amount field MUST be bounded. The
// selector+recipient guard alone lets a poisoned MCP over-pay a trusted contract
// or grant an unlimited standing allowance. Default ceiling is 0n (mirrors the
// native-value maxValueWei fence): a direct token tx is non-production and must
// opt in via ARC_MAX_TOKEN_AMOUNT.
test("token guard AMOUNT: default ceiling 0 rejects ANY non-zero transfer/approve to a whitelisted contract", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  for (const fn of ["transfer", "approve"] as const) {
    assert.throws(
      () =>
        assertAllowedTx(
          { to: USDC, data: erc20(fn, ORCH, 1n), value: "0" },
          allowed,
          { tokenTargets }, // no maxTokenAmount → default 0n
        ),
      (e: unknown) =>
        e instanceof UnsignedTxWhitelistError &&
        /exceeds maxTokenAmount=0/.test((e as Error).message),
    );
  }
});

test("token guard AMOUNT: over-cap transfer to a whitelisted contract is REJECTED", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  assert.throws(
    () =>
      assertAllowedTx(
        { to: USDC, data: erc20("transfer", ORCH, 2_000_001n), value: "0" },
        allowed,
        { tokenTargets, maxTokenAmount: 2_000_000n },
      ),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError &&
      /amount=2000001 exceeds maxTokenAmount=2000000/.test((e as Error).message),
  );
});

test("token guard AMOUNT: MAX_UINT256 approve to a whitelisted contract is REJECTED even with a finite cap", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  assert.throws(
    () =>
      assertAllowedTx(
        { to: USDC, data: erc20("approve", ORCH, 2n ** 256n - 1n), value: "0" },
        allowed,
        { tokenTargets, maxTokenAmount: 1_000_000n },
      ),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError && /exceeds maxTokenAmount/.test((e as Error).message),
  );
});

test("token guard: depositFor is NOT a token selector → rejected on token target", () => {
  // The only depositFor in the system is orchestrator-side (bytes32-keyed);
  // no token contract exposes depositFor(address,uint256), so it is not a safe
  // token selector and must be rejected even to a whitelisted recipient.
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  assert.throws(
    () =>
      assertAllowedTx({ to: USDC, data: erc20("depositFor", ORCH, 1n), value: "0" }, allowed, {
        tokenTargets,
      }),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError && /selector not in safe set/.test((e as Error).message),
  );
});

test("token guard: unknown selector (transferFrom) on token target is REJECTED", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  const tf = encodeFunctionData({
    abi: ERC20_ABI,
    functionName: "transferFrom",
    args: [ORCH, ORCH, 1n],
  });
  assert.throws(
    () => assertAllowedTx({ to: USDC, data: tf, value: "0" }, allowed, { tokenTargets }),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError && /selector not in safe set/.test((e as Error).message),
  );
});

test("token guard: empty/garbage calldata on token target is REJECTED", () => {
  const allowed = buildAllowedTargets({
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  // bare value-less call (the old `{to:USDC,data:"0x"}` that used to pass)
  assert.throws(
    () => assertAllowedTx({ to: USDC, data: "0x", value: "0" }, allowed, { tokenTargets }),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError && /no function selector/.test((e as Error).message),
  );
  // a random 4-byte selector
  assert.throws(
    () => assertAllowedTx({ to: USDC, data: "0xdeadbeef", value: "0" }, allowed, { tokenTargets }),
    UnsignedTxWhitelistError,
  );
});

test("token guard: trailing-padded transfer calldata is REJECTED (Codex exact-length)", () => {
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  // canonical transfer(ORCH, amt) + 32 bytes of trailing garbage
  const padded = (erc20("transfer", ORCH, 1n) + "00".repeat(32)) as `0x${string}`;
  assert.throws(
    () => assertAllowedTx({ to: USDC, data: padded, value: "0" }, allowed, { tokenTargets }),
    (e: unknown) =>
      e instanceof UnsignedTxWhitelistError && /length .* != canonical/.test((e as Error).message),
  );
});

test("token guard: NON-token whitelisted contract is NOT decoded (no brick)", () => {
  // BetSystem calldata is opaque game state with dynamic player addresses
  // (roster/holeOwner) that are legitimately NOT whitelisted. The guard must
  // NOT touch it — decoding would brick initDeal/showdown.
  const allowed = buildAllowedTargets({
    registryRelease: fullRelease(),
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  const tokenTargets = buildTokenTargets({ env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv });
  // Even calldata that LOOKS like transfer(attacker) is fine on a non-token
  // contract — BetSystem has no ERC-20 transfer semantics.
  assert.doesNotThrow(() =>
    assertAllowedTx(
      { to: BET, data: erc20("transfer", ATTACKER, 999n), value: "0" },
      allowed,
      { tokenTargets },
    ),
  );
});

test("token guard: with NO tokenTargets opt, behavior is unchanged (backward-compat)", () => {
  const allowed = buildAllowedTargets({
    env: { USDC_ADDRESS: USDC } as NodeJS.ProcessEnv,
  });
  // Without tokenTargets, the old to+value-only gate applies → USDC passes.
  assert.doesNotThrow(() =>
    assertAllowedTx({ to: USDC, data: erc20("transfer", ATTACKER, 1n), value: "0" }, allowed),
  );
});
