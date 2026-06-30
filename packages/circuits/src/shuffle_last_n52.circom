// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "./shuffle_commit_tpl.circom";

// ZK Shuffle Gas milestone — N=52 final-round shuffle (deck_N anchor).
//
// Public signal count: 1 output + 2 + 4*52 + 4*52 = 211.
//   output  inputCommit                   previous deck commitment (chained
//                                          against deckCommitment[round-1])
//   [..]    pk                             BabyJub joint public key
//   [..]    outputC1[52], outputC2[52]     deck_N — the fully shuffled deck;
//                                          DealSystem stores it so DecryptSystem
//                                          can read each card's ciphertext.
//
// The output deck is a Groth16 public signal, so the deck DealSystem writes
// to storage is verifier-bound exactly the way the legacy circuit bound it —
// no on-chain Poseidon hash needed. See plan "AKTİF MİLESTONE".
component main { public [pk, outputC1, outputC2] } = ShuffleEncryptLast(52);
