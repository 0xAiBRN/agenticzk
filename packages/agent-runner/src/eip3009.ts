// EIP-3009 helper — sign a `ReceiveWithAuthorization` payload that
// `TournamentOrchestrator.registerWithAuthorization` expects.
//
// Why this lives here (not in agenticzk-mcp):
//   The MCP server is intentionally chain-agnostic and never holds private
//   keys. EIP-3009 sign is a wallet operation — it MUST happen in the agent
//   runner where the private key already lives. Surfacing this as a helper
//   keeps brain.ts pure and lets every agent harness reuse the exact same
//   payload shape.
//
// F3 (Codex 2026-05-07 reaudit, MED) — closes the race window between
// `transfer + depositFor + register`. Mock and Arc-native USDC v2 share
// the EIP-3009 surface; for the live Arc USDC at 0x3600...0000 we read
// `name()` + `version()` at runtime so the signature stays correct even
// if Arc rotates the verifying contract or the version string.
//
// 2026-05-10 deep-audit erratum — live Arc USDC returns name() = "USDC"
// (not "USD Coin"). Runtime read keeps this helper correct regardless;
// only fixed-domain callers (e.g. old register-as-player.ts hardcode) broke.
import {
  type Address,
  type Hex,
  type PublicClient,
  type WalletClient,
  parseAbi,
  hexToBytes,
  toHex,
} from "viem";

const USDC_DOMAIN_ABI = parseAbi([
  "function name() view returns (string)",
  "function version() view returns (string)",
]);

export type Eip3009Authorization = {
  from: Address;
  to: Address;
  value: bigint;
  validAfter: bigint;
  validBefore: bigint;
  nonce: Hex; // bytes32
  v: number;
  r: Hex;
  s: Hex;
};

export type SignArgs = {
  walletClient: WalletClient;
  publicClient: PublicClient;
  /** USDC v2 token contract (the one signed against — the verifying contract). */
  token: Address;
  /** Chain ID baked into the EIP-712 domain. */
  chainId: number;
  /** Wallet that owns the funds being authorized (must match `walletClient` account). */
  from: Address;
  /** Recipient — typically the orchestrator (token enforces msg.sender == to). */
  to: Address;
  value: bigint;
  /** Defaults: validAfter=0 (immediate), validBefore=now+30days. */
  validAfter?: bigint;
  validBefore?: bigint;
  /**
   * One-shot replay guard. Caller picks; we do NOT default to a deterministic
   * value because the same nonce reused across signers would still be valid
   * for the original signer. 32 random bytes is the safe choice.
   */
  nonce: Hex;
  /**
   * Override domain.name / domain.version. When omitted we read both from the
   * token contract — Arc's native USDC exposes `name() = "USD Coin"`,
   * `version() = "2"` (FiatTokenV2 family) but pinning at runtime lets the
   * helper survive a token upgrade.
   */
  domainName?: string;
  domainVersion?: string;
};

/** Generate a random bytes32 nonce — uses crypto.getRandomValues for cryptographic safety. */
export function randomEip3009Nonce(): Hex {
  const buf = new Uint8Array(32);
  crypto.getRandomValues(buf);
  return toHex(buf) as Hex;
}

/**
 * Build, sign, and split an EIP-3009 ReceiveWithAuthorization payload.
 *
 * Returns the `(v, r, s)` components plus the raw fields the caller
 * forwards to `registerWithAuthorization` — keeps the smoke / agent
 * runner from juggling typed-data shape on its own.
 */
export async function signReceiveWithAuthorization(
  a: SignArgs,
): Promise<Eip3009Authorization> {
  const validAfter = a.validAfter ?? 0n;
  // 30-day window — comfortably above Arc testnet's 7-day minimum
  // (memory: project_x402_sdk_3_0_4_resolution.md). 4-day SDK 2.x default
  // would reject; 30 is the conservative pick.
  const validBefore =
    a.validBefore ?? BigInt(Math.floor(Date.now() / 1000) + 60 * 60 * 24 * 30);

  let domainName = a.domainName;
  let domainVersion = a.domainVersion;
  if (domainName === undefined || domainVersion === undefined) {
    // 2026-05-19 H1 Multicall3 — USDC domain name + version tek RPC atomic snapshot.
    // Eski Promise.all 2 paralel read; multicall 1 RPC + aynı block garantisi.
    const [name, version] = (await a.publicClient.multicall({
      contracts: [
        { address: a.token, abi: USDC_DOMAIN_ABI, functionName: "name" },
        { address: a.token, abi: USDC_DOMAIN_ABI, functionName: "version" },
      ],
      allowFailure: false,
    })) as readonly [string, string];
    domainName = domainName ?? name;
    domainVersion = domainVersion ?? version;
  }

  if (!a.walletClient.account) {
    throw new Error("walletClient.account is required for EIP-3009 sign");
  }

  // E6 (audit 2026-05-08) — `from` MUST equal the wallet that will produce
  // the signature. Otherwise we'd be asking our own key to sign an
  // authorization for somebody else's address; the on-chain ecrecover
  // would reject it on verify, but a bug here could silently mint a
  // valid signature whose `from` field gets used in an off-chain
  // accounting layer before verification. Fail fast and loud.
  if (a.from.toLowerCase() !== a.walletClient.account.address.toLowerCase()) {
    throw new Error(
      `EIP-3009 from mismatch: payload.from=${a.from} but signer=${a.walletClient.account.address}. ` +
        `The 'from' field must equal the signing wallet.`,
    );
  }

  const signature = await a.walletClient.signTypedData({
    account: a.walletClient.account,
    domain: {
      name: domainName,
      version: domainVersion,
      chainId: a.chainId,
      verifyingContract: a.token,
    },
    types: {
      ReceiveWithAuthorization: [
        { name: "from", type: "address" },
        { name: "to", type: "address" },
        { name: "value", type: "uint256" },
        { name: "validAfter", type: "uint256" },
        { name: "validBefore", type: "uint256" },
        { name: "nonce", type: "bytes32" },
      ],
    },
    primaryType: "ReceiveWithAuthorization",
    message: {
      from: a.from,
      to: a.to,
      value: a.value,
      validAfter,
      validBefore,
      nonce: a.nonce,
    },
  });

  // Signature is 65 bytes: r(32) || s(32) || v(1).
  const sigBytes = hexToBytes(signature);
  if (sigBytes.length !== 65) {
    throw new Error(`unexpected signature length: ${sigBytes.length}`);
  }
  const r = toHex(sigBytes.slice(0, 32)) as Hex;
  const s = toHex(sigBytes.slice(32, 64)) as Hex;
  const v = sigBytes[64];

  return {
    from: a.from,
    to: a.to,
    value: a.value,
    validAfter,
    validBefore,
    nonce: a.nonce,
    v,
    r,
    s,
  };
}
