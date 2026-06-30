// deploy-protocol-registry.ts — Codex versioning rapor (2026-05-28) P0
// implementation. Standalone deploy: ProtocolRegistry kontratını Arc'a yayar
// + en son `latest.json` deployment'ını ilk release entry olarak register
// eder.
//
// Akış:
//   1. `packages/contracts/deployments/<chainId>/latest.json` oku
//   2. ProtocolRegistry deploy (admin = DEPLOYER_ADDRESS env)
//   3. bytecodeManifestHash hesapla = keccak256(concat(bytecodeHashes))
//      (manifest enrichment 2026-05-28 commit `e67653d` zaten yazıyor)
//   4. circuitSetHash = keccak256(concat(sha256 sıralı hash bundle))
//      (`packages/circuits/build/manifest.json` `generate-manifest.mjs`'ten)
//   5. registerRelease({version: latestVersion+1, semver, hashes, addresses})
//   6. `latest.json`'a `protocolRegistry` field ekle
//   7. `.env`'e POKER_PROTOCOL_REGISTRY satırı ekle (idempotent)
//
// Idempotent: aynı registry adresine ikinci kez deploy edilmez; latest.json'da
// `protocolRegistry` varsa registerRelease tekrar denenir (latestVersion+1).
//
// Sahip kuralı [[reference_arc_drpc_premium_endpoint]] — yalnız dRPC premium.

import "../src/load-env.js";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { execSync } from "node:child_process";
import {
    createPublicClient,
    createWalletClient,
    encodeFunctionData,
    http,
    type Address,
    type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { ARC_TESTNET } from "../src/chain.js";
import {
    computeCircuitSetHash,
    loadCircuitManifest,
    readCeremonyMarker,
    resolveCircuitManifestPath,
    type CircuitManifest,
} from "../src/circuit-set-hash.js";
// D2 §3/§8 — the three release integrity hashes live in ONE shared module so
// deploy ⇄ boot-verify ⇄ doctor compute the SAME bytes (anti-drift). These were
// previously inline here; relocated VERBATIM to src/release-hashes.ts.
import {
    computeBytecodeManifestHash,
    computeVerifierSetHash,
    readContractConstants,
    computeRulesetHash,
} from "../src/release-hashes.js";
// rank11 — pure, unit-tested interim-release gate decision.
import { isInterimReleaseBlocked } from "../src/deploy-registry-binding.js";
import { upsertEnvContent } from "../src/release-keyvalues.js";

// -----------------------------------------------------------------------------
// Config
// -----------------------------------------------------------------------------

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "../../..");
const CONTRACTS_DIR = path.resolve(REPO_ROOT, "packages/contracts");
const CIRCUITS_BUILD_DIR = path.resolve(REPO_ROOT, "packages/circuits/build");
// D6-01/HIGH-4 — the REAL manifest is circuit-set-manifest.json (NOT
// manifest.json, which does not exist). Resolved via the SHARED util so the
// deploy script and the agent boot-verify read the SAME bytes
// (CIRCUIT_MANIFEST_PATH env override, build-dir default).
const CIRCUIT_MANIFEST_PATH = resolveCircuitManifestPath();

const ARC_CHAIN_ID = Number(process.env.ARC_CHAIN_ID ?? 5042002);
const ARC_RPC_URL = process.env.ARC_RPC_URL;
const DEPLOYER_PK = process.env.DEPLOYER_PK as Hex | undefined;
const PROTOCOL_VERSION_SEMVER = process.env.PROTOCOL_VERSION_SEMVER ?? "0.4.3-testnet-bug-c-fix";

if (!ARC_RPC_URL) throw new Error("ARC_RPC_URL eksik");
if (!DEPLOYER_PK) throw new Error("DEPLOYER_PK eksik");

const DRY_RUN = process.argv.includes("--dry-run");

// -----------------------------------------------------------------------------
// D2 §2 — registry-first / register-release MODE split (HIGH-3 + P1 + P2).
//   --mode=registry-only    : deploy ProtocolRegistry ONLY (no release register,
//                             no contracts{} read, no hash compute). Runs BEFORE
//                             deploy-arc.ts (the true "registry-first" bootstrap).
//   --mode=register-release : assumes a registry exists; reads a fresh latest.json
//                             from deploy-arc.ts, computes all four hashes, asserts
//                             EXPECTED_PROTOCOL_VERSION_UINT == latestVersion()+1,
//                             then registerRelease.
// No --mode => HARD-FAIL (no silent "do everything" default — that was HIGH-3's
// root cause).
// -----------------------------------------------------------------------------
type DeployMode = "registry-only" | "register-release";

