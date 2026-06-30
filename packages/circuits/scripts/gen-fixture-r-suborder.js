// Finding-1 adversarial fixture — r = k * subgroup order (sub-order bypass).
//
// Pre-mainnet audit 2026-05-21: the G13/MS-4 fix only forced r != 0. But the
// BabyJub subgroup has order
//   l = 2736030358979909402780800718157159386076813972158567259200215660948447373041
// and for any subgroup point P, (k*l)*P = identity. So r in {l, 2l, 3l, 4l, 5l}
// (all of which fit in the old Num2Bits(253) range) make r*G = r*pk = identity
// — the re-encryption is a no-op, output ciphertext == input ciphertext, and a
// malicious shuffler links cards across the round while still proving a
// "valid" shuffle.
//
// Expected ZK behavior AFTER the fix: scalar_range.circom's CanonicalScalar
// enforces 0 < r < l, so witness generation MUST reject any r >= l. Before the
// fix the witness generates successfully (Codex PoC confirmed this).
//
// Run:   node scripts/gen-fixture-r-suborder.js [N] [outputPath] [mult]
//   N           deck size (default 4)
//   outputPath  default build/fixture_rsub_n${N}_input.json
//   mult        r[0] = mult * subgroupOrder (default 1 → r=l; 2 → r=2l ...)

// 2026-05-08: vendored babyjub.mjs (was: require('circomlibjs')) — drops elliptic GHSA-848j-6mx2-7j84 chain.
import buildBabyjub from '../vendor/babyjub.mjs';
import fs from 'fs';

const N = parseInt(process.argv[2] || '4', 10);
const MULT = BigInt(process.argv[4] || '1');
const OUT_PATH = process.argv[3] || `build/fixture_rsub_n${N}_input.json`;

if (MULT < 1n) {
    throw new Error(`mult must be >= 1, got ${MULT}`);
}

(async () => {
    const bj = await buildBabyjub();
    const F  = bj.F;
    const G  = bj.Base8;
    const subOrder = bj.subOrder;

    // ADVERSARIAL re-encryption scalar for slot 0: a multiple of the subgroup
    // order. (mult*l)*G == identity, so it is a no-op re-encryption — exactly
    // the r=0 attack, just disguised as a non-zero scalar.
    const badR = MULT * subOrder;

    // Same deterministic sk/pk as gen-shuffle-encrypt-input.js.
    const sk = 1111111111111111111111111111111111111111111111111111111n % subOrder;
    const pk = bj.mulPointEscalar(G, sk);

    const rInit = [];
    const r     = [];
    const base  = 222222222222222222222222222222222222222222222222222222n;
    for (let i = 0; i < N; i++) {
        rInit.push((base + BigInt(i) * 97n) % subOrder);
        // ADVERSARIAL: slot 0 uses r = mult*l; the rest are honest scalars.
        if (i === 0) {
            r.push(badR);
        } else {
            r.push((base * 3n + BigInt(i) * 101n) % subOrder);
        }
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

    let positions;
    if (N === 4) {
        positions = [2, 3, 0, 1];
    } else {
        positions = Array.from({ length: N }, (_, i) => (i + Math.floor(N / 2)) % N);
    }
    const invPositions = new Array(N);
    for (let i = 0; i < N; i++) invPositions[positions[i]] = i;

    const outputC1 = [];
    const outputC2 = [];
    for (let i = 0; i < N; i++) {
        const src = positions[i];
        if (r[i] % subOrder === 0n) {
            // r is a multiple of l → r*G = r*pk = identity → no-op re-encryption.
            outputC1.push(inputC1[src]);
            outputC2.push(inputC2[src]);
        } else {
            const rG  = bj.mulPointEscalar(G, r[i]);
            const rPk = bj.mulPointEscalar(pk, r[i]);
            outputC1.push(bj.addPoint(inputC1[src], rG));
            outputC2.push(bj.addPoint(inputC2[src], rPk));
        }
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
    console.log(`Wrote ${OUT_PATH} (N=${N}, r[0]=${MULT}*l = ${badR})`);
    console.log('  ⚠ ADVERSARIAL: r[0] is a multiple of the subgroup order.');
    console.log('  Expected: snarkjs witness generation MUST reject (CanonicalScalar).');
})();
