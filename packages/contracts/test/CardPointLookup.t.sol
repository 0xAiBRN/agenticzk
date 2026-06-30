// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import {CardPointLookup} from "../src/lib/CardPointLookup.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";

/// @notice End-to-end check that the off-chain `gen-card-points.mjs` JSON
///         lines up with the on-chain hash key. If this passes, ShowdownInvoker
///         can trust `cardIdOf[BabyJub.key(M)]` as ground truth for every
///         k = 1..52.
contract CardPointLookupTest is Test {
    CardPointLookup lookup;
    uint256[] xs;
    uint256[] ys;

    function setUp() public {
        string memory raw = vm.readFile("data/card-points.json");
        xs = new uint256[](52);
        ys = new uint256[](52);
        for (uint256 i = 0; i < 52; i++) {
            string memory base = string.concat(".points[", vm.toString(i), "]");
            xs[i] = vm.parseJsonUint(raw, string.concat(base, ".x"));
            ys[i] = vm.parseJsonUint(raw, string.concat(base, ".y"));
        }
        lookup = new CardPointLookup();
        lookup.setCards(0, 52, xs, ys);
        lookup.lock();
    }

    function test_lookup_card1_matches_G() public view {
        // Card 1 (== 2 of clubs in our convention) is m_1 = G itself.
        bytes32 k = keccak256(abi.encodePacked(xs[0], ys[0]));
        assertEq(lookup.cardIdOf(k), 1);
    }

    function test_lookup_card52_matches_lastEntry() public view {
        bytes32 k = keccak256(abi.encodePacked(xs[51], ys[51]));
        assertEq(lookup.cardIdOf(k), 52);
    }

    function test_lookup_unknownPoint_returnsZero() public view {
        // identity (0, 1) is not a card (k=0 reserved).
        bytes32 k = keccak256(abi.encodePacked(uint256(0), uint256(1)));
        assertEq(lookup.cardIdOf(k), 0);
    }

    function test_lookup_via_BabyJubKey() public view {
        // Same hashing path the showdown invoker will use:
        // BabyJub.key(point) → keccak256(abi.encodePacked(x, y)).
        BabyJub.Point memory m2 = BabyJub.Point(xs[1], ys[1]);
        assertEq(lookup.cardIdOf(BabyJub.key(m2)), 2);
    }

    function test_lookup_allCards_uniqueAndComplete() public view {
        // Sanity: every k = 1..52 maps to its own slot, no collisions.
        for (uint8 k = 1; k <= 52; k++) {
            bytes32 h = keccak256(abi.encodePacked(xs[k - 1], ys[k - 1]));
            assertEq(lookup.cardIdOf(h), k, "slot mismatch");
        }
    }

    function test_setCards_rejectsBadLength() public {
        CardPointLookup fresh = new CardPointLookup();
        // setCards(0, 8, …) expects exactly 8 entries; pass 7.
        uint256[] memory short_ = new uint256[](7);
        uint256[] memory ok = new uint256[](8);
        for (uint256 i = 0; i < 7; i++) { short_[i] = xs[i]; }
        for (uint256 i = 0; i < 8; i++) { ok[i] = ys[i]; }
        vm.expectRevert(CardPointLookup.LengthMismatch.selector);
        fresh.setCards(0, 8, short_, ok);
    }

    function test_setCards_rejectsDuplicate() public {
        CardPointLookup fresh = new CardPointLookup();
        // Two slots collide on (xs[0], ys[0]) (== G). Slot 1 == G passes; slot 2
        // must be 2·G per the M-4 k·G chain (derin audit 2026-06-10), so a
        // duplicate G is now rejected as NonCanonicalPoint(2) — the chain fires
        // before (and strictly subsumes) the legacy DuplicatePoint backstop. A
        // duplicate can no longer be loaded at all: canonical k·G points are
        // distinct by construction, so DuplicatePoint is now unreachable
        // defensive code.
        uint256[] memory dx = new uint256[](2);
        uint256[] memory dy = new uint256[](2);
        dx[0] = xs[0]; dy[0] = ys[0];
        dx[1] = xs[0]; dy[1] = ys[0];
        vm.expectRevert(abi.encodeWithSelector(CardPointLookup.NonCanonicalPoint.selector, uint8(2)));
        fresh.setCards(0, 2, dx, dy);
    }

    /// @dev MS-4 K1 — first slot must equal canonical BabyJub generator.
    function test_setCards_rejectsWrongGenerator() public {
        CardPointLookup fresh = new CardPointLookup();
        // Flip first entry to 2G — still on-curve + in-subgroup, but ≠ G.
        BabyJub.Point memory g = BabyJub.Point(BabyJub.GX, BabyJub.GY);
        BabyJub.Point memory g2 = BabyJub.add(g, g);
        uint256[] memory bx = new uint256[](1);
        uint256[] memory by = new uint256[](1);
        bx[0] = g2.x;
        by[0] = g2.y;
        vm.expectRevert(CardPointLookup.GeneratorMismatch.selector);
        fresh.setCards(0, 1, bx, by);
    }

    /// @dev MS-4 K1 — every slot must lie on the BabyJubJub curve.
    function test_setCards_rejectsOffCurvePoint() public {
        CardPointLookup fresh = new CardPointLookup();
        // Seed slot 0 with G cleanly, then attempt slot 1 with (1, 2) — off-curve.
        uint256[] memory bx0 = new uint256[](1);
        uint256[] memory by0 = new uint256[](1);
        bx0[0] = xs[0]; by0[0] = ys[0];
        fresh.setCards(0, 1, bx0, by0);

        uint256[] memory bx = new uint256[](1);
        uint256[] memory by = new uint256[](1);
        bx[0] = 1;
        by[0] = 2;
        vm.expectRevert(abi.encodeWithSelector(CardPointLookup.PointOffCurve.selector, uint8(2)));
        fresh.setCards(1, 2, bx, by);
    }

    /// @notice MB-2 (audit 2026-05-13) — every card point must live in the
    ///         prime-order subgroup. BabyJubJub cofactor h=8 means an on-curve
    ///         point can still sit in a small-order torsion component, which
    ///         enables the classical small-subgroup attack: ElGamal operations
    ///         leak the secret scalar mod h, reducing the 252-bit DLP to a
    ///         3-bit brute force and breaking card privacy.
    ///
    ///         Test vector: (0, P-1) — order-2 torsion point. On-curve
    ///         (0 + (-1)² = 1 + 0 ✅) but 2·(0,-1) = (0,1) = identity, so it
    ///         lies outside the prime-order subgroup.
    function test_setCards_rejectsTorsionPoint() public {
        CardPointLookup fresh = new CardPointLookup();
        // Seed slot 0 with G so the next batch starts at slot 1.
        uint256[] memory bx0 = new uint256[](1);
        uint256[] memory by0 = new uint256[](1);
        bx0[0] = xs[0]; by0[0] = ys[0];
        fresh.setCards(0, 1, bx0, by0);

        // Slot 1 (card 2) → order-2 torsion. Field prime P matches BabyJub.sol.
        uint256 P = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
        uint256[] memory bx = new uint256[](1);
        uint256[] memory by = new uint256[](1);
        bx[0] = 0;
        by[0] = P - 1;

        // Sanity: torsion point IS on-curve (so we know the subgroup check is
        // what catches it, not the cheaper isOnCurve check).
        assertTrue(BabyJub.isOnCurve(BabyJub.Point(bx[0], by[0])), "torsion vector must satisfy curve eq");
        assertFalse(
            BabyJub.isInPrimeOrderSubgroup(BabyJub.Point(bx[0], by[0])),
            "torsion vector must fail subgroup check"
        );

        vm.expectRevert(abi.encodeWithSelector(CardPointLookup.PointNotInSubgroup.selector, uint8(2)));
        fresh.setCards(1, 2, bx, by);
    }

    /// @notice Strict sequential — `start` must equal nextSlot, so batches
    ///         cannot skip or overlap.
    function test_setCards_rejectsSkippedSlot() public {
        CardPointLookup fresh = new CardPointLookup();
        uint256[] memory bx = new uint256[](5);
        uint256[] memory by = new uint256[](5);
        for (uint256 i = 0; i < 5; i++) { bx[i] = xs[i + 5]; by[i] = ys[i + 5]; }
        vm.expectRevert(CardPointLookup.InvalidRange.selector);
        fresh.setCards(5, 10, bx, by); // nextSlot is 0, not 5
    }

    /// @notice Only the deployer can populate the mapping.
    function test_setCards_rejectsNonDeployer() public {
        CardPointLookup fresh = new CardPointLookup();
        uint256[] memory bx = new uint256[](1);
        uint256[] memory by = new uint256[](1);
        bx[0] = xs[0]; by[0] = ys[0];

        vm.prank(address(0xBAD));
        vm.expectRevert(CardPointLookup.NotDeployer.selector);
        fresh.setCards(0, 1, bx, by);
    }

    /// @notice After lock(), setCards permanently reverts.
    function test_setCards_rejectsAfterLock() public {
        // setUp() already locked the default `lookup`. Try to append.
        uint256[] memory bx = new uint256[](1);
        uint256[] memory by = new uint256[](1);
        bx[0] = xs[0]; by[0] = ys[0];
        vm.expectRevert(CardPointLookup.AlreadyLocked.selector);
        lookup.setCards(52, 53, bx, by);
    }

    /// @notice lock() requires the full 52 cards to be loaded first.
    function test_lock_rejectsIncompleteInit() public {
        CardPointLookup fresh = new CardPointLookup();
        uint256[] memory bx = new uint256[](10);
        uint256[] memory by = new uint256[](10);
        for (uint256 i = 0; i < 10; i++) { bx[i] = xs[i]; by[i] = ys[i]; }
        fresh.setCards(0, 10, bx, by);
        vm.expectRevert(CardPointLookup.IncompleteInit.selector);
        fresh.lock();
    }

    /// @notice Only the deployer can lock.
    function test_lock_rejectsNonDeployer() public {
        CardPointLookup fresh = new CardPointLookup();
        fresh.setCards(0, 52, xs, ys);
        vm.prank(address(0xBAD));
        vm.expectRevert(CardPointLookup.NotDeployer.selector);
        fresh.lock();
    }

    /// @notice Cannot lock twice.
    function test_lock_rejectsDoubleLock() public {
        vm.expectRevert(CardPointLookup.AlreadyLocked.selector);
        lookup.lock();
    }

    /// @notice Realistic deploy flow on Arc: 4 suit-sized batches of 13.
    ///         Each batch ~7-8M gas, well under Arc's per-tx block limit.
    function test_setCards_fourSuitBatches() public {
        CardPointLookup fresh = new CardPointLookup();
        for (uint8 suit = 0; suit < 4; suit++) {
            uint8 start = suit * 13;
            uint8 end = start + 13;
            uint256[] memory bx = new uint256[](13);
            uint256[] memory by = new uint256[](13);
            for (uint256 i = 0; i < 13; i++) {
                bx[i] = xs[start + i];
                by[i] = ys[start + i];
            }
            fresh.setCards(start, end, bx, by);
            assertEq(fresh.nextSlot(), end, "nextSlot must advance");
        }
        assertEq(fresh.nextSlot(), 52, "all 52 cards loaded");
        fresh.lock();
        assertTrue(fresh.locked(), "locked flag set");

        // Spot-check a few entries to confirm batch boundaries did not
        // corrupt the mapping.
        assertEq(fresh.cardIdOf(keccak256(abi.encodePacked(xs[0], ys[0]))), 1);
        assertEq(fresh.cardIdOf(keccak256(abi.encodePacked(xs[12], ys[12]))), 13);
        assertEq(fresh.cardIdOf(keccak256(abi.encodePacked(xs[13], ys[13]))), 14);
        assertEq(fresh.cardIdOf(keccak256(abi.encodePacked(xs[51], ys[51]))), 52);
    }

    /// @notice Gas profile for one lookup — measure baseline.
    function test_gasProfile_singleLookup() public {
        bytes32 k = keccak256(abi.encodePacked(xs[25], ys[25]));
        uint256 gasStart = gasleft();
        lookup.cardIdOf(k);
        uint256 used = gasStart - gasleft();
        emit log_named_uint("gas/lookup", used);
    }
}
