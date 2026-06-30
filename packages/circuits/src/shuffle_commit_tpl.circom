// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "./shuffle_encrypt_tpl.circom";
include "./deck_commit.circom";

// ZK Shuffle Gas milestone (2026-05-21) — commitment-public shuffle circuits.
//
// The shuffle relation is UNCHANGED. Each template here wraps the frozen
// `ShuffleEncrypt(N)` from shuffle_encrypt_tpl.circom (Barnett-Smart permute
// + re-encrypt; the F-1 canonical-scalar-range guard 0 < r < l lives inside
// `ReEncrypt` and is inherited unchanged). The ONLY change is which decks are
// Groth16 public signals:
//
//   ShuffleEncryptFirst   round 1        input deck PUBLIC, output COMMITTED
//   ShuffleEncryptMid     rounds 2..N-1  input COMMITTED,   output COMMITTED
//   ShuffleEncryptLast    round N        input COMMITTED,   output deck PUBLIC
//
// Why three circuits. The deck must stay on-chain-readable: DecryptSystem
// reads each card's c1/c2 from DealSystem storage and feeds c1 to the decrypt
// verifier as a public input (the industry-standard "implicit binding" — see
// research report section 3). A deck in storage is only trustworthy if it is
// verifier-bound. Two ways to bind a deck: (a) make it a Groth16 public
// signal, (b) hash it on-chain with Poseidon. Measured gas: (a) ~2.07M for a
// 52-card deck, (b) ~3.84M. Public-signal binding is both cheaper AND the
// already-proven mechanism (today's 418-signal circuit, 100+ live runs). So:
//   - the two ANCHOR decks — deck_0 (fed from initDeal storage) and deck_N
//     (stored for DecryptSystem) — are bound as public signals;
//   - every intermediate deck is bound through the cheap commitment chain.
// No Poseidon hash ever runs on-chain. See plan "AKTİF MİLESTONE".
//
// Why `First` does NOT reconstruct deck_0 from pk. deck_0's production
// construction ("DKG / committee blinding") is not yet finalised. A
// ceremony-frozen circuit must not bake in an unfinalised format, so `First`
// takes deck_0 as a public input: the contract feeds whatever initDeal
// stored and the circuit only proves "I correctly shuffled the deck I was
// given". This decouples the circuit from the initial-deck format entirely.
//
// DealSystem selects the verifier by round index: round 0 -> First,
// 0 < round < N-1 -> Mid, round == N-1 -> Last (for N=2 only First+Last run).

// ---------------------------------------------------------------
// Round 1 — input deck public (deck_0 anchor), output committed.
// ---------------------------------------------------------------
template ShuffleEncryptFirst(N) {
    signal input pk[2];
    signal input inputC1[N][2];    // public — deck_0 (contract feeds from initDeal)
    signal input inputC2[N][2];    // public
    signal input outputC1[N][2];   // private witness — shuffled deck
    signal input outputC2[N][2];   // private witness
    signal input positions[N];     // private — permutation
    signal input invPositions[N];  // private — inverse permutation
    signal input r[N];             // private — re-encryption randomness

    signal output outputCommit;

    component shuffle = ShuffleEncrypt(N);
    shuffle.pk[0] <== pk[0];
    shuffle.pk[1] <== pk[1];
    for (var i = 0; i < N; i++) {
        for (var j = 0; j < 2; j++) {
            shuffle.inputC1[i][j]  <== inputC1[i][j];
            shuffle.inputC2[i][j]  <== inputC2[i][j];
            shuffle.outputC1[i][j] <== outputC1[i][j];
            shuffle.outputC2[i][j] <== outputC2[i][j];
        }
        shuffle.positions[i]    <== positions[i];
        shuffle.invPositions[i] <== invPositions[i];
        shuffle.r[i]            <== r[i];
    }

    component outCommit = DeckCommit(N);
    for (var k = 0; k < N; k++) {
        for (var q = 0; q < 2; q++) {
            outCommit.c1[k][q] <== outputC1[k][q];
            outCommit.c2[k][q] <== outputC2[k][q];
        }
    }
    outputCommit <== outCommit.out;
}

// ---------------------------------------------------------------
// Rounds 2..N-1 — both decks private, both bound by commitment.
// (Equivalent to the Codex PoC's ShuffleEncryptCommitted.)
// ---------------------------------------------------------------
template ShuffleEncryptMid(N) {
    signal input pk[2];
    signal input inputC1[N][2];    // private witness
    signal input inputC2[N][2];    // private witness
    signal input outputC1[N][2];   // private witness
    signal input outputC2[N][2];   // private witness
    signal input positions[N];     // private
    signal input invPositions[N];  // private
    signal input r[N];             // private

    signal output inputCommit;
    signal output outputCommit;

    component shuffle = ShuffleEncrypt(N);
    shuffle.pk[0] <== pk[0];
    shuffle.pk[1] <== pk[1];
    for (var i = 0; i < N; i++) {
        for (var j = 0; j < 2; j++) {
            shuffle.inputC1[i][j]  <== inputC1[i][j];
            shuffle.inputC2[i][j]  <== inputC2[i][j];
            shuffle.outputC1[i][j] <== outputC1[i][j];
            shuffle.outputC2[i][j] <== outputC2[i][j];
        }
        shuffle.positions[i]    <== positions[i];
        shuffle.invPositions[i] <== invPositions[i];
        shuffle.r[i]            <== r[i];
    }

    component inCommit = DeckCommit(N);
    component outCommit = DeckCommit(N);
    for (var k = 0; k < N; k++) {
        for (var q = 0; q < 2; q++) {
            inCommit.c1[k][q]  <== inputC1[k][q];
            inCommit.c2[k][q]  <== inputC2[k][q];
            outCommit.c1[k][q] <== outputC1[k][q];
            outCommit.c2[k][q] <== outputC2[k][q];
        }
    }
    inputCommit  <== inCommit.out;
    outputCommit <== outCommit.out;
}

// ---------------------------------------------------------------
// Round N — input committed, output deck public (deck_N anchor).
// ---------------------------------------------------------------
template ShuffleEncryptLast(N) {
    signal input pk[2];
    signal input inputC1[N][2];    // private witness
    signal input inputC2[N][2];    // private witness
    signal input outputC1[N][2];   // public — deck_N (contract stores for decrypt)
    signal input outputC2[N][2];   // public
    signal input positions[N];     // private
    signal input invPositions[N];  // private
    signal input r[N];             // private

    signal output inputCommit;

    component shuffle = ShuffleEncrypt(N);
    shuffle.pk[0] <== pk[0];
    shuffle.pk[1] <== pk[1];
    for (var i = 0; i < N; i++) {
        for (var j = 0; j < 2; j++) {
            shuffle.inputC1[i][j]  <== inputC1[i][j];
            shuffle.inputC2[i][j]  <== inputC2[i][j];
            shuffle.outputC1[i][j] <== outputC1[i][j];
            shuffle.outputC2[i][j] <== outputC2[i][j];
        }
        shuffle.positions[i]    <== positions[i];
        shuffle.invPositions[i] <== invPositions[i];
        shuffle.r[i]            <== r[i];
    }

    component inCommit = DeckCommit(N);
    for (var k = 0; k < N; k++) {
        for (var q = 0; q < 2; q++) {
            inCommit.c1[k][q] <== inputC1[k][q];
            inCommit.c2[k][q] <== inputC2[k][q];
        }
    }
    inputCommit <== inCommit.out;
}
