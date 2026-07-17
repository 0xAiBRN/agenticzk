// deploy-arc.ts — viem ile agenticzk tam stack deploy.
//
// Sebep (Audit-2026-05-14 P0-1 v3, Sahip karar 2026-05-15):
//   Foundry `forge script` Arc testnet RPC'leri (dRPC + public) ile silent-
//   hang yapıyor — Foundry'nin kendi RPC retry mantığı yok, 429 alınca
//   sessizce bekliyor (GH issue #4719, #1826). Mevcut DeployMVT + DeployMS8
//   Solidity script'leri mantık olarak doğru ama runtime'da kullanılamıyor.
//
// Çözüm: viem ile TS deploy — dRPC tek transport + retry + açık log.
// (Sahip kuralı 2026-05-15: bu süreçte fallback yok, sadece dRPC premium.)
// Forge artifact'larından (out/) bytecode + abi okur, sırayla deploy eder.
//
// Kullanım:
//   cd packages/agent-runner
//   pnpm exec tsx scripts/deploy-arc.ts                # Arc testnet (.env'den)
//   pnpm exec tsx scripts/deploy-arc.ts --dry-run      # gas tahmin, broadcast yok
//   ARC_RPC_URL=https://rpc.testnet.arc.network pnpm exec tsx scripts/deploy-arc.ts
//
// Çıktı:
//   - stdout her kontrat için 1 satır: adres + gas
//   - JSON dosyası: packages/contracts/deployments/<chainId>/<timestamp>.json
//   - Adresler `out` objesinde, env update için kullanılır

import "../src/load-env.js";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import {
    createPublicClient,
    createWalletClient,
    http,
    formatUnits,
    parseUnits,
    encodeFunctionData,
    keccak256,
    type Address,
    type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { execSync } from "node:child_process";
// audit 2026-05-22 #15 — Arc chain tanımı tek kaynak: chain.ts `ARC_TESTNET`
// (canonical — F-07: multicall3 + fees dahil). Eski lokal `defineChain` kopyası
// kaldırıldı; deploy zaten explicit transport kullanır, rpcUrls.default önemsiz.
import { ARC_TESTNET } from "../src/chain.js";
// 2026-05-27 — üretim path arc-tx.ts'in sendUnsignedTx'ini import et. dRPC'nin
// viem writeContract/sendTransaction pipeline'ı eth_fillTransaction'a düşüyor,
// arc-tx.ts manuel signTransaction + eth_sendRawTransaction direct request ile
// bunu atlatır (Codex audit'lardan geçmiş canlı koşum kodu).
import { sendUnsignedTx } from "../src/arc-tx.js";
// HC#11 production-rail (audit 2026-05-30 HIGH-2) — pure, RPC-free resolution
// of the ProtocolRegistry binding so the silent-disable guard is unit-testable.
import { resolveRegistryBinding } from "../src/deploy-registry-binding.js";

// ───────────────────────────────────────────────────────────────────────────
// Sabit yapılandırma
// ───────────────────────────────────────────────────────────────────────────

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "../../..");
const CONTRACTS_DIR = path.resolve(REPO_ROOT, "packages/contracts");
const OUT_DIR = path.resolve(CONTRACTS_DIR, "out");
const DATA_DIR = path.resolve(CONTRACTS_DIR, "data");
const DEPLOYMENTS_DIR = path.resolve(CONTRACTS_DIR, "deployments");
const DEPLOY_PROGRESS_PATH = process.env.ARC_DEPLOY_PROGRESS_PATH
    ? path.resolve(process.env.ARC_DEPLOY_PROGRESS_PATH)
    : path.resolve(DEPLOYMENTS_DIR, "5042002", "progress-current.json");

// Arc resmi adresleri (testnet ve mainnet ortak)
const ARC_IDENTITY_REGISTRY: Address = "0x8004A818BFB912233c491871b3d84c89A494BD9e";
const ARC_REPUTATION_REGISTRY: Address = "0x8004B663056A597Dffe9eCcC1965A193B7388713";
const ARC_VALIDATION_REGISTRY: Address = "0x8004Cb1BF31DAf7788923b405b754f57acEB4272";
const ARC_USDC: Address = "0x3600000000000000000000000000000000000000";
const ZERO_ADDR: Address = "0x0000000000000000000000000000000000000000";

// Fun-mode (2026-07-16): the game is FREE — rake=0, entry=0, on-chain points only
// (no money at stake → not gambling). Default ON; set POKER_FREE_MODE=0 ONLY for a
// legacy paid-mode deploy (regression/rollback). Free-mode is INHERENTLY a
// registry-first/production deploy: the orchestrator ctor requires a non-zero
// PointsRegistry, and PointsRegistry itself requires a real (protocolRegistry,
// version) — so a gate-disabled local bootstrap CANNOT be free-mode (hard error below).
const FREE_MODE = process.env.POKER_FREE_MODE !== "0";

// Rake parametreleri — free-mode forces 0 (the orchestrator ctor reverts
// InvalidBpsConfig if freeMode && (houseRakeBps!=0 || organizerRakeBps!=0)).
// Legacy paid deploy (POKER_FREE_MODE=0) keeps the DeployMS8 %1+%1 production config.
const HOUSE_RAKE_BPS = FREE_MODE ? 0n : 100n;        // free: 0 · legacy: %1
const ORGANIZER_RAKE_BPS = FREE_MODE ? 0n : 100n;    // free: 0 · legacy: %1

// .env yükleme tek otorite: `import "../src/load-env.js"` (yukarıda) — canonical
// packages/agent-runner/.env'i CWD-bağımsız ÖNCE yükler, repo-root .env'i
// fallback yapar. Eski `dotenv.config({path: REPO_ROOT/.env})` reload'u (rank1,
// deploy-hygiene audit 2026-06-13) KALDIRILDI: load-env zaten repo-root'u
// override:false ile yükler, ama bu satır farklı CWD'den koşulduğunda stale
// repo-root symlink'i canonical'ın ÜZERİNE yazma riski taşıyordu (silent misbind).

// ───────────────────────────────────────────────────────────────────────────
// CLI args
// ───────────────────────────────────────────────────────────────────────────

const argv = process.argv.slice(2);
const DRY_RUN = argv.includes("--dry-run");
const TESTNET_PATH = !argv.includes("--mainnet");  // default testnet
const RPC_RETRY_ATTEMPTS = Number(process.env.ARC_DEPLOY_RPC_RETRY_ATTEMPTS ?? 8);
const RPC_RETRY_BASE_MS = Number(process.env.ARC_DEPLOY_RPC_RETRY_BASE_MS ?? 5_000);
const ALLOW_NON_DRPC = process.env.ARC_DEPLOY_ALLOW_NON_DRPC === "1";
// rank6+9 (deploy-hygiene 2026-06-13) — RESUME_* env vars are honored ONLY behind
// this explicit opt-in, so a leftover RESUME_* from a prior crashed deploy can no
// longer silently make a "fresh" deploy reuse stale addresses.
const ALLOW_RESUME = argv.includes("--resume") || process.env.ARC_DEPLOY_RESUME === "1";

// ───────────────────────────────────────────────────────────────────────────
// Env validation
// ───────────────────────────────────────────────────────────────────────────

const DEPLOYER_PK = process.env.DEPLOYER_PK as Hex | undefined;
const ARC_RPC_URL = process.env.ARC_RPC_URL ?? "";
const ADMIN_ADDRESS = (process.env.ADMIN_ADDRESS ?? "") as Address;

if (!DEPLOYER_PK) {
    console.error("[deploy] DEPLOYER_PK .env'de yok");
    process.exit(1);
}
if (TESTNET_PATH && !ADMIN_ADDRESS) {
    console.error("[deploy] ADMIN_ADDRESS .env'de yok (houseTreasury)");
    process.exit(1);
}
// Sahip kuralı (2026-05-15): bu süreçte sadece dRPC premium endpoint kullanılır.
// Public Arc RPC'ye fallback yok — 429'lar dRPC tarafında izole kalır ki teknik
// destekle delil toplayabilelim. dRPC URL pattern'i `lb.drpc.live/arc-testnet/<dkey>`.
if (!ARC_RPC_URL.includes("drpc.live") && !ALLOW_NON_DRPC) {
    console.error("[deploy] ARC_RPC_URL dRPC premium endpoint olmalı (lb.drpc.live/arc-testnet/...).");
    console.error("[deploy] Aldığım: " + (ARC_RPC_URL || "(boş)"));
    console.error("[deploy] Geçici public RPC denemesi için ARC_DEPLOY_ALLOW_NON_DRPC=1 set et.");
    process.exit(1);
}

