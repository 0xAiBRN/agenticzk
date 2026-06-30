// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "circomlib/circuits/babyjub.circom";
include "circomlib/circuits/escalarmulany.circom";
include "circomlib/circuits/escalarmulfix.circom";
include "circomlib/circuits/bitify.circom";
include "circomlib/circuits/comparators.circom";
include "./scalar_range.circom";

// Milestone 2 Stage 2 — encrypted shuffle templates (Barnett-Smart style one-round).
//
// Proves: given public (pk, inputDeck, outputDeck), the prover knows
//   - a permutation `positions` of 0..N-1
//   - re-encryption randomness r[N]
// such that for every output slot i:
//     let src = positions[i]
//     outputDeck[i].c1 = inputDeck[src].c1 + r[i] * G
//     outputDeck[i].c2 = inputDeck[src].c2 + r[i] * pk
//
// Where BABYJUB_G is the base-8 subgroup generator. A valid re-encrypted
// shuffle preserves the plaintext multiset (by re-encryption homomorphism)
// but scrambles the order and randomizes ciphertexts, so observers can't
// link any input to any output without the full agent secret set.
//
// Deck encoding convention:
//   inputDeck[i] = [[c1x, c1y], [c2x, c2y]]  — ciphertext i
//   outputDeck[i] same shape
//
// A full poker shuffle invokes this circuit once per agent (each with
// their own private randomness and permutation), chained sequentially.
// Only after N rounds, with the joint pk constructed from all agents,
// is the resulting deck safe to deal from.
//
// Entry files: `shuffle_encrypt.circom` (N=4 MVT) and
//              `shuffle_encrypt_n52.circom` (N=52 production deck).

// ---------------------------------------------------------------
// Reusable helper: select inputDeck[positions[i]] for one coordinate,
//                   using a length-N row of the selector matrix.
// ---------------------------------------------------------------
template SelectFromN(N) {
    signal input values[N];       // one coordinate across all N entries
    signal input positions;       // claimed source index (constrained elsewhere to be in [0,N))
    signal output out;

    // Accumulate sum_j (isEq(positions, j) * values[j])
    component isEq[N];
    signal prod[N];
    signal acc[N + 1];
    // A1 soundness fix (2026-06-10): one-hot accumulator.
    signal sel[N + 1];
    acc[0] <== 0;
    sel[0] <== 0;
    for (var j = 0; j < N; j++) {
        isEq[j] = IsEqual();
        isEq[j].in[0] <== positions;
        isEq[j].in[1] <== j;
        prod[j] <== isEq[j].out * values[j];
        acc[j + 1] <== acc[j] + prod[j];
        sel[j + 1] <== sel[j] + isEq[j].out;
    }
    // A1 SOUNDNESS FIX (2026-06-10, PoC-confirmed): exactly one selector must
    // fire. `LessThan(7)` (in PermutationOf) admits a field-wraparound negative
    // window {p-76..p-1}; a `positions` there makes every IsEqual=0 and `out`=0
    // vacuously, so PermutationOf's `pick[i].out===i` passes for i=0 without a
    // real index — breaking permutation integrity (card drop/duplicate, proof
    // still verifies). Forcing sel===1 forces `positions` into [0,N) and a real
    // selection, in BOTH the permutation check and the deck-coordinate selects.
    // See .audit/2026-06-10 (A1).
    sel[N] === 1;
    out <== acc[N];
}

// ---------------------------------------------------------------
// Permutation sanity: positions[0..N-1] must be a permutation of 0..N-1.
// Uses the same inverse-permutation witness trick as shuffle_permutation:
// prover supplies inverse `invPositions` and we constrain
//      positions[invPositions[k]] === k   for all k.
//
// G13/MS-4 (audit P3, 2026-05-04): out-of-range bypass closed. Without these
// `LessThan` checks an attacker could set invPositions[0]=N — every IsEqual
// in SelectFromN evaluates 0, the partial sum collapses to 0, and the
// `=== i=0` check passes silently for the i=0 row. Range bound on BOTH arrays
// removes that escape hatch and forces real permutation soundness.
// BITS=7 (max 127) is the smallest value covering N up to 52 (production
// deck); for N<=8 the constraint cost is identical so a single BITS works
// for every instantiation.
// ---------------------------------------------------------------
template PermutationOf(N) {
    signal input positions[N];
    signal input invPositions[N];

    var BITS = 7;
    component posLt[N];
    component invLt[N];
    for (var k = 0; k < N; k++) {
        posLt[k] = LessThan(BITS);
        posLt[k].in[0] <== positions[k];
        posLt[k].in[1] <== N;
        posLt[k].out === 1;

        invLt[k] = LessThan(BITS);
        invLt[k].in[0] <== invPositions[k];
        invLt[k].in[1] <== N;
        invLt[k].out === 1;
    }

    component pick[N];
    for (var i = 0; i < N; i++) {
        pick[i] = SelectFromN(N);
        for (var j = 0; j < N; j++) pick[i].values[j] <== positions[j];
        pick[i].positions <== invPositions[i];
        pick[i].out === i;
    }
}

