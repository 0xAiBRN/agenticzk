// MS-6 adversarial fixture — N-1 decrypt-share withhold (boycott).
//
// Hold'em uyum G11 / Faz 2 MS-1: 4 agents share the deck. For each
// hole card (cardIdx 0..7) the threshold is N-1 = 3 shares (the owner
// of that card holds the 4th key locally). A malicious agent
// withholds their share for one or more cards — the table can't
// reveal those cards and freezes.
//
// On-chain countermeasure (already implemented, MS-1 G11 voidHand
// commit 2bf404c):
//   1) `armDecryptDeadline(tableId, cardIdx)` — anyone arms 60s timer
//   2) On expiry, `expireDecrypt(tableId, cardIdx)` slashes the
//      boycotter (-10 reputation, +1 to consecutive-decrypt-timeout
//      streak; -50 + Slashed once streak hits 3) and triggers
//      `TableSystem.voidHand("decrypt-timeout")` which refunds every
//      seat's handContribution.
//
// This fixture generates the *off-chain* witness for that scenario —
// the input.json you would feed to `snarkjs prove` if the boycotting
// agent did try to publish a malformed share (e.g. a forged d_i not
// matching their committed pk). The contract's verifier path
// (DecryptVerifier.verifyProof) must reject it; this fixture is the
// adversarial input that proves the rejection works.
//
// Run:   node scripts/gen-fixture-decrypt-boycott.js [N] [boycotterIdx] [outputPath]

// 2026-05-08: vendored babyjub.mjs (was: require('circomlibjs')) — drops elliptic GHSA-848j-6mx2-7j84 chain.
import buildBabyjub from '../vendor/babyjub.mjs';
import fs from 'fs';

const N = parseInt(process.argv[2] || '4', 10);
const BOYCOTTER_IDX = parseInt(process.argv[3] || '3', 10);
const OUT_PATH = process.argv[4] || `build/fixture_boycott_n${N}_input.json`;

if (BOYCOTTER_IDX < 0 || BOYCOTTER_IDX >= N) {
    throw new Error(`boycotterIdx must be in [0, ${N - 1}], got ${BOYCOTTER_IDX}`);
}

(async () => {
    const bj = await buildBabyjub();
    const F  = bj.F;
    const G  = bj.Base8;
    const subOrder = bj.subOrder;

    // Per-agent secret keys → joint pk = Σ pk_i.
    const sks = [];
    const pks = [];
    let jointPk = null;
    for (let i = 0; i < N; i++) {
        const sk = (1111111111111111111111111111111111111111111111111111111n + BigInt(i) * 137n) % subOrder;
        const pk = bj.mulPointEscalar(G, sk);
        sks.push(sk);
        pks.push(pk);
        jointPk = jointPk == null ? pk : bj.addPoint(jointPk, pk);
    }

    // Encrypt cardIdx 0 (a hole card owned by seat 0) under jointPk.
    const cardRank = 1n; // m = G (lowest non-identity card)
    const m = bj.mulPointEscalar(G, cardRank);
    const rEnc = (222222222222222222222222222222222222222222222222222222n) % subOrder;
    const c1 = bj.mulPointEscalar(G, rEnc);
    const c2 = bj.addPoint(m, bj.mulPointEscalar(jointPk, rEnc));

    // Honest shares: d_i = sk_i * c1 for i != BOYCOTTER_IDX and i != 0 (hole owner).
    // The hole owner combines N-1 shares with their own sk locally; in the
    // standard path they don't publish.
    const shares = [];
    for (let i = 0; i < N; i++) {
        if (i === BOYCOTTER_IDX) {
            // ADVERSARIAL: forged share — random point, NOT sk_i * c1.
            // verifyProof must reject.
            const fake = bj.mulPointEscalar(G, (BigInt(i) + 7n) * 31n % subOrder);
            shares.push({ contributor: i, d: fake, fake: true });
        } else if (i === 0) {
            // Hole owner — wouldn't publish on standard path; emit nothing.
            continue;
        } else {
            const d = bj.mulPointEscalar(c1, sks[i]);
            shares.push({ contributor: i, d, fake: false });
        }
    }

    const pt = (p) => [F.toString(p[0]), F.toString(p[1])];
    const input = {
        N,
        boycotterIdx: BOYCOTTER_IDX,
        jointPk: pt(jointPk),
        c1: pt(c1),
        c2: pt(c2),
        cardPlaintext: pt(m),
        agentPks: pks.map(pt),
        shares: shares.map((s) => ({
            contributorIdx: s.contributor,
            contributorPk: pt(pks[s.contributor]),
            d: pt(s.d),
            adversarial: s.fake
        }))
    };

    fs.writeFileSync(OUT_PATH, JSON.stringify(input, null, 2));
    console.log(`Wrote ${OUT_PATH} (N=${N}, boycotter=seat ${BOYCOTTER_IDX})`);
    console.log('  ⚠ ADVERSARIAL: seat ' + BOYCOTTER_IDX + ' publishes a forged share');
    console.log('  Expected on-chain: DecryptVerifier rejects → seat stays "withholding"');
    console.log('  → 60s after armDecryptDeadline, expireDecrypt slashes seat ' + BOYCOTTER_IDX);
    console.log('  → voidHand refunds the table');
})();