// ───────────────────────────────────────────────────────────────────────────
// Chain + Client setup
// ───────────────────────────────────────────────────────────────────────────

// Sahip kuralı (2026-05-15): TEK transport = dRPC premium. Fallback yok.
// 429/code:15 patern'i bu süreçte dRPC tarafında izole kalır.
//
// onFetchResponse hook: dRPC 429/5xx döndüğünde response header'larından
// TraceID'yi çekip stderr'e bas. Eski denemelerde Foundry silent-hang
// yaptığı için response body'lere ulaşamamıştık → bu sefer dRPC teknik
// desteğe somut delil sunabileceğiz.
const transport = http(ARC_RPC_URL, {
    retryCount: 3,
    retryDelay: 300,
    timeout: 30_000,
    batch: false,
    onFetchResponse: async (response) => {
        if (response.status >= 400) {
            const traceId =
                response.headers.get("x-drpc-trace-id") ??
                response.headers.get("x-drpc-traceid") ??
                response.headers.get("x-request-id") ??
                response.headers.get("traceparent") ??
                "(none)";
            // Body'yi clone ile oku — orijinal stream'i tüketmeden.
            let bodyPreview = "(unread)";
            try {
                const clone = response.clone();
                const text = await clone.text();
                bodyPreview = text.length > 512 ? text.slice(0, 512) + "…" : text;
            } catch (_) {
                /* sessizce yut, ana akış zaten hata yönetiyor */
            }
            console.error(
                `[drpc-error] status=${response.status} trace=${traceId} ts=${new Date().toISOString()}`,
            );
            console.error(`[drpc-error] body=${bodyPreview}`);
        }
    },
});

const publicClient = createPublicClient({ chain: ARC_TESTNET, transport });
const account = privateKeyToAccount(DEPLOYER_PK);
const walletClient = createWalletClient({ account, chain: ARC_TESTNET, transport });

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

function isRateLimitError(e: unknown): boolean {
    const msg = e instanceof Error ? e.message : String(e);
    return /429|too many request|too many requests|rate.?limit|code.?15/i.test(msg);
}

// 2026-05-27 — terminal RPC errors that must NOT trigger retry (asla geçici
// değil, RPC altyapı incompatibility'si). isRateLimitError regex'i yanlış
// pozitif verince saatler boşa giden retry zincirini engeller.
function isTerminalRpcError(e: unknown): boolean {
    const msg = e instanceof Error ? e.message : String(e);
    // -32601 JSON-RPC standardında "method not found" — RPC provider o metodu
    // desteklemiyor, retry hiçbir şey çözmez. dRPC bazı viem internal
    // çağrılarda (eth_fillTransaction vb.) bu hatayı veriyor.
    return /-?32601|method.*not.*(exist|available|found)|does not exist\/is not available/i.test(msg);
}

function maskSecrets(s: unknown): string {
    return String(s)
        .replace(/(https:\/\/lb\.drpc\.live\/arc-testnet\/)[A-Za-z0-9_-]+/g, "$1***")
        .replace(/sk-or-v1-[A-Za-z0-9]+/g, "sk-or-v1-***");
}

async function withRpcBackoff<T>(label: string, op: () => Promise<T>): Promise<T> {
    let lastErr: unknown;
    for (let attempt = 1; attempt <= RPC_RETRY_ATTEMPTS; attempt++) {
        try {
            return await op();
        } catch (e) {
            lastErr = e;
            // Terminal RPC error (örn. -32601 method-not-found) — retry nafile,
            // hemen throw et ki kullanıcı doğru teşhisi görebilsin.
            if (isTerminalRpcError(e)) {
                console.error(
                    `[rpc-terminal] ${label}: terminal RPC error (no retry): ${
                        e instanceof Error ? e.message.slice(0, 200) : String(e).slice(0, 200)
                    }`,
                );
                throw e;
            }
            if (!isRateLimitError(e) || attempt === RPC_RETRY_ATTEMPTS) throw e;
            const wait = RPC_RETRY_BASE_MS * Math.pow(2, attempt - 1);
            console.warn(`[rpc-retry] ${label}: rate-limited, retry ${attempt}/${RPC_RETRY_ATTEMPTS} after ${wait}ms`);
            await sleep(wait);
        }
    }
    throw lastErr;
}

// ───────────────────────────────────────────────────────────────────────────
// Helpers
// ───────────────────────────────────────────────────────────────────────────

interface Artifact {
    abi: any[];
    bytecode: Hex;
    deployedBytecode?: Hex; // runtime bytecode (rec #3 RESUME length guard)
}

const deploymentProgress: {
    chainId: number;
    deployer: Address;
    admin: Address;
    startedAt: string;
    updatedAt: string;
    contracts: Record<string, Address>;
} = {
    chainId: 5042002,
    deployer: account.address,
    admin: ADMIN_ADDRESS,
    startedAt: new Date().toISOString(),
    updatedAt: new Date().toISOString(),
    contracts: {},
};

const DEPLOY_LABEL_TO_ENV: Record<string, string> = {
    TournamentOrchestrator: "POKER_ORCHESTRATOR",
    TableSystem: "POKER_TABLE_SYSTEM",
    BetSystem: "POKER_BET_SYSTEM",
    ShowdownSystem: "POKER_SHOWDOWN_SYSTEM",
    DealSystem: "POKER_DEAL_SYSTEM",
    DecryptSystem: "POKER_DECRYPT_SYSTEM",
    HandFlowRouter: "POKER_HAND_FLOW_ROUTER",
    CardPointLookup: "POKER_CARD_POINT_LOOKUP",
    ShowdownInvoker: "POKER_SHOWDOWN_INVOKER",
    // Fun-mode (2026-07-16) — the on-chain points ladder + voluntary x402 donation router.
    PointsRegistry: "POKER_POINTS_REGISTRY",
    DonationRouter: "POKER_DONATION_ROUTER",
    // ZK Shuffle Gas (2026-05-21) — the single 418-signal ShuffleEncrypt52Verifier
    // was split into 4 verifiers (round-specific first/mid/last + deck_commit).
    ShuffleFirst52Verifier: "SHUFFLE_FIRST_VERIFIER",
    ShuffleMid52Verifier: "SHUFFLE_MID_VERIFIER",
    ShuffleLast52Verifier: "SHUFFLE_LAST_VERIFIER",
    DeckCommitVerifier: "DECK_COMMIT_VERIFIER",
    DecryptVerifier: "DECRYPT_VERIFIER",
};

function saveDeployProgress(label: string, addr: Address): void {
    const key = DEPLOY_LABEL_TO_ENV[label] ?? label;
    deploymentProgress.contracts[key] = addr;
    deploymentProgress.updatedAt = new Date().toISOString();
    fs.mkdirSync(path.dirname(DEPLOY_PROGRESS_PATH), { recursive: true });
    fs.writeFileSync(DEPLOY_PROGRESS_PATH, JSON.stringify(deploymentProgress, null, 2));
}

// Versioning (2026-05-28 Codex versioning_futureproof raporu, non-invasive paket
// 1/3) — her loadArtifact çağrısında bytecode hash + deployedBytecode hash
// hesapla, manifest enrichment için sakla. Hash = keccak256(bytecode hex). Bu
// veri `latest.json` manifestine yazılır; agent boot'unda local artifact vs
// chain bytecode cross-check için kullanılır (Doctor komutu).
type ArtifactHashes = {
    creationBytecodeHash: Hex;
    deployedBytecodeHash: Hex | null; // null → forge artifact'ında deployedBytecode yok
};
const BYTECODE_HASHES: Record<string, ArtifactHashes> = {};

function loadArtifact(name: string, contractFile?: string): Artifact {
    const fileName = contractFile ?? `${name}.sol`;
    const filePath = path.resolve(OUT_DIR, fileName, `${name}.json`);
    if (!fs.existsSync(filePath)) {
        throw new Error(`Artifact bulunamadı: ${filePath} — önce 'forge build --via-ir' koştur`);
    }
    const raw = JSON.parse(fs.readFileSync(filePath, "utf8"));
    const bytecode = raw.bytecode?.object as Hex;
    if (!bytecode || !bytecode.startsWith("0x")) {
        throw new Error(`Geçersiz bytecode: ${name}`);
    }
    const deployedBytecode = raw.deployedBytecode?.object as Hex | undefined;
    BYTECODE_HASHES[name] = {
        creationBytecodeHash: keccak256(bytecode),
        deployedBytecodeHash:
            deployedBytecode && deployedBytecode.startsWith("0x") && deployedBytecode !== "0x"
                ? keccak256(deployedBytecode)
                : null,
    };
    return { abi: raw.abi, bytecode, deployedBytecode };
}