// ---------------------------------------------------------------
// ReEncrypt a single ciphertext (c1,c2) under pk with randomness r.
// Output (newC1, newC2) = (c1 + r*G, c2 + r*pk).
// ---------------------------------------------------------------
template ReEncrypt() {
    signal input pk[2];
    signal input c1[2];
    signal input c2[2];
    signal input r;

    signal output newC1[2];
    signal output newC2[2];

    var BABYJUB_BASE8[2] = [
        5299619240641551281634865583518297030282874472190772894086521144482721001553,
        16950150798460657717958625567821834550301663161624707787222815936182638968203
    ];

    // Finding-1 (pre-mainnet audit 2026-05-21): canonical scalar range
    // 0 < r < subgroup order. G13/MS-4 only forced r != 0, but
    //   r in {l, 2l, 3l, 4l, 5l}  ⇒  rG = identity, rPk = identity
    //   ⇒ newC = c (no re-encryption) — a malicious shuffler keeps
    // ciphertexts identifiable across rounds with a "valid" proof.
    // CanonicalScalar enforces 0 < r < l. See scalar_range.circom.
    component rCanon = CanonicalScalar();
    rCanon.s <== r;

    component rG = EscalarMulFix(253, BABYJUB_BASE8);
    for (var i = 0; i < 253; i++) rG.e[i] <== rCanon.bits[i];

    component rPk = EscalarMulAny(253);
    for (var i = 0; i < 253; i++) rPk.e[i] <== rCanon.bits[i];
    rPk.p[0] <== pk[0];
    rPk.p[1] <== pk[1];

    component addC1 = BabyAdd();
    addC1.x1 <== c1[0];
    addC1.y1 <== c1[1];
    addC1.x2 <== rG.out[0];
    addC1.y2 <== rG.out[1];

    component addC2 = BabyAdd();
    addC2.x1 <== c2[0];
    addC2.y1 <== c2[1];
    addC2.x2 <== rPk.out[0];
    addC2.y2 <== rPk.out[1];

    newC1[0] <== addC1.xout;
    newC1[1] <== addC1.yout;
    newC2[0] <== addC2.xout;
    newC2[1] <== addC2.yout;
}

// ---------------------------------------------------------------
// Shuffle + re-encrypt N cards.
// ---------------------------------------------------------------
template ShuffleEncrypt(N) {
    signal input pk[2];
    signal input inputC1[N][2];
    signal input inputC2[N][2];
    signal input outputC1[N][2];
    signal input outputC2[N][2];

    // Private witness
    signal input positions[N];
    signal input invPositions[N];
    signal input r[N];

    // Validate positions is a permutation
    component perm = PermutationOf(N);
    for (var k = 0; k < N; k++) {
        perm.positions[k] <== positions[k];
        perm.invPositions[k] <== invPositions[k];
    }

    // For each output slot i: pick source at positions[i] and re-encrypt
    component pickC1x[N];
    component pickC1y[N];
    component pickC2x[N];
    component pickC2y[N];
    component reenc[N];

    for (var i = 0; i < N; i++) {
        // Select source ciphertext coordinate-wise
        pickC1x[i] = SelectFromN(N);
        pickC1y[i] = SelectFromN(N);
        pickC2x[i] = SelectFromN(N);
        pickC2y[i] = SelectFromN(N);
        for (var j = 0; j < N; j++) {
            pickC1x[i].values[j] <== inputC1[j][0];
            pickC1y[i].values[j] <== inputC1[j][1];
            pickC2x[i].values[j] <== inputC2[j][0];
            pickC2y[i].values[j] <== inputC2[j][1];
        }
        pickC1x[i].positions <== positions[i];
        pickC1y[i].positions <== positions[i];
        pickC2x[i].positions <== positions[i];
        pickC2y[i].positions <== positions[i];

        // Re-encrypt selected ciphertext under pk with randomness r[i]
        reenc[i] = ReEncrypt();
        reenc[i].pk[0] <== pk[0];
        reenc[i].pk[1] <== pk[1];
        reenc[i].c1[0] <== pickC1x[i].out;
        reenc[i].c1[1] <== pickC1y[i].out;
        reenc[i].c2[0] <== pickC2x[i].out;
        reenc[i].c2[1] <== pickC2y[i].out;
        reenc[i].r <== r[i];

        outputC1[i][0] === reenc[i].newC1[0];
        outputC1[i][1] === reenc[i].newC1[1];
        outputC2[i][0] === reenc[i].newC2[0];
        outputC2[i][1] === reenc[i].newC2[1];
    }
}
