// fetch-artifacts.ts — ZK proving-artifact fetcher (FIX-2, 2026-06-22).
//
// A fresh clone has the COMMITTED circuit-set-manifest.json but NOT the ~712MB of
// zkey+wasm proving artifacts (gitignored). Without them poker_shuffle_prove /
// poker_decrypt_* cannot run and the MCP throws at boot. This script downloads a
// checksummed release tarball and verifies every runtime artifact, FAIL-CLOSED,
// against the on-chain-bound manifest — so a stranger can clone-and-play.
//
// HC#11 integrity chain (no label/paper hashes):
//   (1) computeCircuitSetHash(committed manifest) === latest.json.circuitSetHash
//       — the manifest is the cryptographic pre-image of the on-chain
//       ProtocolRegistry circuitSetHash (proves the manifest is canonical).
//   (2) each downloaded zkey/wasm: actual sha256 === manifest's claimed sha256
//       — proves the bytes match the audited release. Any mismatch ABORTS and
//       nothing is moved into ZK_ARTIFACTS_DIR.
//
// Idempotent: if all artifacts are already present with matching sha256, it skips
// the download. Explicit (run `pnpm fetch:zk`) — NEVER auto-run on install/boot.
//
// NOTE: the release tarball upload is owner-gated (it makes the ~712MB
// single-party testnet zkey public). Until it is uploaded the download URL 404s;
// override with ZK_ARTIFACTS_URL or point ZK_ARTIFACTS_DIR at a copy you already
// have. The idempotent-skip path works today against a local build/ dir.

import "../src/load-env.js";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import {
  DEFAULT_CIRCUIT_MANIFEST_PATH,
  loadCircuitManifest,
  computeCircuitSetHash,
} from "../src/circuit-set-hash.js";

const REPO_ROOT = path.resolve(DEFAULT_CIRCUIT_MANIFEST_PATH, "../../../..");
const ZK_DIR = process.env.ZK_ARTIFACTS_DIR
  ? path.resolve(process.env.ZK_ARTIFACTS_DIR)
  : path.dirname(DEFAULT_CIRCUIT_MANIFEST_PATH); // packages/circuits/build
const CHAIN_ID = process.env.ARC_CHAIN_ID ?? "5042002";
const RELEASE_TAG = process.env.ZK_ARTIFACTS_TAG ?? "zk-artifacts-v0.6.5";
// Recommended host: the main repo (agenticzk), version-pinned tag (owner sets the
// final repo/tag at public-flip — Sahip decision). Override with ZK_ARTIFACTS_URL.
const DEFAULT_URL = `https://github.com/0xAiBRN/agenticzk/releases/download/${RELEASE_TAG}/${RELEASE_TAG}.tar.gz`;
const ARTIFACTS_URL = process.env.ZK_ARTIFACTS_URL ?? DEFAULT_URL;

function sha256File(p: string): string {
  const h = crypto.createHash("sha256");
  h.update(fs.readFileSync(p));
  return "0x" + h.digest("hex");
}

type Art = { rel: string; sha256: string };

/** The 10 RUNTIME artifacts (5 zkey + 5 wasm) from the manifest — r1cs/ptau are
 *  build-only and NOT shipped (prover.ts loads only wasm + zkey). */
function runtimeArtifacts(): Art[] {
  const manifest = loadCircuitManifest(
    fs.existsSync(path.join(ZK_DIR, "circuit-set-manifest.json"))
      ? path.join(ZK_DIR, "circuit-set-manifest.json")
      : DEFAULT_CIRCUIT_MANIFEST_PATH,
  );
  const circuits = (manifest.circuits ?? []) as Array<{
    id: string;
    wasm?: { path?: string; sha256?: string | null };
    zkey?: { path?: string; sha256?: string | null };
  }>;
  const out: Art[] = [];
  for (const c of circuits) {
    for (const a of [c.wasm, c.zkey]) {
      if (!a?.path || !a?.sha256) {
        throw new Error(`[fetch:zk] manifest circuit ${c.id} missing wasm/zkey path or sha256 — manifest corrupt`);
      }
      out.push({ rel: a.path, sha256: a.sha256 });
    }
  }
  return out;
}

