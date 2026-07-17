// tx-whitelist.ts — signer-boundary allow-list for MCP/LLM-originated unsigned
// txs (audit 2026-05-30 D3, Audit Kritik #1 — fund-drain shield).
//
// The signer (arc-tx.ts) and the collector (orchestrator.ts) both consult this
// so a poisoned `unsignedTx.to/value/data` can never be signed with the agent
// key. Source of truth: the on-chain ProtocolRegistry active release (HC#11) +
// the contract env vars — NO hardcoded addresses. The only literal is the
// zero-address sentinel used to skip empty registry slots.
//
// Because Arc gas is native USDC, a non-zero `value` drains real money — so the
// default value ceiling is 0 (no legit poker tx sends native value); a future
// native-value need is surfaced as an explicit ARC_MAX_TX_VALUE_WEI env opt-in.
import { isAddress, getAddress, decodeFunctionData, type Address } from "viem";
import type { FullActiveRelease } from "./registry-verify.js";

const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";

// Value-moving ERC-20 functions. Whitelisting `to=USDC` is NOT enough (Codex
// 2026-05-30 BLOCKER): a poisoned/stale MCP could return
// `{ to: USDC, data: transfer(attacker, balance) }` — the `to` passes the
// address whitelist while the calldata drains the wallet. So for a TOKEN target
// we ALSO decode the selector and bind the recipient/spender to a whitelisted
// contract. Both functions here have the same `(address dest, uint256)` shape,
// so `args[0]` is always the address that receives/controls the funds. Any
// selector NOT in this set on a token target is rejected (decodeFunctionData
// throws) — including `transferFrom`, `permit`, `increaseAllowance`, and the
// EIP-3009 `transferWithAuthorization`/`receiveWithAuthorization` family.
//
// Scope: only the two ERC-20 primitives a token contract actually exposes.
// `depositFor` is deliberately NOT here — the only `depositFor` in the system is
// `TournamentOrchestrator.depositFor(bytes32,uint256,uint256)` (orchestrator,
// bytes32-keyed, not a token target and not decoded). No token contract has a
// `depositFor(address,uint256)`.
//
// The production path never targets a token contract directly. Fun-mode
// (2026-07-16 pivot): register is the plain permissionless `register(bytes32,
// uint256)` to the orchestrator — no token move at all. (A legacy paid game
// registers via EIP-3009 `registerWithAuthorization`, where the token is only
// the signing domain, never the tx `to`.) The USDC target stays whitelisted
// because the VOLUNTARY x402 DonationRouter donation signs an EIP-3009
// ReceiveWithAuthorization against USDC — but, as with register, the token is
// only the signing domain and never the tx `to`. This transfer/approve surface
// exists ONLY for a legacy/clone `transfer`/`approve` flow, and even those may
// only pay a whitelisted project contract (e.g. the orchestrator), never a free
// address.
const TOKEN_VALUE_ABI = [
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
] as const;

export class UnsignedTxWhitelistError extends Error {
  constructor(public readonly reason: string, public readonly tx: unknown) {
    super(`unsigned-tx rejected by whitelist: ${reason}`);
    this.name = "UnsignedTxWhitelistError";
  }
}

export type RawUnsignedTx = {
  to?: unknown;
  data?: unknown;
  value?: unknown;
  gas?: unknown;
};

/**
 * Build the boot-time target Set. `registryRelease` may be undefined (no
 * registry / unregistered clone) — env still seeds the Set so local play works.
 *
 * MUST fold in BOTH the registry struct AND every contract env var. The two
 * targets NOT recoverable from the poker release struct — IDENTITY_REGISTRY
 * (ERC-8004 identity.register) and USDC_ADDRESS (legacy clone register
 * transfer/depositFor) — are brick-risk landmines: missing either = the agent
 * cannot register = total brick (D3 MUST-FIX #5).
 */
export function buildAllowedTargets(args: {
  registryRelease?: FullActiveRelease;
  env?: NodeJS.ProcessEnv;
}): Set<Address> {
  const env = args.env ?? process.env;
  const set = new Set<Address>();
  const add = (a?: string) => {
    if (a && isAddress(a) && a.toLowerCase() !== ZERO_ADDRESS) {
      set.add(getAddress(a)); // checksum-normalize for case-insensitive membership
    }
  };

  // (1) registry release struct — every non-zero address field.
  const r = args.registryRelease;
  if (r) {
    add(r.tournamentOrchestrator);
    add(r.tableSystem);
    add(r.betSystem);
    add(r.dealSystem);
    add(r.decryptSystem);
    add(r.showdownSystem);
    add(r.showdownInvoker);
    add(r.handFlowRouter);
    add(r.cardPointLookup);
    add(r.shuffleFirstVerifier);
    add(r.shuffleMidVerifier);
    add(r.shuffleLastVerifier);
    add(r.deckCommitVerifier);
    add(r.decryptVerifier);
    add(r.feePolicy);
    add(r.rulesetRegistry);
  }

  // (2) env targets (fallback + non-release targets).
  add(env.POKER_ORCHESTRATOR);
  add(env.POKER_TABLE_SYSTEM);
  add(env.POKER_BET_SYSTEM);
  add(env.POKER_DEAL_SYSTEM);
  add(env.POKER_DECRYPT_SYSTEM);
  add(env.POKER_SHOWDOWN_INVOKER);
  add(env.POKER_HAND_FLOW_ROUTER);
  add(env.IDENTITY_REGISTRY); // ERC-8004 identity.register — NOT in poker release struct
  add(env.USDC_ADDRESS); // EIP-3009 signing domain (voluntary x402 DonationRouter donation) + legacy clone register transfer/depositFor
  add(env.POKER_DONATION_ROUTER); // fun-mode voluntary x402 donation target (agent→project treasury)

  return set;
}

