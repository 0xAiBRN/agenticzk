// circuit-set-hash.ts — SINGLE canonical circuit-set-hash algorithm
// (pre-mainnet hard audit 2026-05-30, DESIGN 4 / D6-01 + D6-02, MUST-FIX #8).
//
// This is the ONE source of truth for the keccak chain over the ZK circuit-set
// manifest. It is imported by BOTH:
//   - scripts/deploy-protocol-registry.ts  (registration time — computes the
//     circuitSetHash that gets bound into the on-chain ProtocolRelease)
//   - src/registry-verify.ts               (agent boot time — recomputes the
//     local hash and compares it to the registered Active release)
//
// If these two ever computed the hash differently, EVERY honest agent would
// fail boot-verify with a false-positive mismatch. Extracting the algorithm
// here makes algorithm-drift impossible (MUST-FIX #8 / MEDIUM D4 finding).
//
// Both callers MUST read the SAME manifest source. The canonical source is the
// committed standalone file `packages/circuits/build/circuit-set-manifest.json`
// (the file that ships with a repo clone). Resolution is centralised in
// `resolveCircuitManifestPath()` with a `CIRCUIT_MANIFEST_PATH` env override.
//
// HONEST SINGLE-PARTY MARKING (DESIGN 4 / F): the manifest carries
// `ceremony.multiParty === false` + `ceremony.transcriptHash === null`. The
// hash binds only the binary sha256 chain (ptau + per-circuit r1cs/wasm/zkey);
// the ceremony block is metadata surfaced by `readCeremonyMarker()` so no
// consumer can silently assume a multi-party trusted setup.

import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { keccak256, concat, toHex, type Hex } from "viem";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

/** Repo root, two levels up from packages/agent-runner/src. */
const REPO_ROOT = path.resolve(__dirname, "../../..");

/** Default committed manifest location — ships with a repo clone. */
export const DEFAULT_CIRCUIT_MANIFEST_PATH = path.resolve(
  REPO_ROOT,
  "packages/circuits/build/circuit-set-manifest.json",
);

/**
 * Resolve the circuit-set manifest path. Both the deploy script and the agent
 * boot-verify call this so they read the SAME bytes. `CIRCUIT_MANIFEST_PATH`
 * env overrides the build-dir default (e.g. a clone-and-play bundle that ships
 * the manifest alongside the zkeys). An explicit `override` arg wins over env.
 */
export function resolveCircuitManifestPath(
  override?: string,
  env: Record<string, string | undefined> = process.env,
): string {
  if (override && override.length > 0) return path.resolve(override);
  const fromEnv = env.CIRCUIT_MANIFEST_PATH;
  if (fromEnv && fromEnv.length > 0) return path.resolve(fromEnv);
  return DEFAULT_CIRCUIT_MANIFEST_PATH;
}

/** The parsed circuit-set-manifest.json shape we depend on (partial). */
export interface CircuitManifest {
  circuitSetId: string;
  /** Per-PROVENANCE-honesty (2026-06-08): the set's distinct Powers-of-Tau, for
   *  display only — the canonical hash binds the PER-CIRCUIT ptau below. */
  ptaus?: Array<{ path?: string; sha256?: string | null }>;
  circuits?: Array<{
    id: string;
    r1cs?: { sha256?: string | null };
    wasm?: { sha256?: string | null };
    zkey?: { sha256?: string | null };
    vk?: { sha256?: string | null };
    /** The ptau this specific circuit was compiled against (pot19 for the N=52
     *  shuffle/deck, pot14 for elgamal_decrypt). Bound into the hash. */
    ptau?: { sha256?: string | null };
  }>;
  ceremony?: {
    multiParty?: boolean;
    transcriptHash?: string | null;
    participantCount?: number;
    note?: string;
  };
}

/**
 * Load + parse the manifest. HARD-FAILS (throws) if the file is absent — never
 * a label/empty fallback (D6-01: "any missing required input => HARD-FAIL").
 */
export function loadCircuitManifest(manifestPath: string): CircuitManifest {
  if (!fs.existsSync(manifestPath)) {
    throw new Error(
      `[circuit-set-hash] circuit-set-manifest.json not found: ${manifestPath}\n` +
        `It ships committed with the repo for clone-and-play. If you rebuilt the circuits\n` +
        `locally, regenerate it with:  node packages/circuits/scripts/generate-manifest.mjs\n` +
        `Or set CIRCUIT_MANIFEST_PATH to the committed manifest for the active release.`,
    );
  }
  return JSON.parse(fs.readFileSync(manifestPath, "utf8")) as CircuitManifest;
}

