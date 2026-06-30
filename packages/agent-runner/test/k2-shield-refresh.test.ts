// k2-shield-refresh.test.ts — K2 wallet-shield regression (derin/v4 audit).
//
// The fund-drain shield (allowedTargets / maxTxValueWei / tokenTargets /
// maxTokenAmount) is threaded into the commit-reveal bet path via the ctx that
// commitRevealCtxFromClients builds. The original V4 bug: the constructor armed
// the shield, but run()'s post-boot ctx refresh OMITTED it, silently disarming
// the gate on the production USDC bet path. The fix unifies BOTH build sites into
// one private builder (Orchestrator.buildCommitRevealCtx), so they can no longer
// diverge. This test drives that builder and asserts the shield is live: a tx to
// a NON-whitelisted address (wallet-drain) is rejected synchronously by the gate
// — BEFORE any network send (assertAllowedTx runs before estimateArcFees).
import { test } from "node:test";
import assert from "node:assert/strict";
import { Orchestrator, type OrchestratorOpts } from "../src/orchestrator.js";

// A throwaway but VALID secp256k1 key — makeClients() only derives an address at
// construction (no network); the gate rejects before any RPC call.
const DUMMY_PK = ("0x" + "11".repeat(32)) as `0x${string}`;
// All-lowercase addresses: isAddress() accepts them without checksum, so the
// gate reaches the ALLOW-LIST check (not the upstream format check). A mixed-case
// address would fail EIP-55 first and mask which guard fired.
const ADDR = "0x000000000000000000000000000000000000dead" as `0x${string}`;
const BET = "0x00000000000000000000000000000000000000b1" as `0x${string}`;
const ATTACKER = "0x00000000000000000000000000000000deadbeef" as `0x${string}`;
// tx == read RPC → commitRevealCtxFromClients makes no probe client; the URL is
// never contacted anyway (the allow-list gate throws first).
const RPC = "http://127.0.0.1:1";

const stubMcp = {
  async connect() {},
  async listTools() {
    return [];
  },
  async close() {},
  async call() {
    return { ok: true };
  },
} as unknown as OrchestratorOpts["mcp"];

type CtxLike = { broadcast: (tx: unknown, label: string) => Promise<unknown> } | undefined;
const buildCtx = (o: Orchestrator): CtxLike =>
  (o as unknown as { buildCommitRevealCtx: () => CtxLike }).buildCommitRevealCtx();

const baseOpts = {
  agentName: "k2",
  agentAddress: ADDR,
  agentPk: DUMMY_PK,
  agentId: "1",
  tournamentId: ("0x" + "22".repeat(32)) as `0x${string}`,
  tableId: ("0x" + "33".repeat(32)) as `0x${string}`,
  mcp: stubMcp,
  brain: {} as OrchestratorOpts["brain"],
  pollMs: 1,
  maxTurns: 1,
  log: () => {},
} satisfies Partial<OrchestratorOpts>;

test("K2: buildCommitRevealCtx arms the fund-drain shield (ctor + run() refresh share one builder)", async () => {
  const orch = new Orchestrator({
    ...baseOpts,
    betSystem: BET,
    txRpcUrl: RPC,
    readRpcUrl: RPC,
    allowedTargets: new Set<`0x${string}`>([BET]),
    maxTxValueWei: 0n,
    tokenTargets: new Set<`0x${string}`>(),
    maxTokenAmount: 0n,
  });
  const ctx = buildCtx(orch);
  assert.ok(ctx, "commit-reveal ctx must be built when betSystem is bound");
  // A non-whitelisted target (wallet drain) must be rejected by the shield. If a
  // future edit drops the shield from buildCommitRevealCtx (the V4 K2 regression),
  // this broadcast would reach the network instead of throwing here.
  await assert.rejects(
    () => ctx!.broadcast({ to: ATTACKER, data: "0x", value: 0n }, "evil-drain"),
    /not in allowed contract set/i,
  );
});

// (The "whitelisted target passes the gate" / not-over-blocking property is
//  covered network-free by tx-whitelist.test.ts against assertAllowedTx directly;
//  re-testing it here would require a real network send to observe the pass.)

test("K2: buildCommitRevealCtx returns undefined without betSystem (Faz 1 single-tx compat)", () => {
  const orch = new Orchestrator({ ...baseOpts });
  assert.equal(buildCtx(orch), undefined);
});