function parseMode(): DeployMode {
    const arg = process.argv.find((a) => a.startsWith("--mode="));
    const mode = arg?.split("=")[1];
    if (mode === "registry-only" || mode === "register-release") return mode;
    throw new Error(
        "[deploy-protocol-registry] --mode is REQUIRED. Usage:\n" +
        "  tsx scripts/deploy-protocol-registry.ts --mode=registry-only    [--dry-run]\n" +
        "  tsx scripts/deploy-protocol-registry.ts --mode=register-release [--dry-run]\n" +
        "No silent default — registry-first ordering must be explicit (HIGH-3).",
    );
}

const MODE: DeployMode = parseMode();

// -----------------------------------------------------------------------------
// Artifact loader
// -----------------------------------------------------------------------------

function loadArtifact(contractName: string): { abi: any[]; bytecode: Hex } {
    const artifactPath = path.resolve(
        CONTRACTS_DIR,
        "out",
        `${contractName}.sol`,
        `${contractName}.json`,
    );
    const raw = JSON.parse(fs.readFileSync(artifactPath, "utf8"));
    const bytecode = raw.bytecode?.object as Hex;
    if (!bytecode || !bytecode.startsWith("0x")) {
        throw new Error(`Invalid bytecode for ${contractName}`);
    }
    return { abi: raw.abi, bytecode };
}

// -----------------------------------------------------------------------------
// Hash helpers — RELOCATED to src/release-hashes.ts (D2 §3/§8, anti-drift). The
// four compute functions (bytecode / verifier / rulesetConstants / ruleset) are
// imported above so deploy + boot-verify + doctor share ONE implementation.
// -----------------------------------------------------------------------------
// D6-04 — monotonic version + idempotent registration ABI (latestVersion +
// getRelease for the dup-check; minimal fragments).
// -----------------------------------------------------------------------------

const REGISTRY_VERSION_ABI = [
    {
        type: "function",
        name: "latestVersion",
        stateMutability: "view",
        inputs: [],
        outputs: [{ type: "uint64" }],
    },
    {
        type: "function",
        name: "getRelease",
        stateMutability: "view",
        inputs: [{ name: "version", type: "uint64" }],
        outputs: [
            {
                type: "tuple",
                components: [
                    { name: "version", type: "uint64" },
                    { name: "semver", type: "string" },
                    { name: "registeredAt", type: "uint64" },
                    { name: "rulesetHash", type: "bytes32" },
                    { name: "circuitSetHash", type: "bytes32" },
                    { name: "verifierSetHash", type: "bytes32" },
                    { name: "bytecodeManifestHash", type: "bytes32" },
                    { name: "ceremonyTranscriptHash", type: "bytes32" },
                    { name: "tournamentOrchestrator", type: "address" },
                    { name: "tableSystem", type: "address" },
                    { name: "betSystem", type: "address" },
                    { name: "dealSystem", type: "address" },
                    { name: "decryptSystem", type: "address" },
                    { name: "showdownSystem", type: "address" },
                    { name: "showdownInvoker", type: "address" },
                    { name: "handFlowRouter", type: "address" },
                    { name: "cardPointLookup", type: "address" },
                    { name: "shuffleFirstVerifier", type: "address" },
                    { name: "shuffleMidVerifier", type: "address" },
                    { name: "shuffleLastVerifier", type: "address" },
                    { name: "deckCommitVerifier", type: "address" },
                    { name: "decryptVerifier", type: "address" },
                    { name: "feePolicy", type: "address" },
                    { name: "rulesetRegistry", type: "address" },
                    { name: "status", type: "uint8" },
                ],
            },
        ],
    },
] as const;

// -----------------------------------------------------------------------------
// Main
// -----------------------------------------------------------------------------

/// D2 §2c — clone-portable env-write targets. The repo-local .env is always a
/// target (a clone with no operator env still gets its .env updated). The two
/// operator secret mirrors (formerly hardcoded ~/... paths, P2) are
/// now opt-in via SECRETS_ENV_PATH / ARCHIVE_ENV_PATH so the script is portable.
/// B1 (Codex round-3, 2026-06-13) — NEVER write deployment identity THROUGH the
/// repo-root .env when it is a symlink that escapes the repo (e.g. the owner's
/// secrets-only store). Following that symlink re-creates the split-brain rank7
/// removed (deployment identity back inside the secrets file). The canonical
/// runtime .env already gets POKER_PROTOCOL_REGISTRY via runFinalSync→
/// sync-runtime-env, so skipping the out-of-repo symlink loses nothing. Mirrors
/// the F3 guard in sync-runtime-env.ts.
function isOutOfRepoSymlink(p: string): boolean {
    try {
        if (!fs.lstatSync(p).isSymbolicLink()) return false;
    } catch {
        return false; // not a stat-able path
    }
    // Resolve the link target. realpathSync needs the target to EXIST; for a
    // DANGLING symlink (target missing) fall back to readlinkSync + manual resolve
    // so we still refuse to write deployment identity THROUGH an out-of-repo link
    // that merely points at a not-yet-created file (Codex round-4 follow-up).
    let target: string;
    try {
        target = fs.realpathSync(p);
    } catch {
        try {
            target = path.resolve(path.dirname(p), fs.readlinkSync(p));
        } catch {
            return false;
        }
    }
    return !target.startsWith(REPO_ROOT + path.sep);
}