/** Step (1): the committed manifest IS the on-chain circuitSetHash pre-image. */
function assertManifestIsCanonical(): string {
  const manifestPath = fs.existsSync(path.join(ZK_DIR, "circuit-set-manifest.json"))
    ? path.join(ZK_DIR, "circuit-set-manifest.json")
    : DEFAULT_CIRCUIT_MANIFEST_PATH;
  const computed = computeCircuitSetHash(loadCircuitManifest(manifestPath));
  const latestJson = path.join(REPO_ROOT, `packages/contracts/deployments/${CHAIN_ID}/latest.json`);
  if (!fs.existsSync(latestJson)) {
    throw new Error(`[fetch:zk] deployment manifest not found: ${latestJson}`);
  }
  // circuitSetHash lives under protocolRelease (the REGISTERED, on-chain-bound
  // value — the same one doctor.ts verifies), not at the top level.
  const lj = JSON.parse(fs.readFileSync(latestJson, "utf8"));
  const onChain = (lj.protocolRelease?.circuitSetHash ?? lj.circuitSetHash ?? "").toLowerCase();
  if (!onChain) {
    throw new Error(`[fetch:zk] latest.json has no protocolRelease.circuitSetHash — cannot verify (refusing).`);
  }
  if (computed.toLowerCase() !== onChain) {
    throw new Error(
      `[fetch:zk] FAIL-CLOSED: manifest circuitSetHash ${computed} != latest.json ${onChain}. ` +
        `The committed manifest is not the canonical (on-chain-bound) one — refusing to fetch.`,
    );
  }
  return computed;
}

function allPresentAndValid(arts: Art[]): boolean {
  for (const a of arts) {
    const p = path.join(ZK_DIR, a.rel);
    if (!fs.existsSync(p)) return false;
    if (sha256File(p).toLowerCase() !== a.sha256.toLowerCase()) return false;
  }
  return true;
}

async function download(url: string, dest: string): Promise<void> {
  process.stdout.write(`[fetch:zk] downloading ${url}\n`);
  const res = await fetch(url);
  if (!res.ok || !res.body) {
    throw new Error(
      `[fetch:zk] download failed: HTTP ${res.status} for ${url}. ` +
        `If the release is not uploaded yet (owner-gated), set ZK_ARTIFACTS_URL or copy the build/ dir manually.`,
    );
  }
  const buf = Buffer.from(await res.arrayBuffer());
  fs.writeFileSync(dest, buf);
}

async function main() {
  console.log("================================================================");
  console.log("  AgenticZK — fetch:zk (ZK proving artifacts, checksum-verified)");
  console.log("================================================================");
  console.log(`  ZK_ARTIFACTS_DIR : ${ZK_DIR}`);

  const circuitSetHash = assertManifestIsCanonical();
  console.log(`  circuitSetHash   : ${circuitSetHash} (matches latest.json / on-chain release)`);

  const arts = runtimeArtifacts();
  console.log(`  runtime artifacts: ${arts.length} (5 zkey + 5 wasm)`);

  if (allPresentAndValid(arts)) {
    console.log("  ✓ all artifacts present + sha256-verified — nothing to download (idempotent skip).");
    return;
  }

  // Download → temp → extract → per-file sha256 verify → verify-all-then-copy
  // (no partial install: every artifact is sha256-verified BEFORE any is copied
  // into place, so a corrupt/incomplete download never lands a half set).
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "agenticzk-zk-"));
  try {
    const tarball = path.join(tmp, "artifacts.tar.gz");
    await download(ARTIFACTS_URL, tarball);
    process.stdout.write("[fetch:zk] extracting…\n");
    execFileSync("tar", ["-xzf", tarball, "-C", tmp], { stdio: "inherit" });

    // The tarball roots at the build/ contents (the artifact rel paths). Verify
    // every runtime artifact against the manifest BEFORE moving anything in.
    for (const a of arts) {
      const src = path.join(tmp, a.rel);
      if (!fs.existsSync(src)) {
        throw new Error(`[fetch:zk] FAIL-CLOSED: tarball missing ${a.rel}`);
      }
      const got = sha256File(src);
      if (got.toLowerCase() !== a.sha256.toLowerCase()) {
        throw new Error(
          `[fetch:zk] FAIL-CLOSED: sha256 mismatch for ${a.rel}\n  expected ${a.sha256}\n  got      ${got}\n` +
            "Refusing to install — the downloaded artifact is NOT the audited release.",
        );
      }
    }
    // All verified → copy into place (mkdir parents as needed). Verify-all-first
    // means we never copy a file unless the WHOLE set passed sha256.
    for (const a of arts) {
      const src = path.join(tmp, a.rel);
      const dst = path.join(ZK_DIR, a.rel);
      fs.mkdirSync(path.dirname(dst), { recursive: true });
      fs.copyFileSync(src, dst);
    }
    console.log(`  ✓ installed + sha256-verified ${arts.length} artifacts into ${ZK_DIR}`);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }

  if (!allPresentAndValid(arts)) {
    throw new Error("[fetch:zk] post-install verification failed — artifacts incomplete");
  }
  console.log("  ✓ done — poker_shuffle_prove / poker_decrypt_* are now runnable.");
}

main().catch((e) => {
  console.error((e as Error)?.message ?? e);
  process.exit(1);
});