/**
 * Build the set of TOKEN targets — value-moving ERC-20 contracts that, even when
 * whitelisted, must have their calldata recipient/spender bound to a whitelisted
 * contract (Codex 2026-05-30 BLOCKER). A poker/identity contract is NOT a token
 * target: it carries dynamic player-address args (initDeal roster, showdown
 * holeOwner) that are legitimately NOT in the whitelist, so decoding them would
 * brick the agent. Only genuine token contracts are decoded.
 */
export function buildTokenTargets(args: { env?: NodeJS.ProcessEnv }): Set<Address> {
  const env = args.env ?? process.env;
  const set = new Set<Address>();
  const add = (a?: string) => {
    if (a && isAddress(a) && a.toLowerCase() !== ZERO_ADDRESS) set.add(getAddress(a));
  };
  add(env.USDC_ADDRESS);
  add(env.CHIP_ADDRESS); // legacy entry token (moved to legacy/ 2026-05-10) — defensive if a clone re-enables it
  return set;
}

/**
 * MUST-FIX #6 (audit 2026-05-30) — is this a PRODUCTION boot? A production boot
 * is signalled by a real deployment wiring (state-machine contract addresses
 * resolved) OR an explicit AGENT_PUBLIC_MODE=1. A local/unregistered clone
 * (HC#10 clone-and-play) has neither and may boot with an empty whitelist.
 *
 * Pure so the agent.ts boot gate is regression-protected (V6 MEDIUM-2).
 */
export function isProductionBoot(args: {
  stateMachineContractsResolved: boolean;
  env?: NodeJS.ProcessEnv;
}): boolean {
  const env = args.env ?? process.env;
  return args.stateMachineContractsResolved || env.AGENT_PUBLIC_MODE === "1";
}

/**
 * Boot guard: an EMPTY whitelist on a PRODUCTION boot means BOTH the registry
 * release and the contract env vars yielded no address → every tx would be
 * rejected = silent total brick. Throw so the operator sees it instead of an
 * agent that joins but can never act. A non-production (local clone) boot with
 * an empty Set is allowed (the gate is a no-op there).
 *
 * @returns true when the gate should hard-fail (caller throws); kept as a
 *          predicate so the exact message stays in agent.ts.
 */
export function shouldHardFailEmptyWhitelist(args: {
  whitelistSize: number;
  productionBoot: boolean;
}): boolean {
  return args.whitelistSize === 0 && args.productionBoot;
}

const HEX = /^0x([0-9a-fA-F]{2})*$/;

/**
 * Selector + argument guard for a TOKEN target (Codex 2026-05-30 BLOCKER). The
 * `to` is already whitelisted; here we decode the calldata and require:
 *   (a) the selector is one of the safe value-moving functions, and
 *   (b) the recipient/spender address argument is itself a whitelisted contract,
 *       and
 *   (c) the amount (`args[1]`) is bounded by `maxTokenAmount` (NEW-HIGH-01,
 *       derin-audit 2026-06-10).
 * Anything else — an unknown selector (e.g. a raw `transferFrom`), a known
 * selector paying a free/attacker address, or an over-ceiling / MAX_UINT256
 * amount — is rejected. `data` is assumed to have already passed the HEX shape
 * check in `assertAllowedTx`.
 */
