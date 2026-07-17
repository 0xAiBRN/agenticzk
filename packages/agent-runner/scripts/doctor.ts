// doctor.ts — agent boot/runtime self-check raporu.
//
// Codex 2026-05-28 versioning_futureproof raporu, non-invasive paket 3/3.
// Çalıştırma:
//   pnpm exec tsx packages/agent-runner/scripts/doctor.ts
//
// Ne yapar (read-only, network'e dokunmaz sadece RPC ping):
//   1. env adres tablosu (eksik/var) + opsiyonel cüzdan adres
//   2. deployment manifest okur (latest.json) — protocolVersion + gitCommit
//      + bytecodeHashes + circuitSetManifest pointer
//   3. her kontrat adresi için on-chain bytecode keccak hash + manifest ile
//      cross-check (deploy-arc.ts BYTECODE_HASHES.deployedBytecodeHash)
//   4. circuit-set-manifest.json varlığı + ptau/zkey/r1cs sha256 kontrolü
//   5. ARC RPC ping (chainId match)
//   6. PLAYER_SESSION_SEED varlığı (içerik ASLA log'lanmaz, sadece "set/unset")
//   7. USDC bakiyesi (varsa AGENT_ADDRESS — bilgi amaçlı)
//
// Çıktı: tek tablo halinde insan-okunur rapor + JSON sonu. Hatasız çıkış
// kodu = "hazır". Hata varsa exit code != 0.

import "../src/load-env.js";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { createPublicClient, http, keccak256, formatUnits } from "viem";
import type { Hex, Address } from "viem";
// D2 §5 — recompute the four release integrity hashes LOCALLY (shared module,
// same bytes as deploy + boot-verify) and cross-check == on-chain release.
import {
    computeBytecodeManifestHash,
    computeVerifierSetHash,
    readContractConstants,
    computeRulesetHash,
} from "../src/release-hashes.js";
import { computeLocalCircuitSetHash } from "../src/circuit-set-hash.js";
import { withReadRetry, makeRetryingPublicClient } from "../src/arc-tx.js";
import { resolveMcpServerDir } from "../src/paths.js";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");

const REQUIRED_CONTRACT_ENVS = [
    "POKER_ORCHESTRATOR",
    "POKER_TABLE_SYSTEM",
    "POKER_BET_SYSTEM",
    "POKER_DEAL_SYSTEM",
    "POKER_DECRYPT_SYSTEM",
    "POKER_SHOWDOWN_SYSTEM",
    "POKER_SHOWDOWN_INVOKER",
    "POKER_HAND_FLOW_ROUTER",
    "POKER_CARD_POINT_LOOKUP",
    // NOTE: POKER_POINTS_REGISTRY is NOT unconditionally required — it exists only in
    // free mode. It is required-checked conditionally after the manifest is loaded
    // (adversarial-review #6) so a legacy paid deploy (config.freeMode===false) does
    // not hard-fail. Its bytecode/address are still cross-checked via ENV_TO_MANIFEST +
    // MANIFEST_TO_ARTIFACT (which skip gracefully when the address is absent).
    "USDC_ADDRESS",
    "IDENTITY_REGISTRY",
] as const;

// Bu env → manifest.contracts key mapping.
const ENV_TO_MANIFEST: Record<string, string> = {
    POKER_ORCHESTRATOR: "POKER_ORCHESTRATOR",
    POKER_TABLE_SYSTEM: "POKER_TABLE_SYSTEM",
    POKER_BET_SYSTEM: "POKER_BET_SYSTEM",
    POKER_DEAL_SYSTEM: "POKER_DEAL_SYSTEM",
    POKER_DECRYPT_SYSTEM: "POKER_DECRYPT_SYSTEM",
    POKER_SHOWDOWN_SYSTEM: "POKER_SHOWDOWN_SYSTEM",
    POKER_SHOWDOWN_INVOKER: "POKER_SHOWDOWN_INVOKER",
    POKER_HAND_FLOW_ROUTER: "POKER_HAND_FLOW_ROUTER",
    POKER_CARD_POINT_LOOKUP: "POKER_CARD_POINT_LOOKUP",
    // Fun-mode (2026-07-16) — PointsRegistry is HC#11 bytecode-bound (BYTECODE_MANIFEST_KEYS).
    POKER_POINTS_REGISTRY: "POKER_POINTS_REGISTRY",
};

// Manifest contract key → bytecodeHashes key (loadArtifact name) mapping.
const MANIFEST_TO_ARTIFACT: Record<string, string> = {
    POKER_ORCHESTRATOR: "TournamentOrchestrator",
    POKER_TABLE_SYSTEM: "TableSystem",
    POKER_BET_SYSTEM: "BetSystem",
    POKER_DEAL_SYSTEM: "DealSystem",
    POKER_DECRYPT_SYSTEM: "DecryptSystem",
    POKER_SHOWDOWN_SYSTEM: "ShowdownSystem",
    POKER_SHOWDOWN_INVOKER: "ShowdownInvoker",
    POKER_HAND_FLOW_ROUTER: "HandFlowRouter",
    POKER_CARD_POINT_LOOKUP: "CardPointLookup",
    POKER_POINTS_REGISTRY: "PointsRegistry",
};

// B5a (Codex second-opinion 2026-06-06 BLOCKER) — the 5 ZK verifiers are the
// SOUNDNESS heart (a swapped verifier = forged shuffle/decrypt proofs that drain
// the pot). They are hashed in latest.json.bytecodeHashes but were NOT in the
// runtime cross-check loop, so a verifier swap passed doctor. Fold them into the
// SAME loop. Verifiers carry no immutables → they raw-match the manifest hash
// (no artifact needed even on a clone without out/).
const VERIFIER_TO_ARTIFACT: Record<string, string> = {
    SHUFFLE_FIRST_VERIFIER: "ShuffleFirst52Verifier",
    SHUFFLE_MID_VERIFIER: "ShuffleMid52Verifier",
    SHUFFLE_LAST_VERIFIER: "ShuffleLast52Verifier",
    DECK_COMMIT_VERIFIER: "DeckCommitVerifier",
    DECRYPT_VERIFIER: "DecryptVerifier",
};

// ─── B5 (versioning research 2026-06-05 §4.1) — masked-runtime deployed-code bind ──
// A raw keccak(eth_getCode) != keccak(artifact.deployedBytecode) is EXPECTED for any
// contract with `immutable` fields (solc emits zeros in the artifact, fills them at
// construction). The old check could only WARN ("immutable args farkı olabilir"),
// leaving B5 open: a swapped on-chain implementation at a registered address passed.
// The fix: zero the immutable byte-ranges in BOTH the on-chain code and the artifact
// (artifact is already zeroed there), then compare byte-for-byte. CBOR metadata is
// identical in both (same compile) so no strip is needed. A match is HARD proof the
// deployed runtime IS the audited artifact; a mismatch is a FAIL (possible swap).

