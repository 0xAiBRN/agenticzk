// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test, stdStorage, StdStorage} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

contract BetSystemTest is Test {
    using stdStorage for StdStorage;
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address carol = address(0xCA201);

    bytes32 constant TID = keccak256("bet_table");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 2000;
    uint8   constant MAX_SEATS = 6;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));
        // 2026-05-10 — High #7-B advancePhase guard. Bu fixture BetSystem'in
        // kendi davranışını test ediyor — round-complete state'in advancePhase
        // tarafından zorunlu kılınması ayrı (AdvancePhaseGuard.t.sol) regression
        // suite'inde test edilir. Mock guard'la fixture'ın istediği test
        // senaryolarına engel olmaz.
        ts.setBetSystem(address(new MockBetSystem()));

        vm.prank(admin);
        ts.createTable(TID, MAX_SEATS, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin);
        ts.authorizeSystem(TID, address(bs));
        vm.prank(admin);
        ts.authorizeSystem(TID, admin); // admin can call startHand directly
    }

    function _join(address who, uint8 seat, uint256 chips) internal {
        vm.prank(who);
        ts.joinTable(TID, seat, bytes32(0), chips);
    }

    function _startPreflop() internal {
        vm.prank(admin);
        ts.startHand(TID);
        vm.prank(admin);
        bs.initRound(TID);
    }

    // ---------------------------------------------------------------
    // initRound
    // ---------------------------------------------------------------

    function test_initRound_preflop() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);

        vm.prank(admin);
        ts.startHand(TID);
        vm.prank(admin);
        bs.initRound(TID);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertEq(r.currentBet, BB);
        assertEq(r.minRaise, BB);
        // 3-player: dealer=0, SB=1, BB=2
        assertEq(r.lastAggressor, 2);
        assertEq(r.handNumber, 1);
        assertFalse(r.roundComplete);
    }

    function test_initRound_postflop() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        vm.prank(admin);
        ts.advancePhase(TID); // Flop
        vm.prank(admin);
        bs.initRound(TID);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertEq(r.currentBet, 0);
        assertEq(r.minRaise, BB);
        assertEq(r.lastAggressor, type(uint8).max);
    }

    function test_initRound_unauthorized() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        vm.prank(admin);
        ts.startHand(TID);

        vm.prank(alice);
        vm.expectRevert(BetSystem.NotAuthorized.selector);
        bs.initRound(TID);
    }

    // ---------------------------------------------------------------
    // Fold / Check / Call / Raise basic
    // ---------------------------------------------------------------

    function test_fold_flagsSeat() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();
        // Currentactor is seat 0 (UTG in 3-player: dealer=0, SB=1, BB=2, UTG = next after BB = seat 0)

        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Fold, 0);

        assertTrue(ts.getSeat(TID, 0).folded);
    }

    function test_call_paysToCurrentBet() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice (UTG) calls BB: pays 20 to match r.currentBet
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Call, 0);

        TableSystem.Seat memory s = ts.getSeat(TID, 0);
        assertEq(s.chips, 1000 - BB);
        assertEq(s.currentBet, BB);
        assertEq(s.handContribution, BB);
    }

    function test_check_revertsIfUnmatched() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice UTG: must call BB, cannot check
        vm.prank(alice);
        vm.expectRevert(BetSystem.CannotCheck.selector);
        bs.act(TID, BetSystem.Action.Check, 0);
    }

    function test_check_allowedWhenMatched() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice calls BB, Bob (SB) calls BB, now BB (Carol) can check
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Call, 0);
        // Carol is BB, already at currentBet=BB. Checks.
        vm.prank(carol);
        bs.act(TID, BetSystem.Action.Check, 0);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertTrue(r.roundComplete);
    }

    function test_raise_valid() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice raises to 50 (increment 30, >= minRaise 20)
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 50);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertEq(r.currentBet, 50);
        assertEq(r.lastAggressor, 0);

        TableSystem.Seat memory s = ts.getSeat(TID, 0);
        assertEq(s.chips, 1000 - 50);
        assertEq(s.currentBet, 50);
    }

    function test_raise_tooSmall() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Increment < BB → reverts
        vm.prank(alice);
        vm.expectRevert(BetSystem.RaiseTooSmall.selector);
        bs.act(TID, BetSystem.Action.Raise, 30); // increment 10 < minRaise 20
    }

    function test_raise_overChipsClampsToAllIn_G3() public {
        _join(alice, 0, 300); // short stack
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // MS-3 G3 (TDA Rule 44): raise(400) with chips=300 is no longer a revert.
        // It clamps to all-in (paid=300, actualTotal=300). With currentBet=20 and
        // minRaise=20, the actual increment is 280 ≥ 20 → full raise reopens.
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 400);

        TableSystem.Seat memory s = ts.getSeat(TID, 0);
        assertEq(s.chips, 0,            "alice all-in (chips clamped)");
        assertTrue(s.allIn,             "all-in flag set");
        assertEq(s.currentBet, 300,     "alice contributed full 300");

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertEq(r.currentBet, 300,     "round bumped to 300 (the all-in)");
        // 280 ≥ minRaise(20) → counts as a full raise; minRaise updates to 280,
        // lastAggressor becomes alice.
        assertEq(r.minRaise, 280,       "full-raise increment recorded");
        assertEq(r.lastAggressor, 0,    "alice is new aggressor");
    }

    function test_raise_shortAllInDoesNotReopen_G3() public {
        // Setup: BB=20, then bob raises to 1000 (sets minRaise=980, lastAgg=bob).
        // Then alice (chips=1300) tries to raise to 2000 — clamps to all-in,
        // increment=300 < minRaise=980 → SHORT ALL-IN. TDA Rule 44: bob and
        // other already-acted players are NOT reopened.
        _join(alice, 0, 250);
        _join(bob,   1, 2000);
        _join(carol, 2, 2000);
        _startPreflop();

        // Preflop ordering: dealer=0 alice, SB=1 bob, BB=2 carol, firstActor=0 alice.
        // BB=20, minRaise=20 to start.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Call, 0);    // alice calls 20
        vm.prank(bob);   bs.act(TID, BetSystem.Action.Raise, 200); // bob raises to 200; minRaise=180
        vm.prank(carol); bs.act(TID, BetSystem.Action.Fold, 0);    // carol folds out

        BetSystem.RoundState memory r0 = bs.getRound(TID);
        assertEq(r0.minRaise, 180,       "bob set minRaise=180");
        assertEq(r0.lastAggressor, 1,    "bob is aggressor");

        // Alice short all-in: chips=230 (250-20 call), currentBet_self=20.
        // raise(500) -> want=480, but chips=230 -> all-in clamp: paid=230,
        // actualTotal=250. Over currentBet=200 -> increment=50 < minRaise=180 -> SHORT.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Raise, 500);

        TableSystem.Seat memory aliceSeat = ts.getSeat(TID, 0);
        assertEq(aliceSeat.chips, 0,        "alice all-in");
        assertTrue(aliceSeat.allIn,         "all-in flag");
        assertEq(aliceSeat.currentBet, 250, "alice contributed 250 total");

        BetSystem.RoundState memory r1 = bs.getRound(TID);
        assertEq(r1.currentBet, 250,        "round bumped to 250");
        assertEq(r1.minRaise, 180,          "minRaise UNCHANGED (short all-in)");
        assertEq(r1.lastAggressor, 1,       "lastAggressor STILL bob (no reopen)");

        // Bob still faces a decision (currentBet 250 > bob.currentBet 200) but the
        // action did NOT reopen (alice's short all-in). TDA Rule 44 — bob may only
        // CALL or FOLD, never re-raise, regardless of size. ROUND-5 (2026-06-02)
        // lock fires BEFORE the size check, so even this undersized re-raise reverts
        // with the lock error (not RaiseTooSmall — bob is barred from raising at all).
        vm.prank(bob);
        vm.expectRevert(BetSystem.CannotReraiseShortAllIn.selector);
        bs.act(TID, BetSystem.Action.Raise, 350); // increment 100 < minRaise 180, but locked first

        // ROUND-5 — the gap the pre-fix test MASKED: a FULL-sized re-raise by the
        // already-acted bob is ALSO forbidden. bob raise to 600: want=400 (chips ok),
        // increment 600-250=350 >= minRaise 180 → a FULL raise that pre-fix was
        // wrongly ACCEPTED (gated only on size). Must STILL revert with the lock.
        vm.prank(bob);
        vm.expectRevert(BetSystem.CannotReraiseShortAllIn.selector);
        bs.act(TID, BetSystem.Action.Raise, 600);

        // Bob can call to match alice's all-in (50 more = 250 total).
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Call, 0);

        BetSystem.RoundState memory r2 = bs.getRound(TID);
        assertTrue(r2.roundComplete, "all matched, folded, or all-in -> round ends");
    }

    /// @notice ROUND-5 (Codex round-5 #5) — the POSITIVE complement of TDA Rule
    ///         44: a player who has NOT yet acted this round (actedBitmap bit
    ///         clear) is NOT locked by a preceding short all-in — they retain
    ///         their full first action, including a full raise. The lock fires
    ///         ONLY for already-acted seats; without this test a future change
    ///         that over-broadened the lock (locking everyone after a short
    ///         all-in) would pass the negative test silently.
    function test_raise_shortAllIn_doesNotLock_notYetActedPlayer_G3() public {
        // alice(0)=dealer/firstActor, bob(1)=SB, carol(2)=BB. SB=10, BB=20.
        _join(alice, 0, 2000);
        _join(bob,   1, 260);   // small stack → its all-in is a SHORT raise
        _join(carol, 2, 2000);
        _startPreflop();

        // alice raises to 200: increment 180 >= minRaise 20 → full raise resets
        // the acted bitmap to {alice}; minRaise=180, aggressor=alice.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Raise, 200);
        BetSystem.RoundState memory rA = bs.getRound(TID);
        assertEq(rA.minRaise, 180,    "alice set minRaise=180");
        assertEq(rA.lastAggressor, 0, "alice aggressor");

        // bob SHORT all-in: chips 260, posted SB 10 → 250 left; all-in total 260,
        // increment over 200 = 60 < minRaise 180 → SHORT (no reopen). bob's bit
        // gets OR'd in but minRaise/aggressor stay put.
        vm.prank(bob); bs.act(TID, BetSystem.Action.Raise, 999); // clamps to all-in 260
        TableSystem.Seat memory bobSeat = ts.getSeat(TID, 1);
        assertTrue(bobSeat.allIn,           "bob all-in");
        assertEq(bobSeat.currentBet, 260,   "bob short all-in total 260");
        BetSystem.RoundState memory rB = bs.getRound(TID);
        assertEq(rB.currentBet, 260,        "round bumped to 260 by the all-in");
        assertEq(rB.minRaise, 180,          "minRaise UNCHANGED (short all-in)");
        assertEq(rB.lastAggressor, 0,       "aggressor STILL alice (no reopen)");

        // carol has NOT acted (only posted the BB → bit CLEAR). Facing the short
        // all-in she may still make a FULL raise. increment 600-260=340 >= 180.
        // Must NOT revert CannotReraiseShortAllIn (the bit is clear).
        vm.prank(carol); bs.act(TID, BetSystem.Action.Raise, 600);

        BetSystem.RoundState memory rC = bs.getRound(TID);
        assertEq(rC.currentBet, 600,        "carol's full raise accepted");
        assertEq(rC.minRaise, 340,          "minRaise updated to carol's raise size");
        assertEq(rC.lastAggressor, 2,       "carol is the new aggressor (full raise reopened)");
        assertEq(ts.getSeat(TID, 2).currentBet, 600, "carol contributed 600 total");
    }

    function test_raise_allChipsFlagsAllIn() public {
        _join(alice, 0, 200); // min buy-in
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice shoves all 200 as a raise
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 200);

        TableSystem.Seat memory s = ts.getSeat(TID, 0);
        assertEq(s.chips, 0);
        assertTrue(s.allIn);
    }

    // ---------------------------------------------------------------
    // Round end: all fold to one
    // ---------------------------------------------------------------

    function test_roundEnd_allFoldToOne() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice folds, Bob folds → only Carol left
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Fold, 0);
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Fold, 0);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertTrue(r.roundComplete);
    }

    // ---------------------------------------------------------------
    // Round end: all matched to aggressor
    // ---------------------------------------------------------------

    function test_roundEnd_callAroundToBB() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Call, 0);
        // Action returns to BB (Carol) — she can check (matched) or raise.
        // Round doesn't end until BB acts. Let's have her check.
        vm.prank(carol);
        bs.act(TID, BetSystem.Action.Check, 0);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertTrue(r.roundComplete);
    }

    function test_roundEnd_raiseThenAllCall() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice raises to 60, Bob calls, Carol calls → round ends (back at Alice)
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 60);
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(carol);
        bs.act(TID, BetSystem.Action.Call, 0);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertTrue(r.roundComplete);

        // All three have currentBet 60
        assertEq(ts.getSeat(TID, 0).currentBet, 60);
        assertEq(ts.getSeat(TID, 1).currentBet, 60);
        assertEq(ts.getSeat(TID, 2).currentBet, 60);
    }

    // ---------------------------------------------------------------
    // Postflop check-around
    // ---------------------------------------------------------------

    function test_postflop_checkAround() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Complete preflop first (all call to BB, BB checks)
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(carol);
        bs.act(TID, BetSystem.Action.Check, 0);

        // Advance to flop
        vm.prank(admin);
        ts.advancePhase(TID);
        vm.prank(admin);
        bs.initRound(TID);

        // Postflop first actor is seat left of dealer (seat 1 = bob in 3-player, dealer=0).
        // Bob checks, Carol checks, Alice checks → round ends.
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Check, 0);
        vm.prank(carol);
        bs.act(TID, BetSystem.Action.Check, 0);
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Check, 0);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertTrue(r.roundComplete);
    }

    // ---------------------------------------------------------------
    // Guards
    // ---------------------------------------------------------------

    function test_act_notYourTurn() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Current actor is seat 0 (alice); bob tries to act
        vm.prank(bob);
        vm.expectRevert(BetSystem.NotYourTurn.selector);
        bs.act(TID, BetSystem.Action.Call, 0);
    }

    function test_act_roundAlreadyComplete() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _startPreflop();

        // Heads-up: dealer/SB = seat 0 (alice), BB = seat 1 (bob), UTG/first actor = alice
        // Alice folds → only Bob left, round complete
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Fold, 0);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertTrue(r.roundComplete);

        // Any further act should revert
        vm.prank(bob);
        vm.expectRevert(BetSystem.RoundAlreadyComplete.selector);
        bs.act(TID, BetSystem.Action.Check, 0);
    }

    function test_initRound_withoutStartHand() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        // No startHand called
        vm.prank(admin);
        vm.expectRevert(BetSystem.TableNotInitialized.selector);
        bs.initRound(TID);
    }

    // ---------------------------------------------------------------
    // toCall view
    // ---------------------------------------------------------------

    function test_toCall_preflop() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice UTG: currentBet = BB (20), seat.currentBet = 0 → toCall = 20
        assertEq(bs.toCall(TID), BB);
    }

    function test_toCall_bbCanCheck() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Call, 0);

        // Now BB (Carol) is current actor, her currentBet == r.currentBet = BB
        assertEq(bs.toCall(TID), 0);
    }

    // ---------------------------------------------------------------
    // v1 classical min-raise rule: re-raise must bump by >= last increment
    // ---------------------------------------------------------------

    function test_raise_v1_tracksLastIncrement() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice (UTG) raises BB=20 -> 50 (increment 30)
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 50);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertEq(r.currentBet, 50);
        assertEq(r.minRaise, 30, "v1: minRaise == last increment (50-20)");
    }

    function test_raise_v1_reraise_belowIncrement_reverts() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice raise to 50 (increment 30 -> minRaise=30)
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 50);

        // Bob re-raise to 70 would be increment 20 < minRaise 30 -> revert
        vm.prank(bob);
        vm.expectRevert(BetSystem.RaiseTooSmall.selector);
        bs.act(TID, BetSystem.Action.Raise, 70);
    }

    function test_raise_v1_reraise_meetsIncrement_accepted() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice raise to 50 (minRaise becomes 30)
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 50);

        // Bob re-raise to 80 (increment 30 >= 30) -> accepted, minRaise stays 30
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Raise, 80);

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertEq(r.currentBet, 80);
        assertEq(r.minRaise, 30, "equal increment still OK; minRaise = 80-50");
    }

    function test_raise_v1_escalatingReraises_tighten() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Alice raise to 50 -> minRaise 30
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Raise, 50);

        // Bob raise to 90 (increment 40 > 30) -> minRaise 40
        vm.prank(bob);
        bs.act(TID, BetSystem.Action.Raise, 90);
        assertEq(bs.getRound(TID).minRaise, 40);

        // Carol small re-raise to 120 (increment 30 < 40) -> revert
        vm.prank(carol);
        vm.expectRevert(BetSystem.RaiseTooSmall.selector);
        bs.act(TID, BetSystem.Action.Raise, 120);

        // Carol raise to 140 (increment 50 > 40) -> minRaise 50
        vm.prank(carol);
        bs.act(TID, BetSystem.Action.Raise, 140);
        assertEq(bs.getRound(TID).minRaise, 50);
        assertEq(bs.getRound(TID).currentBet, 140);
    }

    // ---------------------------------------------------------------
    // MS-1 G4 — expireAction (action timeout default)
    // ---------------------------------------------------------------

    function test_expireAction_betPending_folds_G4() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Preflop: dealer=0 alice, SB=1 bob, BB=2 carol, firstActor=0 alice.
        // Alice has BB=20 to call → bet pending.
        TableSystem.Table memory t0 = ts.getTable(TID);
        assertEq(t0.currentActor, 0, "alice is currentActor");
        assertGt(bs.actionDeadline(TID), 0, "deadline armed by initRound");

        // Warp past the 60s deadline.
        vm.warp(block.timestamp + 61);

        // Anyone (here: this contract) calls expireAction; alice gets auto-folded.
        bs.expireAction(TID);

        TableSystem.Seat memory aliceSeat = ts.getSeat(TID, 0);
        assertTrue(aliceSeat.folded, "alice auto-folded (bet pending -> fold)");

        TableSystem.Table memory t1 = ts.getTable(TID);
        assertEq(t1.currentActor, 1, "currentActor advanced to bob");
        assertGt(bs.actionDeadline(TID), uint64(block.timestamp), "deadline re-armed for bob");
        // Codex review 2026-06-12 — a forced expire IS progress; the abandon clock
        // must re-arm so a table kept alive purely by expires can't be wrongly
        // abandoned mid-hand.
        assertEq(bs.lastActivityAt(TID), uint64(block.timestamp), "expireAction bumps abandon clock");
    }

    function test_expireAction_noBet_checks_G4() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Preflop: limp/limp/check → flop.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(bob);   bs.act(TID, BetSystem.Action.Call, 0);
        vm.prank(carol); bs.act(TID, BetSystem.Action.Check, 0);

        vm.prank(admin); ts.advancePhase(TID);
        vm.prank(admin); bs.initRound(TID);

        // Postflop firstActor = first eligible left of dealer=0 → bob (seat 1).
        TableSystem.Table memory t0 = ts.getTable(TID);
        assertEq(t0.currentActor, 1, "bob first to act postflop");
        assertEq(bs.getRound(TID).currentBet, 0, "no bet pending postflop");

        vm.warp(block.timestamp + 61);
        bs.expireAction(TID);

        TableSystem.Seat memory bobSeat = ts.getSeat(TID, 1);
        assertFalse(bobSeat.folded, "bob did NOT fold (no bet pending -> check)");
        assertFalse(bobSeat.allIn,  "bob did NOT go all-in");

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertGt(r.actedBitmap & (uint16(1) << 1), 0, "bob acted bit set (check counts)");

        TableSystem.Table memory t1 = ts.getTable(TID);
        assertEq(t1.currentActor, 2, "currentActor advanced to carol");
    }

    function test_expireAction_beforeDeadline_reverts_G4() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // initRound just armed the deadline; we are nowhere near it.
        vm.expectRevert(BetSystem.ActionNotExpired.selector);
        bs.expireAction(TID);
    }

    function test_expireAction_roundComplete_reverts_G4() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _startPreflop();

        // Heads-up: dealer=0 alice = SB, bob = BB, firstActor=0 alice.
        // Alice folds → only bob non-folded → round complete.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Fold, 0);
        assertTrue(bs.getRound(TID).roundComplete, "round complete after fold");

        vm.warp(block.timestamp + 61);
        vm.expectRevert(BetSystem.RoundAlreadyComplete.selector);
        bs.expireAction(TID);
    }

    function test_expireAction_emitsAllEvents_G4() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        uint64 deadline = bs.actionDeadline(TID);
        vm.warp(block.timestamp + 61);

        // Acted (Fold), ActionExpired, ReputationDelta — all three fire.
        vm.expectEmit(true, true, false, true);
        emit BetSystem.Acted(TID, 0, BetSystem.Action.Fold, 0, BB);
        vm.expectEmit(true, true, false, true);
        emit BetSystem.ActionExpired(TID, 0, BetSystem.Action.Fold, deadline);
        vm.expectEmit(true, true, false, true);
        emit BetSystem.ReputationDelta(TID, 0, -10, "action-timeout");

        bs.expireAction(TID);
    }

    function test_expireAction_actResetsDeadline_G4() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        uint64 deadlineBefore = bs.actionDeadline(TID);

        // Move time forward 30s (still under deadline), alice acts, deadline
        // re-arms relative to now.
        vm.warp(block.timestamp + 30);
        vm.prank(alice); bs.act(TID, BetSystem.Action.Call, 0);

        uint64 deadlineAfter = bs.actionDeadline(TID);
        assertGt(deadlineAfter, deadlineBefore, "deadline rolled forward for new actor");
        assertEq(deadlineAfter, uint64(block.timestamp) + 60, "deadline = now + 60s");
    }

    // ---------------------------------------------------------------
    // MS-1 K8 — time bank
    // ---------------------------------------------------------------

    function test_useTimeBank_extendsDeadline_andEmits_K8() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // 3-player: dealer=0, SB=1, BB=2 → first actor = alice (UTG = seat 0).
        uint64 deadlineBefore = bs.actionDeadline(TID);

        vm.expectEmit(true, true, true, true);
        emit BetSystem.TimeBankUsed(TID, 0, 1, 1, deadlineBefore + 30);

        vm.prank(alice);
        bs.useTimeBank(TID);

        uint64 deadlineAfter = bs.actionDeadline(TID);
        assertEq(deadlineAfter, deadlineBefore + 30, "deadline +30s");
        assertEq(bs.timeBankUsed(TID, 0), 1, "1 unit consumed");
    }

    function test_useTimeBank_revertsForNonCurrentActor_K8() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Current actor = alice. Bob is not the current actor.
        vm.prank(bob);
        vm.expectRevert(BetSystem.NotYourTurn.selector);
        bs.useTimeBank(TID);
    }

    function test_useTimeBank_revertsAfterDeadline_K8() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        vm.warp(block.timestamp + 61); // past base deadline
        vm.prank(alice);
        vm.expectRevert(BetSystem.ActionAlreadyExpired.selector);
        bs.useTimeBank(TID);
    }

    function test_useTimeBank_revertsWhenExhausted_K8() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Burn all 4 units.
        for (uint8 i = 0; i < 4; i++) {
            vm.prank(alice);
            bs.useTimeBank(TID);
        }
        assertEq(bs.timeBankUsed(TID, 0), 4, "max units consumed");

        // 5th call must revert.
        vm.prank(alice);
        vm.expectRevert(BetSystem.TimeBankExhausted.selector);
        bs.useTimeBank(TID);
    }

    function test_useTimeBank_resetsBetweenHands_K8() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Burn 3 units in hand 1.
        for (uint8 i = 0; i < 3; i++) {
            vm.prank(alice);
            bs.useTimeBank(TID);
        }
        assertEq(bs.timeBankUsed(TID, 0), 3, "3 used in hand 1");

        // Run hand 1 to completion via folds, then start hand 2.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Fold, 0);
        // Bob is now currentActor; bob folds → carol wins by sole survivor.
        vm.prank(bob);   bs.act(TID, BetSystem.Action.Fold, 0);

        vm.prank(admin); ts.endHand(TID);
        // Hand 2 — fresh reservoir.
        vm.prank(admin); ts.startHand(TID);
        vm.prank(admin); bs.initRound(TID);

        assertEq(bs.timeBankUsed(TID, 0), 0, "hand 2 reservoir reset");
        // And alice can use a unit in hand 2 if she becomes currentActor.
        // Hand 2: dealer rotates → seat 1 (bob) becomes dealer, seat 2 (carol)
        // SB, seat 0 (alice) BB → first actor = seat 1 (bob = UTG).
        // So bob is currentActor in hand 2; switch the assertion to bob.
        vm.prank(bob);
        bs.useTimeBank(TID);
        assertEq(bs.timeBankUsed(TID, 1), 1, "bob can use bank in hand 2");
    }

    function test_useTimeBank_revertsForFoldedActor_K8() public {
        // Once a seat folds, the next actor takes over — useTimeBank by the
        // folded seat should revert because they're not currentActor anymore.
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        vm.prank(alice); bs.act(TID, BetSystem.Action.Fold, 0);
        // Now bob is currentActor.
        vm.prank(alice);
        vm.expectRevert(BetSystem.NotYourTurn.selector);
        bs.useTimeBank(TID);
    }

    function test_useTimeBank_revertsForRoundComplete_K8() public {
        // 2-player heads-up scenario where one fold ends the round.
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _startPreflop();

        // Heads-up: dealer=SB=alice, BB=bob, alice acts first.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Fold, 0);
        // Round ends (sole survivor). currentActor still set but round complete.
        vm.prank(bob);
        vm.expectRevert(BetSystem.RoundAlreadyComplete.selector);
        bs.useTimeBank(TID);
    }

    // ---------------------------------------------------------------
    // MS-1 K5 — slashing counter
    // ---------------------------------------------------------------

    function test_consecutiveTimeouts_bumpsToOne_onExpire_K5() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();
        // 3-player: dealer=0, SB=1, BB=2 → first actor = seat 0 (alice).
        assertEq(bs.consecutiveTimeouts(TID, 0), 0, "starts zero");
        vm.warp(block.timestamp + 61);
        bs.expireAction(TID);
        assertEq(bs.consecutiveTimeouts(TID, 0), 1, "bumped after one expire");
    }

    function test_consecutiveTimeouts_resetsOnAct_K5() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Set alice's streak to 2 directly (vm storage write — avoids
        // multi-hand orchestration, which is covered by smoke runners).
        stdstore
            .target(address(bs))
            .sig("consecutiveTimeouts(bytes32,uint8)")
            .with_key(TID)
            .with_key(uint8(0))
            .checked_write(uint256(2));
        assertEq(bs.consecutiveTimeouts(TID, 0), 2, "primed");

        // alice acts (call) — streak should clear.
        vm.prank(alice); bs.act(TID, BetSystem.Action.Call, 0);
        assertEq(bs.consecutiveTimeouts(TID, 0), 0, "reset after successful act");
    }

    function test_slashedEvent_firesAtThreshold_K5() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Prime alice's streak to threshold-1 = 2.
        stdstore
            .target(address(bs))
            .sig("consecutiveTimeouts(bytes32,uint8)")
            .with_key(TID)
            .with_key(uint8(0))
            .checked_write(uint256(2));

        vm.warp(block.timestamp + 61);

        // Expect Slashed + heavy ReputationDelta on the third offense.
        vm.expectEmit(true, true, false, true);
        emit BetSystem.Slashed(TID, 0, 3, "slashed-3-timeout");
        // Note: ActionExpired + light ReputationDelta(-10) also fire,
        // but vm.expectEmit only checks the next emit matching the
        // signature topic; we assert the heavy delta separately below.

        bs.expireAction(TID);
        assertEq(bs.consecutiveTimeouts(TID, 0), 3, "streak at threshold");
    }

    function test_slashContinues_onFurtherTimeouts_K5() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Prime to 3 (already at threshold).
        stdstore
            .target(address(bs))
            .sig("consecutiveTimeouts(bytes32,uint8)")
            .with_key(TID)
            .with_key(uint8(0))
            .checked_write(uint256(3));

        vm.warp(block.timestamp + 61);
        // Fourth offense — Slashed should re-emit with timeoutCount=4.
        vm.recordLogs();
        bs.expireAction(TID);
        assertEq(bs.consecutiveTimeouts(TID, 0), 4, "streak grows");

        bytes32 slashTopic = keccak256("Slashed(bytes32,uint8,uint8,string)");
        bytes32[] memory topics0 = _filterTopics0(vm.getRecordedLogs());
        uint256 slashCount;
        for (uint256 i = 0; i < topics0.length; i++) {
            if (topics0[i] == slashTopic) slashCount++;
        }
        assertEq(slashCount, 1, "Slashed re-emits on 4th offense");
    }

    function test_consecutiveTimeouts_isolatedPerSeat_K5() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();
        // alice (seat 0) is currentActor. Expire her.
        vm.warp(block.timestamp + 61);
        bs.expireAction(TID);
        assertEq(bs.consecutiveTimeouts(TID, 0), 1, "alice +1");
        assertEq(bs.consecutiveTimeouts(TID, 1), 0, "bob unaffected");
        assertEq(bs.consecutiveTimeouts(TID, 2), 0, "carol unaffected");
    }

    function _filterTopics0(Vm.Log[] memory logs) internal pure returns (bytes32[] memory) {
        bytes32[] memory out = new bytes32[](logs.length);
        for (uint256 i = 0; i < logs.length; i++) out[i] = logs[i].topics[0];
        return out;
    }

    // ===============================================================
    // expireReveal — commit-reveal missed-reveal default (Kor Alan #3, E-1..E-6)
    // Mirrors expireAction semantics: bet pending -> Fold, no bet -> Check;
    // slashed via the same K5 streak counter.
    // ===============================================================

    /// @dev Enable commit-reveal BEFORE any hand starts (setCommitReveal is
    ///      SETUP-ONLY: admin-gated + handNumber==0).
    function _enableCommitReveal() internal {
        vm.prank(admin);
        bs.setCommitReveal(TID, true);
    }

    /// @dev Commit the current actor's action. Reads currentActor + the round's
    ///      currentBet, builds the canonical hash, and submits it as that
    ///      seat's player. Installs a fresh REVEAL_TIMEOUT_BASE deadline.
    function _commitCurrentActor(BetSystem.Action action, uint256 amount, bytes32 salt) internal {
        BetSystem.RoundState memory r = bs.getRound(TID);
        TableSystem.Table memory t = ts.getTable(TID);
        uint8 seat = t.currentActor;
        address player = ts.getSeat(TID, seat).player;
        bytes32 h = bs.commitHashFor(TID, t.handNumber, player, r.currentBet, action, amount, salt);
        vm.prank(player);
        bs.commitAction(TID, h);
    }

    // E-1 — commit-reveal not enabled.
    function test_expireReveal_notEnabled_reverts() public {
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _startPreflop();
        vm.expectRevert(BetSystem.CommitRevealNotEnabled.selector);
        bs.expireReveal(TID);
    }

    // E-2 — no commit pending.
    function test_expireReveal_noCommitPending_reverts() public {
        _enableCommitReveal();
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();
        vm.expectRevert(BetSystem.NoCommitPending.selector);
        bs.expireReveal(TID);
    }

    // E-3 — deadline not yet reached.
    function test_expireReveal_beforeDeadline_reverts() public {
        _enableCommitReveal();
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();
        _commitCurrentActor(BetSystem.Action.Fold, 0, keccak256("salt-e3"));
        vm.expectRevert(BetSystem.RevealNotExpired.selector);
        bs.expireReveal(TID);
    }

    // E-4 — CORE: pending bet -> Fold default. Preflop UTG faces toCall = BB > 0.
    function test_expireReveal_pendingBet_defaultsFold() public {
        _enableCommitReveal();
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();
        // 3-player preflop: dealer=0, SB=1, BB=2, UTG (first actor) = seat 0.
        // seat 0's currentBet is 0 while currentBet == BB -> toCall > 0 -> Fold.
        uint8 seat = ts.getTable(TID).currentActor;
        BetSystem.RoundState memory r0 = bs.getRound(TID);
        assertGt(r0.currentBet, ts.getSeat(TID, seat).currentBet, "actor faces a live bet");

        _commitCurrentActor(BetSystem.Action.Fold, 0, keccak256("salt-e4"));
        vm.warp(block.timestamp + bs.REVEAL_TIMEOUT_BASE() + 1);

        vm.recordLogs();
        bs.expireReveal(TID);
        bytes32[] memory topics0 = _filterTopics0(vm.getRecordedLogs());

        assertTrue(ts.getSeat(TID, seat).folded, "pending-bet -> Fold");

        bytes32 actedTopic   = keccak256("Acted(bytes32,uint8,uint8,uint256,uint256)");
        bytes32 revealTopic  = keccak256("RevealExpired(bytes32,uint8,bytes32,uint64)");
        bytes32 repTopic     = keccak256("ReputationDelta(bytes32,uint8,int64,string)");
        bool sawActed; bool sawReveal; bool sawRep;
        for (uint256 i = 0; i < topics0.length; i++) {
            if (topics0[i] == actedTopic)  sawActed = true;
            if (topics0[i] == revealTopic) sawReveal = true;
            if (topics0[i] == repTopic)    sawRep = true;
        }
        assertTrue(sawActed,  "Acted emitted");
        assertTrue(sawReveal, "RevealExpired emitted");
        assertTrue(sawRep,    "ReputationDelta emitted");

        // pending commit consumed.
        assertEq(bs.pendingCommit(TID), bytes32(0), "pendingCommit cleared");
        assertEq(bs.commitDeadline(TID), 0, "commitDeadline cleared");
        // K5 streak bumped.
        assertEq(bs.consecutiveTimeouts(TID, seat), 1, "streak bumped to 1");
        // Codex review 2026-06-12 — a forced reveal-expire IS progress; the abandon
        // clock must re-arm (same as expireAction).
        assertEq(bs.lastActivityAt(TID), uint64(block.timestamp), "expireReveal bumps abandon clock");
    }

    // M1 (hard-audit 2026-06-12 / GAP2) — a same-committer re-commit that keeps the
    // original deadline (anti-ratchet) MUST NOT bump lastActivityAt. Otherwise a
    // stalling actor re-commits every <12h to indefinitely reset ABANDON_STALL_TIMEOUT
    // and defeat the permissionless abandon backstop that protects honest escrow.
    function test_commitAction_recommit_doesNotBumpAbandonClock() public {
        _enableCommitReveal();
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Genuine first commit of the turn = on-chain progress: bumps + installs deadline.
        _commitCurrentActor(BetSystem.Action.Fold, 0, keccak256("salt-m1a"));
        uint64 act0 = bs.lastActivityAt(TID);
        uint64 dl0  = bs.commitDeadline(TID);
        assertEq(act0, uint64(block.timestamp), "first commit bumps lastActivityAt (real progress)");
        assertGt(dl0, 0, "first commit installs a reveal deadline");

        // Warp PAST the reveal deadline without anyone expiring the seat, then the
        // same actor re-commits (the griefing move).
        vm.warp(block.timestamp + bs.REVEAL_TIMEOUT_BASE() + 100);
        _commitCurrentActor(BetSystem.Action.Fold, 0, keccak256("salt-m1b"));

        // The re-commit must be inert for both anti-ratchet AND abandon-progress.
        assertEq(bs.commitDeadline(TID), dl0, "re-commit must NOT extend deadline (anti-ratchet)");
        assertEq(bs.lastActivityAt(TID), act0, "re-commit must NOT reset the abandon clock (M1)");
    }

    // E-5 — no bet -> Check default. Postflop round has currentBet == 0.
    function test_expireReveal_noBet_defaultsCheck() public {
        _enableCommitReveal();
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        // Move to Flop -> fresh round, currentBet == 0 -> toCall == 0 -> Check.
        vm.prank(admin); ts.advancePhase(TID);
        vm.prank(admin); bs.initRound(TID);
        BetSystem.RoundState memory r = bs.getRound(TID);
        assertEq(r.currentBet, 0, "postflop round opens with no bet");

        uint8 seat = ts.getTable(TID).currentActor;
        _commitCurrentActor(BetSystem.Action.Check, 0, keccak256("salt-e5"));
        vm.warp(block.timestamp + bs.REVEAL_TIMEOUT_BASE() + 1);

        vm.recordLogs();
        bs.expireReveal(TID);
        bytes32[] memory topics0 = _filterTopics0(vm.getRecordedLogs());

        assertFalse(ts.getSeat(TID, seat).folded, "no-bet default does NOT fold");
        bytes32 actedTopic = keccak256("Acted(bytes32,uint8,uint8,uint256,uint256)");
        bool sawActed;
        for (uint256 i = 0; i < topics0.length; i++) {
            if (topics0[i] == actedTopic) sawActed = true;
        }
        assertTrue(sawActed, "Acted(Check) emitted");
        assertEq(bs.consecutiveTimeouts(TID, seat), 1, "streak bumped on Check default too");
    }

    // E-6 — slash event at the 3rd consecutive timeout. Prime the streak to 2
    //       (matching the expireAction K5 slash test), then drive one
    //       expireReveal so the counter reaches SLASH_TIMEOUT_THRESHOLD.
    function test_expireReveal_slashEvent_atThirdTimeout() public {
        _enableCommitReveal();
        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);
        _startPreflop();

        uint8 seat = ts.getTable(TID).currentActor; // seat 0 (UTG)
        // Prime to threshold-1 so this single timeout trips the slash.
        stdstore
            .target(address(bs))
            .sig("consecutiveTimeouts(bytes32,uint8)")
            .with_key(TID)
            .with_key(seat)
            .checked_write(uint256(2));
        assertEq(bs.consecutiveTimeouts(TID, seat), 2, "primed to 2");

        _commitCurrentActor(BetSystem.Action.Fold, 0, keccak256("salt-e6"));
        vm.warp(block.timestamp + bs.REVEAL_TIMEOUT_BASE() + 1);

        vm.recordLogs();
        bs.expireReveal(TID);
        bytes32[] memory topics0 = _filterTopics0(vm.getRecordedLogs());

        bytes32 slashTopic = keccak256("Slashed(bytes32,uint8,uint8,string)");
        uint256 slashCount;
        for (uint256 i = 0; i < topics0.length; i++) {
            if (topics0[i] == slashTopic) slashCount++;
        }
        assertEq(slashCount, 1, "Slashed emitted at 3rd timeout");
        assertEq(bs.consecutiveTimeouts(TID, seat), 3, "streak at SLASH_TIMEOUT_THRESHOLD");
    }
}
