// MS-6 adversarial fixture — identity permutation.
//
// Audit P3 soundness check: a malicious shuffler picks σ = identity
// (positions[i] = i for all i). The cards stay in their original
// slots; the shuffle is purely cosmetic (re-encryption may still
// happen with valid r[i] values to mask the no-op). Without a
// permutation-non-trivial constraint, downstream agents accept the
// "shuffled" deck and the order is publicly known — an attacker who
// observed the seed deck can read every hole-card slot.
//
// Expected ZK behavior: the shuffle circuit MUST reject identity
// permutation. Two possible mitigations:
//   (a) Constrain Σ positions[i] - Σ i == 0 won't work (identity satisfies);
//       need at least one positions[i] != i, expressible via a
//       "sum-of-(positions[i] == i)" check < N.
//   (b) Compose multiple agents' shuffles so identity by one is masked
//       by the others (B3.7 design intent — each agent ADDS entropy).
//
// Run:   node scripts/gen-fixture-identity-perm.js [N] [outputPath]

// 2026-05-08: vendored babyjub.mjs (was: require('circomlibjs')) — drops elliptic GHSA-848j-6mx2-7j84 chain.
import buildBabyjub from '../vendor/babyjub.mjs';
import fs from 'fs';

const N = parseInt(process.argv[2] || '4', 10);
const OUT_PATH = process.argv[3] || `build/fixture_identity_perm_n${N}_input.json`;

(async () => {
    const bj = await buildBabyjub();
    const F  = bj.F;
    const G  = bj.Base8;
    const subOrder = bj.subOrder;

    const sk = 1111111111111111111111111111111111111111111111111111111n % subOrder;
    const pk = bj.mulPointEscalar(G, sk);

    const rInit = [];
    const r     = [];
    const base  = 222222222222222222222222222222222222222222222222222222n;
    for (let i = 0; i < N; i++) {
        rInit.push((base + BigInt(i) * 97n) % subOrder);
        // Valid (non-zero) re-encryption blinding — only the permutation
        // is degenerate. This isolates the soundness check.
        r.push((base * 3n + BigInt(i) * 101n) % subOrder);
    }

    const m = [];
    for (let i = 0; i < N; i++) m.push(bj.mulPointEscalar(G, BigInt(i + 1)));

    const inputC1 = [];
    const inputC2 = [];
    for (let i = 0; i < N; i++) {
        const c1 = bj.mulPointEscalar(G, rInit[i]);
        const rpk = bj.mulPointEscalar(pk, rInit[i]);
        const c2 = bj.addPoint(m[i], rpk);
        inputC1.push(c1);
        inputC2.push(c2);
    }

    // ADVERSARIAL: identity permutation.
    const positions = Array.from({ length: N }, (_, i) => i);
    const invPositions = positions.slice();

    const outputC1 = [];
    const outputC2 = [];
    for (let i = 0; i < N; i++) {
        const src = positions[i]; // == i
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
    console.log('  ⚠ ADVERSARIAL: identity permutation σ = (0,1,...,N-1)');
    console.log('  Expected: ZK circuit (or composition of N agents) must reject.');
})();
