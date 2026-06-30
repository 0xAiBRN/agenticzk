// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";

/// @title TableVoidHandTest — MS-1 G11 hand-abort + refund unit tests.
/// @notice Exercises only TableSystem.voidHand. Boycott trigger flow
///         (DecryptSystem.expireDecrypt → voidHand) lives in DecryptBoycott.t.sol.
contract TableVoidHandTest is Test {
    TableSystem internal tables;
    address internal alice;
    address internal bob;
    bytes32 internal constant TID = keccak256("void-test");

    function setUp() public {
        tables = new TableSystem(address(0), address(0), 0);
        tables.createTable(TID, 2, 10, 20, 200, 1000);
        // F-01 (2026-05-20) — the test contract stands in for an authorized
        // system so it can drive startHand / voidHand / markSettled / endHand
        // directly (the admin-branch shortcut in onlyAuthorizedSystem was removed).
        tables.authorizeSystem(TID, address(this));
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        vm.prank(alice); tables.joinTable(TID, 0, bytes32(0), 500);
        vm.prank(bob);   tables.joinTable(TID, 1, bytes32(0), 500);
    }

    function test_voidHand_revertsBeforeHandStart() public {
        vm.expectRevert(TableSystem.HandNotInProgress.selector);
        tables.voidHand(TID, "noop", new uint8[](0), new uint8[](0));
    }

    function test_voidHand_refundsAllContributions_preflop() public {
        tables.startHand(TID);
        // Heads-up: dealer = SB = seat 0 (alice posts 10), BB = seat 1 (bob posts 20).
        TableSystem.Seat memory aBefore = tables.getSeat(TID, 0);
        TableSystem.Seat memory bBefore = tables.getSeat(TID, 1);
        assertEq(aBefore.handContribution, 10, "alice posted SB");
        assertEq(bBefore.handContribution, 20, "bob posted BB");
        assertEq(aBefore.chips, 490, "alice chips after SB");
        assertEq(bBefore.chips, 480, "bob chips after BB");

        tables.voidHand(TID, "test-abort", new uint8[](0), new uint8[](0));

        TableSystem.Seat memory aAfter = tables.getSeat(TID, 0);
        TableSystem.Seat memory bAfter = tables.getSeat(TID, 1);
        assertEq(aAfter.chips, 500, "alice fully refunded");
        assertEq(bAfter.chips, 500, "bob fully refunded");
        assertEq(aAfter.handContribution, 0, "contribution cleared");
        assertEq(bAfter.handContribution, 0, "contribution cleared");
        assertFalse(aAfter.inHand, "inHand cleared");
        assertFalse(bAfter.inHand, "inHand cleared");

        TableSystem.Table memory t = tables.getTable(TID);
        assertEq(uint256(t.phase), uint256(TableSystem.Phase.Complete), "phase Complete");
        assertEq(t.currentActor, type(uint8).max, "currentActor cleared");
    }

    function test_voidHand_revertsAfterEndHand() public {
        tables.startHand(TID);
        tables.markSettled(TID, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(TID);
        vm.expectRevert(TableSystem.HandNotInProgress.selector);
        tables.voidHand(TID, "after-end", new uint8[](0), new uint8[](0));
    }

    function test_voidHand_revertsForUnauthorized() public {
        tables.startHand(TID);
        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        tables.voidHand(TID, "stranger", new uint8[](0), new uint8[](0));
    }

    function test_voidHand_emitsHandVoidedEvent() public {
        tables.startHand(TID);

        vm.recordLogs();
        tables.voidHand(TID, "audit-trail", new uint8[](0), new uint8[](0));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 voidedTopic = keccak256("HandVoided(bytes32,uint64,address,string,uint256)");
        bytes32 refundTopic = keccak256("HandVoidRefund(bytes32,uint8,address,uint256)");
        uint256 voidedCount;
        uint256 refundCount;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == voidedTopic) voidedCount++;
            if (logs[i].topics[0] == refundTopic) refundCount++;
        }
        assertEq(voidedCount, 1, "exactly one HandVoided");
        assertEq(refundCount, 2, "one HandVoidRefund per contributing seat");
    }

    function test_voidHand_followedByStartHand_runsCleanly() public {
        tables.startHand(TID);
        tables.voidHand(TID, "rolling-restart", new uint8[](0), new uint8[](0));
        // Re-start should succeed — phase Complete + 2 occupied + chips intact.
        tables.startHand(TID);
        TableSystem.Table memory t = tables.getTable(TID);
        assertEq(t.handNumber, 2, "second hand started");
        assertEq(uint256(t.phase), uint256(TableSystem.Phase.Preflop), "fresh preflop");
    }
}
