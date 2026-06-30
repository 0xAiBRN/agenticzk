// Milestone 2 Stage 2a — generate ElGamal test vector for the circuit.
//
// Output: build/elgamal_input.json
// Given a random r and a random sk (-> pk = sk*G) and a card index i
// (encoded as m = i*G for now), compute the ciphertext (c1, c2) and
// emit both the public (pk, m, c1, c2) and private (r) inputs.
//
// Run:  node scripts/gen-elgamal-input.js [card_index]

// 2026-05-08: vendored babyjub.mjs (was: require('circomlibjs')) — drops elliptic GHSA-848j-6mx2-7j84 chain.
import buildBabyjub from '../vendor/babyjub.mjs';
import crypto from 'crypto';
import fs from 'fs';

const CARD = parseInt(process.argv[2] || '7', 10);

(async () => {
    const bj = await buildBabyjub();
    const F = bj.F;
    const subOrder = bj.subOrder;
    const G = bj.Base8;

    // Deterministic seed: same result across runs so Foundry calldata is stable.
    // Using a fixed sk (private key) and a fixed r (randomness).
    const sk = 12345678901234567890123456789012345678901234567890123n % subOrder;
    const r  = 98765432109876543210987654321098765432109876543210987n % subOrder;

    // pk = sk * G
    const pk = bj.mulPointEscalar(G, sk);

    // m = CARD * G (plaintext as a point)
    const m = bj.mulPointEscalar(G, BigInt(CARD));

    // c1 = r * G
    const c1 = bj.mulPointEscalar(G, r);

    // rPk = r * pk
    const rPk = bj.mulPointEscalar(pk, r);

    // c2 = m + r*pk
    const c2 = bj.addPoint(m, rPk);

    const toStr = (p) => [F.toString(p[0]), F.toString(p[1])];

    const input = {
        pk: toStr(pk),
        m:  toStr(m),
        c1: toStr(c1),
        c2: toStr(c2),
        r:  r.toString()
    };

    fs.writeFileSync('build/elgamal_input.json', JSON.stringify(input, null, 2));
    console.log('Wrote build/elgamal_input.json (card =', CARD + ')');
    console.log('  pk:', input.pk);
    console.log('  m :', input.m);
    console.log('  c1:', input.c1);
    console.log('  c2:', input.c2);
})();
