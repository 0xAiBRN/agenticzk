// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "circomlib/circuits/poseidon.circom";

// ZK Shuffle Gas milestone (2026-05-21) — in-circuit deck commitment.
//
// Compresses an encrypted N-card deck (4 BabyJub field coordinates per card —
// c1.x, c1.y, c2.x, c2.y) into ONE Poseidon commitment field element.
//
// Purpose: the gas-optimised shuffle circuits (shuffle_commit_tpl.circom)
// expose this commitment as a Groth16 public signal INSTEAD of the full 4*N
// deck coordinates. A 52-card deck side drops from 208 public signals to 1.
// Groth16 verify gas is (181 + 6*ell) kgas in the public-input count `ell`,
// so collapsing 208 -> 1 is the entire gas win. See plan "AKTİF MİLESTONE —
// ZK Shuffle Gas".
//
// The commitment is consumed ONLY inside circuits — DealSystem chains rounds
// with a plain bytes32 equality (`outputCommit[r] == inputCommit[r+1]`) and
// NEVER recomputes a Poseidon hash on-chain. Measured trade-off that drove
// this design: an on-chain Poseidon hash of a 52-card deck costs ~3.84M gas,
// while binding the same deck as a Groth16 public signal costs ~2.07M — so
// the two ANCHOR decks are bound as public signals and the intermediate
// decks via this commitment chain, with zero on-chain hashing. Because there
// is no on-chain counterpart, there is no circom<->Solidity matching
// constraint and the arity is a pure in-circuit cost: RATE-16 (the widest
// circomlib Poseidon) minimises the permutation count.
//
// Binding: every assignment is `<==` (constrained). `<--` would let a
// malicious prover output a commitment that disagrees with the witnessed
// deck — see research report Risk R1. There is no `<--` in this file.
//
// Input order is card-major and MUST be identical everywhere a deck is
// committed (first / mid / last circuits) so the chain equalities line up:
//   card0.c1.x, card0.c1.y, card0.c2.x, card0.c2.y, card1.c1.x, ...
template DeckCommit(N) {
    var RATE = 16;
    var TOTAL = 4 * N;
    var CHUNKS = (TOTAL + RATE - 1) \ RATE;

    signal input c1[N][2];
    signal input c2[N][2];
    signal output out;

    // Flatten the deck card-major into one contiguous array.
    signal flat[TOTAL];
    for (var i = 0; i < N; i++) {
        flat[4 * i]     <== c1[i][0];
        flat[4 * i + 1] <== c1[i][1];
        flat[4 * i + 2] <== c2[i][0];
        flat[4 * i + 3] <== c2[i][1];
    }

    // Level 0 — hash each 16-element chunk. For N=52, TOTAL=208=13*16 exactly,
    // so no chunk is padded; the `idx < TOTAL` guard only engages for N values
    // whose 4*N is not a multiple of 16 (kept so the template is reusable).
    component chunk[CHUNKS];
    signal chunkOut[CHUNKS];
    for (var c = 0; c < CHUNKS; c++) {
        chunk[c] = PoseidonEx(RATE, 1);
        chunk[c].initialState <== 0;
        for (var j = 0; j < RATE; j++) {
            var idx = c * RATE + j;
            if (idx < TOTAL) {
                chunk[c].inputs[j] <== flat[idx];
            } else {
                chunk[c].inputs[j] <== 0;
            }
        }
        chunkOut[c] <== chunk[c].out[0];
    }

    // Level 1 — hash the chunk roots into one deck commitment.
    component root = PoseidonEx(CHUNKS, 1);
    root.initialState <== 0;
    for (var k = 0; k < CHUNKS; k++) {
        root.inputs[k] <== chunkOut[k];
    }
    out <== root.out[0];
}
