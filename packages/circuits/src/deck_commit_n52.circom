// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "./deck_commit.circom";

// ZK Shuffle Gas milestone (2026-05-21) — DA-fault adjudication circuit.
//
// `DeckCommit(52)` with the full encrypted deck exposed as a PUBLIC input and
// its Poseidon commitment as the public output. This circuit proves ONLY
// "commitment X is the DeckCommit of deck D" — there is no shuffle relation.
//
// Why it exists. The gas-optimised shuffle (shuffle_first/_mid/_last) makes
// every intermediate deck a PRIVATE witness bound to the chain solely through
// its Poseidon `outputCommit`. That is sound against forgery (no prover can
// fake a deck for a commitment) but NOT against availability griefing: a
// malicious round can submit a valid proof yet emit, as the data-availability
// payload, a deck whose bytes do not match the `outputCommit` it proved. The
// next shuffler then cannot build a matching proof and would be wrongly
// slashed for "boycott".
//
// `DealSystem.reportShuffleDAFault` closes that gap. The reporter supplies the
// emitted deck (pinned on-chain by keccak256 == _lastEmittedDeckHash) plus a
// proof from THIS circuit. The contract reads the proven commitment and, if it
// disagrees with the stored chain commitment, slashes the round that emitted
// the bad deck instead of the stuck (innocent) next shuffler.
//
// Because it shares the exact `DeckCommit(52)` template with the shuffle
// circuits, this circuit's `out` for a deck D is bit-identical to that deck's
// `inputCommit`/`outputCommit` in shuffle_first/_mid/_last — which is what
// makes the on-chain `out == storedCommitment` comparison meaningful.
//
// Public-signal layout (209 total — outputs first, then public inputs):
//   [0]        out                  Poseidon commitment of the deck
//   [1..104]   c1[52][2] row-major  encrypted deck — first ElGamal component
//   [105..208] c2[52][2] row-major  encrypted deck — second ElGamal component
component main { public [c1, c2] } = DeckCommit(52);
