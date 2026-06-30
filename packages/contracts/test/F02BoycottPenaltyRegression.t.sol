// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";

/// @title F02BoycottPenaltyRegression — F-02 (Codex pre-mainnet readiness audit, 2026-05-20)
/// @notice Proves the boycott-to-void exploit is closed. A seat that withholds
///         shuffle/decrypt work FORFEITS its hand contribution to the honest
///         seats (it never gets a free refund), and a third consecutive
///         boycott eliminates it from the tournament. Exercises
///         `TableSystem.voidHand` directly — the test contract stands in for
///         the authorized DealSystem / DecryptSystem timeout entrypoints.
contract F02BoycottPenaltyRegression is Test {
    TableSystem internal tables;
    address internal admin;
    address internal a; // seat 0
    address internal b; // seat 1
    address internal c; // seat 2
    bytes32 internal constant TID = keccak256("f02-regression");

    function setUp() public {
        admin = makeAddr("f02-admin");
        a = makeAddr("f02-a");
        b = makeAddr("f02-b");
        c = makeAddr("f02-c");

        tables = new TableSystem(address(0), address(0), 0);
        vm.prank(admin);
        tables.createTable(TID, 3, 10, 20, 200, 1000);
        // The test contract acts as the authorized system (stands in for
        // DealSystem / DecryptSystem, which call voidHand on the live path).
        vm.prank(admin);
        tables.authorizeSystem(TID, address(this));

        vm.prank(a); tables.joinTable(TID, 0, bytes32(0), 500);
        vm.prank(b); tables.joinTable(TID, 1, bytes32(0), 500);
        vm.prank(c); tables.joinTable(TID, 2, bytes32(0), 500);
    }

    /// @dev Start a hand and bring all three seats to an equal 100-chip
    ///      contribution so the forfeit arithmetic is easy to read.
    ///      Post-state: every seat has chips == 400, handContribution == 100.
    function _seedEqualPot() internal {
        tables.startHand(TID);
        // 3-handed startHand posts SB=10 (seat 1) and BB=20 (seat 2).
        // Top every seat up to a flat 100-chip contribution.
        _contribute(0, 100);
        _contribute(1, 90);
        _contribute(2, 80);
    }

    function _contribute(uint8 seat, uint256 amount) internal {
        tables.adjustChips(TID, seat, -int256(amount));
        tables.addHandContribution(TID, seat, amount);
    }

    function _seats(uint8 x) internal pure returns (uint8[] memory r) {
        r = new uint8[](1);
        r[0] = x;
    }

    function _none() internal pure returns (uint8[] memory r) {
        r = new uint8[](0);
    }

    // ---------------------------------------------------------------
    // Forfeit — the boycotter loses its contribution to the honest seats
    // ---------------------------------------------------------------

    function test_F02_boycotterForfeitsContributionToHonestSeats() public {
        _seedEqualPot(); // each seat: chips 400, contribution 100

        // seat 1 boycotts. Its 100-chip contribution is split between the two
        // honest seats; seat 1 gets NO refund.
        tables.voidHand(TID, "decrypt-timeout", _seats(1), _none());

        // honest seats: own 100 refunded + 50 (half of seat 1's forfeit).
        assertEq(tables.getSeat(TID, 0).chips, 550, "honest seat 0 refund + compensation");
        assertEq(tables.getSeat(TID, 2).chips, 550, "honest seat 2 refund + compensation");
        // boycotter: keeps its remaining stack, contribution is gone.
        assertEq(tables.getSeat(TID, 1).chips, 400, "boycotter forfeited its contribution");

        // Chip total conserved (3 x 500 buy-in).
        uint256 total = tables.getSeat(TID, 0).chips
            + tables.getSeat(TID, 1).chips
            + tables.getSeat(TID, 2).chips;
        assertEq(total, 1500, "chips conserved - forfeit only redistributes");

        // Per-hand state cleared, hand marked Voided.
        assertEq(tables.getSeat(TID, 1).handContribution, 0, "contribution cleared");
        assertEq(
            uint256(tables.handSettlement(TID)),
            uint256(TableSystem.HandSettlement.Voided),
            "hand marked Voided"
        );
    }

    /// @notice The exploit it kills: under the old voidHand the boycotter was
    ///         refunded its full contribution, so a player facing a loss could
    ///         reset the hand for free. Now a boycott can never return more
    ///         chips than the player put in.
    function test_F02_boycottIsNeverProfitable() public {
        _seedEqualPot();
        uint256 before = tables.getSeat(TID, 1).chips; // 400 (stack outside pot)
        tables.voidHand(TID, "shuffle-timeout", _seats(1), _none());
        // Boycotter ends with exactly its out-of-pot stack — the 100 it
        // committed is gone. A normal showdown loss costs the same 100; a
        // boycott can never be cheaper.
        assertEq(tables.getSeat(TID, 1).chips, before, "boycott returns nothing");
    }

    // ---------------------------------------------------------------
    // Third consecutive boycott — elimination from the tournament
    // ---------------------------------------------------------------

    function test_F02_thirdConsecutiveBoycottEliminates() public {
        _seedEqualPot();

        vm.recordLogs();
        // seat 1 is both an offender (forfeit) and in eliminateSeats — the
        // caller (DealSystem/DecryptSystem) passes this once the consecutive
        // timeout streak hits SLASH_TIMEOUT_THRESHOLD.
        tables.voidHand(TID, "decrypt-timeout", _seats(1), _seats(1));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Stack zeroed → eliminated.
        assertEq(tables.getSeat(TID, 1).chips, 0, "boycotter stack zeroed on 3rd strike");

        // PlayerEliminated emitted + recorded in the elimination order.
        bytes32 elimTopic = keccak256("PlayerEliminated(bytes32,uint8,address,uint256)");
        bool sawEliminated;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == elimTopic) sawEliminated = true;
        }
        assertTrue(sawEliminated, "PlayerEliminated emitted");
        assertEq(tables.eliminationOrder(TID).length, 1, "boycotter recorded in elimination order");
    }

    function test_F02_firstBoycottDoesNotEliminate() public {
        _seedEqualPot();
        // First boycott: offender only, NOT in eliminateSeats.
        tables.voidHand(TID, "decrypt-timeout", _seats(1), _none());
        assertGt(tables.getSeat(TID, 1).chips, 0, "boycotter stays in the tournament");
        assertEq(tables.eliminationOrder(TID).length, 0, "no elimination on first boycott");
    }

    // ---------------------------------------------------------------
    // Edge cases
    // ---------------------------------------------------------------

    function test_F02_everySeatBoycotts_forfeitRemovedFromPlay() public {
        _seedEqualPot();
        uint8[] memory allThree = new uint8[](3);
        allThree[0] = 0;
        allThree[1] = 1;
        allThree[2] = 2;

        tables.voidHand(TID, "decrypt-timeout", allThree, _none());

        // Nobody honest → no redistribution. Every seat forfeits its 100-chip
        // contribution; the 300 leaves play. Each keeps only its 400 stack.
        assertEq(tables.getSeat(TID, 0).chips, 400, "seat 0 forfeited, no refund");
        assertEq(tables.getSeat(TID, 1).chips, 400, "seat 1 forfeited, no refund");
        assertEq(tables.getSeat(TID, 2).chips, 400, "seat 2 forfeited, no refund");
    }

    function test_F02_noFaultVoid_refundsEveryone() public {
        _seedEqualPot();
        // Empty offender list — a no-fault void refunds every seat in full
        // (legacy behaviour, preserved for completeness).
        tables.voidHand(TID, "no-fault", _none(), _none());
        assertEq(tables.getSeat(TID, 0).chips, 500, "seat 0 fully refunded");
        assertEq(tables.getSeat(TID, 1).chips, 500, "seat 1 fully refunded");
        assertEq(tables.getSeat(TID, 2).chips, 500, "seat 2 fully refunded");
    }
}