/** Zero the immutable byte ranges in a runtime-bytecode hex (no 0x). start/length in BYTES. */
function maskImmutables(
    hexNo0x: string,
    immRefs: Record<string, { start: number; length: number }[]>,
): string {
    const buf = hexNo0x.split("");
    for (const groups of Object.values(immRefs || {})) {
        for (const { start, length } of groups) {
            const from = start * 2;
            const to = (start + length) * 2;
            for (let i = from; i < to && i < buf.length; i++) buf[i] = "0";
        }
    }
    return buf.join("");
}

function countImmutableBytes(immRefs: Record<string, { start: number; length: number }[]>): number {
    let n = 0;
    for (const groups of Object.values(immRefs || {})) for (const g of groups) n += g.length;
    return n;
}

/** Load a forge artifact (out/<name>.sol/<name>.json). Returns null if absent — a
 *  clone that hasn't run `forge build` degrades to a WARN instead of a hard fail. */
function loadDeployedArtifact(artifactName: string): any | null {
    const p = path.resolve(
        REPO_ROOT,
        "packages/contracts/out",
        `${artifactName}.sol`,
        `${artifactName}.json`,
    );
    if (!fs.existsSync(p)) return null;
    try {
        return JSON.parse(fs.readFileSync(p, "utf8"));
    } catch {
        return null;
    }
}

type Check = { name: string; status: "ok" | "warn" | "fail"; detail: string };

function symbol(s: Check["status"]): string {
    return s === "ok" ? "✓" : s === "warn" ? "⚠" : "✗";
}