function envWriteTargets(): string[] {
    const repoEnv = path.resolve(REPO_ROOT, ".env");
    const targets: string[] = [];
    if (isOutOfRepoSymlink(repoEnv)) {
        console.warn(
            `[output] SKIP ${repoEnv} → ${fs.realpathSync(repoEnv)} ` +
            `(out-of-repo symlink; deployment identity stays OUT of the secrets file — ` +
            `the canonical runtime .env is synced separately via sync-runtime-env).`,
        );
    } else {
        targets.push(repoEnv); // clone-portable default (real in-repo file)
    }
    // Explicit operator mirrors (opt-in via env) — the operator chose these paths
    // deliberately, so honor them even if they live outside the repo.
    if (process.env.SECRETS_ENV_PATH) targets.push(process.env.SECRETS_ENV_PATH);
    if (process.env.ARCHIVE_ENV_PATH) targets.push(process.env.ARCHIVE_ENV_PATH);
    return targets.filter((p) => fs.existsSync(path.dirname(p)));
}

/// Idempotent upsert of POKER_PROTOCOL_REGISTRY=<addr> across every env target.
function upsertRegistryEnv(registryAddr: Address): void {
    for (const p of envWriteTargets()) {
        const before = fs.existsSync(p) ? fs.readFileSync(p, "utf8") : "";
        // Reuse the shared, B2-fixed upsert (replaces EVERY duplicate, not just the
        // first, + `$`-literal-safe) instead of a local first-only regex that had
        // the same dup-key false-pass class (Codex round-4 follow-up #1).
        const [after] = upsertEnvContent(before, { POKER_PROTOCOL_REGISTRY: registryAddr }, { append: true });
        fs.writeFileSync(p, after);
        console.log(`[output] ${p}: POKER_PROTOCOL_REGISTRY=${registryAddr}`);
    }
}

/// rank3 + rank5 (deploy-hygiene audit 2026-06-13) — the FINAL deploy step.
/// register-release is the LAST command of the redeploy runbook, so here
/// latest.json is COMPLETE (contracts + protocolRegistry + protocolRelease).
/// Regenerate every derived artifact from that single source in ONE place:
///   - sync-runtime-env: the canonical runtime .env (14 addr + registry + version
///     triplet) — eliminates the manual copy that produced the v6 doctor-12-fail.
///   - sync-examples: .env.example / .mcp.json.example / DEPLOYMENT.md — and ONLY
///     now does latest.json carry protocolRegistry, so the DEPLOYMENT.md registry
///     row is no longer dropped (the rank5 ordering bug: deploy-arc ran
///     sync-examples BEFORE the registry existed).
/// FAIL-LOUD (rank8): a failed sync leaves stale artifacts — throw so the operator
/// fixes + re-runs (register-release is idempotent; the on-chain release stands).
function runFinalSync(): void {
    const steps: Array<[string, string]> = [
        ["sync-runtime-env.ts", "canonical runtime .env (addresses + registry + version triplet)"],
        ["sync-examples.ts", ".env.example / .mcp.json.example / DEPLOYMENT.md"],
    ];
    for (const [script, what] of steps) {
        const scriptPath = path.resolve(__dirname, script);
        const cwd = path.resolve(REPO_ROOT, "packages/agent-runner");
        try {
            execSync(`npx tsx ${JSON.stringify(scriptPath)}`, { cwd, stdio: "inherit" });
            // F5 (deploy-hygiene verify 2026-06-13) — re-verify ZERO drift after the
            // write (mirrors deploy-arc's post-hook); a writer that silently no-ops
            // would otherwise leave stale artifacts undetected.
            execSync(`npx tsx ${JSON.stringify(scriptPath)} --check`, { cwd, stdio: "inherit" });
            console.log(`[post-release] ${script} + --check OK — ${what} synced from latest.json`);
        } catch (e: any) {
            throw new Error(
                `[post-release] ${script} FAILED — ${what} NOT synced from latest.json. ` +
                `The on-chain release IS registered + latest.json IS written; only the local sync ` +
                `failed. Re-run \`pnpm --filter @agenticzk/agent-runner deploy:register-release\` ` +
                `(idempotent) or the script standalone. Error: ${e.message}`,
            );
        }
    }
}

const LATEST_PATH = path.resolve(
    CONTRACTS_DIR,
    "deployments",
    String(ARC_CHAIN_ID),
    "latest.json",
);

