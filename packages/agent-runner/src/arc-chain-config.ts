// Arc chain definition + RPC URL config + viem transport factories.
//
// Split out of chain.ts (Bulgu #13, 2026-05-22) — chain.ts is now a barrel
// re-exporting this module. This file owns responsibilities (1) chain-config
// and (2) transport. It depends on nothing else in agent-runner — wallet and
// tx modules import from here, never the reverse (one-way dependency graph).
//
// Override via env to target local anvil:
//   ARC_RPC_URL=http://127.0.0.1:8545
//   ARC_CHAIN_ID=31337
import { defineChain, fallback, http } from "viem";

// Codex 2026-05-13 mission-hardening B2 — TX / READ RPC split.
//
// Observed: QuickNode held a deployer tx pending even at high fees while
// dRPC mined it; dRPC's read path then died on free-tier eth_call timeout.
// Tx submission and state reads have wildly different load profiles, so
// they should be independently configurable.
//
// Resolution order (each url falls back to ARC_RPC_URL then the public
// default), so existing single-URL setups keep working:
//   tx   = ARC_TX_RPC_URL   || ARC_RPC_URL || https://rpc.testnet.arc.network
//   read = ARC_READ_RPC_URL || ARC_RPC_URL || https://rpc.testnet.arc.network
const ARC_PUBLIC_DEFAULT_RPC = "https://rpc.testnet.arc.network";
export const ARC_RPC_URL_FALLBACK = process.env.ARC_RPC_URL ?? ARC_PUBLIC_DEFAULT_RPC;
export const ARC_TX_RPC_URL = process.env.ARC_TX_RPC_URL ?? ARC_RPC_URL_FALLBACK;
export const ARC_READ_RPC_URL = process.env.ARC_READ_RPC_URL ?? ARC_RPC_URL_FALLBACK;

// 2026-05-14 hybrid fallback — v2arastir RPC self-hosting raporundan Yol D.
// Opt-in: env doluysa primary ARC_READ_RPC_URL + bu CSV listesi sıralı
// denenir (viem fallback transport, kendi retry'ı kapalı; withReadRetry
// üst katmanı zaten transient'leri yutuyor). Env boşsa eski tek-URL davranışı.
//
// Runtime function (NOT module-level const) — chain.ts dotenv'den önce
// import edilebildiği için (smoke script'leri dotenv.config'i body'de
// çağırır), env'i runtime'da okumak Codex'in resolveTxBroadcastUrls
// pattern'iyle tutarlı + import sırası bug'larına bağışıklık verir.
//
// Tipik üretim config (.env.example'da örnek):
//   ARC_READ_RPC_URLS=https://lb.drpc.org/ogrpc?network=arc-testnet&dkey=<KEY>,https://endpoints.omniatech.io/v1/arc/testnet/<KEY>
export function getReadRpcUrls(): string[] {
  return (process.env.ARC_READ_RPC_URLS ?? "")
    .split(",")
    .map((u) => u.trim())
    .filter((u) => u.length > 0);
}
// Kept for backwards compat — call sites that still read RPC_URL get the
// single fallback (equivalent to ARC_RPC_URL behaviour before the split).
const RPC_URL = ARC_RPC_URL_FALLBACK;
// CHAIN_ID is consumed by arc-tx.ts (signTransaction chainId) — exported so the
// tx module imports it directly from config (one-way dep, no barrel cycle).
export const CHAIN_ID = Number(process.env.ARC_CHAIN_ID ?? 5042002);

// HTTP transport-level resilience (viem already retries connection-level
// failures, but free-tier providers also return JSON-RPC errors in 200
// responses — those slip past viem's retry and need our wrapper below).
const HTTP_TIMEOUT_MS = Number(process.env.ARC_HTTP_TIMEOUT_MS ?? 30_000);
const HTTP_RETRY_COUNT = Number(process.env.ARC_HTTP_RETRY_COUNT ?? 3);
const HTTP_RETRY_DELAY_MS = Number(process.env.ARC_HTTP_RETRY_DELAY_MS ?? 200);

export function makeArcTransport(rpcUrl: string) {
  return http(rpcUrl, {
    timeout: HTTP_TIMEOUT_MS,
    retryCount: HTTP_RETRY_COUNT,
    retryDelay: HTTP_RETRY_DELAY_MS,
  });
}

// 2026-05-14 — Read fallback transport. ARC_READ_RPC_URLS env doluysa
// primary URL + bu listeyi sıralı dener (viem fallback, internal retry kapalı —
// withReadRetry üst katmanı transient backoff zaten yapıyor). Boşsa tek-URL.
export function makeReadTransport(primaryUrl: string) {
  const extras = getReadRpcUrls();
  if (extras.length === 0) {
    return makeArcTransport(primaryUrl);
  }
  const all = [primaryUrl, ...extras];
  const unique = Array.from(new Set(all));
  // 2026-05-19 H4 viem 2.49.3+ Arc-native upgrade — dinamik ranking aktif.
  // rank:true viem default weights (70% stability + 30% latency) ile RPC'leri
  // canlı performansa göre sıralar; statik env-order yerine quota burnout
  // otomatik hot-swap. retryCount:0 korunur — withReadRetry üst katmanı zaten
  // 429/5xx transient'leri yutuyor.
  return fallback(
    unique.map((url) => makeArcTransport(url)),
    { rank: true, retryCount: 0 },
  );
}