function assertSafeTokenCalldata(
  to: Address,
  data: `0x${string}`,
  allowed: ReadonlySet<Address>,
  tx: unknown,
  maxTokenAmount: bigint,
): void {
  // A token target with no (or truncated) function call cannot be a legit
  // transfer/approve/depositFor — reject. (4-byte selector = 10 hex chars.)
  if (data.length < 10) {
    throw new UnsignedTxWhitelistError(`token target ${to} called with no function selector`, tx);
  }
  let decoded: { functionName: string; args: readonly unknown[] };
  try {
    decoded = decodeFunctionData({ abi: TOKEN_VALUE_ABI, data });
  } catch {
    // Selector not in the safe set (transfer/approve) → reject.
    throw new UnsignedTxWhitelistError(
      `token target ${to} selector not in safe set (transfer/approve)`,
      tx,
    );
  }
  // Exact-length bind (Codex 2026-05-31 non-blocking note): both safe functions
  // are selector(4 B) + 2 ABI words (32 B each) = 68 B = "0x" + 136 hex = 138
  // chars. viem's decoder tolerates trailing padding; rejecting any non-canonical
  // length removes that ambiguity so a safe-selector call is EXACTLY 2 words.
  const CANONICAL_LEN = 2 + 8 + 64 * 2; // 0x + 4-byte selector + 2 words
  if (data.length !== CANONICAL_LEN) {
    throw new UnsignedTxWhitelistError(
      `token target ${to} calldata length ${data.length} != canonical ${CANONICAL_LEN}`,
      tx,
    );
  }
  // args[0] is the recipient (transfer.to / approve.spender) for every function
  // in TOKEN_VALUE_ABI — both share the (address,uint256) shape.
  const dest = decoded.args[0];
  if (typeof dest !== "string" || !isAddress(dest) || !allowed.has(getAddress(dest))) {
    throw new UnsignedTxWhitelistError(
      `token ${to} ${decoded.functionName} recipient/spender ${String(dest)} not in allowed contract set`,
      tx,
    );
  }
  // (c) Amount bound (NEW-HIGH-01, derin-audit 2026-06-10). The selector +
  // recipient checks above stop a drain to a free address, but a poisoned MCP
  // could still return `transfer(orchestrator, ENTIRE_BALANCE)` or
  // `approve(orchestrator, MAX_UINT256)` — over-paying a trusted contract or
  // granting an unlimited standing allowance. So bound `args[1]` (the amount —
  // identical position for both `transfer` and `approve`) by `maxTokenAmount`.
  // The default ceiling is 0n (mirrors the maxValueWei native-value fence): the
  // PRODUCTION path NEVER sends a direct token tx (register is EIP-3009 to the
  // orchestrator, where the token is only the signing domain, never the tx
  // `to`), so a direct transfer/approve is legacy/clone-only and must opt in to
  // a ceiling via `ARC_MAX_TOKEN_AMOUNT`. A MAX_UINT256 approve exceeds any
  // finite ceiling and is therefore always rejected.
  const amount = decoded.args[1];
  if (typeof amount !== "bigint") {
    throw new UnsignedTxWhitelistError(
      `token ${to} ${decoded.functionName} amount not a uint256`,
      tx,
    );
  }
  if (amount > maxTokenAmount) {
    throw new UnsignedTxWhitelistError(
      `token ${to} ${decoded.functionName} amount=${amount} exceeds maxTokenAmount=${maxTokenAmount}`,
      tx,
    );
  }
}

/**
 * Shape + whitelist + value-bound + token-calldata check. Returns a normalized
 * tx or throws an `UnsignedTxWhitelistError`. A malformed payload is itself a red
 * flag and is rejected identically to a whitelist miss.
 *
 * `opts.tokenTargets` — the subset of allowed addresses that are value-moving
 * token contracts (see `buildTokenTargets`). When `to` is one of them the
 * calldata's selector + recipient + amount are additionally validated, closing
 * both the "whitelisted `to=USDC` + drain calldata" hole (Codex 2026-05-30
 * BLOCKER) and the uncapped-amount / MAX_UINT256-approve hole (`opts.maxTokenAmount`,
 * default 0n; NEW-HIGH-01 derin-audit 2026-06-10).
 */
export function assertAllowedTx(
  tx: RawUnsignedTx,
  allowed: ReadonlySet<Address>,
  opts: {
    maxValueWei?: bigint;
    tokenTargets?: ReadonlySet<Address>;
    maxTokenAmount?: bigint;
  } = {},
): { to: Address; data: `0x${string}`; value: bigint } {
  // shape: to
  if (typeof tx.to !== "string" || !isAddress(tx.to)) {
    throw new UnsignedTxWhitelistError(`invalid to=${String(tx.to)}`, tx);
  }
  const to = getAddress(tx.to);
  // shape: data
  if (typeof tx.data !== "string" || !HEX.test(tx.data)) {
    throw new UnsignedTxWhitelistError(`invalid data shape`, tx);
  }
  // shape: value
  let value = 0n;
  if (tx.value !== undefined && tx.value !== null) {
    try {
      value = BigInt(tx.value as string | number | bigint);
    } catch {
      throw new UnsignedTxWhitelistError(`non-numeric value=${String(tx.value)}`, tx);
    }
    if (value < 0n) throw new UnsignedTxWhitelistError(`negative value`, tx);
  }
  // whitelist: to
  if (!allowed.has(to)) {
    throw new UnsignedTxWhitelistError(
      `to=${to} not in allowed contract set (size=${allowed.size})`,
      tx,
    );
  }
  // value bound (default 0 — no legit poker tx sends native value)
  const maxValue = opts.maxValueWei ?? 0n;
  if (value > maxValue) {
    throw new UnsignedTxWhitelistError(`value=${value} exceeds maxValueWei=${maxValue}`, tx);
  }
  // token-target calldata guard: a whitelisted `to` that is a value-moving token
  // contract must also pass a selector + recipient check (Codex 2026-05-30).
  if (opts.tokenTargets?.has(to)) {
    assertSafeTokenCalldata(to, tx.data as `0x${string}`, allowed, tx, opts.maxTokenAmount ?? 0n);
  }
  return { to, data: tx.data as `0x${string}`, value };
}
