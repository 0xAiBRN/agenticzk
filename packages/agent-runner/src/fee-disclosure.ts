// fee-disclosure.ts — HC#11 / versioning-research §1 pre-sign FEE DISCLOSURE.
//
// Fund SAFETY is already guaranteed elsewhere:
//   • the rake (HOUSE_RAKE_BPS + ORGANIZER_RAKE_BPS) is folded into rulesetHash and
//     HARD-verified at boot (registry-verify.ts) — a fee change between releases
//     cannot be silent;
//   • registerWithAuthorization reverts AuthorizationValueMismatch unless the signed
//     value == the on-chain entryFee — a wrong env entryFee cannot over-charge.
//
// What was MISSING (research §1) is an agent pre-sign preflight that SURFACES the
// fee terms the user/agent will face BEFORE authorizing any funds, and FAIL-CLOSES
// when the fee policy cannot even be read (you should never fund a deployment whose
// rake you can't read). This module is that preflight — pure formatter + a thin
// reader, so the formatting is unit-testable without a chain.
//
// Fun-mode (2026-07-16 pivot): when the tournament is FREE (entryFee==0 AND
// totalRakeBps==0) there is nothing to authorize — the formatter emits a FREE
// disclosure ("no entry fee, no rake; you earn on-chain placement points, no money
// at stake") instead of the paid rake/prize-pool wording. The fail-closed read
// behavior is unchanged (a deployment whose rake is UNREADABLE still throws in
// public mode — free mode is a read RESULT of rake==0, not a reason to skip the read).

import { type Address } from "viem";

/** Minimal ABI for the two orchestrator rake immutables. */
export const RAKE_ABI = [
  { type: "function", name: "HOUSE_RAKE_BPS", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "ORGANIZER_RAKE_BPS", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
] as const;

export interface FeeDisclosure {
  /** The entry fee the agent will authorize (USDC 6-dec units), if known from env. */
  entryFee?: bigint;
  houseRakeBps: bigint;
  organizerRakeBps: bigint;
  totalRakeBps: bigint;
  /** True when the rake constants were rulesetHash-verified against the audited
   *  release at boot (registry configured + verify passed). */
  rulesetVerified: boolean;
  semver?: string;
}

/** USDC ERC-20 view is 6 decimals; trim trailing zeros for readability. */
function usdc6(v: bigint): string {
  const s = (Number(v) / 1e6).toFixed(6).replace(/0+$/, "").replace(/\.$/, "");
  return `${s === "" ? "0" : s} USDC`;
}

/** bps → percent, trimmed (200 → "2%", 50 → "0.5%"). */
function bpsPct(bps: bigint): string {
  const s = (Number(bps) / 100).toFixed(2).replace(/0+$/, "").replace(/\.$/, "");
  return `${s === "" ? "0" : s}%`;
}

/** Pure human-readable disclosure line. */
export function formatFeeDisclosure(d: FeeDisclosure): string {
  // Fun-mode (2026-07-16 pivot): a FREE tournament has entryFee==0 AND zero total
  // rake — no money is ever at stake, so the paid rake/prize-pool wording would be
  // false. Emit a FREE disclosure instead. `entryFee === 0n` (not `undefined`) is
  // the free signal — undefined still means "AGENT_ENTRY_FEE_USDC enforced by the
  // paid contract". The boundClause still surfaces whether the ruleset (which now
  // pins rake==0) was rulesetHash-verified at boot.
  if (d.entryFee === 0n && d.totalRakeBps === 0n) {
    const boundClause = d.rulesetVerified
      ? "bound to the audited release via rulesetHash (verified at boot)"
      : "NOT rulesetHash-verified this boot (no registry / unverified deploy)";
    return (
      `FEE DISCLOSURE — FREE — no entry fee, no rake; you earn on-chain placement ` +
      `points, no money at stake. Fee constants ${boundClause}` +
      (d.semver ? ` — release ${d.semver}` : "") +
      "."
    );
  }
  const entry =
    d.entryFee !== undefined
      ? usdc6(d.entryFee)
      : "(AGENT_ENTRY_FEE_USDC; contract enforces value==entryFee)";
  const boundClause = d.rulesetVerified
    ? "bound to the audited release via rulesetHash (verified at boot)"
    : "NOT rulesetHash-verified this boot (no registry / unverified deploy)";
  return (
    `FEE DISCLOSURE — entry=${entry} · rake=${bpsPct(d.totalRakeBps)} ` +
    `(house ${bpsPct(d.houseRakeBps)} + organizer ${bpsPct(d.organizerRakeBps)}), ` +
    `deducted from the prize pool at finalize ONLY (payouts are net of it); ` +
    `FULL refund on cancel/expire (rake never moves on a non-finalize exit). ` +
    `Fee constants ${boundClause}` +
    (d.semver ? ` — release ${d.semver}` : "") +
    "."
  );
}

/**
 * Read the rake constants, build + LOG the disclosure. Returns the disclosure on
 * success, undefined when skipped (non-fail-closed read failure). Throws when the
 * rake reads fail AND failClosed (public mode): never commit funds to a deployment
 * whose fee policy is unreadable.
 */
export async function discloseFees(args: {
  reader: { readContract: (a: any) => Promise<any> };
  orchestrator: Address;
  entryFee?: bigint;
  rulesetVerified: boolean;
  semver?: string;
  failClosed: boolean;
  log: (line: string) => void;
}): Promise<FeeDisclosure | undefined> {
  let house: bigint;
  let org: bigint;
  try {
    const h = await args.reader.readContract({
      address: args.orchestrator,
      abi: RAKE_ABI,
      functionName: "HOUSE_RAKE_BPS",
    });
    const o = await args.reader.readContract({
      address: args.orchestrator,
      abi: RAKE_ABI,
      functionName: "ORGANIZER_RAKE_BPS",
    });
    house = BigInt(h);
    org = BigInt(o);
  } catch (e) {
    const msg =
      `[fee-disclosure] could not read rake constants from orchestrator ${args.orchestrator}: ` +
      `${(e as Error)?.message ?? String(e)}`;
    if (args.failClosed) {
      throw new Error(
        `${msg} — refusing to commit funds without a readable fee policy ` +
          `(fix POKER_ORCHESTRATOR/ARC_RPC_URL, or unset AGENT_PUBLIC_MODE for a local run).`,
      );
    }
    args.log(`WARNING: ${msg} — fee disclosure skipped (non-public).`);
    return undefined;
  }
  const d: FeeDisclosure = {
    entryFee: args.entryFee,
    houseRakeBps: house,
    organizerRakeBps: org,
    totalRakeBps: house + org,
    rulesetVerified: args.rulesetVerified,
    semver: args.semver,
  };
  args.log(formatFeeDisclosure(d));
  return d;
}
