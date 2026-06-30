// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";

/// @notice Round-trip + algebraic-identity sanity for BabyJub.add / sub / neg.
/// @dev Fixtures generated with circomlibjs.buildBabyjub (Base8 subgroup
///      generator). Any deviation here means the Solidity formula diverged
///      from circomlib's reference, which would silently break ElGamal
///      decrypt verification on Showdown.
contract BabyJubTest is Test {
    // BabyJub subgroup generator (Base8 in circomlibjs).
    uint256 constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;

    // 2·G via circomlibjs.addPoint(G, G).
    uint256 constant G2X = 10031262171927540148667355526369034398030886437092045105752248699557385197826;
    uint256 constant G2Y = 633281375905621697187330766174974863687049529291089048651929454608812697683;

    // 3·G via circomlibjs.addPoint(2G, G).
    uint256 constant G3X = 2763488322167937039616325905516046217694264098671987087929565332380420898366;
    uint256 constant G3Y = 15305195750036305661220525648961313310481046260814497672243197092298550508693;

    function _G() internal pure returns (BabyJub.Point memory) {
        return BabyJub.Point(GX, GY);
    }
    function _G2() internal pure returns (BabyJub.Point memory) {
        return BabyJub.Point(G2X, G2Y);
    }
    function _G3() internal pure returns (BabyJub.Point memory) {
        return BabyJub.Point(G3X, G3Y);
    }

    function test_identity_isAdditiveZero() public view {
        BabyJub.Point memory id = BabyJub.identity();
        BabyJub.Point memory r = BabyJub.add(_G(), id);
        assertTrue(BabyJub.eq(r, _G()), "G + 0 != G");
    }

    function test_doubleG_matchesCircomlib() public view {
        BabyJub.Point memory r = BabyJub.add(_G(), _G());
        assertTrue(BabyJub.eq(r, _G2()), "G + G != 2G");
    }

    function test_tripleG_matchesCircomlib() public view {
        BabyJub.Point memory r = BabyJub.add(_G2(), _G());
        assertTrue(BabyJub.eq(r, _G3()), "2G + G != 3G");
    }

    function test_addAssociativity_pairs() public view {
        // (G + G) + G == G + (G + G)
        BabyJub.Point memory left = BabyJub.add(BabyJub.add(_G(), _G()), _G());
        BabyJub.Point memory right = BabyJub.add(_G(), BabyJub.add(_G(), _G()));
        assertTrue(BabyJub.eq(left, right), "associativity broken");
        assertTrue(BabyJub.eq(left, _G3()), "associativity result != 3G");
    }

    function test_negation_addsToIdentity() public view {
        BabyJub.Point memory negG = BabyJub.neg(_G());
        BabyJub.Point memory r = BabyJub.add(_G(), negG);
        BabyJub.Point memory id = BabyJub.identity();
        assertTrue(BabyJub.eq(r, id), "G + (-G) != identity");
    }

    function test_subtraction_inverseOfAdd() public view {
        // 3G - G == 2G
        BabyJub.Point memory r = BabyJub.sub(_G3(), _G());
        assertTrue(BabyJub.eq(r, _G2()), "3G - G != 2G");
    }

    function test_subtraction_self_isIdentity() public view {
        BabyJub.Point memory r = BabyJub.sub(_G(), _G());
        BabyJub.Point memory id = BabyJub.identity();
        assertTrue(BabyJub.eq(r, id), "G - G != identity");
    }

    function test_sum_emptyList_isIdentity() public view {
        BabyJub.Point[] memory pts = new BabyJub.Point[](0);
        BabyJub.Point memory r = BabyJub.sum(pts);
        BabyJub.Point memory id = BabyJub.identity();
        assertTrue(BabyJub.eq(r, id), "sum([]) != identity");
    }

    function test_sum_threeG_equals_3G() public view {
        BabyJub.Point[] memory pts = new BabyJub.Point[](3);
        pts[0] = _G();
        pts[1] = _G();
        pts[2] = _G();
        BabyJub.Point memory r = BabyJub.sum(pts);
        assertTrue(BabyJub.eq(r, _G3()), "sum([G,G,G]) != 3G");
    }

    function test_key_isDeterministic() public pure {
        bytes32 k1 = BabyJub.key(BabyJub.Point(GX, GY));
        bytes32 k2 = BabyJub.key(BabyJub.Point(GX, GY));
        assertEq(k1, k2, "key non-deterministic");
        bytes32 kg2 = BabyJub.key(BabyJub.Point(G2X, G2Y));
        assertTrue(k1 != kg2, "G and 2G hash collision");
    }

    /// @notice Gas profile for one BabyJub add — measure baseline before
    ///         optimization (Montgomery batch inverse, etc).
    function test_gasProfile_singleAdd() public {
        uint256 gasStart = gasleft();
        BabyJub.add(_G(), _G());
        uint256 used = gasStart - gasleft();
        emit log_named_uint("gas/add", used);
    }

    // ---------------------------------------------------------------
    // MS-6 — property-based fuzz
    // ---------------------------------------------------------------

    /// @dev Synthesize a curve point as kG via repeated add (caps `k` to keep
    ///      fuzz runs cheap — 50 adds ≈ 50K gas per call, 256 default runs
    ///      stay under the per-test budget).
    function _kG(uint256 k) internal view returns (BabyJub.Point memory acc) {
        acc = BabyJub.identity();
        uint256 capped = k % 50;
        for (uint256 i = 0; i < capped; i++) acc = BabyJub.add(acc, _G());
    }

    function testFuzz_addCommutativity(uint8 a, uint8 b) public view {
        BabyJub.Point memory p = _kG(uint256(a));
        BabyJub.Point memory q = _kG(uint256(b));
        BabyJub.Point memory pq = BabyJub.add(p, q);
        BabyJub.Point memory qp = BabyJub.add(q, p);
        assertTrue(BabyJub.eq(pq, qp), "add not commutative");
    }

    function testFuzz_addAssociativity(uint8 a, uint8 b, uint8 c) public view {
        BabyJub.Point memory p = _kG(uint256(a));
        BabyJub.Point memory q = _kG(uint256(b));
        BabyJub.Point memory r = _kG(uint256(c));
        BabyJub.Point memory left  = BabyJub.add(BabyJub.add(p, q), r);
        BabyJub.Point memory right = BabyJub.add(p, BabyJub.add(q, r));
        assertTrue(BabyJub.eq(left, right), "add not associative");
    }

    function testFuzz_negationInverse(uint8 a) public view {
        BabyJub.Point memory p = _kG(uint256(a));
        BabyJub.Point memory negP = BabyJub.neg(p);
        BabyJub.Point memory id = BabyJub.identity();
        assertTrue(BabyJub.eq(BabyJub.add(p, negP), id), "P + (-P) != id");
    }

    function testFuzz_subtractionInverseOfAdd(uint8 a, uint8 b) public view {
        BabyJub.Point memory p = _kG(uint256(a));
        BabyJub.Point memory q = _kG(uint256(b));
        BabyJub.Point memory pq = BabyJub.add(p, q);
        BabyJub.Point memory back = BabyJub.sub(pq, q);
        assertTrue(BabyJub.eq(back, p), "(P + Q) - Q != P");
    }
}
