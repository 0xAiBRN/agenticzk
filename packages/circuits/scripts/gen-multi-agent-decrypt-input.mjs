// MS-4 B (replay protection) — split the existing single-agent decrypt fixture
// into two per-agent partial shares so DecryptSystem tests can exercise the
// real Barnett-Smart mental-poker path: each agent submits with their own
// session pk_i, and the on-chain sender↔pk binding rejects cross-sender
// replay.
//
// Math: the existing shuffle_encrypt fixture was generated with a single
// secret sk_total = 1111…1111 mod subOrder, so PK = sk_total · G. We split
// that into two valid shares without re-running the shuffle:
//
//   sk_0 = 1                           pk_0 = G                = BASE8
//   sk_1 = (sk_total - 1) mod q        pk_1 = sk_1 · G         = PK - G
//
//   pk_0 + pk_1 = G + (sk_total - 1)·G = sk_total · G = PK     ✅ joint preserved
//
// Per-card slot 0 partial decrypt shares (c1 = post-shuffle c1[0]):
//   d_0 = sk_0 · c1 = c1
//   d_1 = sk_1 · c1 = sk_total·c1 - c1 = SHARE_D - c1          (BabyJub neg)
//   d_0 + d_1 = SHARE_D = sk_total · c1                        ✅ recovers m
//
// Output: two snarkjs-ready input JSONs in build/. Each is a valid witness for
// elgamal_decrypt.circom — `snarkjs groth16 fullprove` produces independent
// proofs that DecryptSystem will accept after the new sender↔pk binding lands.

// 2026-05-21: vendored babyjub.mjs (was: circomlibjs) — completes the
// 2026-05-08 migration that dropped the elliptic GHSA-848j-6mx2-7j84 chain;
// this generator was missed in that pass.
import buildBabyjub from '../vendor/babyjub.mjs';
import fs from 'node:fs';
import path from 'node:path';

const OUT_DIR = process.argv[2] || 'build';

const ptStr = (F, p) => [F.toString(p[0]), F.toString(p[1])];

function loadExistingShuffle(F) {
    // Use the shuffle_encrypt_n52_public.json — same data DecryptSystem.t.sol
    // already parses, so we don't drift from the on-chain deck.
    const pub = JSON.parse(
        fs.readFileSync(path.join(OUT_DIR, 'shuffle_encrypt_n52_public.json'), 'utf8')
    );
    if (pub.length !== 418) throw new Error(`expected 418 signals, got ${pub.length}`);
    // Layout: pk[2] + inputC1[52][2] + inputC2[52][2] + outputC1[52][2] + outputC2[52][2]
    const PK = [BigInt(pub[0]), BigInt(pub[1])];
    // outputC1[0] starts at offset 210
    const outC1_0 = [BigInt(pub[210]), BigInt(pub[211])];
    return { PK, outC1_0 };
}

(async () => {
    const bj = await buildBabyjub();
    const F  = bj.F;
    const G  = bj.Base8;
    const subOrder = bj.subOrder;

    // sk_total must equal the value gen-decrypt-input.js used for the existing
    // single-agent fixture; otherwise PK won't reconcile.
    const sk_total = 1111111111111111111111111111111111111111111111111111111n % subOrder;
    const PK_check = bj.mulPointEscalar(G, sk_total);

    const { PK, outC1_0 } = loadExistingShuffle(F);

    // Sanity: existing fixture's PK matches sk_total·G.
    if (F.toString(PK_check[0]) !== PK[0].toString() ||
        F.toString(PK_check[1]) !== PK[1].toString()) {
        throw new Error('PK mismatch — sk_total drifted from shuffle fixture');
    }

    // The fixture's c1 for slot 0 is what DecryptSystem.cardCiphertext(0) will
    // return on-chain. Encode it as F-elements for circomlibjs ops.
    const c1 = [F.e(outC1_0[0]), F.e(outC1_0[1])];

    // ---- agent 0: sk_0 = 1, pk_0 = G, d_0 = c1 -----------------------------
    const sk_0 = 1n;
    const pk_0 = bj.mulPointEscalar(G, sk_0); // == G == BASE8
    const d_0  = c1;                          // sk_0 · c1 == c1

    // ---- agent 1: sk_1 = sk_total-1, pk_1 = PK - G, d_1 = SHARE_D - c1 -----
    const sk_1 = (sk_total - 1n + subOrder) % subOrder;
    const pk_1_arr = bj.mulPointEscalar(G, sk_1);
    // d_1 should also satisfy d_1 = sk_1 · c1 — check with circomlibjs
    const d_1_expected = bj.mulPointEscalar(c1, sk_1);
    // d_1_alt computed as SHARE_D - c1 (BabyJub neg = -x, y) — must equal d_1_expected
    const SHARE_D = bj.mulPointEscalar(c1, sk_total);
    const negC1 = [F.neg(c1[0]), c1[1]];
    const d_1_alt = bj.addPoint(SHARE_D, negC1);
    if (F.toString(d_1_expected[0]) !== F.toString(d_1_alt[0]) ||
        F.toString(d_1_expected[1]) !== F.toString(d_1_alt[1])) {
        throw new Error('d_1 sanity: sk_1·c1 != SHARE_D - c1');
    }

    // Sanity: d_0 + d_1 == SHARE_D == sk_total · c1
    const d_sum = bj.addPoint(d_0, d_1_expected);
    if (F.toString(d_sum[0]) !== F.toString(SHARE_D[0]) ||
        F.toString(d_sum[1]) !== F.toString(SHARE_D[1])) {
        throw new Error('d_0 + d_1 != SHARE_D — split is broken');
    }

    // pk_0 + pk_1 == PK
    const pk_sum = bj.addPoint(pk_0, pk_1_arr);
    if (pk_sum[0].toString() !== PK[0].toString() ||
        pk_sum[1].toString() !== PK[1].toString()) {
        // F-elements vs raw bigint — normalise both sides via F.toString.
        if (F.toString(pk_sum[0]) !== PK[0].toString() ||
            F.toString(pk_sum[1]) !== PK[1].toString()) {
            throw new Error('pk_0 + pk_1 != PK — split broken');
        }
    }

    const input0 = {
        pk: ptStr(F, pk_0),
        c1: ptStr(F, c1),
        d:  ptStr(F, d_0),
        sk: sk_0.toString()
    };
    const input1 = {
        pk: ptStr(F, pk_1_arr),
        c1: ptStr(F, c1),
        d:  ptStr(F, d_1_expected),
        sk: sk_1.toString()
    };

    const out0 = path.join(OUT_DIR, 'elgamal_decrypt_n52_agent0_input.json');
    const out1 = path.join(OUT_DIR, 'elgamal_decrypt_n52_agent1_input.json');
    fs.writeFileSync(out0, JSON.stringify(input0, null, 2));
    fs.writeFileSync(out1, JSON.stringify(input1, null, 2));
    console.log(`Wrote ${out0}`);
    console.log(`Wrote ${out1}`);
    console.log('  pk_0:', input0.pk);
    console.log('  pk_1:', input1.pk);
    console.log('  d_0 :', input0.d);
    console.log('  d_1 :', input1.d);
})();