async function main() {
    const checks: Check[] = [];
    let exitCode = 0;

    // ─── 1. env adres tablosu ─────────────────────────────────────────────
    const envValues: Record<string, string | undefined> = {};
    for (const name of REQUIRED_CONTRACT_ENVS) {
        const v = process.env[name];
        envValues[name] = v;
        if (!v || !/^0x[a-fA-F0-9]{40}$/.test(v)) {
            checks.push({ name: `env:${name}`, status: "fail", detail: v ? "geçersiz format" : "set değil" });
            exitCode = 1;
        } else {
            checks.push({ name: `env:${name}`, status: "ok", detail: v });
        }
    }
    // PLAYER_SESSION_SEED — içerik ASLA log'lanmaz.
    const hasSeed = !!process.env.PLAYER_SESSION_SEED;
    checks.push({
        name: "env:PLAYER_SESSION_SEED",
        status: hasSeed ? "ok" : "warn",
        detail: hasSeed ? "set (içerik gizli)" : "set değil — agent ZK derive edemez",
    });

    // ─── 1b. sibling MCP freshness — cryptographic version-pair (#106-3) ──────
    //   The runtime MCP and the deployed contracts are a COUPLED versioned pair: the MCP
    //   builds the publishSessionPk Schnorr proof-of-possession (C-1) whose domain the
    //   deployed DealSystem verifies. A STALE MCP (cloned/built before C-1) emits an
    //   invalid PoP → DealSystem hard-reverts SessionPkProofInvalid mid-hand, AFTER gas is
    //   spent (the live Mac failure). doctor checks env↔manifest↔on-chain exhaustively but
    //   never the MCP — so this NETWORK-FREE built-dist marker check closes the exact
    //   returning-user stale-MCP class. Marker = the on-chain-coupled PoP domain string.
    try {
        const mcpDir = resolveMcpServerDir();
        const distIndex = path.join(mcpDir, "dist", "index.js");
        const markerFile = path.join(mcpDir, "dist", "zk", "shuffle-input.js");
        const COUPLING_MARKER = "SessionPkPoP.v1"; // AgenticZK.DealSystem.SessionPkPoP.v1
        if (!fs.existsSync(distIndex)) {
            checks.push({ name: "mcp:built", status: "fail", detail: `${distIndex} yok — MCP derlenmemiş. Çalıştır: bash scripts/onboard.sh` });
            exitCode = 1;
        } else if (!fs.existsSync(markerFile) || !fs.readFileSync(markerFile, "utf8").includes(COUPLING_MARKER)) {
            checks.push({
                name: "mcp:version-pair",
                status: "fail",
                detail: `sibling MCP STALE — C-1 PoP marker yok; publishSessionPk SessionPkProofInvalid ile revert eder. Güncelle: bash scripts/onboard.sh`,
            });
            exitCode = 1;
        } else {
            checks.push({ name: "mcp:version-pair", status: "ok", detail: `built + C-1 PoP present` });
        }
    } catch (e: any) {
        // MCP dir not resolvable here is not necessarily fatal (play-hand resolves it again
        // at spawn) — warn so the operator notices, don't hard-fail an otherwise-fine env.
        checks.push({ name: "mcp:version-pair", status: "warn", detail: `MCP dizini çözülemedi: ${e?.message ?? e}` });
    }

    // ─── 2. deployment manifest oku ───────────────────────────────────────
    const chainId = Number(process.env.ARC_CHAIN_ID ?? 5042002);
    const manifestPath = path.resolve(REPO_ROOT, "packages/contracts/deployments", String(chainId), "latest.json");
    let manifest: any = null;
    if (!fs.existsSync(manifestPath)) {
        checks.push({ name: "manifest:latest.json", status: "warn", detail: `not found at ${manifestPath}` });
    } else {
        try {
            manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
            const meta = `protocolVersion=${manifest.protocolVersion ?? "?"} gitCommit=${(manifest.gitCommit ?? "?").slice(0, 7)} dirty=${manifest.gitDirty ?? "?"} status=${manifest.status ?? "?"}`;
            checks.push({ name: "manifest:latest.json", status: "ok", detail: meta });
        } catch (e: any) {
            checks.push({ name: "manifest:latest.json", status: "fail", detail: `parse error: ${e.message}` });
            exitCode = 1;
        }
    }

    // Fun-mode (2026-07-16, adversarial-review #6) — POKER_POINTS_REGISTRY is required
    // ONLY when the deployment is free mode (config.freeMode !== false). A legacy paid
    // deploy has no PointsRegistry, so requiring it there would false-fail doctor.
    {
        const isFree = manifest?.config?.freeMode !== false; // absent/true ⇒ free
        const pr = process.env.POKER_POINTS_REGISTRY;
        if (isFree) {
            if (!pr || !/^0x[a-fA-F0-9]{40}$/.test(pr)) {
                checks.push({ name: "env:POKER_POINTS_REGISTRY", status: "fail", detail: pr ? "geçersiz format" : "set değil (free mode requires it)" });
                exitCode = 1;
            } else {
                checks.push({ name: "env:POKER_POINTS_REGISTRY", status: "ok", detail: pr });
                envValues["POKER_POINTS_REGISTRY"] = pr;
            }
        } else {
            checks.push({ name: "env:POKER_POINTS_REGISTRY", status: "warn", detail: "legacy paid deploy — PointsRegistry not deployed (skipped)" });
        }
    }

    // env adresleri manifest.contracts ile eşleşiyor mu?
    if (manifest?.contracts) {
        for (const [envKey, manKey] of Object.entries(ENV_TO_MANIFEST)) {
            const envAddr = envValues[envKey]?.toLowerCase();
            const manAddr = (manifest.contracts[manKey] || "").toLowerCase();
            if (envAddr && manAddr && envAddr !== manAddr) {
                checks.push({
                    name: `match:${envKey}`,
                    status: "fail",
                    detail: `env=${envAddr} ≠ manifest=${manAddr}`,
                });
                exitCode = 1;
            } else if (envAddr && manAddr) {
                checks.push({ name: `match:${envKey}`, status: "ok", detail: "env=manifest" });
            }
        }
    }

    // ─── 3. on-chain bytecode hash cross-check ────────────────────────────
    const rpcUrl =
        process.env.ARC_READ_RPC_URL ||
        process.env.ARC_RPC_URL ||
        process.env.ARC_TX_RPC_URL ||
        "https://rpc.testnet.arc.network";
    // DR-1 (hard audit 2026-06-30) — wrap the WHOLE doctor client in the same
    //   transient-retry proxy the agent runtime uses. Commit 412c143 retry-
    //   wrapped only the versioning reads, leaving getChainId (:217) + the
    //   betSystem wiring readContract (:368) on a bare client → a single Arc
    //   keyless-RPC "HTTP-200 + JSON-RPC error" blip false-FAILed the whole
    //   preflight, pushing the (non-technical) end user toward the all-gate-
    //   bypass SKIP_PREFLIGHT=1 escape hatch. The proxy retries getChainId/
    //   getCode/getLogs and readContract (via the wrapped `call`) uniformly.
    const client = makeRetryingPublicClient(createPublicClient({ transport: http(rpcUrl) }));

    try {
        const remoteChainId = await client.getChainId();
        if (remoteChainId !== chainId) {
            checks.push({
                name: "rpc:chainId",
                status: "fail",
                detail: `expected ${chainId}, got ${remoteChainId}`,
            });
            exitCode = 1;
        } else {
            checks.push({ name: "rpc:chainId", status: "ok", detail: `${remoteChainId} via ${rpcUrl}` });
        }
    } catch (e: any) {
        checks.push({ name: "rpc:chainId", status: "fail", detail: `RPC ping failed: ${e.message}` });
        exitCode = 1;
    }

    if (manifest?.bytecodeHashes && manifest?.contracts) {
        // B5a — system contracts (9, may carry immutables) + ZK verifiers (5,
        // soundness-critical, no immutables) in ONE loop so EVERY registered
        // contract's deployed runtime is cross-checked.
        const ALL_BYTECODE_CHECKS = { ...MANIFEST_TO_ARTIFACT, ...VERIFIER_TO_ARTIFACT };
        for (const [manKey, artifactName] of Object.entries(ALL_BYTECODE_CHECKS)) {
            const addr = manifest.contracts[manKey] as Address | undefined;
            const expectedHash = manifest.bytecodeHashes[artifactName]?.deployedBytecodeHash as Hex | undefined;
            if (!addr || !expectedHash) continue;
            try {
                // B5/fail-closed (Codex pre-mainnet 2026-06-08) — retry transient
                // RPC blips before the swap-detection read gives up. Arc testnet RPC
                // is flaky, so a single getCode error must not FALSE-fail; but a
                // PERSISTENT one must fail closed (catch below), never a benign WARN.
                let code: Awaited<ReturnType<typeof client.getBytecode>>;
                {
                    let lastErr: unknown;
                    for (let attempt = 0; attempt < 3; attempt++) {
                        try {
                            code = await client.getBytecode({ address: addr });
                            lastErr = undefined;
                            break;
                        } catch (e) {
                            lastErr = e;
                            await new Promise((r) => setTimeout(r, 400 * (attempt + 1)));
                        }
                    }
                    if (lastErr) throw lastErr;
                }
                if (!code) {
                    checks.push({ name: `bytecode:${artifactName}`, status: "fail", detail: `no code at ${addr}` });
                    exitCode = 1;
                    continue;
                }
                const onChainHash = keccak256(code);
                if (onChainHash.toLowerCase() === expectedHash.toLowerCase()) {
                    checks.push({
                        name: `bytecode:${artifactName}`,
                        status: "ok",
                        detail: `${addr.slice(0, 10)}… matches manifest (no immutables)`,
                    });
                } else {
                    // B5 — raw mismatch is expected with immutables. Do the masked
                    // runtime verification against the audited artifact instead of WARN.
                    const art = loadDeployedArtifact(artifactName);
                    const artObj = (art?.deployedBytecode?.object as string | undefined)
                        ?.toLowerCase()
                        .replace(/^0x/, "");
                    if (!artObj) {
                        // #89 (2026-06-27 Mac clone-and-play test) — clone-user WARN, not FAIL.
                        // A raw hash mismatch is EXPECTED for an immutable-bearing contract; the
                        // masked-runtime swap-detection needs the artifact's immutableReferences,
                        // which only a source `forge build` (out/) provides. A clone-and-play user
                        // has no out/, so this hard-FAILed every immutable contract → the user was
                        // forced into SKIP_PREFLIGHT=1, which bypasses the ENTIRE preflight (all the
                        // good checks too). Degrading THIS check to WARN is strictly MORE
                        // verification: every other check (address match, manifest binding, RPC,
                        // registry wiring, non-immutable bytecode) still runs and still gates.
                        // Integrity for the clone-user rests on the committed-manifest binding —
                        // `versioning:bytecodeManifestHash` (recompute == on-chain registered) is an
                        // INDEPENDENT HARD-FAIL above, so a tampered manifest still fails the doctor
                        // regardless of this degrade. A developer with out/ still gets full masked
                        // swap-detection (the branches below). Honest: this WARN says the deeper
                        // per-contract deployed-runtime check was skipped for lack of a local build.
                        checks.push({
                            name: `bytecode:${artifactName}`,
                            status: "warn",
                            detail: `${addr.slice(0, 10)}… raw hash differs (immutables) + no local artifact — integrity via committed-manifest binding (bytecodeManifestHash gates separately); run 'forge build' for full deployed-runtime swap-detection`,
                        });
                    } else if (keccak256(("0x" + artObj) as Hex).toLowerCase() !== expectedHash.toLowerCase()) {
                        checks.push({
                            name: `bytecode:${artifactName}`,
                            status: "fail",
                            detail: `${addr.slice(0, 10)}… local artifact deployedBytecode != manifest hash — stale/tampered local build (rebuild + resync manifest)`,
                        });
                        exitCode = 1;
                    } else {
                        const immRefs = art.deployedBytecode.immutableReferences || {};
                        const onHex = code.toLowerCase().replace(/^0x/, "");
                        if (onHex.length !== artObj.length) {
                            checks.push({
                                name: `bytecode:${artifactName}`,
                                status: "fail",
                                detail: `${addr.slice(0, 10)}… deployed runtime length != artifact (different contract!)`,
                            });
                            exitCode = 1;
                        } else if (maskImmutables(onHex, immRefs) === artObj) {
                            checks.push({
                                name: `bytecode:${artifactName}`,
                                status: "ok",
                                detail: `${addr.slice(0, 10)}… deployed runtime == audited artifact (B5: ${countImmutableBytes(immRefs)}B immutables masked)`,
                            });
                        } else {
                            checks.push({
                                name: `bytecode:${artifactName}`,
                                status: "fail",
                                detail: `${addr.slice(0, 10)}… deployed runtime != audited artifact even after masking immutables — POSSIBLE CONTRACT SWAP`,
                            });
                            exitCode = 1;
                        }
                    }
                }
            } catch (e: any) {
                // FAIL-CLOSED (Codex pre-mainnet 2026-06-08) — after the retries a
                // persistent eth_getCode failure means we CANNOT verify the deployed
                // bytecode. The masked-bytecode check is the SOLE live contract-swap
                // detector; a swap-detection read that can't complete must NOT pass
                // the gate as a benign WARN (a hostile/down RPC would otherwise wave a
                // swapped contract through). Re-run doctor if the RPC was transient.
                checks.push({
                    name: `bytecode:${artifactName}`,
                    status: "fail",
                    detail: `eth_getCode failed after 3 retries — CANNOT verify deployed bytecode (possible contract swap, or transient RPC: re-run): ${e.message}`,
                });
                exitCode = 1;
            }
        }
    }

    // ─── 3c. on-chain CONTRACT WIRING cross-check (2026-06-04) ────────────
    //   Bricked-0.6.0 lesson: registry RECORDED betSystem correctly + bytecode
    //   matched, but TableSystem.betSystem()==address(0) on-chain because the
    //   resume-redeploy SKIPPED setBetSystem. advancePhase then reverts
    //   BetSystemNotConfigured() forever → every hand freezes at preflop, the
    //   runner spins for hours. doctor reported fail=0/gate-open=true on that
    //   DEAD deploy because it only checked RECORDED addresses, never the
    //   actual on-chain wiring. TableSystem.setBetSystem is the ONLY mutable
    //   cross-system link (all other refs are constructor-immutable); assert it
    //   is live and points at the deployed BetSystem.
    {
        const tableAddr = envValues.POKER_TABLE_SYSTEM as Address | undefined;
        const betAddr = envValues.POKER_BET_SYSTEM as Address | undefined;
        const HEX40 = /^0x[a-fA-F0-9]{40}$/;
        if (tableAddr && betAddr && HEX40.test(tableAddr) && HEX40.test(betAddr)) {
            try {
                const wiredBet = (await client.readContract({
                    address: tableAddr,
                    abi: [
                        { type: "function", name: "betSystem", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
                    ] as const,
                    functionName: "betSystem",
                })) as Address;
                const ZERO = "0x0000000000000000000000000000000000000000";
                if (wiredBet.toLowerCase() === ZERO) {
                    checks.push({
                        name: "wiring:tableSystem.betSystem",
                        status: "fail",
                        detail:
                            `TableSystem.betSystem()==address(0) — BetSystem NOT wired (setBetSystem skipped). ` +
                            `advancePhase reverts BetSystemNotConfigured() → every hand freezes at preflop. ` +
                            `Run tableSystem.setBetSystem(${betAddr}) or clean redeploy.`,
                    });
                    exitCode = 1;
                } else if (wiredBet.toLowerCase() !== betAddr.toLowerCase()) {
                    checks.push({
                        name: "wiring:tableSystem.betSystem",
                        status: "fail",
                        detail: `TableSystem.betSystem()=${wiredBet} ≠ deployed BetSystem=${betAddr} — wrong BetSystem wired`,
                    });
                    exitCode = 1;
                } else {
                    checks.push({
                        name: "wiring:tableSystem.betSystem",
                        status: "ok",
                        detail: `TableSystem.betSystem() == BetSystem (${betAddr.slice(0, 10)}…) — advancePhase path live`,
                    });
                }
            } catch (e: any) {
                checks.push({
                    name: "wiring:tableSystem.betSystem",
                    status: "fail",
                    detail: `TableSystem.betSystem() read failed: ${e.message}`,
                });
                exitCode = 1;
            }
        }
    }

    // ─── 3b. HC#11 versioning gate ARMED check (BLOCKER-1, 2026-05-30) ────
    //   For a Production/PUBLIC deploy the orchestrator MUST be bound to the
    //   live ProtocolRegistry at construction (immutable field), and that
    //   registry's active release MUST point back at the deployed orchestrator.
    //   Otherwise createTournament's gate is dead + disableNewGames is a
    //   write-only audit log (the exact HC#11 / D6 paper-versioning violation).
    //
    //   Gated on POKER_PROTOCOL_REGISTRY: when unset this is a local/testnet
    //   bootstrap (gate intentionally disabled) → warn, do not fail. When set
    //   the deploy claims to be production → hard assertions.
    const expectedRegistry = process.env.POKER_PROTOCOL_REGISTRY as Address | undefined;
    const orchAddr = envValues.POKER_ORCHESTRATOR as Address | undefined;
    if (!expectedRegistry || !/^0x[a-fA-F0-9]{40}$/.test(expectedRegistry)) {
        checks.push({
            name: "versioning:gate",
            status: "warn",
            detail:
                "POKER_PROTOCOL_REGISTRY unset — HC#11 gate DISABLED (local/testnet bootstrap). " +
                "A production/public deploy must set POKER_PROTOCOL_REGISTRY + POKER_PROTOCOL_VERSION_UINT.",
        });
    } else if (!orchAddr || !/^0x[a-fA-F0-9]{40}$/.test(orchAddr)) {
        checks.push({
            name: "versioning:gate",
            status: "fail",
            detail: "POKER_PROTOCOL_REGISTRY set but POKER_ORCHESTRATOR missing/invalid — cannot verify binding",
        });
        exitCode = 1;
    } else {
        const ORCH_ABI = [
            { type: "function", name: "protocolRegistry", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
            { type: "function", name: "protocolVersion", stateMutability: "view", inputs: [], outputs: [{ type: "uint64" }] },
        ] as const;
        const REGISTRY_ABI = [
            {
                type: "function",
                name: "getActiveRelease",
                stateMutability: "view",
                inputs: [],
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
            {
                // HIGH-B (2026-05-30) — the createTournament gate calls
                // isReadyForNewGames(orch.protocolVersion()). Doctor must assert
                // the gate is actually OPEN for the BOUND version, not merely
                // that getActiveRelease() (the LATEST) names this orchestrator.
                type: "function",
                name: "isReadyForNewGames",
                stateMutability: "view",
                inputs: [{ name: "version", type: "uint64" }],
                outputs: [{ type: "bool" }],
            },
        ] as const;
        try {
            // (a) orchestrator bound to a NON-ZERO registry at construction.
            //   A revert here means the deployed orchestrator predates the
            //   protocolRegistry immutable field entirely (the old hardcoded-
            //   ZERO_ADDR build) → gate structurally DEAD, redeploy required.
            // withReadRetry (2026-06-30) — a transient "HTTP request failed"
            //   blip on a keyless Arc RPC must NOT be silently caught as ZERO
            //   (that would print a FALSE "gate DEAD / pool-drain" alarm on a
            //   perfectly-bound contract). Retry first; the .catch only maps a
            //   genuine revert (old contract w/o the field — throws fast, no
            //   retry) or a full-budget RPC outage to ZERO.
            const boundRegistry = (await withReadRetry("versioning:orch.protocolRegistry", () =>
                client.readContract({
                    address: orchAddr,
                    abi: ORCH_ABI,
                    functionName: "protocolRegistry",
                }),
            ).catch(() => "0x0000000000000000000000000000000000000000")) as Address;
            const ZERO = "0x0000000000000000000000000000000000000000";
            if (boundRegistry.toLowerCase() === ZERO) {
                checks.push({
                    name: "versioning:orch-bound",
                    status: "fail",
                    detail: "orch.protocolRegistry()==address(0) — EITHER the orchestrator was deployed without registry binding (gate DEAD; immutable → redeploy required) OR the RPC was unreachable for the whole retry budget. If rpc:chainId / versioning:getActiveRelease also FAILED above, it is an RPC outage → re-run when stable, do NOT redeploy.",
                });
                exitCode = 1;
            } else if (boundRegistry.toLowerCase() !== expectedRegistry.toLowerCase()) {
                checks.push({
                    name: "versioning:orch-bound",
                    status: "fail",
                    detail: `orch.protocolRegistry()=${boundRegistry} ≠ env POKER_PROTOCOL_REGISTRY=${expectedRegistry}`,
                });
                exitCode = 1;
            } else {
                checks.push({ name: "versioning:orch-bound", status: "ok", detail: `bound to ${boundRegistry}` });
            }

            // (a2) C-2 (deep audit 2026-06-29, MED-3) — the C-2 anti-drain gate
            //   lives on TableSystem's OWN immutables (authorizeSystem reads
            //   protocolRegistry/protocolVersion there). doctor previously checked
            //   only the orchestrator, so "fail=0 gate-open" could coexist with a
            //   registry==0 TableSystem (C-2 gate OFF → a malicious table admin
            //   self-authorizes an EOA → pool drain). Same false-green class as the
            //   betSystem==0 ship. Assert TableSystem binds the SAME registry+version.
            //   NOTE: the outer `tableAddr` (line ~362) is block-scoped to the
            //   wiring check, not visible here — re-resolve from envValues.
            const tableAddr = envValues.POKER_TABLE_SYSTEM as Address | undefined;
            if (tableAddr) {
                // withReadRetry (2026-06-30) — same rationale as orch.protocolRegistry
                //   above: a transient blip on this read must not masquerade as a
                //   ZERO registry → false "C-2 gate OFF / pool-drain" alarm.
                const tsReg = (await withReadRetry("versioning:table.protocolRegistry", () =>
                    client.readContract({ address: tableAddr, abi: ORCH_ABI, functionName: "protocolRegistry" }),
                ).catch(() => ZERO)) as Address;
                const tsVer = (await withReadRetry("versioning:table.protocolVersion", () =>
                    client.readContract({ address: tableAddr, abi: ORCH_ABI, functionName: "protocolVersion" }),
                ).catch(() => 0n)) as bigint;
                const orchVer = (await withReadRetry("versioning:orch.protocolVersion", () =>
                    client.readContract({ address: orchAddr!, abi: ORCH_ABI, functionName: "protocolVersion" }),
                ).catch(() => 0n)) as bigint;
                if (tsReg.toLowerCase() === ZERO) {
                    checks.push({
                        name: "versioning:tableSystem-bound",
                        status: "fail",
                        detail: "TableSystem.protocolRegistry()==address(0) — EITHER the C-2 authorizeSystem gate is OFF (a malicious table admin could self-authorize an EOA → pool drain; immutable → redeploy required) OR the RPC was unreachable for the whole retry budget. If rpc:chainId / versioning:getActiveRelease also FAILED above, it is an RPC outage → re-run when stable, do NOT redeploy.",
                    });
                    exitCode = 1;
                } else if (tsReg.toLowerCase() !== expectedRegistry.toLowerCase()) {
                    checks.push({
                        name: "versioning:tableSystem-bound",
                        status: "fail",
                        detail: `TableSystem.protocolRegistry()=${tsReg} ≠ env POKER_PROTOCOL_REGISTRY=${expectedRegistry} (C-2 gate bound to wrong registry)`,
                    });
                    exitCode = 1;
                } else if (tsVer === 0n || orchVer === 0n) {
                    // DR-2 (hard audit 2026-06-30) — tsVer/orchVer are `.catch(()=>0n)`.
                    //   If BOTH version reads exhaust their retry budget (while tsReg
                    //   succeeded + matched), the old `tsVer !== orchVer` check saw
                    //   `0n !== 0n` == false → fell through to a FALSE "C-2 gate armed
                    //   … v0". Equality satisfied by two error-sentinels, not two
                    //   verified values. A real bound version is always >= 1, so v0
                    //   here means "could not read the version" → FAIL, never green.
                    checks.push({
                        name: "versioning:tableSystem-bound",
                        status: "fail",
                        detail: `protocolVersion read returned 0 (TableSystem=${tsVer}, orchestrator=${orchVer}) — could not verify the C-2 gate version (RPC unreachable or contract predates the field). Re-run when the RPC is stable; do NOT treat as armed.`,
                    });
                    exitCode = 1;
                } else if (tsVer !== orchVer) {
                    checks.push({
                        name: "versioning:tableSystem-bound",
                        status: "fail",
                        detail: `TableSystem.protocolVersion()=${tsVer} ≠ orchestrator.protocolVersion()=${orchVer} (C-2 gate version-skew)`,
                    });
                    exitCode = 1;
                } else {
                    checks.push({ name: "versioning:tableSystem-bound", status: "ok", detail: `C-2 gate armed — bound to ${tsReg} v${tsVer}` });
                }
            }

            // (b) registry's active release points BACK at this orchestrator
            const active = (await withReadRetry("versioning:getActiveRelease", () => client.readContract({
                address: expectedRegistry,
                abi: REGISTRY_ABI,
                functionName: "getActiveRelease",
            }))) as {
                tournamentOrchestrator: Address;
                version: bigint;
                semver: string;
                rulesetHash: Hex;
                circuitSetHash: Hex;
                verifierSetHash: Hex;
                bytecodeManifestHash: Hex;
            };
            if (active.tournamentOrchestrator.toLowerCase() === orchAddr.toLowerCase()) {
                checks.push({
                    name: "versioning:active-release",
                    status: "ok",
                    detail: `getActiveRelease().tournamentOrchestrator == orchestrator (v${active.version})`,
                });
            } else {
                checks.push({
                    name: "versioning:active-release",
                    status: "fail",
                    detail: `getActiveRelease().tournamentOrchestrator=${active.tournamentOrchestrator} ≠ deployed orchestrator=${orchAddr}`,
                });
                exitCode = 1;
            }

            // (b2) rec #4 (Codex round-3, 2026-06-13) — getActiveRelease() binds
            //   the FULL system-address set, not just the orchestrator. A swapped
            //   NON-orchestrator system contract (registry says X, runtime env uses
            //   Y) passes check (b) yet wires the agent to an address the canonical
            //   release does not recognize. Compare EVERY registry-bound system
            //   address against the env it was synced from. Skip a field when the
            //   registry value is zero (unbound) or the env key is absent — those
            //   are not drift (don't false-fail a partial/optional binding).
            {
                const reg = active as unknown as Record<string, string | undefined>;
                const REGISTRY_SYSTEM_ENV: Array<[string, string]> = [
                    ["tableSystem", "POKER_TABLE_SYSTEM"],
                    ["betSystem", "POKER_BET_SYSTEM"],
                    ["dealSystem", "POKER_DEAL_SYSTEM"],
                    ["decryptSystem", "POKER_DECRYPT_SYSTEM"],
                    ["showdownSystem", "POKER_SHOWDOWN_SYSTEM"],
                    ["showdownInvoker", "POKER_SHOWDOWN_INVOKER"],
                    ["handFlowRouter", "POKER_HAND_FLOW_ROUTER"],
                    ["cardPointLookup", "POKER_CARD_POINT_LOOKUP"],
                    ["shuffleFirstVerifier", "SHUFFLE_FIRST_VERIFIER"],
                    ["shuffleMidVerifier", "SHUFFLE_MID_VERIFIER"],
                    ["shuffleLastVerifier", "SHUFFLE_LAST_VERIFIER"],
                    ["deckCommitVerifier", "DECK_COMMIT_VERIFIER"],
                    ["decryptVerifier", "DECRYPT_VERIFIER"],
                ];
                const ZERO_ADDR = "0x0000000000000000000000000000000000000000";
                let compared = 0;
                let mismatched = 0;
                for (const [field, envKey] of REGISTRY_SYSTEM_ENV) {
                    const onReg = (reg[field] ?? "").toLowerCase();
                    const onEnv = (envValues[envKey] ?? "").toLowerCase();
                    if (!/^0x[a-f0-9]{40}$/.test(onReg) || onReg === ZERO_ADDR) continue; // unbound in registry
                    if (!/^0x[a-f0-9]{40}$/.test(onEnv)) continue; // not in runtime env
                    compared++;
                    if (onReg !== onEnv) {
                        mismatched++;
                        checks.push({
                            name: `versioning:active-release:${field}`,
                            status: "fail",
                            detail:
                                `getActiveRelease().${field}=${reg[field]} ≠ env ${envKey}=${envValues[envKey]} — ` +
                                `registry-bound system address drifted from the runtime env`,
                        });
                        exitCode = 1;
                    }
                }
                if (compared > 0 && mismatched === 0) {
                    checks.push({
                        name: "versioning:active-release:systems",
                        status: "ok",
                        detail: `all ${compared} registry-bound system addresses == runtime env (no drift)`,
                    });
                }
            }

            // (c) HIGH-B (2026-05-30) — the BOUND version's gate is actually OPEN.
            //   orch.protocolVersion() is IMMUTABLE; createTournament gates on
            //   isReadyForNewGames(protocolVersion). A later registerRelease can
            //   auto-deprecate the bound version → every createTournament reverts
            //   NewGamesDisabled while getActiveRelease() (the LATEST) STILL names
            //   this orchestrator. Check (b) alone reports GREEN on that dead gate.
            //   Assert: (1) the orchestrator's bound version == the active
            //   release's version, and (2) isReadyForNewGames(boundVersion)==true.
            //
            //   Correct multi-pass deploy ordering: register the NEW release
            //   FIRST (which may auto-deprecate the prior active version), THEN
            //   deploy/bind the orchestrator to that NEW version — never leave an
            //   orchestrator bound to a version a subsequent registerRelease has
            //   already moved out of the Active state.
            const boundVersion = (await withReadRetry("versioning:bound.protocolVersion", () => client.readContract({
                address: orchAddr,
                abi: ORCH_ABI,
                functionName: "protocolVersion",
            }))) as bigint;
            if (boundVersion !== active.version) {
                checks.push({
                    name: "versioning:bound-version",
                    status: "fail",
                    detail: `orch.protocolVersion()=${boundVersion} ≠ getActiveRelease().version=${active.version} — orchestrator is bound to a non-active (deprecated/superseded) release; createTournament gate will revert NewGamesDisabled`,
                });
                exitCode = 1;
            } else {
                checks.push({
                    name: "versioning:bound-version",
                    status: "ok",
                    detail: `orch.protocolVersion()==getActiveRelease().version (v${boundVersion})`,
                });
            }

            const gateOpen = (await withReadRetry("versioning:isReadyForNewGames", () => client.readContract({
                address: expectedRegistry,
                abi: REGISTRY_ABI,
                functionName: "isReadyForNewGames",
                args: [boundVersion],
            }))) as boolean;
            if (gateOpen) {
                checks.push({
                    name: "versioning:gate-open",
                    status: "ok",
                    detail: `isReadyForNewGames(v${boundVersion})==true — createTournament gate is OPEN for the bound version`,
                });
            } else {
                checks.push({
                    name: "versioning:gate-open",
                    status: "fail",
                    detail: `isReadyForNewGames(v${boundVersion})==false — the bound version's gate is CLOSED (deprecated or disableNewGames); createTournament reverts NewGamesDisabled even though getActiveRelease() still names this orchestrator`,
                });
                exitCode = 1;
            }

            // (d) D2 §5a — FOUR-HASH local-recompute cross-check (BLOCKING). Doctor
            //   is the single command that proves: committed latest.json ⇄ on-chain
            //   release ⇄ orchestrator binding are all consistent. Each hash is
            //   recomputed LOCALLY via the SHARED release-hashes.ts / circuit-set-hash.ts
            //   (same bytes as deploy + boot-verify) and asserted == the active release.
            //   (1) latest.json.protocolRegistry == env POKER_PROTOCOL_REGISTRY
            const manifestRegistry = (manifest?.protocolRegistry || "").toLowerCase();
            if (manifestRegistry) {
                if (manifestRegistry === expectedRegistry.toLowerCase()) {
                    checks.push({ name: "versioning:manifest-registry", status: "ok", detail: "latest.json.protocolRegistry == env" });
                } else {
                    checks.push({
                        name: "versioning:manifest-registry",
                        status: "fail",
                        detail: `latest.json.protocolRegistry=${manifestRegistry} ≠ env POKER_PROTOCOL_REGISTRY=${expectedRegistry.toLowerCase()} — stale committed manifest`,
                    });
                    exitCode = 1;
                }
            } else {
                checks.push({
                    name: "versioning:manifest-registry",
                    status: "warn",
                    detail: "latest.json has no protocolRegistry field — run deploy-protocol-registry.ts --mode=registry-only",
                });
            }

            //   (2) recompute + cross-check the four release integrity hashes.
            const ARC_CHAIN_ID = chainId;
            // rank2 (deploy-hygiene audit 2026-06-13) — fall back to the release
            // semver recorded in latest.json so an unset PROTOCOL_VERSION_SEMVER no
            // longer silently disables the rulesetHash proof.
            const SEMVER = process.env.PROTOCOL_VERSION_SEMVER
                || manifest?.protocolRelease?.semver
                || manifest?.protocolVersion;
            const hashAssert = (label: string, local: Hex, onchain: Hex) => {
                if (local.toLowerCase() === onchain.toLowerCase()) {
                    checks.push({ name: `versioning:${label}`, status: "ok", detail: `local recompute == registered (${onchain.slice(0, 10)}…)` });
                } else {
                    checks.push({
                        name: `versioning:${label}`,
                        status: "fail",
                        detail: `local=${local.slice(0, 10)}… ≠ registered=${onchain.slice(0, 10)}… — committed artifacts drifted from the on-chain release`,
                    });
                    exitCode = 1;
                }
            };
            // rank2 (deploy-hygiene audit 2026-06-13) — POKER_PROTOCOL_REGISTRY is
            // SET here, so this deploy CLAIMS production/public. The four HC#11
            // release-integrity hashes are then MANDATORY proof: a recompute we
            // CANNOT perform must FAIL the gate, never drop to a benign WARN that
            // lets a drifted/unverifiable release pass doctor green. (Local/testnet
            // bootstrap with the registry UNSET took the warn branch far above and
            // never reaches this code.)
            try {
                if (manifest?.bytecodeHashes) {
                    hashAssert("bytecodeManifestHash", computeBytecodeManifestHash(manifest), active.bytecodeManifestHash);
                    hashAssert("verifierSetHash", computeVerifierSetHash(manifest), active.verifierSetHash);
                } else {
                    checks.push({ name: "versioning:bytecodeManifestHash", status: "fail", detail: "latest.json.bytecodeHashes missing — cannot recompute the bytecode/verifier integrity hashes for a registry-bound (production) deploy" });
                    exitCode = 1;
                }
                // circuitSetHash from the committed circuit-set-manifest.json.
                try {
                    hashAssert("circuitSetHash", computeLocalCircuitSetHash(), active.circuitSetHash);
                } catch (ce: any) {
                    checks.push({ name: "versioning:circuitSetHash", status: "fail", detail: `cannot recompute (registry-bound deploy → MANDATORY): ${ce.message?.split("\n")[0]} — build circuits or restore packages/circuits/build/circuit-set-manifest.json` });
                    exitCode = 1;
                }
                // rulesetHash from LIVE on-chain constant reads (needs the 5 system
                // addresses from env + the release semver to agree).
                const rsOk = envValues.POKER_ORCHESTRATOR && envValues.POKER_TABLE_SYSTEM &&
                    envValues.POKER_DEAL_SYSTEM && envValues.POKER_BET_SYSTEM && envValues.POKER_DECRYPT_SYSTEM;
                if (rsOk && SEMVER) {
                    const rcLive = await readContractConstants(client, {
                        tournamentOrchestrator: envValues.POKER_ORCHESTRATOR as Address,
                        tableSystem: envValues.POKER_TABLE_SYSTEM as Address,
                        dealSystem: envValues.POKER_DEAL_SYSTEM as Address,
                        betSystem: envValues.POKER_BET_SYSTEM as Address,
                        decryptSystem: envValues.POKER_DECRYPT_SYSTEM as Address,
                    });
                    hashAssert("rulesetHash", computeRulesetHash(rcLive, ARC_CHAIN_ID, SEMVER), active.rulesetHash);

                    // B1 (Codex gpt-5.6-sol 2026-07-16) — the bytecodeManifestHash key
                    // set (whether PointsRegistry is bound) is selected from the LOCAL
                    // manifest.config.freeMode, whereas rulesetHash binds the LIVE
                    // orchestrator.freeMode. If they disagree, a free-mode orchestrator
                    // could ship a paid-shaped manifest that OMITS PointsRegistry (a
                    // swapped/rogue ladder would then go undetected by the manifest).
                    // Hard-fail on the mismatch so manifest membership can never be
                    // paper-decoupled from what the contract actually is.
                    const liveFree = rcLive.freeMode;
                    const localFree = manifest?.config?.freeMode !== false; // absent/true ⇒ free
                    if (liveFree !== localFree) {
                        checks.push({
                            name: "versioning:freeMode-coherence",
                            status: "fail",
                            detail: `live orchestrator.freeMode=${liveFree} ≠ latest.json.config.freeMode=${manifest?.config?.freeMode} — bytecodeManifestHash key set is decoupled from reality (B1)`,
                        });
                        exitCode = 1;
                    } else {
                        checks.push({ name: "versioning:freeMode-coherence", status: "ok", detail: `freeMode=${liveFree} (live == manifest)` });
                    }
                    // B1 — in free mode the manifest MUST bind the SAME PointsRegistry the
                    // live orchestrator actually awards to. Verify orchestrator.pointsRegistry()
                    // == manifest.contracts.POKER_POINTS_REGISTRY (whose runtime bytecode hash
                    // the loop above already matched). Otherwise a deploy could bind ladder-A's
                    // bytecode+address in the manifest while wiring the orchestrator to ladder-B.
                    if (liveFree) {
                        try {
                            const livePR = (await client.readContract({
                                address: envValues.POKER_ORCHESTRATOR as Address,
                                abi: [{ type: "function", name: "pointsRegistry", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] }],
                                functionName: "pointsRegistry",
                            })) as Address;
                            const manPR = (manifest?.contracts?.POKER_POINTS_REGISTRY ?? "") as string;
                            if (!manPR || livePR.toLowerCase() !== manPR.toLowerCase()) {
                                checks.push({
                                    name: "versioning:pointsRegistry-binding",
                                    status: "fail",
                                    detail: `live orchestrator.pointsRegistry()=${livePR} ≠ manifest POKER_POINTS_REGISTRY=${manPR || "(absent)"} — the bytecode-verified ladder is NOT the one the orchestrator awards to (B1)`,
                                });
                                exitCode = 1;
                            } else {
                                // B1 round-2 (Codex gpt-5.6-sol 2026-07-17) — doctor's artifact
                                // compare deliberately MASKS immutable bytes, so a genuine
                                // PointsRegistry CLONE bound to the WRONG (registry, version) would
                                // pass the bytecode/address checks yet reject EVERY award at its
                                // canonical-writer gate → every finisher silently scores zero. Verify
                                // the ladder's on-chain immutables match the orchestrator's binding.
                                const IMM_ABI = [
                                    { type: "function", name: "protocolRegistry", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
                                    { type: "function", name: "protocolVersion", stateMutability: "view", inputs: [], outputs: [{ type: "uint64" }] },
                                ] as const;
                                const [prReg, prVer, orchVer2] = await Promise.all([
                                    client.readContract({ address: livePR, abi: IMM_ABI, functionName: "protocolRegistry" }) as Promise<Address>,
                                    client.readContract({ address: livePR, abi: IMM_ABI, functionName: "protocolVersion" }) as Promise<bigint>,
                                    client.readContract({ address: envValues.POKER_ORCHESTRATOR as Address, abi: IMM_ABI, functionName: "protocolVersion" }) as Promise<bigint>,
                                ]);
                                const wantReg = (envValues.POKER_PROTOCOL_REGISTRY ?? manifest?.protocolRegistry ?? "") as string;
                                if (wantReg && prReg.toLowerCase() !== wantReg.toLowerCase()) {
                                    checks.push({ name: "versioning:pointsRegistry-binding", status: "fail", detail: `PointsRegistry.protocolRegistry()=${prReg} ≠ POKER_PROTOCOL_REGISTRY=${wantReg} — ladder bound to a DIFFERENT registry; awards would revert (B1)` });
                                    exitCode = 1;
                                } else if (prVer !== orchVer2) {
                                    checks.push({ name: "versioning:pointsRegistry-binding", status: "fail", detail: `PointsRegistry.protocolVersion()=${prVer} ≠ orchestrator.protocolVersion()=${orchVer2} — ladder bound to the WRONG version; every award would revert at the canonical-writer gate → silent zero (B1)` });
                                    exitCode = 1;
                                } else {
                                    checks.push({ name: "versioning:pointsRegistry-binding", status: "ok", detail: `orchestrator.pointsRegistry()=${livePR.slice(0, 10)}… == manifest; ladder immutables (registry+version=${prVer}) match the orchestrator` });
                                }
                            }
                        } catch (pe: any) {
                            checks.push({ name: "versioning:pointsRegistry-binding", status: "fail", detail: `cannot read orchestrator.pointsRegistry()/immutables: ${pe.shortMessage ?? pe.message}` });
                            exitCode = 1;
                        }
                    }
                } else {
                    checks.push({
                        name: "versioning:rulesetHash",
                        status: "fail",
                        detail: `cannot recompute (registry-bound deploy → MANDATORY) — ${!SEMVER ? "no PROTOCOL_VERSION_SEMVER and latest.json has no protocolRelease.semver/protocolVersion" : "missing one of the 5 system address envs (POKER_ORCHESTRATOR/TABLE/DEAL/BET/DECRYPT)"}`,
                    });
                    exitCode = 1;
                }
            } catch (he: any) {
                checks.push({ name: "versioning:hash-cross-check", status: "fail", detail: `hash recompute failed: ${he.shortMessage ?? he.message}` });
                exitCode = 1;
            }

            // rank8 (deploy-hygiene audit 2026-06-13) — runtime version-triplet drift.
            // doctor already matches the contract ADDRESSES (match:* above); this
            // catches a STALE version identity in the live .env — the exact v6 trap
            // where the runtime env still said v5 while latest.json / on-chain said
            // v6. Compared against the committed latest.json.protocolRelease (single
            // source of truth). Drift-only: an UNSET key is fine for a play-only
            // clone; only a PRESENT-but-wrong value (the actual footgun) FAILS.
            const rel = manifest?.protocolRelease;
            if (rel && Number.isInteger(rel.version)) {
                const versionPairs: Array<[string, string | undefined, string]> = [
                    ["POKER_PROTOCOL_VERSION_UINT", process.env.POKER_PROTOCOL_VERSION_UINT, String(rel.version)],
                    ["PROTOCOL_VERSION_SEMVER", process.env.PROTOCOL_VERSION_SEMVER, String(rel.semver ?? manifest?.protocolVersion ?? "")],
                ];
                for (const [key, got, want] of versionPairs) {
                    const g = (got ?? "").trim();
                    if (!want || !g) continue; // unset = fine for a clone; only a STALE value is the trap
                    if (g === want) {
                        checks.push({ name: `version-env:${key}`, status: "ok", detail: `env == latest.json (${want})` });
                    } else {
                        checks.push({
                            name: `version-env:${key}`,
                            status: "fail",
                            detail: `env=${g} ≠ latest.json.protocolRelease=${want} — STALE runtime env (run \`pnpm --filter @agenticzk/agent-runner sync:runtime-env\`)`,
                        });
                        exitCode = 1;
                    }
                }
            }
        } catch (e: any) {
            checks.push({
                name: "versioning:gate",
                status: "fail",
                detail: `registry/orchestrator read failed: ${e.shortMessage ?? e.message}`,
            });
            exitCode = 1;
        }
    }

    // ─── 4. circuit-set-manifest.json ─────────────────────────────────────
    const circuitManifestPath = path.resolve(REPO_ROOT, "packages/circuits/build/circuit-set-manifest.json");
    if (!fs.existsSync(circuitManifestPath)) {
        checks.push({
            name: "circuits:manifest",
            status: "warn",
            detail: "circuit-set-manifest.json yok — generate-manifest.mjs koştur",
        });
    } else {
        try {
            const cm = JSON.parse(fs.readFileSync(circuitManifestPath, "utf8"));
            const presentZkeys = (cm.circuits ?? []).filter((c: any) => c?.zkey?.sha256).length;
            const total = (cm.circuits ?? []).length;
            // PER-CIRCUIT ptau (provenance honesty 2026-06-08) — every circuit
            // must carry its own ptau hash, and the distinct ptaus must all be
            // present (replaces the old single top-level cm.ptau check).
            const ptauOk =
                total > 0 &&
                (cm.circuits ?? []).every((c: any) => c?.ptau?.sha256) &&
                (cm.ptaus ?? []).length > 0 &&
                (cm.ptaus ?? []).every((p: any) => p?.sha256);
            const ceremonyOk = !!cm.ceremony?.transcriptHash;
            checks.push({
                name: "circuits:manifest",
                status: presentZkeys === total && ptauOk ? "ok" : "warn",
                detail: `circuits=${presentZkeys}/${total} ptau=${ptauOk ? "ok" : "missing"} ceremony=${
                    ceremonyOk ? "multi-party" : "single-party/testnet"
                }`,
            });
            if (!ceremonyOk) {
                checks.push({
                    name: "circuits:ceremony",
                    status: "warn",
                    detail: "MAINNET öncesi ≥10 katılımcı ceremony şart (docs/CEREMONY_OUTREACH.md)",
                });
            }
        } catch (e: any) {
            checks.push({ name: "circuits:manifest", status: "fail", detail: `parse error: ${e.message}` });
            exitCode = 1;
        }
    }

    // ─── 5. (opsiyonel) USDC bakiye bilgisi ───────────────────────────────
    const agentAddr = process.env.AGENT_ADDRESS as Address | undefined;
    if (agentAddr && /^0x[a-fA-F0-9]{40}$/.test(agentAddr)) {
        try {
            // Native balance (Arc'ta USDC native gas, 18 dec).
            const bal = await client.getBalance({ address: agentAddr });
            checks.push({
                name: "balance:native",
                status: bal > 0n ? "ok" : "warn",
                detail: `${formatUnits(bal, 18)} USDC (native, 18-dec view)`,
            });
        } catch (e: any) {
            checks.push({ name: "balance:native", status: "warn", detail: `eth_getBalance error: ${e.message}` });
        }
    }

    // ─── Rapor ─────────────────────────────────────────────────────────────
    console.log("\n=== AgenticZK — Agent Doctor ===\n");
    const maxName = Math.max(...checks.map((c) => c.name.length));
    for (const c of checks) {
        console.log(`${symbol(c.status)}  ${c.name.padEnd(maxName)}   ${c.detail}`);
    }
    const fails = checks.filter((c) => c.status === "fail").length;
    const warns = checks.filter((c) => c.status === "warn").length;
    const oks = checks.filter((c) => c.status === "ok").length;
    console.log(`\nsummary: ok=${oks} warn=${warns} fail=${fails}`);
    if (fails > 0) console.log("\nDoctor: FAIL — yukarıdaki ✗ kalemleri çöz, sonra agent boot dene.");
    else if (warns > 0) console.log("\nDoctor: WARN — kritik değil ama bak.");
    else console.log("\nDoctor: GREEN — agent boot için hazır.");
    process.exit(exitCode);
}

main().catch((e) => {
    console.error("[doctor] FATAL:", e);
    process.exit(1);
});
