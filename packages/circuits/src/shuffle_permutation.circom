// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "circomlib/circuits/comparators.circom";

// Milestone 2 — Stage 1 ZK shuffle: permutation validity proof.
//
// Proves: "I know `values[]` — a permutation of 0..N-1 — and its inverse permutation
//          `positions[]` such that values[positions[i]] == i for every i."
//
// Public input:  values[N]      — the claimed shuffled deck
// Private input: positions[N]   — inverse permutation witness
//
// Soundness: if positions[i1] == positions[i2] for i1 != i2, the selector forces
// values[positions[i]] to equal both i1 and i2 simultaneously — impossible.
// Completeness: every i has an index because positions is a total function.
//
// Stage 2 (next iteration) will wrap this with ElGamal encryption so the deck
// contents themselves are hidden, not just shuffled in plaintext.
//
// Sizing note: N=8 is the MVT scaffolding. Real deck uses N=52. Both compile
// with the same template; only `main` changes. Constraint count is O(N^2).

template PermutationCheck(N) {
    signal input values[N];      // public: claimed permutation
    signal input positions[N];   // private witness: inverse permutation

    // G13/MS-4 (audit P3, 2026-05-04): without range bounds, an attacker
    // could supply positions[i]=N to make every IsEq evaluate 0; the sum
    // collapses to 0 and `=== i` passes for the i=0 row, leaking soundness.
    // Same bypass applies to `values` (public input but still adversarial-
    // controlled). Bound BOTH arrays to [0, N). BITS=7 covers N up to 127.
    var BITS = 7;
    component posLt[N];
    component valLt[N];
    for (var k = 0; k < N; k++) {
        posLt[k] = LessThan(BITS);
        posLt[k].in[0] <== positions[k];
        posLt[k].in[1] <== N;
        posLt[k].out === 1;

        valLt[k] = LessThan(BITS);
        valLt[k].in[0] <== values[k];
        valLt[k].in[1] <== N;
        valLt[k].out === 1;
    }

    component isEq[N][N];
    signal prod[N][N];
    signal partialSum[N][N + 1];
    // A1 soundness fix (2026-06-10): one-hot accumulator per row.
    signal selSum[N][N + 1];

    for (var i = 0; i < N; i++) {
        partialSum[i][0] <== 0;
        selSum[i][0] <== 0;
        for (var j = 0; j < N; j++) {
            isEq[i][j] = IsEqual();
            isEq[i][j].in[0] <== positions[i];
            isEq[i][j].in[1] <== j;
            // prod is non-zero only when positions[i] == j; in that case it
            // contributes values[j].  Sum over j picks out values[positions[i]].
            prod[i][j] <== isEq[i][j].out * values[j];
            partialSum[i][j + 1] <== partialSum[i][j] + prod[i][j];
            selSum[i][j + 1] <== selSum[i][j] + isEq[i][j].out;
        }
        // Full sum must equal i — i.e., values[positions[i]] === i
        partialSum[i][N] === i;
        // A1 SOUNDNESS FIX (2026-06-10, PoC-confirmed): exactly one selector
        // must fire per row. The LessThan(7) range bound above admits a field-
        // wraparound negative window {p-76..p-1}: an attacker setting
        // positions[i] to such a value makes every IsEqual evaluate 0, so the
        // i=0 row's `partialSum===0` is satisfied vacuously and `values` need
        // not contain 0 — a card is dropped and another duplicated while the
        // proof verifies. Forcing the one-hot sum to 1 makes `positions` (and
        // hence `values`) a true permutation of 0..N-1. See .audit/2026-06-10
        // (A1) + /tmp PoC: attack witness now rejected, honest still accepted.
        selSum[i][N] === 1;
    }
}

component main { public [values] } = PermutationCheck(52);
