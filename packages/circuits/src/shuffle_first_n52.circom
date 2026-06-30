// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "./shuffle_commit_tpl.circom";

// ZK Shuffle Gas milestone — N=52 round-1 shuffle (deck_0 anchor).
//
// Public signal count: 1 output + 2 + 4*52 + 4*52 = 211.
//   output  outputCommit                  deck commitment (chain head)
//   [..]    pk                            BabyJub joint public key
//   [..]    inputC1[52], inputC2[52]       deck_0 (fed by DealSystem from
//                                          initDeal storage — anchor binding)
//
// Compare: the legacy single-circuit `shuffle_encrypt_n52` exposes 418
// signals. This first-round circuit replaces the 208-signal output deck with
// a single commitment, so verify gas roughly halves; rounds 2..N-1 then use
// the 4-signal `shuffle_mid_n52`. See plan "AKTİF MİLESTONE — ZK Shuffle Gas".
component main { public [pk, inputC1, inputC2] } = ShuffleEncryptFirst(52);
