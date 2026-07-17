// fee-disclosure.test.ts — HC#11 pre-sign fee transparency preflight.

import { test } from "node:test";
import assert from "node:assert/strict";

import { formatFeeDisclosure, discloseFees } from "../src/fee-disclosure.js";

const ORCH = "0x00000000000000000000000000000000000000a1" as const;

test("formatFeeDisclosure: entry + 2% rake (1%+1%), verified", () => {
  const s = formatFeeDisclosure({
    entryFee: 1_000_000n, // 1 USDC (6 dec)
    houseRakeBps: 100n,
    organizerRakeBps: 100n,
    totalRakeBps: 200n,
    rulesetVerified: true,
    semver: "0.6.3-testnet-pre-mainnet",
  });
  assert.match(s, /entry=1 USDC/);
  assert.match(s, /rake=2%/);
  assert.match(s, /house 1% \+ organizer 1%/);
  assert.match(s, /deducted from the prize pool at finalize ONLY/);
  assert.match(s, /payouts are net of it/);
  assert.match(s, /FULL refund on cancel\/expire/);
  assert.match(s, /verified at boot/);
  assert.match(s, /0\.6\.3-testnet-pre-mainnet/);
});

test("formatFeeDisclosure: fractional fee + sub-percent rake trims correctly", () => {
  const s = formatFeeDisclosure({
    entryFee: 500_000n, // 0.5 USDC
    houseRakeBps: 50n, // 0.5%
    organizerRakeBps: 25n, // 0.25%
    totalRakeBps: 75n, // 0.75%
    rulesetVerified: true,
  });
  assert.match(s, /entry=0\.5 USDC/);
  assert.match(s, /rake=0\.75%/);
  assert.match(s, /house 0\.5% \+ organizer 0\.25%/);
});

test("formatFeeDisclosure: FREE mode (entry 0 + rake 0) → free line, no paid wording", () => {
  const s = formatFeeDisclosure({
    entryFee: 0n,
    houseRakeBps: 0n,
    organizerRakeBps: 0n,
    totalRakeBps: 0n,
    rulesetVerified: true,
    semver: "0.8.0-funmode",
  });
  assert.match(s, /FREE — no entry fee, no rake/);
  assert.match(s, /on-chain placement points/);
  assert.match(s, /no money at stake/);
  assert.match(s, /verified at boot/);
  assert.match(s, /0\.8\.0-funmode/);
  // MUST NOT carry the paid rake/prize-pool wording.
  assert.doesNotMatch(s, /deducted from the prize pool/);
  assert.doesNotMatch(s, /rake=/);
});

test("discloseFees: FREE mode reads rake==0, logs the FREE disclosure", async () => {
  const logs: string[] = [];
  const reader = {
    async readContract(a: any) {
      if (a.functionName === "HOUSE_RAKE_BPS") return 0n;
      if (a.functionName === "ORGANIZER_RAKE_BPS") return 0n;
      throw new Error("unexpected");
    },
  };
  const d = await discloseFees({
    reader,
    orchestrator: ORCH,
    entryFee: 0n,
    rulesetVerified: true,
    failClosed: true,
    log: (l) => logs.push(l),
  });
  assert.ok(d);
  assert.equal(d!.totalRakeBps, 0n);
  assert.equal(logs.length, 1);
  assert.match(logs[0], /FREE — no entry fee, no rake/);
  assert.doesNotMatch(logs[0], /deducted from the prize pool/);
});

test("formatFeeDisclosure: entry unknown → notes contract enforcement", () => {
  const s = formatFeeDisclosure({
    entryFee: undefined,
    houseRakeBps: 100n,
    organizerRakeBps: 100n,
    totalRakeBps: 200n,
    rulesetVerified: false,
  });
  assert.match(s, /AGENT_ENTRY_FEE_USDC/);
  assert.match(s, /contract enforces value==entryFee/);
  assert.match(s, /NOT rulesetHash-verified this boot/);
});

test("discloseFees: reads rake, logs disclosure, returns it", async () => {
  const logs: string[] = [];
  const reader = {
    async readContract(a: any) {
      if (a.functionName === "HOUSE_RAKE_BPS") return 100n;
      if (a.functionName === "ORGANIZER_RAKE_BPS") return 100n;
      throw new Error("unexpected");
    },
  };
  const d = await discloseFees({
    reader,
    orchestrator: ORCH,
    entryFee: 1_000_000n,
    rulesetVerified: true,
    failClosed: true,
    log: (l) => logs.push(l),
  });
  assert.ok(d);
  assert.equal(d!.totalRakeBps, 200n);
  assert.equal(logs.length, 1);
  assert.match(logs[0], /FEE DISCLOSURE/);
});

test("discloseFees: unreadable rake + failClosed (public) → THROWS", async () => {
  const reader = {
    async readContract() {
      throw new Error("execution reverted (no such getter)");
    },
  };
  await assert.rejects(
    () =>
      discloseFees({
        reader,
        orchestrator: ORCH,
        rulesetVerified: false,
        failClosed: true,
        log: () => {},
      }),
    /refusing to commit funds without a readable fee policy/i,
  );
});

test("discloseFees: unreadable rake + NOT failClosed (local) → warns + returns undefined", async () => {
  const logs: string[] = [];
  const reader = {
    async readContract() {
      throw new Error("network blip");
    },
  };
  const d = await discloseFees({
    reader,
    orchestrator: ORCH,
    rulesetVerified: false,
    failClosed: false,
    log: (l) => logs.push(l),
  });
  assert.equal(d, undefined);
  assert.equal(logs.length, 1);
  assert.match(logs[0], /fee disclosure skipped/i);
});

test("discloseFees: rake returned as number is normalized to bigint", async () => {
  const reader = {
    async readContract(a: any) {
      if (a.functionName === "HOUSE_RAKE_BPS") return 150; // number, not bigint
      return 100;
    },
  };
  const d = await discloseFees({
    reader,
    orchestrator: ORCH,
    rulesetVerified: true,
    failClosed: false,
    log: () => {},
  });
  assert.equal(d!.totalRakeBps, 250n);
});
