// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "./shuffle_commit_tpl.circom";

// ZK Shuffle Gas milestone — N=52 intermediate-round shuffle (rounds 2..N-1).
//
// Public signal count: 2 outputs + 2 = 4.
//   output  inputCommit    previous deck commitment (chained against the
//                          stored deckCommitment[round-1] in DealSystem)
//   output  outputCommit   new deck commitment (stored as deckCommitment[round])
//   [..]    pk             BabyJub joint public key
//
// Both decks are private witness — neither is a Groth16 public signal — so
// verify gas collapses from the legacy ~3.9M (418 signals) to ~240k (4
// signals). This is the circuit used for the majority of shuffle rounds and
// the core of the milestone's gas win.
component main { public [pk] } = ShuffleEncryptMid(52);
