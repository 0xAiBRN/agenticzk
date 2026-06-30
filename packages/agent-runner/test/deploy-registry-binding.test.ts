// deploy-registry-binding.test.ts — HC#11 production-rail (audit 2026-05-30
// HIGH-2 silent-disable guard + MUST-FIX #6 boot empty-Set hard-fail).
//
// V6 MEDIUM-2 flagged that two production-only "silent-disable / silent-brick"
// rails had ZERO regression coverage. These tests pin both pure predicates:
//   (a) resolveRegistryBinding — deploy-arc.ts refuses a PRODUCTION deploy that
//       would bind protocolRegistry=address(0) (dead createTournament gate);
//       and a non-production local deploy still bypasses (gate disabled).
//   (b) isProductionBoot + shouldHardFailEmptyWhitelist — agent.ts refuses to
//       boot a PRODUCTION agent with an empty tx-whitelist (would reject every
//       tx = silent total brick), while a local clone with no contracts boots.
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  resolveRegistryBinding,
  isInterimReleaseBlocked,
  type RegistryBindingEnv,
} from "../src/deploy-registry-binding.js";
import {
  isProductionBoot,
  shouldHardFailEmptyWhitelist,
} from "../src/tx-whitelist.js";

const REGISTRY = "0x00000000000000000000000000000000000000A1";
const ZERO = "0x0000000000000000000000000000000000000000";

// ── (a) deploy-arc.ts registry binding ─────────────────────────────────────