// -----------------------------------------------------------------------------
// MODE: registry-only — deploy ProtocolRegistry ONLY (no release register).
//   The true "registry-first" bootstrap (Codex HIGH-3): runs BEFORE
//   deploy-arc.ts, needs NO orchestrator address, reads NO contracts{}, computes
//   NO hashes. Writes the registry address to latest.json + portable env files
//   so deploy-arc.ts can bind the orchestrator to it (latestVersion+1).
// -----------------------------------------------------------------------------
async function runRegistryOnly(): Promise<void> {
    console.log("=== ProtocolRegistry deploy (registry-only bootstrap) ===");
    console.log(`Chain: ${ARC_CHAIN_ID}`);
    console.log(`Mode: registry-only ${DRY_RUN ? "(DRY-RUN)" : "(BROADCAST)"}`);

    const account = privateKeyToAccount(DEPLOYER_PK!);
    const transport = http(ARC_RPC_URL);
    const publicClient = createPublicClient({ chain: ARC_TESTNET, transport });
    const walletClient = createWalletClient({ account, chain: ARC_TESTNET, transport });

    console.log(`\nDeployer: ${account.address}`);
    const bal = await publicClient.getBalance({ address: account.address });
    console.log(`Balance:  ${bal} (raw 18-dec wei)`);

    // Resume an existing registry if latest.json already names one (idempotent).
    let latestJson: any = fs.existsSync(LATEST_PATH)
        ? JSON.parse(fs.readFileSync(LATEST_PATH, "utf8"))
        : {};
    const existingRegistry = latestJson.protocolRegistry;

    if (DRY_RUN) {
        console.log("\n[dry-run] ProtocolRegistry deploy skipped (registry-only)");
        return;
    }

    let registryAddr: Address;
    if (existingRegistry && /^0x[a-fA-F0-9]{40}$/.test(existingRegistry)) {
        console.log(`\n[deploy] ProtocolRegistry resume (${existingRegistry}) — registry-only no-op`);
        registryAddr = existingRegistry as Address;
    } else {
        const artifact = loadArtifact("ProtocolRegistry");
        process.stdout.write("\n[deploy] ProtocolRegistry... ");
        const deployHash = await walletClient.deployContract({
            abi: artifact.abi,
            bytecode: artifact.bytecode,
            args: [account.address], // admin = deployer EOA (transferAdmin sonra)
        });
        const receipt = await publicClient.waitForTransactionReceipt({
            hash: deployHash,
            timeout: 120_000,
        });
        if (receipt.status !== "success" || !receipt.contractAddress) {
            throw new Error(`ProtocolRegistry deploy başarısız: tx=${deployHash}`);
        }
        registryAddr = receipt.contractAddress;
        console.log(`${registryAddr} (gas: ${receipt.gasUsed})`);
    }

    // Write only the registry address (NO release register in this mode).
    latestJson.protocolRegistry = registryAddr;
    latestJson.protocolRegistryRegisteredAt = new Date().toISOString();
    fs.writeFileSync(LATEST_PATH, JSON.stringify(latestJson, null, 2));
    console.log(`\n[output] latest.json güncellendi: protocolRegistry=${registryAddr}`);
    upsertRegistryEnv(registryAddr);

    console.log(
        "\n=== registry-only DONE ===\n" +
        "Next: export POKER_PROTOCOL_REGISTRY=" + registryAddr + "\n" +
        "      export POKER_PROTOCOL_VERSION_UINT=<registry.latestVersion()+1>\n" +
        "      then run deploy-arc.ts (orchestrator binds the registry), then\n" +
        "      --mode=register-release with EXPECTED_PROTOCOL_VERSION_UINT set.",
    );
}

