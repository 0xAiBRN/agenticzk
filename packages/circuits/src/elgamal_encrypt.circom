// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "circomlib/circuits/babyjub.circom";
include "circomlib/circuits/escalarmulany.circom";
include "circomlib/circuits/escalarmulfix.circom";
include "circomlib/circuits/bitify.circom";
include "circomlib/circuits/comparators.circom";
include "./scalar_range.circom";

// Milestone 2 Stage 2a — ElGamal encrypt primitive over BabyJubjub.
//
// Prove: given public (pk, m, c1, c2), the prover knows `r` such that
//         c1 = r * G       and
//         c2 = m + r * pk
//   where G is the BabyJub base point, and `+` is BabyJub curve addition.
//
// This is the fundamental building block for encrypted-shuffle mental poker:
// each card is encoded as a BabyJub point m_i, and the whole deck is encrypted
// under a joint public key pk = sum(pk_agent). The shuffle circuit will layer
// permutation + re-encryption on top of this primitive.

template ElGamalEncrypt() {
    // Public inputs
    signal input pk[2];     // joint public key (BabyJub point)
    signal input m[2];      // plaintext point (card encoding, e.g. i*G)
    signal input c1[2];     // ciphertext part 1 (= r * G)
    signal input c2[2];     // ciphertext part 2 (= m + r * pk)

    // Private witness
    signal input r;         // randomness (scalar, 0 < r < subgroup order)

    // BabyJub generator (BASE8 — 8-torsion subgroup generator from circomlib)
    var BASE8[2] = [
        5299619240641551281634865583518297030282874472190772894086521144482721001553,
        16950150798460657717958625567821834550301663161624707787222815936182638968203
    ];

    // Finding-1 (pre-mainnet audit 2026-05-21): canonical scalar range
    // 0 < r < subgroup order. Supersedes the G13/MS-4 r!=0-only check —
    // r in {l,2l,3l,4l,5l} also collapse r*G / r*pk to identity (no-op
    // re-encryption, plaintext exposed). See scalar_range.circom.
    component rCanon = CanonicalScalar();
    rCanon.s <== r;

    // r * G  (fixed base, cheaper)
    component rG = EscalarMulFix(253, BASE8);
    for (var i = 0; i < 253; i++) {
        rG.e[i] <== rCanon.bits[i];
    }
    c1[0] === rG.out[0];
    c1[1] === rG.out[1];

    // r * pk  (variable base)
    component rPk = EscalarMulAny(253);
    for (var i = 0; i < 253; i++) {
        rPk.e[i] <== rCanon.bits[i];
    }
    rPk.p[0] <== pk[0];
    rPk.p[1] <== pk[1];

    // m + r*pk
    component add = BabyAdd();
    add.x1 <== m[0];
    add.y1 <== m[1];
    add.x2 <== rPk.out[0];
    add.y2 <== rPk.out[1];

    c2[0] === add.xout;
    c2[1] === add.yout;
}

component main { public [pk, m, c1, c2] } = ElGamalEncrypt();
