/**
 * HC#11 production-rail — pure, RPC-free resolution of the ProtocolRegistry
 * binding the deploy script (scripts/deploy-arc.ts) passes to the
 * TournamentOrchestrator constructor.
 *
 * Extracted from deploy-arc.ts so the HIGH-2 "silent-disable" guard (audit
 * 2026-05-30) is unit-testable WITHOUT running a real deploy. The behavior is
 * byte-for-byte the synchronous part of the original inline block; the only
 * piece that stays in the script is the on-chain `latestVersion()+1` cross-
 * check (it needs an RPC read).
 *
 * Invariants this enforces:
 *  - PRODUCTION (REQUIRE_PROTOCOL_REGISTRY=1 OR DEPLOY_ENV=production) with an
 *    UNSET registry → THROW. A production orchestrator bound to address(0) has
 *    a DEAD createTournament gate and disableNewGames becomes a write-only
 *    audit log — exactly the HC#11 footgun the gate exists to prevent.
 *  - Registry SET but version 0/unset → THROW (mirrors the on-chain
 *    InvalidRegistryBinding guard; fail fast before spending gas).
 *  - Non-production with an UNSET registry → allowed (local/testnet bootstrap),
 *    the caller logs a LOUD warning and binds protocolRegistry=address(0).
 */

const ZERO_ADDR = "0x0000000000000000000000000000000000000000";

export type RegistryBindingEnv = {
  REQUIRE_PROTOCOL_REGISTRY?: string;
  DEPLOY_ENV?: string;
  POKER_PROTOCOL_REGISTRY?: string;
  POKER_PROTOCOL_VERSION_UINT?: string;
  /**
   * C2-LOW-1 (hard audit 2026-06-30) — the deploy target chain id. Any
   * NON-LOCAL chain (i.e. not Anvil/Hardhat) is treated as production:
   * binding TableSystem/orchestrator to protocolRegistry=address(0) on a real
   * chain ships the C-2 anti-pool-drain gate OFF. Tying "production" to the
   * chain id makes the gate arming STRUCTURAL — a deployer cannot ship a
   * gate-OFF build to Arc just by forgetting REQUIRE_PROTOCOL_REGISTRY/
   * DEPLOY_ENV. Only the explicit local chains below permit the gate-disabled
   * bootstrap. Omitted (undefined) → behaves exactly as before (env-flag only).
   */
  chainId?: number;
};

/** Chains where the gate-disabled (registry=address(0)) bootstrap is allowed. */
const LOCAL_CHAIN_IDS = new Set<number>([31337, 1337]);

export type RegistryBinding = {
  /** True when REQUIRE_PROTOCOL_REGISTRY=1 or DEPLOY_ENV=production. */
  isProduction: boolean;
  /** The registry address to bind, or ZERO_ADDR when unset + non-production. */
  protocolRegistryArg: `0x${string}`;
  /** The version to bind (0n only allowed when registry is ZERO_ADDR). */
  protocolVersionArg: bigint;
  /** True when the binding is ZERO_ADDR (gate disabled — caller warns LOUD). */
  gateDisabled: boolean;
};

/**
 * Resolve + validate the ProtocolRegistry binding from environment. Throws on
 * the two fail-closed conditions (production+unset, set+version0). RPC-free.
 */
export function resolveRegistryBinding(
  env: RegistryBindingEnv,
): RegistryBinding {
  // C2-LOW-1 — a deploy to ANY non-local chain is production, regardless of the
  // env flags. This closes the footgun where a public/Arc deploy that forgets
  // REQUIRE_PROTOCOL_REGISTRY/DEPLOY_ENV silently ships a gate-OFF TableSystem.
  const isNonLocalChain =
    env.chainId !== undefined && !LOCAL_CHAIN_IDS.has(env.chainId);
  const isProduction =
    env.REQUIRE_PROTOCOL_REGISTRY === "1" ||
    env.DEPLOY_ENV === "production" ||
    isNonLocalChain;

  const protocolRegistryArg = (env.POKER_PROTOCOL_REGISTRY ?? ZERO_ADDR) as `0x${string}`;
  const protocolVersionArg = BigInt(env.POKER_PROTOCOL_VERSION_UINT ?? 0);

  if (protocolRegistryArg === ZERO_ADDR) {
    if (isProduction) {
      // HIGH-2 / C2-LOW-1: a production/public/non-local deploy MUST NOT
      // silently disable the C-1/C-2/HC#11 gates.
      const why = isNonLocalChain
        ? `the deploy target chain ${env.chainId} is NOT a local chain (Anvil/Hardhat)`
        : "REQUIRE_PROTOCOL_REGISTRY=1 / DEPLOY_ENV=production";
      throw new Error(
        `[HC#11] PRODUCTION deploy (${why}) ` +
          "but POKER_PROTOCOL_REGISTRY is unset. The orchestrator/TableSystem would be bound to " +
          "protocolRegistry=address(0) -> createTournament gate DEAD + C-2 authorizeSystem gate OFF " +
          "(arbitrary-EOA pool drain) + disableNewGames is a write-only audit log. Deploy the " +
          "ProtocolRegistry FIRST (scripts/deploy-protocol-registry.ts --mode=registry-only) then set " +
          "POKER_PROTOCOL_REGISTRY + POKER_PROTOCOL_VERSION_UINT before re-running. (Local/Anvil " +
          "bootstrap: use chainId 31337/1337 to permit the gate-disabled build.)",
      );
    }
    return {
      isProduction,
      protocolRegistryArg: ZERO_ADDR,
      protocolVersionArg,
      gateDisabled: true,
    };
  }

  if (protocolVersionArg === 0n) {
    // Mirror the on-chain InvalidRegistryBinding guard — fail fast in JS
    // before spending gas on a deploy the constructor will revert.
    throw new Error(
      "[HC#11] POKER_PROTOCOL_REGISTRY is set but POKER_PROTOCOL_VERSION_UINT " +
        "is 0/unset. A bound registry MUST reference a real (non-zero) version " +
        "(orchestrator reverts InvalidRegistryBinding otherwise). Set " +
        "POKER_PROTOCOL_VERSION_UINT=<uint64 version this release registers>.",
    );
  }

  return {
    isProduction,
    protocolRegistryArg,
    protocolVersionArg,
    gateDisabled: false,
  };
}

/**
 * rank11 (deploy-hygiene 2026-06-13, Sahip kararı) — pure decision for the
 * register-release interim gate. An on-chain release is the protocol's CANONICAL,
 * immutable version identity (HC#11); it must come from a clean main-branch tree
 * unless an interim/testnet release is EXPLICITLY allowed (--allow-interim /
 * ARC_ALLOW_INTERIM_RELEASE=1). Returns true when the registration must be REFUSED.
 * Extracted here so this mission-critical mainnet-posture gate is unit-tested and
 * can never silently invert.
 */
export function isInterimReleaseBlocked(args: {
  dirty: boolean;
  branch: string;
  allowInterim: boolean;
}): boolean {
  const interim = args.dirty || args.branch !== "main";
  return interim && !args.allowInterim;
}
