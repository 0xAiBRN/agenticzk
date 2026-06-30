// generate-manifest.mjs — Codex 2026-05-28 versioning_futureproof raporu,
// non-invasive paket 2/3. Build artifact'larının kanonik hash manifest'ini
// yazar. Çıktı: packages/circuits/build/circuit-set-manifest.json
//
// Amaç: agent / MCP / Doctor komutu local ZK artifact'larının deploy edilen
// verifier kontratlarıyla bind kalmasını sağlamak. Ceremony sonrası zkey
// değişimi silent fail oluşturmaması için.
//
// Çalıştırma:
//   pnpm exec node packages/circuits/scripts/generate-manifest.mjs
//
// Bütünleyici: deploy-arc.ts (safeCircuitManifest) bu dosyayı okur ve
// `latest.json`'a embed eder.

import { createHash } from "node:crypto";
import { execSync } from "node:child_process";
import { readFileSync, existsSync, writeFileSync, statSync } from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const BUILD_DIR = resolve(__dirname, "../build");

const CIRCUIT_SET_ID = "zk-shuffle-v3-decrypt-v2-n52";

// PER-CIRCUIT Powers-of-Tau (provenance honesty — readiness HIGH 2026-06-07,
// Sahip "kökten çöz" 2026-06-08). The N=52 shuffle + deck_commit circuits are
// compiled with pot19 (2^19, compile-shuffle-encrypt.sh:36 N=52→POT=19 +
// compile-deck-commit.sh:29 POT=19); only the smaller elgamal_decrypt uses pot14
// (2^14, compile-decrypt.sh:19 POT=14). A SINGLE top-level pot14 was a FALSE
// provenance: a 2^14 ptau CANNOT produce a 2^19 zkey, so an auditor running
// `snarkjs zkey verify_from_init` against the recorded ptau would FAIL. Each
// circuit now records its OWN ptau and computeCircuitSetHash binds it per circuit.
const PTAU_SHUFFLE = "pot19_final.ptau"; // shuffle_first/mid/last_n52 + deck_commit_n52
const PTAU_DECRYPT = "pot14_final.ptau"; // elgamal_decrypt

// N=52 deck için aktif circuit'ler. Eski (n!=52) circuit'leri kapsam dışı.
const CIRCUITS = [
    {
        id: "shuffle_first_n52",
        r1cs: "shuffle_first_n52.r1cs",
        wasm: "shuffle_first_n52_js/shuffle_first_n52.wasm",
        zkey: "shuffle_first_n52_final.zkey",
        vk: "shuffle_first_n52_vk.json", // varsa
        ptau: PTAU_SHUFFLE,
    },
    {
        id: "shuffle_mid_n52",
        r1cs: "shuffle_mid_n52.r1cs",
        wasm: "shuffle_mid_n52_js/shuffle_mid_n52.wasm",
        zkey: "shuffle_mid_n52_final.zkey",
        vk: "shuffle_mid_n52_vk.json",
        ptau: PTAU_SHUFFLE,
    },
    {
        id: "shuffle_last_n52",
        r1cs: "shuffle_last_n52.r1cs",
        wasm: "shuffle_last_n52_js/shuffle_last_n52.wasm",
        zkey: "shuffle_last_n52_final.zkey",
        vk: "shuffle_last_n52_vk.json",
        ptau: PTAU_SHUFFLE,
    },
    {
        id: "deck_commit_n52",
        r1cs: "deck_commit_n52.r1cs",
        wasm: "deck_commit_n52_js/deck_commit_n52.wasm",
        zkey: "deck_commit_n52_final.zkey",
        vk: "deck_commit_n52_vk.json",
        ptau: PTAU_SHUFFLE,
    },
    {
        id: "elgamal_decrypt",
        r1cs: "elgamal_decrypt.r1cs",
        wasm: "elgamal_decrypt_js/elgamal_decrypt.wasm",
        zkey: "elgamal_decrypt_final.zkey",
        vk: "elgamal_decrypt_vk.json",
        ptau: PTAU_DECRYPT,
    },
];

