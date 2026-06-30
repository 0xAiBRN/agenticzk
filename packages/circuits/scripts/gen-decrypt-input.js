// Milestone 2 Stage 4 — generate partial-decryption test vector.
//
// Produces build/elgamal_decrypt_input.json (or N-suffixed path).
// The same sk is used as in the shuffle_encrypt generator so the deck
// produced there stays decryptable by this agent (MVT: single-agent joint pk).
//
// Run:  node scripts/gen-decrypt-input.js [N] [outputPath]
//   N           deck size (default 4). Permutation matches gen-shuffle-encrypt-input.js:
//                 N=4 → [2,3,0,1]; N≠4 → rotation by floor(N/2).
//   outputPath  output JSON (default build/elgamal_decrypt_input.json).
//
// Decrypts slot 0 of the shuffled deck. For N=4 the plaintext is m[2]=3*G;
// for general N it is m[positions[0]]=m[floor(N/2)].

// 2026-05-08: vendored babyjub.mjs (was: require('circomlibjs')) — drops elliptic GHSA-848j-6mx2-7j84 chain.
import buildBabyjub from '../vendor/babyjub.mjs';
import fs from 'fs';

const N = parseInt(process.argv[2] || '4', 10);
const OUT_PATH = process.argv[3] || 'build/elgamal_decrypt_input.json';

(async () => {
    const bj = await buildBabyjub();
    const F  = bj.F;
    const G  = bj.Base8;
    const subOrder = bj.subOrder;

    // Same fixed sk as shuffle_encrypt generator — keeps deck decryptable.
    const sk = 1111111111111111111111111111111111111111111111111111111n % subOrder;
    const pk = bj.mulPointEscalar(G, sk);

    // Rebuild the shuffle_encrypt deck so we decrypt an actual post-shuffle cipher.
    const rInitBase = 222222222222222222222222222222222222222222222222222222n;
    const rBase     = rInitBase * 3n;
    const rInit = [], rShuf = [];
    for (let i = 0; i < N; i++) {
        rInit.push((rInitBase + BigInt(i) * 97n) % subOrder);
        rShuf.push((rBase + BigInt(i) * 101n) % subOrder);
    }
    const m = [];
    for (let i = 0; i < N; i++) m.push(bj.mulPointEscalar(G, BigInt(i + 1)));

    const inC1 = [], inC2 = [];
    for (let i = 0; i < N; i++) {
        inC1.push(bj.mulPointEscalar(G, rInit[i]));
        inC2.push(bj.addPoint(m[i], bj.mulPointEscalar(pk, rInit[i])));
    }
    // Permutation must match gen-shuffle-encrypt-input.js exactly so the
    // resulting deck is identical to what the on-chain DealSystem will hold.
    let positions;
    if (N === 4) {
        positions = [2, 3, 0, 1];
    } else {
        positions = Array.from({ length: N }, (_, i) => (i + Math.floor(N / 2)) % N);
    }
    const outC1 = [], outC2 = [];
    for (let i = 0; i < N; i++) {
        const src = positions[i];
        outC1.push(bj.addPoint(inC1[src], bj.mulPointEscalar(G, rShuf[i])));
        outC2.push(bj.addPoint(inC2[src], bj.mulPointEscalar(pk, rShuf[i])));
    }

    // Decrypt slot 0 of the shuffled deck.
    const TARGET = 0;
    const c1 = outC1[TARGET];
    const c2 = outC2[TARGET];
    const d  = bj.mulPointEscalar(c1, sk);

    // Sanity: m_expected = c2 - d
    const negD = [F.neg(d[0]), d[1]]; // BabyJub negation: -(x,y) = (-x, y)
    const mRec = bj.addPoint(c2, negD);
    const mExpected = m[positions[TARGET]];
    if (F.toString(mRec[0]) !== F.toString(mExpected[0]) ||
        F.toString(mRec[1]) !== F.toString(mExpected[1])) {
        throw new Error('decrypt sanity failed: c2 - d != expected plaintext');
    }

    const pt = (p) => [F.toString(p[0]), F.toString(p[1])];
    const input = {
        pk: pt(pk),
        c1: pt(c1),
        d:  pt(d),
        sk: sk.toString()
    };

    fs.writeFileSync(OUT_PATH, JSON.stringify(input, null, 2));
    console.log(`Wrote ${OUT_PATH} (N=${N})`);
    console.log(`  target slot: ${TARGET} (plaintext card idx ${positions[TARGET] + 1})`);
    console.log('  pk:', input.pk);
    console.log('  c1:', input.c1);
    console.log('  d :', input.d);
})();