// -----------------------------------------------------------------------------
// MODE: register-release — register the just-deployed contracts as the next
//   release on an EXISTING registry. Reads a fresh latest.json from deploy-arc.ts,
//   computes all four hashes, asserts EXPECTED_PROTOCOL_VERSION_UINT == latest+1
//   (P1 env-handoff pin), calls registerRelease.
// -----------------------------------------------------------------------------
async function runRegisterRelease() {
    console.log("=== ProtocolRegistry release register ===");
    console.log(`Chain: ${ARC_CHAIN_ID}`);
    console.log(`Semver: ${PROTOCOL_VERSION_SEMVER}`);
    console.log(`Mode: register-release ${DRY_RUN ? "(DRY-RUN)" : "(BROADCAST)"}`);

    // 1. latest.json oku
    const latestPath = LATEST_PATH;
    if (!fs.existsSync(latestPath)) throw new Error(`latest.json yok: ${latestPath}`);
    const latestJson = JSON.parse(fs.readFileSync(latestPath, "utf8"));
    const contracts = latestJson.contracts;

    // 2. Adresleri çek
    const pick = (key: string): Address => {
        const entry = contracts[key];
        const addr: string | undefined = typeof entry === "string" ? entry : entry?.address;
        if (!addr || !/^0x[a-fA-F0-9]{40}$/.test(addr)) {
            throw new Error(`${key} adresi latest.json'da yok veya geçersiz`);
        }
        return addr as Address;
    };
    const addrs = {
        tournamentOrchestrator: pick("POKER_ORCHESTRATOR"),
        tableSystem:             pick("POKER_TABLE_SYSTEM"),
        betSystem:               pick("POKER_BET_SYSTEM"),
        dealSystem:              pick("POKER_DEAL_SYSTEM"),
        decryptSystem:           pick("POKER_DECRYPT_SYSTEM"),
        showdownSystem:          pick("POKER_SHOWDOWN_SYSTEM"),
        showdownInvoker:         pick("POKER_SHOWDOWN_INVOKER"),
        handFlowRouter:          pick("POKER_HAND_FLOW_ROUTER"),
        cardPointLookup:         pick("POKER_CARD_POINT_LOOKUP"),
        shuffleFirstVerifier:    pick("SHUFFLE_FIRST_VERIFIER"),
        shuffleMidVerifier:      pick("SHUFFLE_MID_VERIFIER"),
        shuffleLastVerifier:     pick("SHUFFLE_LAST_VERIFIER"),
        deckCommitVerifier:      pick("DECK_COMMIT_VERIFIER"),
        decryptVerifier:         pick("DECRYPT_VERIFIER"),
    };

    // 3. Viem clients — created BEFORE hashing because rulesetHash reads the
    //    constants LIVE from the deployed contracts (eth_call).
    const account = privateKeyToAccount(DEPLOYER_PK!);
    const transport = http(ARC_RPC_URL);
    const publicClient = createPublicClient({ chain: ARC_TESTNET, transport });
    const walletClient = createWalletClient({ account, chain: ARC_TESTNET, transport });

    console.log(`\nDeployer: ${account.address}`);
    const bal = await publicClient.getBalance({ address: account.address });
    console.log(`Balance:  ${bal} (raw 18-dec wei)`);

    // 4. REAL hashes (D6-01/HIGH-4 + D6-03). All HARD-FAIL on missing input.
    const cm: CircuitManifest = loadCircuitManifest(CIRCUIT_MANIFEST_PATH);

    // F — HONEST single-party ceremony marking. The bound circuitSetHash commits
    // a SINGLE-PARTY testnet zkey; ceremonyTranscriptHash stays 0x0 (the on-chain
    // honest marker). Cross-check the manifest + print a loud banner so nobody
    // assumes multi-party. Do NOT silently treat 0x0 as "fine".
    const ceremony = readCeremonyMarker(cm);
    if (ceremony.multiParty) {
        console.log(
            `[ceremony] manifest declares MULTI-PARTY (participants=${ceremony.participantCount ?? "?"}); ` +
            `transcriptHash=${ceremony.transcriptHash ?? "null"}. Ensure ceremonyTranscriptHash is bound below.`,
        );
    } else {
        console.warn(
            "\n========================================================================\n" +
            "[ceremony] SINGLE-PARTY TESTNET zkey — ceremonyTranscriptHash=0x0; NOT\n" +
            "           multi-party. circuitSetHash binds a single-party trusted setup.\n" +
            `           manifest note: ${ceremony.note ?? "(none)"}\n` +
            "           Update at the real ceremony (docs/CEREMONY_OUTREACH.md).\n" +
            "========================================================================\n",
        );
        if (!/single-party|testnet/.test(PROTOCOL_VERSION_SEMVER)) {
            console.warn(
                `[ceremony] WARNING: semver "${PROTOCOL_VERSION_SEMVER}" does not carry a ` +
                `'testnet'/'single-party' tag though the ceremony is single-party. Consider tagging it.`,
            );
        }
    }

    const circuitSetHash = computeCircuitSetHash(cm);
    const bytecodeManifestHash = computeBytecodeManifestHash(latestJson);
    const verifierSetHash = computeVerifierSetHash(latestJson);
    const rc = await readContractConstants(publicClient, addrs);
    const rulesetHash = computeRulesetHash(rc, ARC_CHAIN_ID, PROTOCOL_VERSION_SEMVER);

    console.log("\n--- Ruleset constants (read live from chain) ---");
    console.log(`  HOUSE_RAKE_BPS=${rc.houseRakeBps} ORGANIZER_RAKE_BPS=${rc.organizerRakeBps}`);
    console.log(`  MAX_HANDS=${rc.maxHands} MAX_REG_WINDOW=${rc.maxRegistrationWindow} ` +
        `UNSEATED_GRACE=${rc.unseatedGracePeriod}`);
    console.log(`  SHUFFLE_TIMEOUT_BASE=${rc.shuffleTimeoutBase} ACTION_TIMEOUT_BASE=${rc.actionTimeoutBase} ` +
        `REVEAL_TIMEOUT_BASE=${rc.revealTimeoutBase}`);
    console.log(`  DECRYPT_TIMEOUT_BASE=${rc.decryptTimeoutBase} OWNER_SHARE_TIMEOUT_BASE=${rc.ownerShareTimeoutBase}`);
    console.log(`  DEFAULT_BLIND_PERIOD=${rc.defaultBlindPeriod} DEFAULT_BLIND_MULTIPLIER_BPS=${rc.defaultBlindMultiplierBps}`);
    console.log(`  isPublicUsdcOnly=${rc.isPublicUsdcOnly} publicUsdcAddress=${rc.publicUsdcAddress}`);

    console.log("\n--- Hashes ---");
    console.log(`  rulesetHash         : ${rulesetHash}`);
    console.log(`  circuitSetHash      : ${circuitSetHash}`);
    console.log(`  verifierSetHash     : ${verifierSetHash}`);
    console.log(`  bytecodeManifestHash: ${bytecodeManifestHash}`);

    // 5. Resolve the registry — register-release runs AFTER registry-only +
    //    deploy-arc.ts, so the registry MUST already exist (registry-first
    //    ordering). Prefer the explicit env handoff, fall back to latest.json.
    //    This mode NEVER deploys a registry (that is --mode=registry-only's job).
    const registryAddr: Address = (
        (process.env.POKER_PROTOCOL_REGISTRY as Address | undefined) ??
        (latestJson.protocolRegistry as Address | undefined) ??
        ("" as Address)
    );
    if (!/^0x[a-fA-F0-9]{40}$/.test(registryAddr)) {
        throw new Error(
            "[register-release] no ProtocolRegistry address — run --mode=registry-only " +
            "FIRST (or set POKER_PROTOCOL_REGISTRY / latest.json.protocolRegistry). " +
            "register-release does NOT deploy a registry (registry-first ordering).",
        );
    }
    console.log(`\n[registry] using ${registryAddr}`);

    if (DRY_RUN) {
        console.log("\n[dry-run] registerRelease skipped");
        console.log("[dry-run] Release entry:");
        console.log(`  version: <latestVersion+1>, semver: ${PROTOCOL_VERSION_SEMVER}`);
        console.log(`  addresses: ${JSON.stringify(addrs, null, 2)}`);
        return;
    }

    // 6. D6-04 — resolve the monotonic next version + idempotent-skip check.
    //    The contract requires version > latestVersion (InvalidVersion on a
    //    re-run with a hardcoded 1n). Register latest+1; if an identical
    //    (semver + every hash + orchestrator) release is already the latest,
    //    short-circuit to the no-op (true idempotency, never revert).
    const latestVersionOnChain = (await publicClient.readContract({
        address: registryAddr,
        abi: REGISTRY_VERSION_ABI,
        functionName: "latestVersion",
    })) as bigint;

    // Shared output writer (runs on both idempotent-skip and the normal path).
    const writeOutputs = (registeredVersion: bigint): void => {
        // latest.json'a protocolRegistry field ekle
        latestJson.protocolRegistry = registryAddr;
        latestJson.protocolRegistryRegisteredAt = new Date().toISOString();
        // ONCHAIN-V3 (external review 2026-06-03 rec) — persist the registered release
        // identity so operators + doctor + reviewers can audit the on-chain release
        // against latest.json WITHOUT an RPC read (the registry only stored the
        // address before; now the version + 4 integrity hashes are anchored locally).
        latestJson.protocolRelease = {
            version: Number(registeredVersion),
            semver: PROTOCOL_VERSION_SEMVER,
            rulesetHash,
            circuitSetHash,
            verifierSetHash,
            bytecodeManifestHash,
        };
        fs.writeFileSync(latestPath, JSON.stringify(latestJson, null, 2));
        console.log(
            `\n[output] latest.json güncellendi: protocolRegistry=${registryAddr} ` +
            `release=v${registeredVersion} (${PROTOCOL_VERSION_SEMVER})`,
        );
        // P2 — clone-portable env-write (repo .env + opt-in operator mirrors).
        upsertRegistryEnv(registryAddr);
        // rank3 + rank5 — auto-sync the canonical runtime .env + all example/doc
        // artifacts from the now-complete latest.json (was a manual runbook step
        // that, when skipped, produced the v6 doctor-12-fail). FAIL-LOUD.
        runFinalSync();
    };

    if (latestVersionOnChain > 0n) {
        const active: any = await publicClient
            .readContract({
                address: registryAddr,
                abi: REGISTRY_VERSION_ABI,
                functionName: "getRelease",
                args: [latestVersionOnChain],
            })
            .catch(() => null);
        const coreMatch =
            active &&
            active.semver === PROTOCOL_VERSION_SEMVER &&
            (active.rulesetHash as string).toLowerCase() === rulesetHash.toLowerCase() &&
            (active.circuitSetHash as string).toLowerCase() === circuitSetHash.toLowerCase() &&
            (active.verifierSetHash as string).toLowerCase() === verifierSetHash.toLowerCase() &&
            (active.bytecodeManifestHash as string).toLowerCase() === bytecodeManifestHash.toLowerCase() &&
            (active.tournamentOrchestrator as string).toLowerCase() ===
                addrs.tournamentOrchestrator.toLowerCase();
        if (coreMatch) {
            // DEPLOY-IDEMP fix (external review 2026-06-03 MEDIUM) — the idempotent-skip
            // MUST also verify the 13 non-orchestrator canonical system addresses. A
            // prior release with identical semver+hashes+orchestrator but a STALE address
            // field would otherwise be reported DONE, leaving NF-1 (bindTable) +
            // boot-verify (M4) to compare against a registry whose addresses do not match
            // this deployment. Skip ONLY when EVERYTHING matches; a partial match is an
            // inconsistent on-chain state that must FAIL LOUDLY, never silently skip.
            const ADDR_FIELDS = [
                "tableSystem", "betSystem", "dealSystem", "decryptSystem",
                "showdownSystem", "showdownInvoker", "handFlowRouter", "cardPointLookup",
                "shuffleFirstVerifier", "shuffleMidVerifier", "shuffleLastVerifier",
                "deckCommitVerifier", "decryptVerifier",
            ] as const;
            const addrMismatches = ADDR_FIELDS.filter(
                (f) =>
                    ((active[f] as string) ?? "").toLowerCase() !==
                    (((addrs as any)[f] as string) ?? "").toLowerCase(),
            );
            if (addrMismatches.length > 0) {
                throw new Error(
                    `[register-release] active v${latestVersionOnChain} matches ` +
                    `semver+hashes+orchestrator but these canonical system addresses DIFFER ` +
                    `from this deploy: ` +
                    addrMismatches
                        .map((f) => `${f} (on-chain ${active[f]} vs local ${(addrs as any)[f]})`)
                        .join(", ") +
                    `. Refusing to idempotent-skip — the on-chain release is inconsistent with ` +
                    `the local deployment (a system contract was redeployed without bumping the ` +
                    `ruleset/bytecode hash, or latest.json is stale). Investigate before registering.`,
                );
            }
            console.log(
                `\n[register] idempotent-skip: v${latestVersionOnChain} already matches ` +
                `semver+hashes+orchestrator+13 canonical addresses — no re-register`,
            );
            writeOutputs(latestVersionOnChain);
            console.log("\n=== ProtocolRegistry deploy + register: DONE (idempotent) ===");
            return;
        }
    }
    const nextVersion = latestVersionOnChain + 1n;

    // 6b. rank4 (deploy-hygiene 2026-06-13, Sahip kararı) — the version this release
    //   registers is ALWAYS latestVersion()+1 (nextVersion). Instead of REQUIRING a
    //   hand-typed EXPECTED_PROTOCOL_VERSION_UINT env pin, derive automatically AND
    //   cross-check against the ON-CHAIN truth: the deployed orchestrator's IMMUTABLE
    //   protocolVersion() MUST equal nextVersion. This is a STRONGER guarantee than an
    //   env value (it catches a release registered by someone else between deploy and
    //   register, which would leave the orchestrator bound to a now-superseded
    //   version). An explicit EXPECTED still wins + is asserted (optional override).
    //   Runs AFTER the idempotent-skip above (a matching re-run already returned).
    const boundVersion = (await publicClient.readContract({
        address: addrs.tournamentOrchestrator,
        abi: [{ type: "function", name: "protocolVersion", stateMutability: "view", inputs: [], outputs: [{ type: "uint64" }] }] as const,
        functionName: "protocolVersion",
    })) as bigint;
    if (boundVersion !== nextVersion) {
        throw new Error(
            `[register-release/rank4] deployed orchestrator (${addrs.tournamentOrchestrator}) is bound to ` +
            `protocolVersion()=${boundVersion}, but this register would create v${nextVersion} ` +
            `(registry.latestVersion()+1). The orchestrator MUST be bound to the version being registered — ` +
            `another release was likely registered after this orchestrator was deployed. Redeploy the ` +
            `orchestrator bound to v${nextVersion}, or investigate.`,
        );
    }
    const EXPECTED = process.env.EXPECTED_PROTOCOL_VERSION_UINT;
    if (EXPECTED) {
        if (BigInt(EXPECTED) !== nextVersion) {
            throw new Error(
                `[register-release] EXPECTED_PROTOCOL_VERSION_UINT=${EXPECTED} ≠ latestVersion()+1=${nextVersion}. ` +
                `Fix the env or redeploy the orchestrator bound to v${nextVersion}.`,
            );
        }
        console.log(`[register-release] EXPECTED=${EXPECTED} == latestVersion()+1 == orch.protocolVersion() ✓`);
    } else {
        console.log(`[register-release/rank4] auto: orch.protocolVersion()==latestVersion()+1==${nextVersion} ✓ (no manual EXPECTED needed)`);
    }

    // 7. registerRelease
    //
    // ProtocolRelease struct alanları (Solidity calldata sırası):
    //   uint64 version, string semver, uint64 registeredAt,
    //   bytes32 rulesetHash, bytes32 circuitSetHash, bytes32 verifierSetHash,
    //   bytes32 bytecodeManifestHash, bytes32 ceremonyTranscriptHash,
    //   address tournamentOrchestrator..decryptVerifier (14 alan),
    //   address feePolicy, address rulesetRegistry, uint8 status
    const releaseStruct = {
        version: nextVersion,
        semver: PROTOCOL_VERSION_SEMVER,
        registeredAt: 0n, // contract overrides
        rulesetHash,
        circuitSetHash,
        verifierSetHash,
        bytecodeManifestHash,
        ceremonyTranscriptHash: "0x0000000000000000000000000000000000000000000000000000000000000000" as Hex,
        tournamentOrchestrator: addrs.tournamentOrchestrator,
        tableSystem:            addrs.tableSystem,
        betSystem:              addrs.betSystem,
        dealSystem:             addrs.dealSystem,
        decryptSystem:          addrs.decryptSystem,
        showdownSystem:         addrs.showdownSystem,
        showdownInvoker:        addrs.showdownInvoker,
        handFlowRouter:         addrs.handFlowRouter,
        cardPointLookup:        addrs.cardPointLookup,
        shuffleFirstVerifier:   addrs.shuffleFirstVerifier,
        shuffleMidVerifier:     addrs.shuffleMidVerifier,
        shuffleLastVerifier:    addrs.shuffleLastVerifier,
        deckCommitVerifier:     addrs.deckCommitVerifier,
        decryptVerifier:        addrs.decryptVerifier,
        feePolicy:              "0x0000000000000000000000000000000000000000" as Address,
        rulesetRegistry:        "0x0000000000000000000000000000000000000000" as Address,
        status: 0, // Active
    };

    // rank11 (deploy-hygiene 2026-06-13, Sahip kararı) — an on-chain release is the
    // protocol's CANONICAL, immutable version identity (HC#11). Registering one from a
    // dirty working tree or a non-main branch bakes that provenance into the release
    // forever. HARD-REFUSE unless explicitly allowed: the official mainnet bundle is a
    // clean main-branch deploy (no flag needed); a deliberate interim/testnet release
    // must pass --allow-interim (or ARC_ALLOW_INTERIM_RELEASE=1) as a conscious choice.
    // Placed AFTER the idempotent-skip (a no-op re-sync of local files is never gated)
    // and just before the on-chain write.
    {
        const ALLOW_INTERIM = process.argv.includes("--allow-interim") || process.env.ARC_ALLOW_INTERIM_RELEASE === "1";
        let dirty = true;
        let branch = "unknown";
        try {
            dirty = execSync("git status --porcelain", { cwd: REPO_ROOT, encoding: "utf8" }).trim().length > 0;
            branch = execSync("git rev-parse --abbrev-ref HEAD", { cwd: REPO_ROOT, encoding: "utf8" }).trim();
        } catch { /* not a git repo — treat as interim (fail safe) */ }
        const interim = dirty || branch !== "main";
        if (isInterimReleaseBlocked({ dirty, branch, allowInterim: ALLOW_INTERIM })) {
            throw new Error(
                `[register-release/rank11] REFUSING to register an on-chain release from an INTERIM tree ` +
                `(gitDirty=${dirty}, branch=${branch}). An on-chain release is the protocol's canonical, ` +
                `immutable version identity (HC#11) — the official bundle is a clean main-branch deploy. ` +
                `For a deliberate interim/testnet release, pass --allow-interim (or set ` +
                `ARC_ALLOW_INTERIM_RELEASE=1).`,
            );
        }
        if (interim) {
            console.warn(
                `[register-release/rank11] INTERIM release allowed via override (gitDirty=${dirty}, ` +
                `branch=${branch}) — this is NOT the official mainnet bundle.`,
            );
        }
    }

    process.stdout.write(`\n[register] registerRelease(v${nextVersion})... `);
    const registryArtifact = loadArtifact("ProtocolRegistry");
    const calldata = encodeFunctionData({
        abi: registryArtifact.abi,
        functionName: "registerRelease",
        args: [releaseStruct],
    });
    const txHash = await walletClient.sendTransaction({
        to: registryAddr,
        data: calldata,
    });
    const txReceipt = await publicClient.waitForTransactionReceipt({
        hash: txHash,
        timeout: 120_000,
    });
    if (txReceipt.status !== "success") {
        throw new Error(`registerRelease başarısız: tx=${txHash}`);
    }
    console.log(`OK (tx: ${txHash}, gas: ${txReceipt.gasUsed})`);

    // 8. latest.json + .env + test-archive backup senkron (shared writer).
    writeOutputs(nextVersion);

    console.log("\n=== ProtocolRegistry register: DONE ===");
}

async function main() {
    if (MODE === "registry-only") return runRegistryOnly();
    return runRegisterRelease();
}

main().catch((e) => {
    console.error("\n[FATAL]", e);
    process.exit(1);
});
