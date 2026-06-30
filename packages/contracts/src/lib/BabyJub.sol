// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title BabyJub - Twisted Edwards point arithmetic for BabyJubJub on bn254.
/// @notice Minimal point ops needed by ShowdownInvoker to recover ElGamal
///         plaintexts on-chain (M = c2 - Σshares) and validate them against
///         the precomputed card-point table.
///
/// @dev BabyJubJub curve (well-known parameters, defined over the bn254 scalar
///      field — same field used by Circom's `babyjubjub` template):
///        a·x² + y² ≡ 1 + d·x²·y²   (mod P)
///
///      Field arithmetic uses native uint256 with addmod/mulmod. Modular
///      inverse uses the EIP-198 modexp precompile at 0x05 via
///      Fermat's little theorem (a^(P-2) mod P), which is available on every
///      EVM-compatible chain — Arc included.
library BabyJub {
    /// @dev BabyJubJub base field = bn254 scalar field order.
    uint256 internal constant P =
        21888242871839275222246405745257275088548364400416034343698204186575808495617;
    /// @dev Curve coefficient a.
    uint256 internal constant A = 168700;
    /// @dev Curve coefficient d.
    uint256 internal constant D = 168696;
    /// @dev BabyJubJub Base8 generator (the prime-order subgroup base point
    ///      circomlib uses by default — `Base8` in
    ///      https://github.com/iden3/circomlib/blob/master/src/babyjub.js).
    ///      Used to validate the deploy-time card-point fixture
    ///      (m_1 = 1·G must equal G — see CardPointLookup constructor).
    uint256 internal constant GX =
        5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 internal constant GY =
        16950150798460657717958625567821834550301663161624707787222815936182638968203;

    /// @dev BabyJubJub prime-order subgroup order (L). Curve has full order 8·L
    ///      (cofactor h = 8); BASE8 is the canonical generator of this
    ///      prime-order subgroup. Used by `isInPrimeOrderSubgroup` to reject
    ///      torsion (small-order) points — required defense against
    ///      torsion-attack DLP leakage of an agent's secret key.
    ///      Reference: https://eips.ethereum.org/EIPS/eip-2494
    uint256 internal constant SUBGROUP_ORDER =
        2736030358979909402780800718157159386076813972158567259200215660948447373041;

    error InverseOfZero();
    error ModExpFailed();

    struct Point {
        uint256 x;
        uint256 y;
    }

    /// @notice Identity element of the additive group: (0, 1).
    function identity() internal pure returns (Point memory) {
        return Point(0, 1);
    }

    /// @notice Point equality.
    function eq(Point memory p1, Point memory p2) internal pure returns (bool) {
        return p1.x == p2.x && p1.y == p2.y;
    }

    /// @notice MS-4 K4 — verify that `(x, y)` satisfies the BabyJubJub
    ///         twisted-Edwards curve equation: a·x² + y² ≡ 1 + d·x²·y² (mod P).
    ///         Pure (no precompile) — uses native addmod/mulmod only.
    /// @dev    Required by `DealSystem.initDeal` (audit P2 / G12) and any path
    ///         that accepts a public key from untrusted input. Without this
    ///         check, an attacker can bind a non-curve "point" as the joint pk;
    ///         downstream BabyJub ops happily proceed but every cipher operation
    ///         becomes meaningless (no DLP guarantee, no privacy).
    function isOnCurve(Point memory p) internal pure returns (bool) {
        // Coordinates must be reduced mod P.
        if (p.x >= P || p.y >= P) return false;
        uint256 x2 = mulmod(p.x, p.x, P);
        uint256 y2 = mulmod(p.y, p.y, P);
        uint256 lhs = addmod(mulmod(A, x2, P), y2, P);
        uint256 dxy = mulmod(D, mulmod(x2, y2, P), P);
        uint256 rhs = addmod(1, dxy, P);
        return lhs == rhs;
    }

    /// @notice Canonical hash key for the point — used as mapping key in the
    ///         card-point lookup table.
    function key(Point memory p) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(p.x, p.y));
    }

    /// @notice Negation in twisted Edwards form: -P = (-x, y) where -x ≡ P-x (mod P).
    function neg(Point memory p) internal pure returns (Point memory) {
        if (p.x == 0) return Point(0, p.y);
        return Point(P - p.x, p.y);
    }

    /// @notice Twisted Edwards point addition.
    /// @dev Uses the unified addition formula (handles doubling, identity, and
    ///      generic add without branching). Two modular inverses per call;
    ///      total cost dominated by 2 modexp precompile invocations.
    ///
    ///      x3 = (x1·y2 + y1·x2) / (1 + d·x1·x2·y1·y2)
    ///      y3 = (y1·y2 - a·x1·x2) / (1 - d·x1·x2·y1·y2)
    function add(Point memory p1, Point memory p2) internal view returns (Point memory) {
        uint256 x1y2 = mulmod(p1.x, p2.y, P);
        uint256 y1x2 = mulmod(p1.y, p2.x, P);
        uint256 y1y2 = mulmod(p1.y, p2.y, P);
        uint256 x1x2 = mulmod(p1.x, p2.x, P);

        // d·x1·x2·y1·y2  (used for both numerators' denominators)
        uint256 t = mulmod(D, mulmod(x1x2, y1y2, P), P);

        uint256 num1 = addmod(x1y2, y1x2, P);
        uint256 den1 = addmod(1, t, P);
        // (P - t) ≡ -t (mod P)
        uint256 den2 = addmod(1, P - (t % P), P);
        // y1·y2 - a·x1·x2  ≡  y1·y2 + (P - a·x1·x2)
        uint256 ax1x2 = mulmod(A, x1x2, P);
        uint256 num2 = addmod(y1y2, P - (ax1x2 % P), P);

        return Point(
            mulmod(num1, modInverse(den1), P),
            mulmod(num2, modInverse(den2), P)
        );
    }

    /// @notice Subtraction = add + neg.
    function sub(Point memory p1, Point memory p2) internal view returns (Point memory) {
        return add(p1, neg(p2));
    }

    /// @notice Sum a list of points: P0 + P1 + ... + Pn-1.
    /// @dev N-1 adds (each ~2 modexps). For empty list returns identity.
    function sum(Point[] memory pts) internal view returns (Point memory acc) {
        if (pts.length == 0) return identity();
        acc = pts[0];
        for (uint256 i = 1; i < pts.length; i++) {
            acc = add(acc, pts[i]);
        }
    }

    /// @notice Scalar multiplication k·P via double-and-add over the
    ///         twisted-Edwards `add` formula. Used internally by
    ///         `isInPrimeOrderSubgroup`; not exported as a hot-path operation
    ///         because each iteration costs ~2 modexp calls (~600 gas).
    /// @dev    Cost: ~ceil(log2(k)) doublings + popcount(k) conditional adds.
    ///         For k = SUBGROUP_ORDER (252-bit, ~half bits set): ~378 adds
    ///         total (~570K gas). Acceptable for one-shot per-session
    ///         validation paths (`publishSessionPk`, `initDeal`); avoid in
    ///         per-card / per-action flows.
    function scalarMul(Point memory p, uint256 k) internal view returns (Point memory) {
        Point memory result = identity();
        Point memory base = p;
        while (k > 0) {
            if (k & 1 == 1) {
                result = add(result, base);
            }
            base = add(base, base);
            k >>= 1;
        }
        return result;
    }

    /// @notice MS-4 (audit Tema 2 / G13, 2026-05-04) — assert that `p` lies in
    ///         the prime-order subgroup generated by Base8. BabyJubJub's full
    ///         curve has cofactor h = 8, so a "valid" point coming from
    ///         untrusted input may sit in one of the small-order torsion
    ///         components instead. Mixing such a point into ElGamal / DLEQ
    ///         operations leaks the secret scalar mod h (classical small-
    ///         subgroup attack — reduces 252-bit DLP to a 3-bit brute-force).
    ///
    ///         Test: `SUBGROUP_ORDER · p == identity`. If `p` is in the
    ///         prime-order subgroup, this holds by Lagrange. If `p` lies in
    ///         any non-prime subgroup of Z/8L, the result is a non-identity
    ///         point and the check fails.
    /// @dev    Caller must FIRST verify `isOnCurve(p)` — feeding off-curve
    ///         points to `scalarMul` produces meaningless arithmetic. This
    ///         function does not re-check on-curve to avoid double work in
    ///         hot paths that already validate.
    function isInPrimeOrderSubgroup(Point memory p) internal view returns (bool) {
        Point memory r = scalarMul(p, SUBGROUP_ORDER);
        return r.x == 0 && r.y == 1;
    }

    /// @notice Modular inverse via 0x05 modexp precompile (Fermat: a^(P-2) mod P).
    function modInverse(uint256 a) internal view returns (uint256 r) {
        if (a == 0) revert InverseOfZero();

        // EIP-198 modexp ABI: [Bsize | Esize | Msize | B | E | M]
        uint256[6] memory input;
        input[0] = 32;
        input[1] = 32;
        input[2] = 32;
        input[3] = a;
        input[4] = P - 2;
        input[5] = P;

        uint256[1] memory output;
        bool ok;
        assembly {
            ok := staticcall(gas(), 0x05, input, 0xc0, output, 0x20)
        }
        if (!ok) revert ModExpFailed();
        r = output[0];
    }
}
