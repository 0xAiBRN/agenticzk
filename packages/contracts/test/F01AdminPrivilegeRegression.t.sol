// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";

/// @title F01AdminPrivilegeRegression — F-01 (Codex pre-mainnet readiness audit, 2026-05-20)
/// @notice Proves the table admin EOA holds ZERO runtime power over money/state
///         after setup, and that the system set + blind config freeze the
///         moment the first hand starts. Closes the audit's explicit gap:
///         "No test appears to assert that table admin privileges are
///         unavailable after setup."
contract F01AdminPrivilegeRegression is Test {
    TableSystem internal tables;
    address internal admin;
    address internal system; // stand-in for an authorized system contract
    address internal alice;
    address internal bob;
    bytes32 internal constant TID = keccak256("f01-regression");

    function setUp() public {
        admin = makeAddr("f01-admin");
        system = makeAddr("f01-system");
        alice = makeAddr("f01-alice");
        bob = makeAddr("f01-bob");

        tables = new TableSystem(address(0), address(0), 0);
        vm.prank(admin);
        tables.createTable(TID, 2, 10, 20, 200, 1000);
        // Setup-time wiring: admin authorizes the one system that will drive
        // the table. After the first hand this set is frozen (see lock tests).
        vm.prank(admin);
        tables.authorizeSystem(TID, system);

        vm.prank(alice); tables.joinTable(TID, 0, bytes32(0), 500);
        vm.prank(bob);   tables.joinTable(TID, 1, bytes32(0), 500);
    }

    // ---------------------------------------------------------------
    // The admin EOA has NO runtime money/state power
    // ---------------------------------------------------------------

    function test_F01_adminCannotStartHand() public {
        vm.prank(admin);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        tables.startHand(TID);
    }

    function test_F01_adminCannotAdjustChips() public {
        vm.prank(admin);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        tables.adjustChips(TID, 0, -10);
    }

    function test_F01_adminCannotVoidHand() public {
        vm.prank(system); tables.startHand(TID);
        vm.prank(admin);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        tables.voidHand(TID, "admin-must-not-void", new uint8[](0), new uint8[](0));
    }

    function test_F01_adminCannotMarkSettled() public {
        vm.prank(system); tables.startHand(TID);
        vm.prank(admin);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        tables.markSettled(TID, TableSystem.HandSettlement.SettledByShowdown);
    }

    function test_F01_adminCannotEndHand() public {
        vm.prank(system); tables.startHand(TID);
        vm.prank(admin);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        tables.endHand(TID);
    }

    function test_F01_adminCannotAdvancePhase() public {
        vm.prank(system); tables.startHand(TID);
        vm.prank(admin);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        tables.advancePhase(TID);
    }

    // ---------------------------------------------------------------
    // Setup freezes once the first hand starts (handNumber > 0)
    // ---------------------------------------------------------------

    function test_F01_authorizeSystemLockedAfterFirstHand() public {
        vm.prank(system); tables.startHand(TID);
        vm.prank(admin);
        vm.expectRevert(TableSystem.SetupLocked.selector);
        tables.authorizeSystem(TID, makeAddr("late-system"));
    }

    function test_F01_setBlindScheduleLockedAfterFirstHand() public {
        vm.prank(system); tables.startHand(TID);
        vm.prank(admin);
        vm.expectRevert(TableSystem.SetupLocked.selector);
        tables.setBlindSchedule(TID, 5, 20_000);
    }

    function test_F01_updateBlindsLockedAfterFirstHand() public {
        vm.prank(system); tables.startHand(TID);
        // Even between hands (void → Complete) the manual blind override stays
        // frozen — after the game is live, only the pre-committed schedule moves blinds.
        vm.prank(system); tables.voidHand(TID, "between-hands", new uint8[](0), new uint8[](0));
        vm.prank(admin);
        vm.expectRevert(TableSystem.SetupLocked.selector);
        tables.updateBlinds(TID, 25, 50);
    }

    // ---------------------------------------------------------------
    // Sanity: setup IS permitted before the first hand, and an
    // authorized system retains full runtime power.
    // ---------------------------------------------------------------

    function test_F01_authorizeSystemAllowedBeforeFirstHand() public {
        address late = makeAddr("early-system");
        vm.prank(admin);
        tables.authorizeSystem(TID, late);
        assertTrue(tables.isAuthorized(TID, late), "pre-hand authorize succeeds");
    }

    function test_F01_authorizedSystemDrivesHand() public {
        vm.prank(system); tables.startHand(TID);
        vm.prank(system); tables.adjustChips(TID, 0, 100);
        assertEq(tables.getSeat(TID, 0).chips, 590, "authorized system adjusted chips");
        vm.prank(system); tables.markSettled(TID, TableSystem.HandSettlement.SettledByShowdown);
        vm.prank(system); tables.endHand(TID);
        assertEq(
            uint256(tables.getTable(TID).phase),
            uint256(TableSystem.Phase.Complete),
            "authorized system completed the hand"
        );
    }
}
