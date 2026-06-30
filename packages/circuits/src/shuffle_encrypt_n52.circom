// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "./shuffle_encrypt_tpl.circom";

// Milestone 2 Stage 2c — N=52 production deck instance of the encrypted shuffle.
//
// Exposes `ShuffleEncrypt(52)` to snarkjs. Template bodies + Barnett-Smart
// commentary live in `shuffle_encrypt_tpl.circom`; this file is an entry
// wrapper so the N=4 MVT artifacts (`shuffle_encrypt.circom`) stay
// untouched and their zkey/verifier remain reproducible.
//
// Public signal count: 2 + 8*52 = 418.
//   [0..1]       pk                           BabyJub point
//   [2..105]     inputC1[52]                  52 * 2-coord points
//   [106..209]   inputC2[52]
//   [210..313]   outputC1[52]
//   [314..417]   outputC2[52]
//
// Ceremony: pot19 (2^19 = 524288 constraint capacity). Constraint count
// scales linearly with N**2 for the selector (SelectFromN invoked 4*N
// times, each with O(N) IsEqual + mul), so N=52 ≈ 52/4 ≈ 13× the N=4
// encryption cost for the selector + N× the re-encryption cost.
component main { public [pk, inputC1, inputC2, outputC1, outputC2] } = ShuffleEncrypt(52);
