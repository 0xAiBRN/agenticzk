// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

contract TableSystemTest is Test {
    TableSystem ts;

    address admin = address(0xA11CE);
    address alice = address(0xA1);
    address bob   = address(0xB0B);
    address carol = address(0xCA);
    address dave  = address(0xDA);
    address betSystem = address(0xBE7);

    bytes32 constant TABLE_ID = keccak256("table_1");
    uint256 constant SMALL_BLIND = 10;
    uint256 constant BIG_BLIND   = 20;
    uint256 constant MIN_BUY_IN  = 200;
    uint256 constant MAX_BUY_IN  = 2000;
    uint8   constant MAX_SEATS   = 6;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        // 2026-05-10 — High #7-B advancePhase guard. Bu fixture'da gerçek
        // BetSystem yok; round-complete view'ı her zaman true dönen stub bağla.
        ts.setBetSystem(address(new MockBetSystem()));
        vm.prank(admin);
        ts.createTable(TABLE_ID, MAX_SEATS, SMALL_BLIND, BIG_BLIND, MIN_BUY_IN, MAX_BUY_IN);
    }

    function _join(address who, uint8 seat, uint256 chips) internal {
        vm.prank(who);
        ts.joinTable(TABLE_ID, seat, bytes32(0), chips);
    }

    function _authorizeBetSystem() internal {
        vm.prank(admin);
        ts.authorizeSystem(TABLE_ID, betSystem);
    }

    // ---------------------------------------------------------------
    // createTable
    // ---------------------------------------------------------------

    function test_createTable_storesConfig() public view {
        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(t.admin, admin);
        assertEq(t.maxSeats, MAX_SEATS);
        assertEq(t.smallBlind, SMALL_BLIND);
        assertEq(t.bigBlind, BIG_BLIND);
        assertEq(t.minBuyIn, MIN_BUY_IN);
        assertEq(t.maxBuyIn, MAX_BUY_IN);
        assertEq(t.occupiedCount, 0);
        assertEq(uint8(t.phase), uint8(TableSystem.Phase.WaitingForPlayers));
    }

    function test_createTable_revertsOnInvalidMaxSeats() public {
        vm.expectRevert(TableSystem.InvalidMaxSeats.selector);
        vm.prank(admin);
        ts.createTable(keccak256("t2"), 1, SMALL_BLIND, BIG_BLIND, MIN_BUY_IN, MAX_BUY_IN);

        vm.expectRevert(TableSystem.InvalidMaxSeats.selector);
        vm.prank(admin);
        ts.createTable(keccak256("t3"), 10, SMALL_BLIND, BIG_BLIND, MIN_BUY_IN, MAX_BUY_IN);
    }

    function test_createTable_revertsOnInvalidBlinds() public {
        vm.expectRevert(TableSystem.InvalidBlinds.selector);
        vm.prank(admin);
        ts.createTable(keccak256("t2"), MAX_SEATS, 0, BIG_BLIND, MIN_BUY_IN, MAX_BUY_IN);

        vm.expectRevert(TableSystem.InvalidBlinds.selector);
        vm.prank(admin);
        ts.createTable(keccak256("t3"), MAX_SEATS, 10, 15, MIN_BUY_IN, MAX_BUY_IN); // bb < 2*sb
    }

    function test_createTable_revertsOnInvalidBuyInRange() public {
        vm.expectRevert(TableSystem.InvalidBuyInRange.selector);
        vm.prank(admin);
        ts.createTable(keccak256("t2"), MAX_SEATS, SMALL_BLIND, BIG_BLIND, 100, MAX_BUY_IN); // min < 10*bb

        vm.expectRevert(TableSystem.InvalidBuyInRange.selector);
        vm.prank(admin);
        ts.createTable(keccak256("t3"), MAX_SEATS, SMALL_BLIND, BIG_BLIND, MIN_BUY_IN, 100); // max < min
    }

    function test_createTable_revertsOnDuplicate() public {
        vm.expectRevert(TableSystem.AlreadyJoined.selector);
        vm.prank(admin);
        ts.createTable(TABLE_ID, MAX_SEATS, SMALL_BLIND, BIG_BLIND, MIN_BUY_IN, MAX_BUY_IN);
    }

    // ---------------------------------------------------------------
    // authorizeSystem
    // ---------------------------------------------------------------

    function test_authorizeSystem_onlyAdmin() public {
        vm.prank(alice);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        ts.authorizeSystem(TABLE_ID, betSystem);

        vm.prank(admin);
        ts.authorizeSystem(TABLE_ID, betSystem);
        assertTrue(ts.isAuthorized(TABLE_ID, betSystem));
    }

    // ---------------------------------------------------------------
    // joinTable / leaveTable
    // ---------------------------------------------------------------

    function test_joinTable_happy() public {
        _join(alice, 0, MIN_BUY_IN);
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, 0);
        assertEq(s.player, alice);
        assertEq(s.chips, MIN_BUY_IN);
        assertTrue(s.occupied);
        assertFalse(s.inHand);

        (uint8 seatIdx, bool has) = ts.seatOf(TABLE_ID, alice);
        assertEq(seatIdx, 0);
        assertTrue(has);
    }

    function test_joinTable_seatOutOfRange() public {
        vm.expectRevert(TableSystem.SeatOutOfRange.selector);
        _join(alice, MAX_SEATS, MIN_BUY_IN);
    }

    function test_joinTable_seatTaken() public {
        _join(alice, 0, MIN_BUY_IN);
        vm.expectRevert(TableSystem.SeatTaken.selector);
        _join(bob, 0, MIN_BUY_IN);
    }

    function test_joinTable_alreadyJoined() public {
        _join(alice, 0, MIN_BUY_IN);
        vm.expectRevert(TableSystem.AlreadyJoined.selector);
        _join(alice, 1, MIN_BUY_IN);
    }

    function test_joinTable_buyInTooLow() public {
        vm.expectRevert(TableSystem.BuyInOutOfRange.selector);
        _join(alice, 0, MIN_BUY_IN - 1);
    }

    function test_joinTable_buyInTooHigh() public {
        vm.expectRevert(TableSystem.BuyInOutOfRange.selector);
        _join(alice, 0, MAX_BUY_IN + 1);
    }

    function test_joinTable_tableNotFound() public {
        vm.expectRevert(TableSystem.TableNotFound.selector);
        vm.prank(alice);
        ts.joinTable(keccak256("nonexistent"), 0, bytes32(0), MIN_BUY_IN);
    }

    function test_leaveTable_happy() public {
        _join(alice, 0, MIN_BUY_IN);
        vm.prank(alice);
        ts.leaveTable(TABLE_ID);

        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, 0);
        assertFalse(s.occupied);

        (, bool has) = ts.seatOf(TABLE_ID, alice);
        assertFalse(has);

        assertEq(ts.getTable(TABLE_ID).occupiedCount, 0);
    }

    function test_leaveTable_duringHand_reverts() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        vm.prank(alice);
        vm.expectRevert(TableSystem.MustLeaveBetweenHands.selector);
        ts.leaveTable(TABLE_ID);
    }

    function test_leaveTable_notSeated() public {
        vm.prank(alice);
        vm.expectRevert(TableSystem.NotSeated.selector);
        ts.leaveTable(TABLE_ID);
    }

    // ---------------------------------------------------------------
    // startHand + blind posting
    // ---------------------------------------------------------------

    function test_startHand_requiresAuth() public {
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        vm.prank(alice);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        ts.startHand(TABLE_ID);
    }

    function test_startHand_needsTwoPlayers() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        vm.prank(betSystem);
        vm.expectRevert(TableSystem.NotEnoughPlayersToStart.selector);
        ts.startHand(TABLE_ID);
    }

    function test_startHand_headsUp_dealerIsSBAndFirstActor() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 2, MIN_BUY_IN);

        vm.prank(betSystem);
        (uint64 handNumber, uint8 dealer, uint8 sbSeat, uint8 bbSeat, uint8 firstActor) = ts.startHand(TABLE_ID);

        assertEq(handNumber, 1);
        // 2-player: dealer = SB = first actor
        assertEq(dealer, sbSeat);
        assertEq(firstActor, dealer);
        // Dealer is first active seat after type(uint8).max (wraps to 0), so Alice (seat 0)
        assertEq(dealer, 0);
        assertEq(bbSeat, 2); // next active after seat 0

        // Blinds posted
        TableSystem.Seat memory sbs = ts.getSeat(TABLE_ID, sbSeat);
        TableSystem.Seat memory bbs = ts.getSeat(TABLE_ID, bbSeat);
        assertEq(sbs.currentBet, SMALL_BLIND);
        assertEq(sbs.chips, MIN_BUY_IN - SMALL_BLIND);
        assertEq(bbs.currentBet, BIG_BLIND);
        assertEq(bbs.chips, MIN_BUY_IN - BIG_BLIND);

        // Phase advanced
        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(uint8(t.phase), uint8(TableSystem.Phase.Preflop));
        assertEq(t.currentActor, firstActor);
    }

    function test_startHand_threePlayer_UTGActsFirst() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        _join(carol, 2, MIN_BUY_IN);

        vm.prank(betSystem);
        (, uint8 dealer, uint8 sbSeat, uint8 bbSeat, uint8 firstActor) = ts.startHand(TABLE_ID);
        // First hand: dealer = first active seat (0), SB = 1, BB = 2, UTG = 0 (wrap)
        assertEq(dealer, 0);
        assertEq(sbSeat, 1);
        assertEq(bbSeat, 2);
        assertEq(firstActor, 0); // UTG is seat after BB (wrap)
    }

    function test_startHand_skipsEmptySeats() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 3, MIN_BUY_IN);
        _join(carol, 5, MIN_BUY_IN);

        vm.prank(betSystem);
        (, uint8 dealer, uint8 sbSeat, uint8 bbSeat,) = ts.startHand(TABLE_ID);
        // First active after max uint8 = seat 0. SB = next active = 3. BB = next active = 5.
        assertEq(dealer, 0);
        assertEq(sbSeat, 3);
        assertEq(bbSeat, 5);
    }

    function test_startHand_rotatesDealer() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        _join(carol, 2, MIN_BUY_IN);

        vm.prank(betSystem);
        (, uint8 dealer1,,,) = ts.startHand(TABLE_ID);
        vm.prank(betSystem);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        vm.prank(betSystem);
        ts.endHand(TABLE_ID);

        vm.prank(betSystem);
        (, uint8 dealer2,,,) = ts.startHand(TABLE_ID);
        assertEq(dealer1, 0);
        assertEq(dealer2, 1);

        vm.prank(betSystem);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        vm.prank(betSystem);
        ts.endHand(TABLE_ID);
        vm.prank(betSystem);
        (, uint8 dealer3,,,) = ts.startHand(TABLE_ID);
        assertEq(dealer3, 2);
    }

    function test_startHand_blindShortAllIn() public {
        _authorizeBetSystem();
        // Alice has only BIG_BLIND - 1 chips; when she posts BB she goes all-in
        // But we need players with valid buy-in. Let's seat her with MIN_BUY_IN, then adjust chips.
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        // Drain alice's chips so she can only post partial small blind
        vm.prank(betSystem);
        ts.adjustChips(TABLE_ID, 0, -int256(MIN_BUY_IN - 5)); // alice now has 5 chips

        vm.prank(betSystem);
        (, uint8 dealer, uint8 sbSeat,,) = ts.startHand(TABLE_ID);
        // Heads-up: dealer = SB = alice (seat 0)
        assertEq(sbSeat, 0);
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, 0);
        assertEq(s.currentBet, 5); // partial blind
        assertEq(s.chips, 0);
        assertTrue(s.allIn);
        assertEq(dealer, 0);
    }

    function test_startHand_incrementsHandNumber() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);

        vm.prank(betSystem);
        (uint64 h1,,,,) = ts.startHand(TABLE_ID);
        vm.prank(betSystem);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        vm.prank(betSystem);
        ts.endHand(TABLE_ID);
        vm.prank(betSystem);
        (uint64 h2,,,,) = ts.startHand(TABLE_ID);

        assertEq(h1, 1);
        assertEq(h2, 2);
    }

    // ---------------------------------------------------------------
    // advancePhase
    // ---------------------------------------------------------------

    function test_advancePhase_sequence() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        _join(carol, 2, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        vm.prank(betSystem);
        TableSystem.Phase p = ts.advancePhase(TABLE_ID);
        assertEq(uint8(p), uint8(TableSystem.Phase.Flop));

        vm.prank(betSystem);
        p = ts.advancePhase(TABLE_ID);
        assertEq(uint8(p), uint8(TableSystem.Phase.Turn));

        vm.prank(betSystem);
        p = ts.advancePhase(TABLE_ID);
        assertEq(uint8(p), uint8(TableSystem.Phase.River));

        vm.prank(betSystem);
        p = ts.advancePhase(TABLE_ID);
        assertEq(uint8(p), uint8(TableSystem.Phase.Showdown));
    }

    function test_advancePhase_resetsCurrentBet() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        // After startHand, SB = BIG_BLIND set (heads-up: dealer = SB, alice seat 0, chips MIN - SB - ?)
        // Wait: heads-up means dealer = SB = alice seat 0 with BIG_BLIND posted? No — dealer=SB posts SMALL_BLIND.
        TableSystem.Seat memory a0 = ts.getSeat(TABLE_ID, 0);
        assertEq(a0.currentBet, SMALL_BLIND);

        vm.prank(betSystem);
        ts.advancePhase(TABLE_ID); // to Flop

        TableSystem.Seat memory a1 = ts.getSeat(TABLE_ID, 0);
        assertEq(a1.currentBet, 0); // reset on new round
        assertEq(a1.handContribution, SMALL_BLIND); // preserved across phases
    }

    function test_advancePhase_requiresInProgress() public {
        _authorizeBetSystem();
        vm.prank(betSystem);
        vm.expectRevert(TableSystem.HandNotInProgress.selector);
        ts.advancePhase(TABLE_ID);
    }

    function test_advancePhase_postFlopActor() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        _join(carol, 2, MIN_BUY_IN);

        vm.prank(betSystem);
        (,uint8 dealer,,,) = ts.startHand(TABLE_ID);
        assertEq(dealer, 0);

        vm.prank(betSystem);
        ts.advancePhase(TABLE_ID); // Flop

        // Post-flop first actor is the first eligible seat left of dealer (seat 1 = bob)
        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(t.currentActor, 1);
    }

    // ---------------------------------------------------------------
    // endHand
    // ---------------------------------------------------------------

    function test_endHand_clearsPerHandState() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.startHand(TABLE_ID);
        vm.prank(betSystem);
        ts.setSeatFlag(TABLE_ID, 0, TableSystem.SeatFlag.Folded, true);
        vm.prank(betSystem);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        vm.prank(betSystem);
        ts.endHand(TABLE_ID);

        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(uint8(t.phase), uint8(TableSystem.Phase.Complete));

        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, 0);
        assertFalse(s.folded);
        assertFalse(s.inHand);
        assertFalse(s.allIn);
        assertEq(s.currentBet, 0);
        assertEq(s.handContribution, 0);
    }

    // ---------------------------------------------------------------
    // adjustChips / setSeatFlag / setCurrentBet / addHandContribution
    // ---------------------------------------------------------------

    function test_adjustChips_increment() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.adjustChips(TABLE_ID, 0, 50);

        assertEq(ts.getSeat(TABLE_ID, 0).chips, MIN_BUY_IN + 50);
    }

    function test_adjustChips_decrement() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.adjustChips(TABLE_ID, 0, -50);

        assertEq(ts.getSeat(TABLE_ID, 0).chips, MIN_BUY_IN - 50);
    }

    function test_adjustChips_notAuthorized() public {
        _join(alice, 0, MIN_BUY_IN);
        vm.prank(bob);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        ts.adjustChips(TABLE_ID, 0, 50);
    }

    function test_setSeatFlag_allThree() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);

        vm.startPrank(betSystem);
        ts.setSeatFlag(TABLE_ID, 0, TableSystem.SeatFlag.InHand, true);
        ts.setSeatFlag(TABLE_ID, 0, TableSystem.SeatFlag.Folded, true);
        ts.setSeatFlag(TABLE_ID, 0, TableSystem.SeatFlag.AllIn, true);
        vm.stopPrank();

        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, 0);
        assertTrue(s.inHand);
        assertTrue(s.folded);
        assertTrue(s.allIn);
    }

    function test_setCurrentActor_authorized() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        vm.prank(betSystem);
        ts.setCurrentActor(TABLE_ID, 1);
        assertEq(ts.getTable(TABLE_ID).currentActor, 1);
    }

    // ---------------------------------------------------------------
    // activeSeats view
    // ---------------------------------------------------------------

    function test_activeSeats_filterOccupiedInHandNotFolded() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        _join(carol, 2, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        uint8[] memory active = ts.activeSeats(TABLE_ID);
        assertEq(active.length, 3);
        assertEq(active[0], 0);
        assertEq(active[1], 1);
        assertEq(active[2], 2);

        vm.prank(betSystem);
        ts.setSeatFlag(TABLE_ID, 1, TableSystem.SeatFlag.Folded, true);

        active = ts.activeSeats(TABLE_ID);
        assertEq(active.length, 2);
        assertEq(active[0], 0);
        assertEq(active[1], 2);
    }

    // ---------------------------------------------------------------
    // Complex flow: 4-player hand through showdown
    // ---------------------------------------------------------------

    function test_fullHandLifecycle_4Players() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        _join(carol, 2, MIN_BUY_IN);
        _join(dave, 3, MIN_BUY_IN);

        vm.startPrank(betSystem);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID); // Flop
        ts.advancePhase(TABLE_ID); // Turn
        ts.advancePhase(TABLE_ID); // River
        ts.advancePhase(TABLE_ID); // Showdown
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();

        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(uint8(t.phase), uint8(TableSystem.Phase.Complete));
        assertEq(t.handNumber, 1);

        // Next hand can start
        vm.prank(betSystem);
        (uint64 h2,,,,) = ts.startHand(TABLE_ID);
        assertEq(h2, 2);
    }

    // ---------------------------------------------------------------
    // updateBlinds (manual override)
    // ---------------------------------------------------------------

    function test_updateBlinds_admin_succeeds_betweenHands() public {
        vm.prank(admin);
        ts.updateBlinds(TABLE_ID, 25, 50);
        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(t.smallBlind, 25);
        assertEq(t.bigBlind, 50);
    }

    function test_updateBlinds_nonAdmin_reverts() public {
        vm.prank(alice);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        ts.updateBlinds(TABLE_ID, 25, 50);
    }

    function test_updateBlinds_invalidBlinds_reverts() public {
        vm.prank(admin);
        vm.expectRevert(TableSystem.InvalidBlinds.selector);
        ts.updateBlinds(TABLE_ID, 25, 30); // bb < sb*2
    }

    function test_updateBlinds_handInProgress_reverts() public {
        _authorizeBetSystem();
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        // F-01 — updateBlinds is setup-only; once handNumber > 0 it is frozen.
        vm.prank(admin);
        vm.expectRevert(TableSystem.SetupLocked.selector);
        ts.updateBlinds(TABLE_ID, 25, 50);
    }

    // ---------------------------------------------------------------
    // setBlindSchedule + auto-escalation in startHand
    // ---------------------------------------------------------------

    function test_setBlindSchedule_admin_storesValues() public {
        vm.prank(admin);
        ts.setBlindSchedule(TABLE_ID, 4, 20_000); // every 4 hands, 2x
        TableSystem.BlindSchedule memory s = ts.blindSchedule(TABLE_ID);
        assertEq(s.period, 4);
        assertEq(s.multiplierBps, 20_000);
        assertEq(s.lastEscalationHand, 0);
    }

    function test_setBlindSchedule_nonAdmin_reverts() public {
        vm.prank(alice);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        ts.setBlindSchedule(TABLE_ID, 4, 20_000);
    }

    function test_setBlindSchedule_invalidMultiplier_reverts() public {
        vm.prank(admin);
        vm.expectRevert(TableSystem.InvalidSchedule.selector);
        ts.setBlindSchedule(TABLE_ID, 4, 5_000); // < 1x
    }

    function test_blindSchedule_disabled_byDefault_noEscalation() public {
        _authorizeBetSystem();
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);

        // Run 3 hands; blinds should never change.
        for (uint i = 0; i < 3; i++) {
            vm.startPrank(betSystem);
            ts.startHand(TABLE_ID);
            ts.advancePhase(TABLE_ID);
            ts.advancePhase(TABLE_ID);
            ts.advancePhase(TABLE_ID);
            ts.advancePhase(TABLE_ID);
            ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
            ts.endHand(TABLE_ID);
            vm.stopPrank();
        }
        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(t.smallBlind, SMALL_BLIND);
        assertEq(t.bigBlind, BIG_BLIND);
    }

    function test_blindSchedule_autoEscalates_atPeriod() public {
        vm.prank(admin);
        ts.setBlindSchedule(TABLE_ID, 2, 20_000); // every 2 hands, 2x

        _authorizeBetSystem();
        _join(alice, 0, 2000);
        _join(bob, 1, 2000);

        // Hand 1: handNumber 0 → 1, nextHand=1, period=2 → no escalate
        vm.startPrank(betSystem);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
        TableSystem.Table memory t1 = ts.getTable(TABLE_ID);
        assertEq(t1.smallBlind, SMALL_BLIND, "hand1: blinds unchanged");

        // Hand 2: nextHand=2, lastEscalation=0, 2-0>=2 → escalate
        vm.startPrank(betSystem);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
        TableSystem.Table memory t2 = ts.getTable(TABLE_ID);
        assertEq(t2.smallBlind, SMALL_BLIND * 2, "hand2: doubled");
        assertEq(t2.bigBlind, BIG_BLIND * 2);

        // Hand 3: nextHand=3, lastEscalation=2, 3-2<2 → no escalate
        vm.startPrank(betSystem);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
        TableSystem.Table memory t3 = ts.getTable(TABLE_ID);
        assertEq(t3.smallBlind, SMALL_BLIND * 2, "hand3: still doubled");

        // Hand 4: nextHand=4, lastEscalation=2, 4-2>=2 → escalate again (4x)
        vm.startPrank(betSystem);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
        TableSystem.Table memory t4 = ts.getTable(TABLE_ID);
        assertEq(t4.smallBlind, SMALL_BLIND * 4, "hand4: 4x");
        assertEq(t4.bigBlind, BIG_BLIND * 4);
    }

    // ---------------------------------------------------------------
    // audit 2026-05-22 K#2 — markSettled overwrite + voidHand subset
    // ---------------------------------------------------------------

    /// @dev markSettled idempotent-değil overwrite koruması: aynı el için ikinci
    ///      çağrı `AlreadySettled` ile revert eder; startHand resetler.
    function test_markSettled_overwrite_reverts() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        // İlk markSettled başarılı.
        vm.prank(betSystem);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);

        // Aynı el için ikinci markSettled — overwrite reddedilmeli.
        vm.prank(betSystem);
        vm.expectRevert(TableSystem.AlreadySettled.selector);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByFold);

        // endHand + yeni el → startHand settlement'ı resetler, tekrar set edilebilir.
        vm.prank(betSystem);
        ts.endHand(TABLE_ID);
        vm.prank(betSystem);
        ts.startHand(TABLE_ID);
        vm.prank(betSystem);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByFold);
    }

    /// @dev voidHand eliminateSeats, offenderSeats'in alt kümesi olmalı; dürüst
    ///      bir oyuncu (offender olmayan seat) elenemez.
    function test_voidHand_nonSubset_reverts() public {
        _authorizeBetSystem();
        _join(alice, 0, MIN_BUY_IN);
        _join(bob, 1, MIN_BUY_IN);
        _join(carol, 2, MIN_BUY_IN);

        vm.prank(betSystem);
        ts.startHand(TABLE_ID);

        // offenderSeats = [1], eliminateSeats = [2] — seat 2 offender değil.
        uint8[] memory offenders = new uint8[](1);
        offenders[0] = 1;
        uint8[] memory eliminate = new uint8[](1);
        eliminate[0] = 2;
        vm.prank(betSystem);
        vm.expectRevert(TableSystem.EliminateNotSubset.selector);
        ts.voidHand(TABLE_ID, "non-subset", offenders, eliminate);

        // Doğru kullanım: eliminateSeats ⊆ offenderSeats → başarılı.
        uint8[] memory eliminateOk = new uint8[](1);
        eliminateOk[0] = 1;
        vm.prank(betSystem);
        ts.voidHand(TABLE_ID, "valid-subset", offenders, eliminateOk);

        TableSystem.Table memory t = ts.getTable(TABLE_ID);
        assertEq(uint256(t.phase), uint256(TableSystem.Phase.Complete), "void to Complete");
    }
}