// Versioning (non-invasive paket 1/3) — git state + protocol version + circuit
// manifest pointer için yardımcılar. Hata olursa null/undefined döndür, deploy
// asla bozulmaz (manifest enrichment best-effort).
function safeGitInfo(): { commit: string | null; dirty: boolean | null; branch: string | null } {
    try {
        const commit = execSync("git rev-parse HEAD", { encoding: "utf8" }).trim();
        const status = execSync("git status --porcelain", { encoding: "utf8" });
        const branch = execSync("git rev-parse --abbrev-ref HEAD", { encoding: "utf8" }).trim();
        return { commit, dirty: status.trim().length > 0, branch };
    } catch {
        return { commit: null, dirty: null, branch: null };
    }
}

function safeCircuitManifest(): unknown {
    try {
        const manifestPath = path.resolve(
            path.dirname(fileURLToPath(import.meta.url)),
            "../../circuits/build/circuit-set-manifest.json",
        );
        if (!fs.existsSync(manifestPath)) return null;
        return JSON.parse(fs.readFileSync(manifestPath, "utf8"));
    } catch {
        return null;
    }
}

async function deploy(
    artifact: Artifact,
    args: readonly unknown[],
    label: string,
    opts: { gas?: bigint; resumeAddr?: string } = {},
): Promise<Address> {
    // Resume: env'de adres varsa re-deploy etme. rank6+9 (deploy-hygiene 2026-06-13)
    // — the resumed address MUST carry real on-chain bytecode; a typo / wrong-network
    // / never-actually-deployed address would otherwise wire a DEAD contract into the
    // bundle (the orchestrator/registry would bind a non-contract). Validate before reuse.
    if (opts.resumeAddr && /^0x[a-fA-F0-9]{40}$/.test(opts.resumeAddr)) {
        if (!DRY_RUN) {
            const code = await publicClient.getBytecode({ address: opts.resumeAddr as Address });
            if (!code || code === "0x") {
                throw new Error(
                    `[deploy/rank6] RESUME ${label}=${opts.resumeAddr} has NO on-chain bytecode ` +
                    `(typo / wrong network / not actually deployed). Refusing to reuse a dead address — ` +
                    `fix or unset RESUME_${label} and let it deploy fresh.`,
                );
            }
            // rec #3 (Codex round-3, 2026-06-13) — bytecode!=0x alone passes a
            // WRONG-but-real contract at the resumed address. The on-chain runtime
            // code LENGTH must equal this artifact's deployedBytecode length:
            // immutables are fixed-width placeholders so length is INVARIANT under
            // immutable substitution (a false-fail-free identity signal, unlike a
            // raw keccak compare). The doctor's masked byte-for-byte cross-check is
            // the authoritative post-deploy gate; this is the early resume guard.
            const expectedDeployed = artifact.deployedBytecode;
            if (expectedDeployed && expectedDeployed.length > 2 && code.length !== expectedDeployed.length) {
                throw new Error(
                    `[deploy/rank6+#3] RESUME ${label}=${opts.resumeAddr} on-chain code length ${code.length} ` +
                    `≠ artifact ${label} deployedBytecode length ${expectedDeployed.length} — WRONG contract at this ` +
                    `address. Unset RESUME_${label} and deploy fresh, or correct the address.`,
                );
            }
        }
        console.log(`[deploy] ${label}... resume (${opts.resumeAddr}) — on-chain bytecode verified`);
        if (!DRY_RUN) saveDeployProgress(label, opts.resumeAddr as Address);
        return opts.resumeAddr as Address;
    }
    process.stdout.write(`[deploy] ${label}... `);
    if (DRY_RUN) {
        console.log("(dry-run, skipping)");
        return "0x0000000000000000000000000000000000000000";
    }
    // Explicit gas: viem'in eth_estimateGas çağrısını atla. Arc public RPC
    // 30M gas cap'i eth_call simulation'da memory expansion fail yaratıyor
    // (CardPointLookup constructor 52 BabyJub on-curve check). Forge default
    // ~30M ama farklı RPC yolundan geliyor; viem deploy için manual değer.
    const hash = await withRpcBackoff(`${label}.deployContract`, () =>
        walletClient.deployContract({
            abi: artifact.abi,
            bytecode: artifact.bytecode,
            args: args as any,
            ...(opts.gas ? { gas: opts.gas } : {}),
        }),
    );
    const receipt = await withRpcBackoff(`${label}.receipt`, () =>
        publicClient.waitForTransactionReceipt({ hash, timeout: 120_000 }),
    );
    if (receipt.status !== "success" || !receipt.contractAddress) {
        throw new Error(`${label} deploy başarısız: tx=${hash}`);
    }
    console.log(`${receipt.contractAddress} (gas: ${receipt.gasUsed})`);
    saveDeployProgress(label, receipt.contractAddress);
    return receipt.contractAddress;
}

async function sendTx(
    to: Address,
    abi: any[],
    functionName: string,
    args: readonly unknown[],
    label: string,
    opts: { gas?: bigint } = {},
): Promise<void> {
    process.stdout.write(`[wire]   ${label}... `);
    if (DRY_RUN) {
        console.log("(dry-run, skipping)");
        return;
    }
    // 2026-05-27 — üretim path arc-tx.ts.sendUnsignedTx kullan. viem
    // writeContract + prepareTransactionRequest pipeline'ı dRPC ile uyumsuz
    // (internal eth_fillTransaction çağrısı -32601 method-not-found).
    // sendUnsignedTx tamamen manuel: getBlock baseFee → signTransaction →
    // doğrudan `client.request({method: "eth_sendRawTransaction", params})`.
    // fillTransaction'a hiç dokunmaz, Codex audit'lardan geçmiş.
    const data = encodeFunctionData({ abi, functionName, args: args as any });
    const result = await withRpcBackoff(`${label}.sendRawTransaction`, () =>
        sendUnsignedTx(
            walletClient,
            publicClient,
            { to, data, gas: opts.gas ?? undefined },
            { label },
        ),
    );
    const hash = result.hash;
    const receipt = await withRpcBackoff(`${label}.receipt`, () =>
        publicClient.waitForTransactionReceipt({ hash, timeout: 120_000 }),
    );
    if (receipt.status !== "success") {
        throw new Error(`${label} reverted: tx=${hash}`);
    }
    console.log(`OK (gas: ${receipt.gasUsed})`);
}

/// Batch-init CardPointLookup. MB-2 subgroup check ~3M gas/point; 52 points
/// in one tx ≈ 156M, way over Arc 30M tek-tx limit. Split into 8-point batches
/// (~20M each) + lock(). Resume-aware: reads on-chain nextSlot/locked and
/// continues from there, safe to re-run after partial failure.
async function batchInitCardLookup(
    addr: Address,
    abi: any[],
    xs: bigint[],
    ys: bigint[],
    isResume: boolean,
): Promise<void> {
    // DEFAULTS FIT ARC'S 16M PER-TX GAS CAP (hard audit 2026-06-30 + Codex).
    // Arc rejects any tx whose gas LIMIT exceeds 16,000,000 ("Transaction
    // creation failed" — confirmed: 16M accepted, 18M rejected). The old
    // defaults (BATCH=8 → ~24M used, SETCARDS_GAS=28M limit) were BOTH over the
    // cap: a fresh CardPointLookup deploy on Arc with the defaults would brick.
    // 4-point batches cost ~14M on Arc (the 2026-05-28 LB note already measured
    // this) → a 16M limit clears it with headroom AND stays at/under the cap.
    // Env override still available for other RPCs / future cap changes.
    const BATCH = Number(process.env.CARD_BATCH_SIZE ?? 4);
    const SETCARDS_GAS = BigInt(process.env.CARD_SETCARDS_GAS ?? "16000000");

    if (DRY_RUN) {
        const numBatches = Math.ceil(52 / BATCH);
        console.log(`[wire]   CardPointLookup batch init: ${numBatches} setCards + 1 lock (dry-run skip)`);
        return;
    }

    let nextSlot = 0;
    if (isResume) {
        const ns = await withRpcBackoff("CardPointLookup.nextSlot", () =>
            publicClient.readContract({
                address: addr,
                abi,
                functionName: "nextSlot",
            }),
        );
        nextSlot = Number(ns);
        const alreadyLocked = (await withRpcBackoff("CardPointLookup.locked", () =>
            publicClient.readContract({
                address: addr,
                abi,
                functionName: "locked",
            }),
        )) as boolean;
        if (alreadyLocked) {
            console.log(`[wire]   CardPointLookup already locked, skip init`);
            return;
        }
        console.log(`[wire]   CardPointLookup resume: nextSlot=${nextSlot}/52`);
    }

    while (nextSlot < 52) {
        const end = Math.min(nextSlot + BATCH, 52);
        const bx = xs.slice(nextSlot, end);
        const by = ys.slice(nextSlot, end);
        // Explicit gas: each BATCH point runs BabyJub isInPrimeOrderSubgroup
        // (252-bit subgroup-order scalarMul) ≈ ~3-3.5M Arc gas/point. With the
        // BATCH=4 default that is ~14M used; the 16M limit (= Arc's per-tx cap)
        // leaves headroom for storage + overhead. NEVER raise SETCARDS_GAS above
        // 16M — Arc rejects the tx outright; lower CARD_BATCH_SIZE instead.
        await sendTx(
            addr,
            abi,
            "setCards",
            [nextSlot, end, bx, by],
            `CardPointLookup.setCards(${nextSlot}, ${end})`,
            { gas: SETCARDS_GAS },
        );
        nextSlot = end;
        // 2026-05-27 — burst-throttle: 7 batch peş peşe yazma free-tier sponsor
        // RPC'lerin (dRPC public, QuickNode, Blockdaemon) 429 rate-limit'ini
        // tetikledi. 3 sn aralık koymak deploy süresini ~21 sn uzatır ama
        // tüm sponsored alias'larda temiz geçiş sağlar. CARD_BATCH_THROTTLE_MS
        // env override ile değiştirilebilir.
        if (nextSlot < 52) {
            const throttleMs = Number(process.env.CARD_BATCH_THROTTLE_MS ?? 3000);
            if (throttleMs > 0) await new Promise((r) => setTimeout(r, throttleMs));
        }
    }

    await sendTx(addr, abi, "lock", [], "CardPointLookup.lock");
}

