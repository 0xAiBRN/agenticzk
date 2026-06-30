// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

include "circomlib/circuits/bitify.circom";
include "circomlib/circuits/comparators.circom";
include "circomlib/circuits/compconstant.circom";

// Finding-1 (pre-mainnet audit 2026-05-21) — canonical BabyJub scalar range.
//
// Every ElGamal randomness `r` and secret scalar `sk` accepted by our circuits
// must satisfy  0 < s < BabyJub subgroup order `l`.
//
// Why: the BabyJub prime-order subgroup has order
//   l = 2736030358979909402780800718157159386076813972158567259200215660948447373041
// For any point P in that subgroup, (k*l)*P = identity. The earlier G13/MS-4
// fix (2026-05-04) only blocked s = 0, but s in {l, 2l, 3l, 4l, 5l} all fit in
// 253 bits and ALSO yield s*P = identity — which lets a malicious shuffler
// submit a "valid" proof while doing a no-op re-encryption (ciphertext
// unchanged across the round), breaking mental-poker hidden-information
// privacy. The same no-op concern applies to a zero/sub-order decrypt scalar.
//
// Constraint = s != 0  (IsZero)  AND  s < l  (CompConstant — the very gadget
// circomlib's AliasCheck uses for the field-modulus canonical check).
//
// `bits` exposes the low 253-bit decomposition so the caller can feed the
// existing 253-bit EscalarMul* components without a second Num2Bits. Bits
// 251..253 are forced to 0 by the range check, since l < 2^251.
template CanonicalScalar() {
    signal input s;
    signal output bits[253];

    // s != 0 — keeps the ciphertext blinded / the key contributory.
    component isZero = IsZero();
    isZero.in <== s;
    isZero.out === 0;

    // 254-bit decomposition (CompConstant needs a 254-wide input).
    component n2b = Num2Bits(254);
    n2b.in <== s;

    // s < l : CompConstant(l-1).out == 1 iff input > l-1. Force == 0, which
    // also rejects any non-canonical (>= p) bit aliasing since l << p.
    // l-1 = 2736030358979909402780800718157159386076813972158567259200215660948447373040
    component range = CompConstant(2736030358979909402780800718157159386076813972158567259200215660948447373040);
    for (var i = 0; i < 254; i++) range.in[i] <== n2b.out[i];
    range.out === 0;

    // Low 253 bits for EscalarMul reuse.
    for (var i = 0; i < 253; i++) bits[i] <== n2b.out[i];
}
