// commit-reveal-setup.ts — Canonical helper to flip BetSystem's
// `commitRevealEnabled[tableId]` flag during table setup.
//
// WHY THIS EXISTS (Codex 2026-05-24 item 4 — canonical setup-path):
//   `setCommitReveal(tableId, true)` is the MEV-protection toggle that
//   forces the 2-tx commit→reveal flow on every action (single-tx `act`
//   reverts CommitRevealRequired when this is on). The contract gates the
//   call to `handNumber == 0` (Finding-2/7 setup-only) — once the first
//   hand starts, the flag is immutable.
//
//   Production mainnet MUST run with this on. Smoke scripts also enable it
//   for parity. Without a single canonical helper, two duplicate ABI decls
//   + two slightly different invocation paths existed across smoke-arc-
//   8agent-usdc and smoke-production-path; a future setup script could
//   forget the call entirely and silently launch a table that accepts
//   raw `act` (the bug Codex flagged). One helper, one truth.
//
// CONTRACT INVARIANT (BetSystem.sol:484-489):
//   - Caller must be the table admin set at createTable time.
//   - Table.handNumber must equal 0 (no hands yet started). Calling after
//     the first startHand reverts CommitRevealSetupOnly.

import { encodeFunctionData, parseAbi } from "viem";

const COMMIT_REVEAL_ABI = parseAbi([
  "function setCommitReveal(bytes32 tableId, bool enabled)",
] as const);

export type SetCommitRevealOpts = {
  /** When provided, used as the gas limit instead of estimateGas. Lets
   *  callers reuse their fixed-gas pattern for threshold-branch flows
   *  (reference_endhand_gas_cap.md style). */
  gas?: bigint;
};

/**
 * Encode the BetSystem.setCommitReveal(tableId, enabled) calldata. Returns
 * an unsigned tx shape (`to + data + value="0"`) the caller can plug into
 * any existing broadcast pipeline (sendUnsignedTx, smoke `send()`, etc).
 *
 * The helper is intentionally NOT a broadcaster — callers already have
 * project-specific gas + nonce + retry conventions; this just centralizes
 * the calldata encoding and ABI so a future script cannot drift on either.
 */
export function encodeSetCommitReveal(
  betSystem: `0x${string}`,
  tableId: `0x${string}`,
  enabled: boolean,
): { to: `0x${string}`; data: `0x${string}`; value: string } {
  return {
    to: betSystem,
    data: encodeFunctionData({
      abi: COMMIT_REVEAL_ABI,
      functionName: "setCommitReveal",
      args: [tableId, enabled],
    }),
    value: "0",
  };
}

// B3 (security review 2026-06-13) — `enableCommitRevealDirect` removed. It was a
// direct sign+broadcast helper with ZERO callers (every real path uses
// `encodeSetCommitReveal` → the caller's own send pipeline). Deleting it shrinks
// the audited signing surface (one fewer place that holds a walletClient + signs).