test("HIGH-2: PRODUCTION (REQUIRE_PROTOCOL_REGISTRY=1) + unset registry THROWS", () => {
  const env: RegistryBindingEnv = { REQUIRE_PROTOCOL_REGISTRY: "1" };
  assert.throws(() => resolveRegistryBinding(env), /\[HC#11\] PRODUCTION deploy/);
});

test("HIGH-2: PRODUCTION (DEPLOY_ENV=production) + unset registry THROWS", () => {
  const env: RegistryBindingEnv = { DEPLOY_ENV: "production" };
  assert.throws(() => resolveRegistryBinding(env), /POKER_PROTOCOL_REGISTRY is unset/);
});

test("non-production + unset registry is ALLOWED (local/testnet bypass preserved)", () => {
  const env: RegistryBindingEnv = {};
  const b = resolveRegistryBinding(env);
  assert.equal(b.isProduction, false);
  assert.equal(b.gateDisabled, true);
  assert.equal(b.protocolRegistryArg, ZERO);
  assert.equal(b.protocolVersionArg, 0n);
});

// ─── C2-LOW-1 (hard audit 2026-06-30) — chainId-aware structural arming ───────
// A deploy to ANY non-local chain is production even with NO env flags set, so a
// public/Arc deploy cannot silently ship a gate-OFF (registry=address(0)) build.
test("C2-LOW-1: non-local chainId (Arc 5042002) + unset registry THROWS (structural arming)", () => {
  const env: RegistryBindingEnv = { chainId: 5042002 };
  assert.throws(() => resolveRegistryBinding(env), /chain 5042002 is NOT a local chain/);
});

test("C2-LOW-1: local chainId (31337 Anvil) + unset registry ALLOWED (gate-disabled bootstrap)", () => {
  const env: RegistryBindingEnv = { chainId: 31337 };
  const b = resolveRegistryBinding(env);
  assert.equal(b.isProduction, false);
  assert.equal(b.gateDisabled, true);
});

test("C2-LOW-1: non-local chainId + registry SET + version → armed (no false throw)", () => {
  const env: RegistryBindingEnv = {
    chainId: 5042002,
    POKER_PROTOCOL_REGISTRY: REGISTRY,
    POKER_PROTOCOL_VERSION_UINT: "1",
  };
  const b = resolveRegistryBinding(env);
  assert.equal(b.isProduction, true);
  assert.equal(b.gateDisabled, false);
});

test("registry SET but version 0/unset THROWS (mirrors InvalidRegistryBinding)", () => {
  const env: RegistryBindingEnv = { POKER_PROTOCOL_REGISTRY: REGISTRY };
  assert.throws(
    () => resolveRegistryBinding(env),
    /POKER_PROTOCOL_VERSION_UINT is 0\/unset/,
  );
});

test("registry SET + non-zero version → armed binding (gate enabled)", () => {
  const env: RegistryBindingEnv = {
    REQUIRE_PROTOCOL_REGISTRY: "1",
    POKER_PROTOCOL_REGISTRY: REGISTRY,
    POKER_PROTOCOL_VERSION_UINT: "2",
  };
  const b = resolveRegistryBinding(env);
  assert.equal(b.isProduction, true);
  assert.equal(b.gateDisabled, false);
  assert.equal(b.protocolRegistryArg.toLowerCase(), REGISTRY.toLowerCase());
  assert.equal(b.protocolVersionArg, 2n);
});

// ── (b) agent.ts boot empty-Set hard-fail ──────────────────────────────────

test("isProductionBoot: state-machine contracts resolved → production", () => {
  assert.equal(
    isProductionBoot({ stateMachineContractsResolved: true, env: {} }),
    true,
  );
});

test("isProductionBoot: AGENT_PUBLIC_MODE=1 → production (even without contracts)", () => {
  assert.equal(
    isProductionBoot({
      stateMachineContractsResolved: false,
      env: { AGENT_PUBLIC_MODE: "1" },
    }),
    true,
  );
});

test("isProductionBoot: bare local clone (no contracts, no public mode) → NOT production", () => {
  assert.equal(
    isProductionBoot({ stateMachineContractsResolved: false, env: {} }),
    false,
  );
});

test("boot hard-fail: empty whitelist on PRODUCTION boot → true (agent.ts throws)", () => {
  assert.equal(
    shouldHardFailEmptyWhitelist({ whitelistSize: 0, productionBoot: true }),
    true,
  );
});

test("boot hard-fail: empty whitelist on LOCAL clone boot → false (clone-and-play boots)", () => {
  assert.equal(
    shouldHardFailEmptyWhitelist({ whitelistSize: 0, productionBoot: false }),
    false,
  );
});

test("boot hard-fail: armed whitelist on PRODUCTION boot → false (normal boot)", () => {
  assert.equal(
    shouldHardFailEmptyWhitelist({ whitelistSize: 8, productionBoot: true }),
    false,
  );
});

// ─── rank11 interim-release gate (deploy-hygiene 2026-06-13) ───────────────────
// The mainnet-posture control: an on-chain release (the protocol's canonical,
// immutable HC#11 identity) must come from a clean main-branch tree unless an
// interim release is EXPLICITLY allowed. Pin the decision so it can never
// silently invert (an inverted gate would let a dirty/feature-branch tree register
// a false "official" mainnet release).
test("interim-gate: clean main, no flag → ALLOWED (the official mainnet bundle)", () => {
  assert.equal(isInterimReleaseBlocked({ dirty: false, branch: "main", allowInterim: false }), false);
});
test("interim-gate: dirty main, no flag → BLOCKED", () => {
  assert.equal(isInterimReleaseBlocked({ dirty: true, branch: "main", allowInterim: false }), true);
});
test("interim-gate: clean feature branch, no flag → BLOCKED", () => {
  assert.equal(isInterimReleaseBlocked({ dirty: false, branch: "fix/shuffle-reset-bug", allowInterim: false }), true);
});
test("interim-gate: detached HEAD ('HEAD'), no flag → BLOCKED", () => {
  assert.equal(isInterimReleaseBlocked({ dirty: false, branch: "HEAD", allowInterim: false }), true);
});
test("interim-gate: interim + explicit --allow-interim → ALLOWED (conscious override)", () => {
  assert.equal(isInterimReleaseBlocked({ dirty: true, branch: "fix/x", allowInterim: true }), false);
});
test("interim-gate: clean main + flag → ALLOWED (flag is harmless on the legit path)", () => {
  assert.equal(isInterimReleaseBlocked({ dirty: false, branch: "main", allowInterim: true }), false);
});
