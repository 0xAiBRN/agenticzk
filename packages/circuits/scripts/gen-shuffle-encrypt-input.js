// Milestone 2 Stage 2b — generate encrypted-shuffle test vector.
//
// Produces build/shuffle_encrypt_input.json. Deterministic — same seeds, same
// output, so the proof/calldata are reproducible on Foundry re-runs.
//
// Pipeline:
//   1) Fix a single-party sk (mental-poker joint pk simplified to one party
//      for the primitive test; Stage 3 will compose N agents).
//   2) Encode cards 0..N-1 as plaintext points m_i = (i+1)*G (offset avoids
//      the curve identity).
//   3) Produce initial ciphertexts with per-card randomness r_init[i].
//   4) Pick a permutation σ (and its inverse).
//   5) Produce reshuffled, re-encrypted output ciphertexts with r[i].
//
// Run:  node scripts/gen-shuffle-encrypt-input.js [N] [outputPath]
//   N           deck size (default 4).
//   outputPath  file to write JSON witness input to
//               (default build/shuffle_encrypt_input.json).

// 2026-05-08: vendored babyjub.mjs (was: require('circomlibjs')) — drops elliptic GHSA-848j-6mx2-7j84 chain.
import buildBabyjub from '../vendor/babyjub.mjs';
import fs from 'fs';

const N = parseInt(process.argv[2] || '4', 10);
const OUT_PATH = process.argv[3] || 'build/shuffle_encrypt_input.json';

(async () => {
    const bj = await buildBabyjub();
    const F  = bj.F;
    const G  = bj.Base8;
    const subOrder = bj.subOrder;

    // Deterministic "randomness" for repeatability. Real-world these come from
    // each agent's local CSPRNG and never leave their machine.
    const sk = 1111111111111111111111111111111111111111111111111111111n % subOrder;
    const pk = bj.mulPointEscalar(G, sk);

    const rInit = [];  // initial encryption randomness
    const r     = [];  // re-encryption randomness
    const base  = 222222222222222222222222222222222222222222222222222222n;
    for (let i = 0; i < N; i++) {
        rInit.push((base + BigInt(i) * 97n) % subOrder);
        r.push((base * 3n + BigInt(i) * 101n) % subOrder);
    }

    // Cards as points: m_i = (i+1)*G
    const m = [];
    for (let i = 0; i < N; i++) m.push(bj.mulPointEscalar(G, BigInt(i + 1)));

    // Initial encryption
    const inputC1 = [];
    const inputC2 = [];
    for (let i = 0; i < N; i++) {
        const c1 = bj.mulPointEscalar(G, rInit[i]);
        const rpk = bj.mulPointEscalar(pk, rInit[i]);
        const c2 = bj.addPoint(m[i], rpk);
        inputC1.push(c1);
        inputC2.push(c2);
    }

    // A deterministic non-identity permutation for N=4:  (0,1,2,3) -> (2,3,0,1)
    //   output[0] = input[2], output[1] = input[3], output[2] = input[0], output[3] = input[1]
    // For N!=4 fall back to a rotation so the generator stays flexible.
    let positions;
    if (N === 4) {
        positions = [2, 3, 0, 1];
    } else {
        positions = Array.from({ length: N }, (_, i) => (i + Math.floor(N / 2)) % N);
    }
    const invPositions = new Array(N);
    for (let i = 0; i < N; i++) invPositions[positions[i]] = i;

    // Re-encrypt into output slots
    const outputC1 = [];
    const outputC2 = [];
    for (let i = 0; i < N; i++) {
        const src = positions[i];
        const rG  = bj.mulPointEscalar(G, r[i]);
        const rPk = bj.mulPointEscalar(pk, r[i]);
        outputC1.push(bj.addPoint(inputC1[src], rG));
        outputC2.push(bj.addPoint(inputC2[src], rPk));
    }

    const pt = (p) => [F.toString(p[0]), F.toString(p[1])];
    const input = {
        pk: pt(pk),
        inputC1: inputC1.map(pt),
        inputC2: inputC2.map(pt),
        outputC1: outputC1.map(pt),
        outputC2: outputC2.map(pt),
        positions: positions.map(String),
        invPositions: invPositions.map(String),
        r: r.map((x) => x.toString())
    };

    fs.writeFileSync(OUT_PATH, JSON.stringify(input, null, 2));
    console.log(`Wrote ${OUT_PATH} (N=${N})`);
    console.log('  permutation positions:', positions.join(','));
})();