// ───────────────────────────────────────────────────────────────────────────
// Main deploy flow
// ───────────────────────────────────────────────────────────────────────────

async function main() {
    console.log(`\n=== agenticzk Arc testnet deploy (viem TS) ===`);
    console.log(`Mode: ${DRY_RUN ? "DRY-RUN (no broadcast)" : "BROADCAST"}`);
    console.log(`Deployer: ${account.address}`);
    // dRPC URL'sinde API key path segment — son segment'i maskele (`/<dkey>`).
    const rpcDisplay = ARC_RPC_URL.replace(/\/[A-Za-z0-9_-]{20,}(?=\/?$)/, "/***");
    console.log(`RPC (tek transport, dRPC): ${rpcDisplay}`);
    console.log();

    // Pre-flight: chain id + balance
    const cid = await withRpcBackoff("eth_chainId", () => publicClient.getChainId());
    if (cid !== 5042002) throw new Error(`Beklenen chainId 5042002, alınan ${cid}`);
    const balance = await withRpcBackoff("eth_getBalance", () => publicClient.getBalance({ address: account.address }));
    console.log(`[pre] chainId=${cid} balance=${formatUnits(balance, 18)} USDC`);
    // ZK Shuffle Gas (2026-05-21) — the deploy grew from 1 to 4 shuffle
    // verifiers (3 carry ~13KB SSTORE2 blobs = big deploy tx each). Old
    // 10-contract set cost ~3.77 USDC; the floor is bumped to a 6 USDC
    // sanity estimate. Resume-aware re-run recovers if a mid-deploy runs dry.
    if (balance < parseUnits("6", 18)) {
        throw new Error(`Yetersiz bakiye: ${formatUnits(balance, 18)} USDC < 6 USDC tahmini`);
    }

    // Load card-points
    const cardPointsPath = path.resolve(DATA_DIR, "card-points.json");
    const cp = JSON.parse(fs.readFileSync(cardPointsPath, "utf8"));
    const cpXs = cp.points.map((p: { x: string }) => BigInt(p.x));
    const cpYs = cp.points.map((p: { y: string }) => BigInt(p.y));
    if (cpXs.length !== 52) throw new Error(`card-points len ${cpXs.length}, beklenen 52`);

    // Load SSTORE2 IC blobs — ZK Shuffle Gas (2026-05-21). One blob per
    // anchor-deck verifier; ShuffleMid52Verifier has no IC blob (4 public
    // signals, raw bytecode under EIP-170).
    const blobFirst = fs.readFileSync(path.resolve(DATA_DIR, "shuffle_first52_ic.bin"));
    const blobLast = fs.readFileSync(path.resolve(DATA_DIR, "shuffle_last52_ic.bin"));
    const blobDeckCommit = fs.readFileSync(path.resolve(DATA_DIR, "deck_commit_ic.bin"));

    // Load artifacts
    const tsArt = loadArtifact("TableSystem");
    const bsArt = loadArtifact("BetSystem");
    const sdArt = loadArtifact("ShowdownSystem");
    const svFirstArt = loadArtifact("ShuffleFirst52Verifier");
    const svMidArt = loadArtifact("ShuffleMid52Verifier");
    const svLastArt = loadArtifact("ShuffleLast52Verifier");
    const dcvArt = loadArtifact("DeckCommitVerifier");
    const dsArt = loadArtifact("DealSystem");
    const dvArt = loadArtifact("DecryptVerifier");
    const decArt = loadArtifact("DecryptSystem");
    const hfrArt = loadArtifact("HandFlowRouter");
    const cpArt = loadArtifact("CardPointLookup");
    const siArt = loadArtifact("ShowdownInvoker");
    const orchArt = loadArtifact("TournamentOrchestrator");
    // Fun-mode (2026-07-16) — PointsRegistry (on-chain ladder) is deployed on every
    // free-mode run; DonationRouter (voluntary x402 donation) only when a treasury is
    // available. Loading their artifacts also auto-populates BYTECODE_HASHES for HC#11.
    const prArt = FREE_MODE ? loadArtifact("PointsRegistry") : null;
    const drArt = FREE_MODE ? loadArtifact("DonationRouter") : null;

    console.log(`[pre] All artifacts loaded from ${OUT_DIR}\n`);
    console.log(`--- Deploy sequence ---`);

    // Resume env — daha önce başarıyla deploy edilen kontratları skip et
    // (deploy partial fail durumunda re-run için). Boş veya geçersizse normal deploy.
    // rank6+9 — only read RESUME_* when --resume is set; otherwise a leftover
    // RESUME_* from a prior crash would silently poison this deploy. Warn loudly if
    // any RESUME_* exists but the flag is absent.
    if (!ALLOW_RESUME) {
        const leftover = Object.keys(process.env).filter((k) => k.startsWith("RESUME_") && process.env[k]);
        if (leftover.length) {
            console.warn(
                `[deploy/rank6+9] IGNORING ${leftover.length} RESUME_* env var(s) on a fresh deploy — ` +
                `pass --resume (or ARC_DEPLOY_RESUME=1) to honor them: ${leftover.join(", ")}`,
            );
        }
    }
    const resumeEnv = (k: string): string | undefined => (ALLOW_RESUME ? process.env[k] : undefined);
    const RESUME = {
        tableSystem: resumeEnv("RESUME_POKER_TABLE_SYSTEM"),
        betSystem: resumeEnv("RESUME_POKER_BET_SYSTEM"),
        showdownSystem: resumeEnv("RESUME_POKER_SHOWDOWN_SYSTEM"),
        shuffleFirstVerifier: resumeEnv("RESUME_SHUFFLE_FIRST_VERIFIER"),
        shuffleMidVerifier: resumeEnv("RESUME_SHUFFLE_MID_VERIFIER"),
        shuffleLastVerifier: resumeEnv("RESUME_SHUFFLE_LAST_VERIFIER"),
        deckCommitVerifier: resumeEnv("RESUME_DECK_COMMIT_VERIFIER"),
        dealSystem: resumeEnv("RESUME_POKER_DEAL_SYSTEM"),
        decryptVerifier: resumeEnv("RESUME_DECRYPT_VERIFIER"),
        decryptSystem: resumeEnv("RESUME_POKER_DECRYPT_SYSTEM"),
        handFlowRouter: resumeEnv("RESUME_POKER_HAND_FLOW_ROUTER"),
        cardPointLookup: resumeEnv("RESUME_POKER_CARD_POINT_LOOKUP"),
        showdownInvoker: resumeEnv("RESUME_POKER_SHOWDOWN_INVOKER"),
        orchestrator: resumeEnv("RESUME_POKER_ORCHESTRATOR"),
        pointsRegistry: resumeEnv("RESUME_POKER_POINTS_REGISTRY"),
        donationRouter: resumeEnv("RESUME_POKER_DONATION_ROUTER"),
    };

    // C-2 (deep audit 2026-06-29, HIGH-1/2) — resolve the HC#11 registry binding
    // BEFORE the TableSystem deploy: TableSystem is now constructor-bound to the
    // SAME (protocolRegistry, protocolVersion) as the orchestrator so its
    // authorizeSystem is gated to the canonical mutator systems. Resolution is a
    // pure function of env + one registry read; nothing deployed below depends on
    // it until here, so this reorder is behaviour-preserving for the orchestrator.
    let bindingEnv: typeof process.env = process.env;
    {
        const reg = process.env.POKER_PROTOCOL_REGISTRY;
        const prod = process.env.REQUIRE_PROTOCOL_REGISTRY === "1" || process.env.DEPLOY_ENV === "production";
        // Exclude the zero address (it is 40 hex chars → passes the regex): let
        // resolveRegistryBinding raise its clear production+unset error instead of
        // an opaque RPC read against address(0) (verify NIT #7).
        if (prod && reg && /^0x[a-fA-F0-9]{40}$/.test(reg) && reg.toLowerCase() !== ZERO_ADDR.toLowerCase() && !process.env.POKER_PROTOCOL_VERSION_UINT) {
            const onchainLatest = (await publicClient.readContract({
                address: reg as Address,
                abi: [{ type: "function", name: "latestVersion", stateMutability: "view", inputs: [], outputs: [{ type: "uint64" }] }] as const,
                functionName: "latestVersion",
            })) as bigint;
            const autoVersion = (onchainLatest + 1n).toString();
            console.log(`[HC#11/rank4] POKER_PROTOCOL_VERSION_UINT unset → auto-derived ${autoVersion} from on-chain registry.latestVersion()+1`);
            bindingEnv = { ...process.env, POKER_PROTOCOL_VERSION_UINT: autoVersion };
        }
    }
    // C2-LOW-1 (hard audit 2026-06-30) — pass the live chain id so the binding
    // is STRUCTURALLY production on any non-local chain (Arc 5042002): a deploy
    // that forgets REQUIRE_PROTOCOL_REGISTRY/DEPLOY_ENV can no longer silently
    // ship a gate-OFF (protocolRegistry=address(0)) TableSystem to a real chain.
    const binding = resolveRegistryBinding({
        REQUIRE_PROTOCOL_REGISTRY: bindingEnv.REQUIRE_PROTOCOL_REGISTRY,
        DEPLOY_ENV: bindingEnv.DEPLOY_ENV,
        POKER_PROTOCOL_REGISTRY: bindingEnv.POKER_PROTOCOL_REGISTRY,
        POKER_PROTOCOL_VERSION_UINT: bindingEnv.POKER_PROTOCOL_VERSION_UINT,
        chainId: cid,
    });
    const IS_PRODUCTION = binding.isProduction;
    const protocolRegistryArg: Address = binding.protocolRegistryArg;
    const protocolVersionArg: bigint = binding.protocolVersionArg;

    // 1. TableSystem(identityRegistry, protocolRegistry, protocolVersion)
    const tableSystem = await deploy(tsArt, [ARC_IDENTITY_REGISTRY, protocolRegistryArg, protocolVersionArg], "TableSystem",
        { resumeAddr: RESUME.tableSystem });

    // 2. BetSystem(tableSystem, reputationRegistry=0)
    const betSystem = await deploy(bsArt, [tableSystem, ZERO_ADDR], "BetSystem",
        { resumeAddr: RESUME.betSystem });

    // 3. wire: tableSystem.setBetSystem(betSystem) — IDEMPOTENT + RESUME-SAFE (2026-06-04)
    //   Bricked-0.6.0 lesson: the old `if (!RESUME.tableSystem) skip` ASSUMED a
    //   resumed TableSystem was already wired. But a resume can happen BEFORE
    //   setBetSystem ever ran (first deploy died at the version gate, leaving
    //   TableSystem.betSystem()==address(0)). That shipped a deploy whose
    //   advancePhase reverts BetSystemNotConfigured() forever → every hand
    //   freezes at preflop. NEVER assume — READ on-chain and apply if unset.
    //   setBetSystem is one-shot (reverts BetSystemAlreadySet on a 2nd call),
    //   so the read guards against a redundant tx and an unrecoverable rebind.
    {
        const wiredBet = (await publicClient
            .readContract({
                address: tableSystem,
                abi: [
                    { type: "function", name: "betSystem", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
                ] as const,
                functionName: "betSystem",
            })
            .catch(() => ZERO_ADDR)) as Address;
        if (wiredBet.toLowerCase() === ZERO_ADDR.toLowerCase()) {
            await sendTx(tableSystem, tsArt.abi, "setBetSystem", [betSystem], "tableSystem.setBetSystem");
            console.log(`[wire]   tableSystem.setBetSystem(${betSystem}) ✓ (was unset)`);
        } else if (wiredBet.toLowerCase() === betSystem.toLowerCase()) {
            console.log(`[wire]   tableSystem.setBetSystem... already wired to ${betSystem} (verified on-chain) — skip`);
        } else {
            throw new Error(
                `tableSystem.betSystem()=${wiredBet} ≠ deployed BetSystem=${betSystem} — wrong wiring; ` +
                `one-shot setter cannot rebind. Refusing to ship a mis-wired deploy.`,
            );
        }
    }

    // 4. ShowdownSystem()
    const showdownSystem = await deploy(sdArt, [], "ShowdownSystem",
        { resumeAddr: RESUME.showdownSystem });

    // 5. Shuffle verifiers — ZK Shuffle Gas (2026-05-21). The single
    //    418-signal verifier became 4: round-specific first/mid/last + the
    //    deck_commit DA-fault verifier. first/last/deck_commit carry a ~13KB
    //    SSTORE2 IC blob (big deploy tx → explicit gas); mid takes no arg.
    const shuffleFirstVerifier = await deploy(
        svFirstArt,
        [`0x${blobFirst.toString("hex")}` as Hex],
        "ShuffleFirst52Verifier",
        { resumeAddr: RESUME.shuffleFirstVerifier, gas: 12_000_000n },
    );
    const shuffleMidVerifier = await deploy(
        svMidArt,
        [],
        "ShuffleMid52Verifier",
        { resumeAddr: RESUME.shuffleMidVerifier },
    );
    const shuffleLastVerifier = await deploy(
        svLastArt,
        [`0x${blobLast.toString("hex")}` as Hex],
        "ShuffleLast52Verifier",
        { resumeAddr: RESUME.shuffleLastVerifier, gas: 12_000_000n },
    );
    const deckCommitVerifier = await deploy(
        dcvArt,
        [`0x${blobDeckCommit.toString("hex")}` as Hex],
        "DeckCommitVerifier",
        { resumeAddr: RESUME.deckCommitVerifier, gas: 12_000_000n },
    );

    // 6. DealSystem(first, mid, last, deckCommit, tableSystem, reputationRegistry=0)
    const dealSystem = await deploy(
        dsArt,
        [
            shuffleFirstVerifier,
            shuffleMidVerifier,
            shuffleLastVerifier,
            deckCommitVerifier,
            tableSystem,
            ZERO_ADDR,
        ],
        "DealSystem",
        { resumeAddr: RESUME.dealSystem },
    );

    // 7. DecryptVerifier()
    const decryptVerifier = await deploy(dvArt, [], "DecryptVerifier",
        { resumeAddr: RESUME.decryptVerifier });

    // 8. DecryptSystem(dealSystem, decryptVerifier, tableSystem, reputationRegistry=0)
    const decryptSystem = await deploy(
        decArt,
        [dealSystem, decryptVerifier, tableSystem, ZERO_ADDR],
        "DecryptSystem",
        { resumeAddr: RESUME.decryptSystem },
    );

    // 9. HandFlowRouter(table, bet, deal, decrypt)
    //    Optional runtime accelerator. It preserves all system authorization
    //    checks and only bundles deterministic calls already sent in sequence.
    const handFlowRouter = await deploy(
        hfrArt,
        [tableSystem, betSystem, dealSystem, decryptSystem],
        "HandFlowRouter",
        { resumeAddr: RESUME.handFlowRouter },
    );

    // 10. CardPointLookup — batch-init pattern (yarın 2026-05-15 refactor).
    //    Constructor argsız → deployer-only setCards(start, end, xs, ys) × 7
    //    (8-point batches, last batch = 4) → lock(). Her batch ~24M gas (MB-2
    //    subgroup check 8 × ~3M), Arc tek-tx limit içinde kalır. 52 noktayı
    //    tek tx'e basmak ≈ 156M gas → block limit aşımı, eski tasarım Arc'a
    //    deploy edilemiyordu.
    const cardPointLookup = await deploy(cpArt, [], "CardPointLookup",
        { resumeAddr: RESUME.cardPointLookup });
    await batchInitCardLookup(cardPointLookup, cpArt.abi, cpXs, cpYs, !!RESUME.cardPointLookup);

    // 11. ShowdownInvoker(dealSystem, decryptSystem, tableSystem, showdownSystem, cardPointLookup)
    const showdownInvoker = await deploy(
        siArt,
        [dealSystem, decryptSystem, tableSystem, showdownSystem, cardPointLookup],
        "ShowdownInvoker",
        { resumeAddr: RESUME.showdownInvoker },
    );

    // 12. TournamentOrchestrator — fun-mode config (FREE_MODE default):
    //     rake=0, isPublicUsdcOnly=false, freeMode=true, pointsRegistry bound.
    //     Legacy paid config (POKER_FREE_MODE=0): finalize-rake %1+%1, isPublicUsdcOnly=true.
    //
    // HC#11 versioning gate (BLOCKER-1 fix, 2026-05-30). `protocolRegistry` +
    // `protocolVersion` are IMMUTABLE on the orchestrator (set once at
    // construction, NO setter). The old code hardcoded ZERO_ADDR/0n here and
    // claimed "wired to live registry in a later step" — IMPOSSIBLE for an
    // immutable field. Result: orchestrator.protocolRegistry()==address(0)
    // FOREVER, the createTournament gate at L597 short-circuits, and
    // disableNewGames becomes a write-only audit log (exactly the HC#11 /
    // audit-2026-05-30 D6 paper-versioning violation).
    //
    // FIX = registry-first ordering + env handoff:
    //   - A Production/PUBLIC deploy MUST deploy the ProtocolRegistry FIRST
    //     (scripts/deploy-protocol-registry.ts — it needs no orchestrator
    //     address at construction; the orchestrator address is registered into
    //     it AFTER) OR pass a known/already-deployed registry address, then set
    //       POKER_PROTOCOL_REGISTRY=<registry addr>
    //       POKER_PROTOCOL_VERSION_UINT=<the uint64 version this release binds>
    //     so the orchestrator binds the REAL registry at construction.
    //   - Local/testnet bootstrap may leave POKER_PROTOCOL_REGISTRY unset →
    //     ZERO_ADDR fallback → gate DISABLED (a LOUD warning is logged so this
    //     can never silently masquerade as a production deploy).
    //
    // NOTE (constructor invariant): the orchestrator reverts InvalidRegistryBinding
    // when registry!=0 && version==0, so a non-zero registry REQUIRES a non-zero
    // version — that is why both env vars must be set together for production.
    // D2 §1 — explicit PRODUCTION signal. Either flag arms the HARD requirement
    // that the orchestrator bind a real ProtocolRegistry (HIGH-2). Neither set =>
    // local/testnet bootstrap (warn-and-continue, gate disabled) is PRESERVED.
    // HC#11 production-rail — resolve + validate the registry binding (pure,
    // RPC-free; throws on production+unset and set+version0). See
    // src/deploy-registry-binding.ts for the invariants + unit tests.
    // rank4 (deploy-hygiene 2026-06-13, Sahip kararı) — AUTO-DERIVE the bound version
    // from on-chain registry.latestVersion()+1 when POKER_PROTOCOL_VERSION_UINT is
    // unset (production). Removes the error-prone manual bump; an EXPLICIT value still
    // wins and is re-asserted against latestVersion()+1 below, so the manual pin
    // remains available as an optional safety override. Semver stays operator-set
    // (a human-meaningful label, not derivable from the uint).
    // C-2 (deep audit 2026-06-29) — bindingEnv / binding / IS_PRODUCTION /
    // protocolRegistryArg / protocolVersionArg are now resolved earlier (before
    // the TableSystem deploy) so the C-2 gate is threaded into TableSystem too.
    // The ARMED/disabled validation + log below uses those already-declared consts.
    if (binding.gateDisabled) {
        console.warn(
            "\n========================================================================\n" +
            "[HC#11] versioning gate DISABLED — not a production deploy.\n" +
            "        POKER_PROTOCOL_REGISTRY is unset, so the orchestrator is bound\n" +
            "        to protocolRegistry=address(0). createTournament will NOT enforce\n" +
            "        a registered+Active release and disableNewGames has NO effect.\n" +
            "        For a Production/PUBLIC deploy: deploy ProtocolRegistry first\n" +
            "        (deploy-protocol-registry.ts --mode=registry-only) then set\n" +
            "        POKER_PROTOCOL_REGISTRY + POKER_PROTOCOL_VERSION_UINT +\n" +
            "        REQUIRE_PROTOCOL_REGISTRY=1 before running this script.\n" +
            "========================================================================\n",
        );
    } else {
        // D2 §1 (defence-in-depth) — when production, the bound version MUST equal
        // registry.latestVersion()+1 (registry-first ordering binds the orchestrator
        // to the version register-release will create). This cheap read catches a
        // stale POKER_PROTOCOL_VERSION_UINT BEFORE spending ~12M gas on an
        // orchestrator bound to a non-active version.
        if (IS_PRODUCTION) {
            const onchainLatest = (await publicClient.readContract({
                address: protocolRegistryArg,
                abi: [{
                    type: "function",
                    name: "latestVersion",
                    stateMutability: "view",
                    inputs: [],
                    outputs: [{ type: "uint64" }],
                }] as const,
                functionName: "latestVersion",
            })) as bigint;
            const expected = onchainLatest + 1n;
            if (protocolVersionArg !== expected) {
                throw new Error(
                    `[HC#11] POKER_PROTOCOL_VERSION_UINT=${protocolVersionArg} but registry ` +
                    `latestVersion()+1=${expected}. Set it to the version this release will register ` +
                    `(registry-first ordering binds the orchestrator to latestVersion+1).`,
                );
            }
        }
        console.log(
            `[HC#11] versioning gate ARMED — protocolRegistry=${protocolRegistryArg} ` +
            `protocolVersion=${protocolVersionArg}`,
        );
    }

    // ── Fun-mode (2026-07-16): PointsRegistry + DonationRouter, deployed BEFORE the
    //    orchestrator (which binds the PointsRegistry address as an immutable ctor arg).
    //
    // Free-mode is INHERENTLY a registry-first/production deploy: the PointsRegistry ctor
    // reverts RegistryRequired/InvalidRegistryBinding on a zero registry+version, and the
    // orchestrator ctor reverts InvalidBpsConfig when freeMode && pointsRegistry==0. A
    // gate-disabled local bootstrap (protocolRegistryArg==0) therefore CANNOT be free-mode
    // — fail LOUD here instead of letting the PointsRegistry deploy tx revert opaquely.
    let pointsRegistry: Address = ZERO_ADDR;
    let donationRouter: Address = ZERO_ADDR;
    let donationTreasury: Address = ZERO_ADDR; // published so the donate path can verify router.treasury() (adversarial-review #1)
    let donationRouterCodeHash = "";            // keccak of the router's ON-CHAIN runtime code — published so poker_donate authenticates the exact deployed bytecode (Codex-review 2026-07-16, BLOCKER-1)
    if (FREE_MODE) {
        if (binding.gateDisabled || protocolRegistryArg.toLowerCase() === ZERO_ADDR.toLowerCase()) {
            throw new Error(
                "[fun-mode] POKER_FREE_MODE requires a registry-first (production) deploy: the PointsRegistry " +
                "ctor needs a real (protocolRegistry, version) and the orchestrator ctor requires pointsRegistry!=0. " +
                "Deploy ProtocolRegistry first (deploy-protocol-registry.ts --mode=registry-only) then set " +
                "POKER_PROTOCOL_REGISTRY + REQUIRE_PROTOCOL_REGISTRY=1 — or pass POKER_FREE_MODE=0 for a legacy paid deploy.",
            );
        }
        // PointsRegistry(protocolRegistry, protocolVersion) — authoritative on-chain ladder.
        // Auth is resolved at award-time via isReadyForNewGamesFor(orchestrator), so it does
        // NOT need the orchestrator address at construction and can be deployed here.
        pointsRegistry = await deploy(
            prArt!,
            [protocolRegistryArg, protocolVersionArg],
            "PointsRegistry",
            { resumeAddr: RESUME.pointsRegistry },
        );

        // DonationRouter(usdc, treasury) — voluntary x402 donations to the fixed project
        // treasury (never a player/winner). Treasury defaults to ADMIN_ADDRESS (project
        // wallet); override with POKER_DONATION_TREASURY. Skipped only if no treasury.
        const DONATION_TREASURY = ((process.env.POKER_DONATION_TREASURY as Address) || ADMIN_ADDRESS) as Address;
        if (DONATION_TREASURY && DONATION_TREASURY.toLowerCase() !== ZERO_ADDR.toLowerCase()) {
            // B2 (Codex gpt-5.6-sol 2026-07-16) — the DonationRouter is ALWAYS deployed
            // FRESH from the audited `drArt` artifact (NO resume). Resuming an arbitrary
            // address was the rogue-router vector: a resumed address could be an ABI-
            // compatible impostor with honest getters but a malicious donate(). Deploying
            // it ourselves from the compiled artifact guarantees the on-chain code IS the
            // audited router (only its immutables — token/treasury — are set by our ctor
            // args, which is why its code-hash can't be matched to the placeholder-
            // immutable artifact hash and must be published from the live deploy). The
            // published codehash below is therefore the audited code, so MCP's
            // getBytecode==codehash check anchors donations to known-good bytecode.
            donationRouter = await deploy(
                drArt!,
                [ARC_USDC, DONATION_TREASURY],
                "DonationRouter",
                // intentionally NO resumeAddr — always fresh (B2 rogue-router closure)
            );
            donationTreasury = DONATION_TREASURY;
            // Belt-and-suspenders: verify the freshly-deployed router's immutables read
            // back exactly as constructed (rejects any RPC/deploy anomaly before publish).
            const DR_VIEW = [
                { type: "function", name: "token", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
                { type: "function", name: "treasury", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
            ] as const;
            const drToken = (await publicClient.readContract({ address: donationRouter, abi: DR_VIEW, functionName: "token" })) as Address;
            const drTreasury = (await publicClient.readContract({ address: donationRouter, abi: DR_VIEW, functionName: "treasury" })) as Address;
            if (drToken.toLowerCase() !== ARC_USDC.toLowerCase() || drTreasury.toLowerCase() !== DONATION_TREASURY.toLowerCase()) {
                throw new Error(`[fun-mode] DonationRouter immutable mismatch after deploy — token=${drToken} (want ${ARC_USDC}) treasury=${drTreasury} (want ${DONATION_TREASURY}); refusing to publish.`);
            }
            // Publish the router's ON-CHAIN runtime code-hash so poker_donate can
            // authenticate the EXACT deployed bytecode (a rogue router with a different
            // donate() has different code → different code-hash → rejected before signing).
            const drCode = await publicClient.getBytecode({ address: donationRouter });
            donationRouterCodeHash = drCode ? keccak256(drCode) : "";
            if (!donationRouterCodeHash) {
                throw new Error("[fun-mode] could not read DonationRouter on-chain code to publish its code-hash; refusing (poker_donate authentication would be unenforceable).");
            }
            console.log(`[fun-mode] DonationRouter deployed fresh @ ${donationRouter} (treasury=${DONATION_TREASURY}, codehash=${donationRouterCodeHash.slice(0, 10)}…).`);
        } else {
            // M3 (Codex gpt-5.6-sol 2026-07-16) — the "skipping" warning belongs HERE (no
            // treasury → the router is genuinely NOT deployed), not inside the success
            // branch above where it printed a false "skipping" after a successful deploy.
            console.warn("[fun-mode] no POKER_DONATION_TREASURY / ADMIN_ADDRESS — skipping DonationRouter (x402 donation disabled).");
        }
    }

    const orchestrator = await deploy(
        orchArt,
        [
            ARC_IDENTITY_REGISTRY,
            ARC_VALIDATION_REGISTRY,
            ADMIN_ADDRESS,                    // houseTreasury (unused when rake=0)
            HOUSE_RAKE_BPS,                   // free: 0
            ORGANIZER_RAKE_BPS,               // free: 0
            !FREE_MODE,                       // isPublicUsdcOnly — false in free mode (no USDC entry)
            ARC_USDC,                         // publicUsdcAddress
            protocolRegistryArg,              // protocolRegistry — HC#11 gate (env POKER_PROTOCOL_REGISTRY; ZERO_ADDR = gate disabled for local/testnet)
            protocolVersionArg,               // protocolVersion — uint64 (env POKER_PROTOCOL_VERSION_UINT; must be >0 when registry set)
            FREE_MODE,                        // freeMode — the game is free, points only
            pointsRegistry,                   // pointsRegistry — on-chain ladder (required non-zero when freeMode)
        ],
        "TournamentOrchestrator",
        { resumeAddr: RESUME.orchestrator, gas: 12_000_000n },
    );

    // C-2 (deep audit 2026-06-29, MED-2) — post-deploy ARMED assert. TableSystem's
    // own immutables carry the C-2 gate, so verify they match the orchestrator's
    // binding (and are non-zero on an armed deploy). Closes the false-green /
    // resumed-pre-fix-TableSystem class (the same family as the bricked-0.6.0
    // betSystem==address(0) ship) before any tournament can register escrow.
    {
        const tsBindAbi = [
            { type: "function", name: "protocolRegistry", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
            { type: "function", name: "protocolVersion", stateMutability: "view", inputs: [], outputs: [{ type: "uint64" }] },
        ] as const;
        const tsReg = (await publicClient.readContract({ address: tableSystem, abi: tsBindAbi, functionName: "protocolRegistry" })) as Address;
        const tsVer = (await publicClient.readContract({ address: tableSystem, abi: tsBindAbi, functionName: "protocolVersion" })) as bigint;
        if (tsReg.toLowerCase() !== protocolRegistryArg.toLowerCase() || tsVer !== protocolVersionArg) {
            throw new Error(
                `[C-2] TableSystem registry binding mismatch — TableSystem.protocolRegistry()=${tsReg}/v${tsVer} ` +
                `but the bound (orchestrator) registry=${protocolRegistryArg}/v${protocolVersionArg}. The C-2 gate would be mis-armed; refusing.`,
            );
        }
        if (!binding.gateDisabled && tsReg.toLowerCase() === ZERO_ADDR.toLowerCase()) {
            throw new Error(
                `[C-2] TableSystem shipped with protocolRegistry=address(0) (gate OFF) on an ARMED deploy — ` +
                `a resumed pre-C-2 TableSystem? authorizeSystem would accept an arbitrary EOA → pool drain. Refusing.`,
            );
        }
        console.log(`[C-2] TableSystem gate ${binding.gateDisabled ? "DISABLED (local/testnet)" : "ARMED"} — protocolRegistry=${tsReg} protocolVersion=${tsVer} (matches orchestrator).`);
    }

    // Fun-mode post-deploy assert (2026-07-16, mirrors the C-2 pattern) — verify the
    // orchestrator shipped with freeMode + the deployed PointsRegistry actually bound as
    // immutables, catching a mis-wired free-mode deploy BEFORE any tournament is created.
    if (FREE_MODE) {
        const funAbi = [
            { type: "function", name: "freeMode", stateMutability: "view", inputs: [], outputs: [{ type: "bool" }] },
            { type: "function", name: "pointsRegistry", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
        ] as const;
        const onFree = (await publicClient.readContract({ address: orchestrator, abi: funAbi, functionName: "freeMode" })) as boolean;
        const onPts = (await publicClient.readContract({ address: orchestrator, abi: funAbi, functionName: "pointsRegistry" })) as Address;
        if (!onFree) {
            throw new Error(`[fun-mode] orchestrator.freeMode()==false on a free-mode deploy — mis-wired ctor; refusing.`);
        }
        if (onPts.toLowerCase() !== pointsRegistry.toLowerCase()) {
            throw new Error(`[fun-mode] orchestrator.pointsRegistry()=${onPts} != deployed PointsRegistry=${pointsRegistry}; refusing.`);
        }
        // adversarial-review #5 — the ADDRESS matching is not enough: verify the ladder
        // is bound to the SAME (protocolRegistry, protocolVersion) as the orchestrator.
        // A PointsRegistry bound to a different registry/version would make its
        // isReadyForNewGamesFor(orchestrator) gate return false → EVERY award silently
        // no-ops (try/catch swallows it) and the ladder never records a point.
        const prBindAbi = [
            { type: "function", name: "protocolRegistry", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
            { type: "function", name: "protocolVersion", stateMutability: "view", inputs: [], outputs: [{ type: "uint64" }] },
        ] as const;
        const prReg = (await publicClient.readContract({ address: pointsRegistry, abi: prBindAbi, functionName: "protocolRegistry" })) as Address;
        const prVer = (await publicClient.readContract({ address: pointsRegistry, abi: prBindAbi, functionName: "protocolVersion" })) as bigint;
        if (prReg.toLowerCase() !== protocolRegistryArg.toLowerCase() || prVer !== protocolVersionArg) {
            throw new Error(
                `[fun-mode] PointsRegistry binding mismatch — PointsRegistry.protocolRegistry()=${prReg}/v${prVer} ` +
                `but orchestrator binds registry=${protocolRegistryArg}/v${protocolVersionArg}. Every award would silently no-op; refusing.`,
            );
        }
        console.log(`[fun-mode] orchestrator ARMED — freeMode=true pointsRegistry=${onPts} (registry ${prReg}/v${prVer}) donationRouter=${donationRouter}`);
    }

    // ─── Çıktı ────────────────────────────────────────────────────────────
    // Versioning enrichment (Codex 2026-05-28 versioning_futureproof raporu,
    // non-invasive paket 1/3): manifest'e gitCommit + dirty + branch +
    // protocolVersion + bytecodeHashes + circuitSetManifest pointer + status
    // alanları ekle. Bu veriler agent boot'unda Doctor cross-check için
    // kullanılır. Hiçbir on-chain davranışı değiştirmez.
    const gitInfo = safeGitInfo();
    // HC#11 anti-drift — derive the manifest semver from the SAME canonical
    // env the register-release script reads (PROTOCOL_VERSION_SEMVER), so the
    // manifest can never lag the registered release (2026-06-03: the old
    // POKER_PROTOCOL_VERSION-only read left latest.json at a stale "0.4.0-testnet"
    // while the registry registered 0.5.1).
    const protocolVersion =
        process.env.PROTOCOL_VERSION_SEMVER || process.env.POKER_PROTOCOL_VERSION || "0.4.0-testnet";
    const status = process.env.POKER_PROTOCOL_STATUS || "Active";
    const circuitSetManifest = safeCircuitManifest();
    const addresses = {
        chainId: cid,
        deployer: account.address,
        admin: ADMIN_ADDRESS,
        deployedAt: new Date().toISOString(),
        protocolVersion,
        status,
        gitCommit: gitInfo.commit,
        gitBranch: gitInfo.branch,
        gitDirty: gitInfo.dirty,
        contracts: {
            POKER_ORCHESTRATOR: orchestrator,
            POKER_TABLE_SYSTEM: tableSystem,
            POKER_BET_SYSTEM: betSystem,
            POKER_SHOWDOWN_SYSTEM: showdownSystem,
            POKER_DEAL_SYSTEM: dealSystem,
            POKER_DECRYPT_SYSTEM: decryptSystem,
            POKER_HAND_FLOW_ROUTER: handFlowRouter,
            POKER_CARD_POINT_LOOKUP: cardPointLookup,
            POKER_SHOWDOWN_INVOKER: showdownInvoker,
            // Fun-mode (2026-07-16) — auto-synced into the runtime env by buildKeyValues.
            ...(FREE_MODE ? { POKER_POINTS_REGISTRY: pointsRegistry } : {}),
            ...(donationRouter.toLowerCase() !== ZERO_ADDR.toLowerCase() ? { POKER_DONATION_ROUTER: donationRouter, POKER_DONATION_TREASURY: donationTreasury } : {}),
            SHUFFLE_FIRST_VERIFIER: shuffleFirstVerifier,
            SHUFFLE_MID_VERIFIER: shuffleMidVerifier,
            SHUFFLE_LAST_VERIFIER: shuffleLastVerifier,
            DECK_COMMIT_VERIFIER: deckCommitVerifier,
            DECRYPT_VERIFIER: decryptVerifier,
            IDENTITY_REGISTRY: ARC_IDENTITY_REGISTRY,
            REPUTATION_REGISTRY: ARC_REPUTATION_REGISTRY,
            VALIDATION_REGISTRY: ARC_VALIDATION_REGISTRY,
            USDC_ADDRESS: ARC_USDC,
        },
        bytecodeHashes: BYTECODE_HASHES,
        circuitSetManifest, // null if packages/circuits/build/circuit-set-manifest.json yoksa
        config: {
            freeMode: FREE_MODE,
            isPublicUsdcOnly: !FREE_MODE,
            HOUSE_RAKE_BPS: Number(HOUSE_RAKE_BPS),
            ORGANIZER_RAKE_BPS: Number(ORGANIZER_RAKE_BPS),
            // Codex-review BLOCKER-1 — the donate path authenticates the router against this.
            ...(donationRouterCodeHash ? { donationRouterCodeHash } : {}),
        },
    };

    console.log(`\n=== Deployment complete ===`);
    console.log(JSON.stringify(addresses, null, 2));

    if (!DRY_RUN) {
        const outDir = path.resolve(DEPLOYMENTS_DIR, String(cid));
        fs.mkdirSync(outDir, { recursive: true });
        const ts = new Date().toISOString().replace(/[:.]/g, "-");
        const outPath = path.resolve(outDir, `${ts}.json`);
        const latestPath = path.resolve(outDir, "latest.json");
        fs.writeFileSync(outPath, JSON.stringify(addresses, null, 2));
        fs.writeFileSync(latestPath, JSON.stringify(addresses, null, 2));
        console.log(`\n[output] ${outPath}`);
        console.log(`[output] ${latestPath}`);

        // Mandatory post-deploy hook (hard-audit 2026-06-12 cross-cutting #1).
        // The "runbook's last step gets skipped" pattern bit us repeatedly: after a
        // redeploy, .env.example/.mcp.json.example/DEPLOYMENT.md silently drifted to
        // the dead prior orchestrator (a fresh clone then copies a dead address —
        // HC#10 day-one breakage + HC#9 "elle drift imkansiz" claim turned false).
        // Run sync-examples automatically so the addresses can NEVER be stale by the
        // time anyone commits, instead of relying on the operator to remember.
        // rank8 (deploy-hygiene audit 2026-06-13) — FAIL-LOUD. A silent WARN here
        // is exactly how stale examples slipped through; if the sync (or its
        // --check re-verification) fails, abort non-zero so the operator CANNOT
        // proceed to register-release / commit on top of drifted artifacts. The
        // on-chain deploy already succeeded + latest.json is written, so this only
        // gates the local artifact sync (re-run sync-examples standalone to fix).
        //
        // NOTE: register-release re-runs sync-examples (with the now-present
        // protocolRegistry) as its FINAL step — this deploy-arc run is the early
        // address-only pass; the DEPLOYMENT.md registry row is filled there (rank5).
        try {
            const syncScript = path.resolve(__dirname, "sync-examples.ts");
            const runnerDir = path.resolve(__dirname, "..");
            execSync(`npx tsx ${JSON.stringify(syncScript)}`, { cwd: runnerDir, stdio: "inherit" });
            execSync(`npx tsx ${JSON.stringify(syncScript)} --check`, { cwd: runnerDir, stdio: "inherit" });
            console.log(`[post-deploy] sync-examples + --check OK — examples/DEPLOYMENT.md match the new latest.json.`);
        } catch (e: any) {
            throw new Error(
                `[post-deploy] sync-examples FAILED — examples/DEPLOYMENT.md NOT in sync with the new ` +
                `latest.json. The on-chain deploy SUCCEEDED + latest.json is written; only the example ` +
                `sync failed. Fix + re-run: pnpm --filter @agenticzk/agent-runner sync-examples. ` +
                `Error: ${e.message}`,
            );
        }

        // Provenance honesty (hard-audit H3): a dirty-tree / feature-branch deploy is
        // fine for INTERIM testnet work, but the on-chain circuitSetHash then encodes
        // that provenance — the OFFICIAL/public/mainnet bundle must be a clean
        // main-branch redeploy (post-ceremony). Surface this loudly, never silently.
        if (gitInfo.dirty || gitInfo.branch !== "main") {
            console.warn(
                `\n[post-deploy] ⚠️  INTERIM deploy (gitDirty=${gitInfo.dirty}, branch=${gitInfo.branch}).\n` +
                `  The official/public/mainnet release MUST be redeployed from a CLEAN main-branch\n` +
                `  tree after the multi-party ceremony — this build is NOT canonical.`,
            );
        }
    }
}

main().catch((err) => {
    console.error(`\n[deploy] FAIL:`, maskSecrets(err.message ?? err));
    if (err.cause) console.error(`  caused by:`, maskSecrets(err.cause.message ?? err.cause));
    process.exit(1);
});