// =====================================================================
// Arc chain definition — R-F3.11 (Codex 2026-05-13 v2arastir rapor uygulaması)
// =====================================================================
//
// Arc'ın resmi gas modeli (docs.arc.network/arc/concepts/stable-fee-design):
//   - Base fee absolute ceiling = 1e-3 USDC/gas (testnet 20 000 gwei)
//   - EWMA smoothing, max %2/blok değişim (k_rate=200 bp)
//   - Spec minMaxFeePerGas floor = 20 gwei
//
// Eski hardcoded ENV.maxFee (500 gwei) Arc cap'in 25× altı bile değil,
// gerçek baseFee (~20-100 gwei) üstünde abartı reserve quota üretiyordu.
// Bu defineChain Arc-spesifik `fees.estimateFeesPerGas` override'ı ile
// viem'in chain-level fee resolution'ına otomatik gas + maxFee bağlar.
// Reserve quota = gas × maxFeePerGas (EIP-1559 spec), gas/fee ikisi de
// dinamik olunca reserve gerçek tüketimi takip eder.
//
// ARC_MAX_FEE_FLOOR_GWEI env hâlâ override (Codex live-run patch'i için).
// Default 20 gwei — Arc spec minimum + EWMA marjı.
//
// NOTE: bu üç sabit arc-tx.ts'in estimateArcFees / estimateArcFees-fallback
// mantığında da kullanılıyor — exported, tx modülü buradan doğrudan import eder.
export const ARC_PRIORITY_FEE_DEFAULT_GWEI = 2n; // 1-2 gwei Arc'ta yeterli; 2 defansif
export const ARC_MAX_FEE_FLOOR_GWEI_DEFAULT = 20n; // Arc spec minimum
export const GWEI = 1_000_000_000n;

// F-07 (Codex pre-mainnet audit, 2026-05-20) — this is the CANONICAL Arc chain
// definition. Two sibling copies exist and MUST stay consistent on
// { id, nativeCurrency (USDC 18-dec), contracts.multicall3, fees }:
//   - scripts/smoke-production-path.ts → `CHAIN`
//   - agenticzk-mcp mcp-server/src/chains.ts → `arcTestnet` (read-only — no
//     tx signing there, so its `fees` override is intentionally omitted)
// A consensus-adjacent property added here must be mirrored before deploy.
export const ARC_TESTNET = defineChain({
  id: CHAIN_ID,
  name: CHAIN_ID === 5042002 ? "Arc Testnet" : `chain-${CHAIN_ID}`,
  // Arc native USDC is 18 decimals (gas-token, like ETH on EVM). The ERC-20
  // view of the same balance is exposed at 6 decimals via IERC20 calls. viem's
  // fee estimation / value formatting reads this field, so it MUST be 18 to
  // avoid 10^12 magnitude errors. See CLAUDE.md "Arc USDC çift interface".
  nativeCurrency: { name: "USDC", symbol: "USDC", decimals: 18 },
  // viem reads rpcUrls.default for fee estimation when no explicit transport
  // is given. Use the fallback (single-URL view) so existing chain config
  // consumers are unaffected by the tx/read split.
  rpcUrls: { default: { http: [RPC_URL] } },
  blockExplorers: {
    default: { name: "ArcScan", url: "https://testnet.arcscan.app" },
  },
  // 2026-05-19 H1 Multicall3 entegrasyonu — Arc testnet'te `0xcA11...` zaten
  // deploy edilmiş (eth_getCode kontrat kodu döndü). viem `client.multicall()`
  // bu adresi chain registry'den otomatik çekiyor; ayrı `multicallAddress`
  // parametresi gerekmiyor. Aynı multicall içi tüm read'ler aynı block'tan
  // → bonus R-F3.12 (RPC eventual consistency) için atomic snapshot garantisi.
  contracts: {
    multicall3: {
      address: "0xcA11bde05977b3631167028862bE2a173976CA11",
    },
  },
  fees: {
    // Arc %2/blok max change → 1.2x multiplier ~10 blok escalation marjı sağlar.
    // Ethereum mainnet için agresif olan 1.2x Arc EWMA'sında bol yeterli.
    baseFeeMultiplier: 1.2,

    async estimateFeesPerGas({ block, multiply }) {
      // baseFeePerGas: Arc EWMA-smoothed değer, block.baseFeePerGas'tan gelir
      const baseFee = block.baseFeePerGas ?? 0n;
      const adjustedBase = multiply(baseFee); // × baseFeeMultiplier

      const priorityGwei = process.env.ARC_PRIORITY_FLOOR_GWEI
        ? BigInt(process.env.ARC_PRIORITY_FLOOR_GWEI)
        : ARC_PRIORITY_FEE_DEFAULT_GWEI;
      const priorityFee = priorityGwei * 1_000_000_000n;

      // Arc silent-drop floor (spec 20 gwei minimum). ENV override:
      //   ARC_MAX_FEE_FLOOR_GWEI=500 (Codex live-run patch geçici floor) — uyumlu
      //   ARC_MAX_FEE_FLOOR_GWEI=20 (resmi spec minimum) — default
      const envFloorGwei = process.env.ARC_MAX_FEE_FLOOR_GWEI
        ? BigInt(process.env.ARC_MAX_FEE_FLOOR_GWEI)
        : ARC_MAX_FEE_FLOOR_GWEI_DEFAULT;
      const envFloor = envFloorGwei * 1_000_000_000n;

      // maxFeePerGas = max(adjustedBase + priorityFee, envFloor)
      const dynamicFee = adjustedBase + priorityFee;
      const maxFeePerGas = dynamicFee > envFloor ? dynamicFee : envFloor;

      return { maxFeePerGas, maxPriorityFeePerGas: priorityFee };
    },
  },
});