/**
 * THE canonical circuit-set hash:
 *
 *   keccak256(concat([
 *     keccak256(utf8 circuitSetId),
 *     for each circuit IN MANIFEST ARRAY ORDER:
 *       keccak256(utf8 circuit.id), ptau.sha256, r1cs.sha256, wasm.sha256, zkey.sha256
 *   ]))
 *
 * - PER-CIRCUIT ptau (provenance honesty 2026-06-08): replaced the single
 *   top-level ptau so the binding reflects the TRUE ptau each circuit used
 *   (pot19 for the N=52 shuffle/deck, pot14 for elgamal_decrypt).
 *
 * - Array order (NOT object-key order) is the canonical ordering, so a JSON
 *   re-serialisation that reorders object keys does NOT change the hash, but a
 *   reordered `circuits[]` array WOULD (intentional — the set is ordered).
 * - `vk.sha256` is `null` in the real manifest and is INTENTIONALLY EXCLUDED.
 * - Every required sha256 is validated `0x`+64-hex; a missing/garbage value
 *   throws (HARD-FAIL, no fallback) so the bound hash always reflects real
 *   artifacts.
 */
export function computeCircuitSetHash(cm: CircuitManifest): Hex {
  const need = (label: string, v: unknown): Hex => {
    if (typeof v !== "string" || !/^0x[0-9a-f]{64}$/i.test(v)) {
      throw new Error(
        `[circuit-set-hash] missing/invalid sha256: ${label} = ${String(v)} ` +
          `(rebuild circuits + regenerate the manifest)`,
      );
    }
    return v as Hex;
  };

  if (typeof cm.circuitSetId !== "string" || cm.circuitSetId.length === 0) {
    throw new Error("[circuit-set-hash] circuit-set-manifest.json circuitSetId missing");
  }
  if (!Array.isArray(cm.circuits) || cm.circuits.length === 0) {
    throw new Error("[circuit-set-hash] circuit-set-manifest.json circuits[] empty");
  }

  const pieces: Hex[] = [];
  pieces.push(keccak256(toHex(cm.circuitSetId)));
  for (const c of cm.circuits) {
    if (typeof c.id !== "string" || c.id.length === 0) {
      throw new Error("[circuit-set-hash] a circuit entry is missing its id");
    }
    pieces.push(keccak256(toHex(String(c.id))));
    // PER-CIRCUIT ptau (provenance honesty 2026-06-08) — binds each circuit to
    // the ACTUAL Powers-of-Tau it was compiled with (pot19 shuffle/deck, pot14
    // decrypt), so the recorded provenance can't lie about a 2^14 ptau producing
    // a 2^19 zkey. Replaces the old single top-level ptau in the binding.
    pieces.push(need(`${c.id}.ptau`, c.ptau?.sha256));
    pieces.push(need(`${c.id}.r1cs`, c.r1cs?.sha256));
    pieces.push(need(`${c.id}.wasm`, c.wasm?.sha256));
    pieces.push(need(`${c.id}.zkey`, c.zkey?.sha256));
  }
  return keccak256(concat(pieces));
}

/**
 * Convenience: resolve path -> load -> hash. Used by registry-verify boot.
 */
export function computeLocalCircuitSetHash(manifestPath?: string): Hex {
  const resolved = resolveCircuitManifestPath(manifestPath);
  return computeCircuitSetHash(loadCircuitManifest(resolved));
}

/**
 * Surface the ceremony marker so callers can assert + log single-party honesty
 * (DESIGN 4 / F). Returns the multiParty flag, transcriptHash, and note.
 * Defaults to single-party-unknown when the block is absent (and the caller
 * should treat absence as "NOT proven multi-party").
 */
export function readCeremonyMarker(cm: CircuitManifest): {
  multiParty: boolean;
  transcriptHash: string | null;
  participantCount: number | null;
  note: string | null;
} {
  const c = cm.ceremony ?? {};
  return {
    multiParty: c.multiParty === true,
    transcriptHash: c.transcriptHash ?? null,
    participantCount: typeof c.participantCount === "number" ? c.participantCount : null,
    note: typeof c.note === "string" ? c.note : null,
  };
}
