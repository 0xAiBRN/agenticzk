// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "circomlib/circuits/babyjub.circom";
include "circomlib/circuits/escalarmulany.circom";
include "circomlib/circuits/escalarmulfix.circom";
include "circomlib/circuits/bitify.circom";
include "./scalar_range.circom";

// Milestone 2 Stage 4 — ElGamal partial decryption proof.
//
// Mental-poker decrypt works by having each agent contribute their share of the
// joint decryption: if joint sk = sum(sk_i) and pk = joint_sk * G, then for any
// ciphertext (c1, c2), the plaintext point is
//     m = c2 - joint_sk * c1
//       = c2 - sum(sk_i * c1)
//       = c2 - sum(d_i)                 where d_i = sk_i * c1
//
// Each agent therefore publishes d_i. The soundness concern is that a malicious
// agent could publish a wrong d_i and poison the recovered plaintext. This
// circuit fixes that by proving d_i is the honest partial decryption for a
// *committed* pk_i:
//
//   Prove:  given public (pk_i, c1, d_i), there exists sk such that
//             pk_i = sk * G     (the same sk that generated the published pk_i)
//             d_i  = sk * c1    (honest share of the decryption)
//
// Two scalar multiplications on the same sk, with one fixed base (G) and one
// variable base (c1). Witness (private) is sk. The on-chain DecryptSystem pins
// pk_i to the agent before verification, so a malicious agent can't swap to a
// different pk_i with a matching proof.
//
// This is structurally a Chaum-Pedersen discrete-log equality proof, expressed
// as a Groth16-SNARK — it's heavier than a bespoke Schnorr-style DLEQ (~60K gas
// vs ~500K) but reuses our existing verifier/compile pipeline and BabyJub
// primitives. A later optimization pass can swap in a DLEQ-only verifier if
// reveal gas becomes a hot path.

template ElGamalDecryptShare() {
    // Public inputs
    signal input pk[2];    // agent public key       = sk * G
    signal input c1[2];    // ciphertext c1
    signal input d[2];     // agent's partial share  = sk * c1

    // Private witness
    signal input sk;       // agent's secret scalar

    // BabyJub base point (BASE8, same as elgamal_encrypt / shuffle_encrypt)
    var BASE8[2] = [
        5299619240641551281634865583518297030282874472190772894086521144482721001553,
        16950150798460657717958625567821834550301663161624707787222815936182638968203
    ];

    // Finding-1 (pre-mainnet audit 2026-05-21): canonical scalar range
    // 0 < sk < subgroup order. The old circuit range-checked sk only with
    // Num2Bits(253) — sk = 0 (and sk in {l,2l,..}) was accepted, letting an
    // agent publish a non-contributory identity session pk. See
    // scalar_range.circom. Also closes Finding-5 (circuit half).
    component skCanon = CanonicalScalar();
    skCanon.s <== sk;

    // Binding 1: pk = sk * G   (the agent's committed public key)
    component skG = EscalarMulFix(253, BASE8);
    for (var i = 0; i < 253; i++) skG.e[i] <== skCanon.bits[i];
    pk[0] === skG.out[0];
    pk[1] === skG.out[1];

    // Binding 2: d = sk * c1  (honest partial decryption share)
    component skC1 = EscalarMulAny(253);
    for (var i = 0; i < 253; i++) skC1.e[i] <== skCanon.bits[i];
    skC1.p[0] <== c1[0];
    skC1.p[1] <== c1[1];
    d[0] === skC1.out[0];
    d[1] === skC1.out[1];
}

component main { public [pk, c1, d] } = ElGamalDecryptShare();
