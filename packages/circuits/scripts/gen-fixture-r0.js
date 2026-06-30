// MS-6 adversarial fixture — r=0 ElGamal bypass.
//
// Audit P3 soundness check: a malicious shuffler picks re-encryption
// randomness r=0 for one or more cards. The output ciphertext is then
// (inputC1 + 0*G, inputC2 + 0*pk) == (inputC1, inputC2) — no actual
// re-encryption happens. Anyone who saw the original ciphertext can
// trivially link it to its post-shuffle slot, defeating mental poker
// privacy.
//
// Expected ZK behavior: the shuffle circuit MUST reject this witness
// (either via a non-zero range constraint on r[i], or by binding the
// re-encryption blinding factor to a non-trivial commitment). If it
// accepts, the audit finding is confirmed and Faz 2 MS-4 must add a
// `Num2Bits + IsZero === 0` constraint per `r[i]`.
//
// Run:   node scripts/gen-fixture-r0.js [N] [outputPath] [zeroCount]
//   N           deck size (default 4)
//   outputPath  default build/fixture_r0_input.json
//   zeroCount   how many slots to zero out (default 1; max N).
//               Slot indices zeroed: 0..zeroCount-1.

// 2026-05-08: vendored babyjub.mjs (was: require('circomlibjs')) — drops elliptic GHSA-848j-6mx2-7j84 chain.
import buildBabyjub from '../vendor/babyjub.mjs';
import fs from 'fs';

const N = parseInt(process.argv[2] || '4', 10);
const OUT_PATH = process.argv[3] || `build/fixture_r0_n${N}_input.json`;
const ZERO_COUNT = parseInt(process.argv[4] || '1', 10);

if (ZERO_COUNT < 1 || ZERO_COUNT > N) {
    throw new Error(`zeroCount must be in [1, ${N}], got ${ZERO_COUNT}`);
}

(async () => {
    const bj = await buildBabyjub();
    const F  = bj.F;
    const G  = bj.Base8;
    const subOrder = bj.subOrder;

    // Same deterministic sk/pk as gen-shuffle-encrypt-input.js so the
    // witness can be diff'd against the happy-path one trivially.
    const sk = 1111111111111111111111111111111111111111111111111111111n % subOrder;
    const pk = bj.mulPointEscalar(G, sk);

    const rInit = [];
    const r     = [];
    const base  = 222222222222222222222222222222222222222222222222222222n;
    for (let i = 0; i < N; i++) {
        rInit.push((base + BigInt(i) * 97n) % subOrder);
        // ADVERSARIAL: zero out r[i] for the first ZERO_COUNT slots.
        if (i < ZERO_COUNT) {
            r.push(0n);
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
        if (r[i] === 0n) {
            // r=0: skip the addPoint (adding identity is a no-op anyway).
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
    console.log(`Wrote ${OUT_PATH} (N=${N}, zeroCount=${ZERO_COUNT})`);
    console.log('  ⚠ ADVERSARIAL: r=0 for slots 0..' + (ZERO_COUNT - 1));
    console.log('  Expected: snarkjs witness OR prove must reject.');
})();