// Hash each distinct ptau once (pot19_final.ptau is ~604 MB — don't re-read it
// for every circuit that shares it).
const _ptauCache = new Map();
function ptauInfo(name) {
    if (!_ptauCache.has(name)) {
        const p = resolve(BUILD_DIR, name);
        _ptauCache.set(name, { path: name, sha256: hashFile(p), bytes: fileSize(p) });
    }
    return _ptauCache.get(name);
}

function hashFile(p) {
    if (!existsSync(p)) return null;
    const buf = readFileSync(p);
    return "0x" + createHash("sha256").update(buf).digest("hex");
}

function fileSize(p) {
    try {
        return statSync(p).size;
    } catch {
        return null;
    }
}

function safeCmd(cmd) {
    try {
        return execSync(cmd, { encoding: "utf8" }).trim();
    } catch {
        return null;
    }
}

function safeVersion(cmd) {
    return safeCmd(cmd);
}

function manifest() {
    const ts = new Date().toISOString();
    const gitCommit = safeCmd("git rev-parse HEAD");
    const gitDirty = (() => {
        const s = safeCmd("git status --porcelain");
        return s === null ? null : s.length > 0;
    })();
    const circomVersion = safeVersion("circom --version") ?? null;
    const snarkjsVersion = (() => {
        try {
            const pkg = JSON.parse(readFileSync(resolve(__dirname, "../node_modules/snarkjs/package.json"), "utf8"));
            return pkg.version;
        } catch {
            // Workspace fallback
            try {
                const pkg = JSON.parse(
                    readFileSync(resolve(__dirname, "../../../node_modules/snarkjs/package.json"), "utf8"),
                );
                return pkg.version;
            } catch {
                return null;
            }
        }
    })();

    const circuits = CIRCUITS.map((c) => {
        const r1csPath = resolve(BUILD_DIR, c.r1cs);
        const wasmPath = resolve(BUILD_DIR, c.wasm);
        const zkeyPath = resolve(BUILD_DIR, c.zkey);
        const vkPath = resolve(BUILD_DIR, c.vk);
        return {
            id: c.id,
            r1cs: { path: c.r1cs, sha256: hashFile(r1csPath), bytes: fileSize(r1csPath) },
            wasm: { path: c.wasm, sha256: hashFile(wasmPath), bytes: fileSize(wasmPath) },
            zkey: { path: c.zkey, sha256: hashFile(zkeyPath), bytes: fileSize(zkeyPath) },
            vk: { path: c.vk, sha256: hashFile(vkPath), bytes: fileSize(vkPath) },
            ptau: ptauInfo(c.ptau),
        };
    });
    // Distinct ptaus across the set (info; the circuit-set hash binds per-circuit).
    const ptaus = [...new Set(CIRCUITS.map((c) => c.ptau))].map(ptauInfo);

    return {
        circuitSetId: CIRCUIT_SET_ID,
        generatedAt: ts,
        gitCommit,
        gitDirty,
        ceremony: {
            // Single-party testnet ceremony (mainnet ≥10 katılımcı ZORUNLU —
            // docs/CEREMONY_OUTREACH.md). Mainnet öncesi transcript hash burada
            // dolacak; bugün null.
            transcriptHash: null,
            multiParty: false,
            participantCount: 1,
            note: "single-party testnet ceremony — mainnet requires multi-party",
        },
        toolchain: {
            circomVersion,
            snarkjsVersion,
        },
        ptaus,
        circuits,
    };
}

function main() {
    const m = manifest();
    const outPath = resolve(BUILD_DIR, "circuit-set-manifest.json");
    writeFileSync(outPath, JSON.stringify(m, null, 2));
    const present = m.circuits.filter((c) => c.zkey.sha256 !== null).length;
    console.log(`[manifest] wrote ${outPath}`);
    const ptausOk = m.ptaus.every((p) => p.sha256) ? "ok" : "missing";
    console.log(
        `[manifest] circuitSetId=${m.circuitSetId} circuits=${present}/${m.circuits.length} ` +
            `ptaus=[${m.ptaus.map((p) => p.path).join(",")}]=${ptausOk}`,
    );
    if (m.ceremony.transcriptHash === null) {
        console.log("[manifest] WARN: ceremony.transcriptHash is null — mainnet'e geçişten önce ceremony şart");
    }
}

main();
