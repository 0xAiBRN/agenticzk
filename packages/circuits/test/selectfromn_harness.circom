// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

// A1 soundness regression harness for the PRODUCTION deck-coordinate selector.
//
// The shuffle_encrypt circuit (whose zkey is registered on-chain) picks each
// card's coordinate with SelectFromN, defined in shuffle_encrypt_tpl.circom.
// That selector is DISTINCT from PermutationCheck's inline selector in
// shuffle_permutation.circom — both received the 2026-06-10 one-hot fix
// (`sel[N] === 1`), but the original permutation-soundness test only exercised
// PermutationCheck, leaving the production SelectFromN unguarded. A regression
// that reverted its one-hot constraint would have shipped silently.
//
// This tiny main instantiates only SelectFromN (the tpl's other templates —
// ElGamal/Shuffle/etc. — are not instantiated, so they add no constraints), so
// the witness-vs-R1CS check in permutation-soundness.sh can reject a field-
// wraparound / out-of-range index against the REAL production selector.
include "../src/shuffle_encrypt_tpl.circom";

component main = SelectFromN(5);
