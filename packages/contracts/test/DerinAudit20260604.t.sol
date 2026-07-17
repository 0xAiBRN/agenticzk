// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title DerinAudit20260604Test — regression coverage for the two escrow-lock
///        BLOCKERs of the 2026-06-04 deep audit (Codex-cross-validated):
///          • B1 — no-show fund-lock when `registered == minPlayers`
///                 (`TournamentOrchestrator.expireUnseated` handsPlayed-aware floor)
///          • #46 — all-active void zero-survivor brick on a tournament-bound
///                 table (`TableSystem.voidHand` honestCount==0 refund rescue)
///        B2 (showdown all-owner-share-forfeit) needs the ZK/decrypt harness and
///        is covered in OwnerShareForfeit.t.sol.
/// @dev   Harness mirrors CodexMainnetReadiness20260526.t.sol (real TableSystem +
///        TournamentOrchestrator + MockIdentityRegistry), extended with a
///        configurable `minPlayers` (the existing helper hardcoded 2, which is
///        EXACTLY why the `registered == minPlayers` branch went untested — the
///        audit's root-cause observation).
contract DerinAudit20260604Test is Test {
    TableSystem internal ts;
    TournamentOrchestrator internal tourney;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant SYS   = address(0x5EAFE7E);

    bytes32 constant TID  = keccak256("da-tournament");
    bytes32 constant TABLE_ID = keccak256("da-table");
    uint256 constant ENTRY = 1_000_000;
    uint256 constant SMALL_BLIND = 10;
    uint256 constant BIG_BLIND   = 20;
    uint256 constant MIN_BUY    = 200;
    uint256 constant MAX_BUY    = 1000;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        tourney  = new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            address(0), 0,
            false, address(0)
        );
        ts = new TableSystem(address(identity), address(0), 0);
        ts.setBetSystem(address(new MockBetSystem()));

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent = identity.registerFor(CAROL, "ipfs://carol");

        address[3] memory players = [ALICE, BOB, CAROL];
        for (uint256 i; i < 3; i++) {
            token.mint(players[i], 10 * ENTRY);
            vm.prank(players[i]);
            token.approve(address(tourney), type(uint256).max);
        }
    }

    // ------------------------------------------------------- helpers

    function _createTournamentMin(uint8 minPlayers, uint8 maxPlayers) internal {
        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        rep[0] = 30; rep[1] = 10;
        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), ENTRY, minPlayers, maxPlayers,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    function _bindTable(uint8 maxSeats, uint256 minBuy) internal {
        ts.createTable(TABLE_ID, maxSeats, SMALL_BLIND, BIG_BLIND, minBuy, MAX_BUY);
        ts.authorizeSystem(TABLE_ID, SYS);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);
    }

    function _prepay(address user, uint256 agentId) internal {
        vm.prank(user); token.transfer(address(tourney), ENTRY);
        vm.prank(user); tourney.depositFor(TID, agentId, ENTRY);
        vm.prank(user); tourney.register(TID, agentId);
    }

    function _seat(address who, uint8 seatIdx, uint256 chips, uint256 agentId) internal {
        vm.prank(who);
        ts.joinTable(TABLE_ID, seatIdx, bytes32(agentId), chips);
    }

    /// @dev Drive one full hand where `bustSeat` busts → sole survivor remains.
    ///      Mirrors CodexMainnetReadiness20260526 `_runFullHandWithMidBust`.
    function _runFullHandWithMidBust(uint8 bustSeat) internal {
        vm.startPrank(SYS);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, bustSeat);
        if (s.chips > 0) ts.adjustChips(TABLE_ID, bustSeat, -int256(s.chips));
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
    }

    function _hasLog(Vm.Log[] memory logs, bytes32 topic0) internal pure returns (bool) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == topic0) return true;
        }
        return false;
    }

    // ===========================================================
    // B1 — No-show fund-lock when registered == minPlayers
    // ===========================================================

    /// @notice The BLOCKER the audit found (PoC). minPlayers=3, 3 register, 2
    ///         seat + 1 no-show, a hand PLAYS (handsPlayed>0) to a single
    ///         survivor → finalize parks `RankingSizeMismatch` (expectedLen 3 vs
    ///         seated ranking 2). Pre-fix EVERY recovery is wedged: expireUnseated
    ///         reverts `CannotExpireBelowMinPlayers` (remaining 2 < 3),
    ///         cancelIfUnderseated reverts `TournamentStillViable` (handsPlayed>0),
    ///         retry re-parks → all entry fees freeze forever.
    ///         Post-fix: once a hand has played, expireUnseated may prune the
    ///         genuine no-show below the floor → expectedLen aligns to 2 → retry
    ///         finalizes → all three parties are paid and the escrow drains to 0.
    function test_B1_noShowFundLock_registeredEqualsMinPlayers_finalizes() public {
        _createTournamentMin(3, 6);
        _bindTable(6, MIN_BUY);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);

        vm.prank(ADMIN); tourney.start(TID);

        // ALICE + BOB sit; CAROL is the no-show.
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);

        // A hand plays: ALICE busts → BOB sole survivor → _triggerFinalize builds
        // ranking [BOB, ALICE] (len 2) → finalizeFromCallback wants expectedLen 3
        // (registered, no-show not yet pruned) → RankingSizeMismatch → PARKED.
        _runFullHandWithMidBust(0);
        assertEq(ts.pendingFinalizeTournament(TABLE_ID), TID, "finalize parked (the bug)");
        assertEq(ts.pendingFinalizeRanking(TABLE_ID).length, 2, "parked seated ranking len 2");
        assertEq(uint256(ts.handsPlayed(TABLE_ID)), 1, "a hand completed (handsPlayed>0)");
        // Tournament NOT finalized yet (no payout queued).
        assertEq(tourney.pendingPayout(TID, bobAgent), 0, "not finalized pre-prune");

        // ---- B1 FIX — prune the genuine no-show BELOW the minPlayers floor.
        // Pre-fix this reverted CannotExpireBelowMinPlayers (permanent lock).
        // Honest seated agents are still protected (isAgentSeated guard).
        vm.expectRevert(TournamentOrchestrator.AgentAlreadySeated.selector);
        tourney.expireUnseated(TID, bobAgent);

        tourney.expireUnseated(TID, carolAgent);
        assertEq(tourney.expectedRankingLength(TID), 2, "expectedLen aligned to seated");
        assertEq(tourney.pendingRefund(TID, carolAgent), ENTRY, "no-show full refund queued");

        // ---- Retry: parked [BOB,ALICE] len 2 == expectedLen 2 → finalize.
        vm.recordLogs();
        ts.retryTournamentFinalize(TABLE_ID);
        assertTrue(
            _hasLog(vm.getRecordedLogs(), keccak256("TournamentFinalized(bytes32,uint256[])")),
            "TournamentFinalized fires after prune+retry"
        );
        assertEq(ts.pendingFinalizeTournament(TABLE_ID), bytes32(0), "parking cleared on success");

        // ---- Co-claim solvency (HC#2): all three paid, escrow drains to 0.
        assertEq(token.balanceOf(address(tourney)), 3 * ENTRY, "escrow holds 3 entry fees");
        uint256 bobBefore = token.balanceOf(BOB);
        uint256 aliceBefore = token.balanceOf(ALICE);
        uint256 carolBefore = token.balanceOf(CAROL);

        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);   // rank0 70% of 2·ENTRY
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent); // rank1 30% of 2·ENTRY
        vm.prank(CAROL); tourney.claimRefund(TID, carolAgent); // full no-show refund (drained LAST)

        assertEq(token.balanceOf(BOB)   - bobBefore,   1_400_000, "BOB 70% seated pool");
        assertEq(token.balanceOf(ALICE) - aliceBefore,   600_000, "ALICE 30% seated pool");
        assertEq(token.balanceOf(CAROL) - carolBefore, ENTRY,     "CAROL full refund");
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero - solvent (HC#2)");
    }

    /// @notice Boundary: the floor is STILL enforced before any hand completes
    ///         (`handsPlayed == 0`). minPlayers=3, 2 seat + 1 no-show, NO hand
    ///         played → the no-show prune below the floor must still revert (the
    ///         "never could start" regime is owned by cancelIfUnderseated, not
    ///         expireUnseated). Pins that the fix is narrowly handsPlayed-gated.
    function test_B1_belowFloor_beforeAnyHand_stillReverts() public {
        _createTournamentMin(3, 6);
        _bindTable(6, MIN_BUY);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);

        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);
        // CAROL no-show; NO hand played → handsPlayed == 0.

        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        assertEq(uint256(ts.handsPlayed(TABLE_ID)), 0, "no hand played");

        // remaining 3-0-1=2 < min 3, handsPlayed==0 → floor enforced.
        vm.expectRevert(TournamentOrchestrator.CannotExpireBelowMinPlayers.selector);
        tourney.expireUnseated(TID, carolAgent);
    }

    /// @notice Claim-order coverage (Codex 2026-06-04 rec): the no-show drains
    ///         its refund BEFORE retryTournamentFinalize fires. claimRefund /
    ///         claimPayout both debit _totalCommittedByToken; this pins that the
    ///         out-of-order drain (refund first, then the seated payouts) stays
    ///         solvent and underflow-free (HC#2). Same B1 fund-lock fixture.
    function test_B1_noShowClaimsRefundBeforeRetry_solvent() public {
        _createTournamentMin(3, 6);
        _bindTable(6, MIN_BUY);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);
        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);

        _runFullHandWithMidBust(0); // ALICE busts → BOB survivor → finalize parks
        tourney.expireUnseated(TID, carolAgent); // handsPlayed>0 → allowed (B1 fix)

        // No-show drains its refund FIRST, while the tournament is still Running
        // (finalize not yet retried). claimRefund has no phase guard.
        uint256 carolBefore = token.balanceOf(CAROL);
        vm.prank(CAROL); tourney.claimRefund(TID, carolAgent);
        assertEq(token.balanceOf(CAROL) - carolBefore, ENTRY, "no-show refund paid before retry");
        assertEq(token.balanceOf(address(tourney)), 2 * ENTRY, "escrow now holds the seated pool only");

        // THEN finalize + the seated payouts drain the rest — no underflow.
        ts.retryTournamentFinalize(TABLE_ID);
        uint256 bobBefore = token.balanceOf(BOB);
        uint256 aliceBefore = token.balanceOf(ALICE);
        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        assertEq(token.balanceOf(BOB)   - bobBefore,   1_400_000, "BOB 70% seated pool");
        assertEq(token.balanceOf(ALICE) - aliceBefore,   600_000, "ALICE 30% seated pool");
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero - solvent (out-of-order)");
    }

    // ===========================================================
    // #46 — all-active void zero-survivor brick on a bound table
    // ===========================================================

    /// @notice Codex's NEW finding (B2 family). On a TOURNAMENT-BOUND table, a
    ///         void where EVERY occupied seat is an offender (e.g. expireDecrypt
    ///         on a community card all-boycott) used to BURN the forfeited pool
    ///         (`honestCount == 0`). When the offenders are all-in that zeroes
    ///         every stack → `_completeHand` sees ZERO survivors → no finalize
    ///         trigger → the prize pool locks. Post-fix: a bound table refunds
    ///         each offender its own contribution (chip-conserving, survivors
    ///         remain). The non-bound F-02 burn is preserved (see
    ///         F02BoycottPenaltyRegression.test_F02_everySeatBoycotts).
    /// @notice The FIX behaviour: on a TOURNAMENT-BOUND table an all-offender
    ///         void REFUNDS each offender its own contribution (chip-conserving)
    ///         instead of burning the pool. Pre-fix the contributions were
    ///         removed from play (F-02 burn), silently shrinking the table's
    ///         chip total — and, when all-in, bricking the tournament (the
    ///         dedicated zero-survivor test below). The non-bound F-02 burn is
    ///         preserved (F02BoycottPenaltyRegression.test_F02_everySeatBoycotts).
    function test_46_boundTable_allOffenderVoid_refundsNotBurn() public {
        _createTournamentMin(2, 6);
        _bindTable(6, MIN_BUY);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        vm.prank(ADMIN); tourney.start(TID);

        _seat(ALICE, 0, MIN_BUY, aliceAgent); // 200
        _seat(BOB,   1, MIN_BUY, bobAgent);   // 200

        vm.startPrank(SYS);
        ts.startHand(TABLE_ID); // blinds: ALICE 190/contrib10, BOB 180/contrib20

        // All-offender void (mirrors expireDecrypt community-card all-boycott:
        // holeOwner==0 so every roster seat can be an offender).
        uint8[] memory allSeats = new uint8[](2);
        allSeats[0] = 0; allSeats[1] = 1;
        ts.voidHand(TABLE_ID, "decrypt-timeout", allSeats, new uint8[](0));
        vm.stopPrank();

        // POST-FIX: each offender refunded its OWN contribution → back to 200.
        // Pre-fix (burn): ALICE 190, BOB 180 — 30 chips destroyed.
        assertEq(ts.getSeat(TABLE_ID, 0).chips, MIN_BUY, "ALICE refunded (not burned)");
        assertEq(ts.getSeat(TABLE_ID, 1).chips, MIN_BUY, "BOB refunded (not burned)");
        assertEq(
            ts.getSeat(TABLE_ID, 0).chips + ts.getSeat(TABLE_ID, 1).chips,
            2 * MIN_BUY,
            "Sigma chips conserved across the rescue (no burn)"
        );
        assertEq(uint256(ts.handsPlayed(TABLE_ID)), 1, "hand counted (MAX_HANDS path live)");
        assertEq(
            uint256(ts.getTable(TABLE_ID).phase),
            uint256(TableSystem.Phase.Complete),
            "table Complete (not bricked)"
        );
    }

    /// @notice The actual BRICK the fix prevents: every seat is ALL-IN (chips 0,
    ///         entire stack in the pot) and every seat is an offender. Pre-fix
    ///         the burn left both at 0 chips → `_completeHand` sees ZERO
    ///         survivors → neither finalize branch fires → the prize pool locks
    ///         forever. Post-fix the refund restores each stack → survivors
    ///         remain → the tournament continues / can finalize. (The all-in
    ///         state is reached here by zeroing the post-blind stack via the
    ///         authorized chip mutation — equivalent to a seat that shoved its
    ///         whole stack in an earlier street; MockBetSystem can't drive real
    ///         bets, but voidHand only reads chips + handContribution.)
    function test_46_allInAllOffender_noZeroSurvivorBrick() public {
        _createTournamentMin(2, 6);
        _bindTable(6, MIN_BUY);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        vm.prank(ADMIN); tourney.start(TID);

        _seat(ALICE, 0, MIN_BUY, aliceAgent);
        _seat(BOB,   1, MIN_BUY, bobAgent);

        vm.startPrank(SYS);
        ts.startHand(TABLE_ID); // ALICE 190/contrib10, BOB 180/contrib20
        // Drive both ALL-IN: zero the remaining stack so chips==0 (entire stack
        // committed). voidHand then refunds the contribution; pre-fix it burned.
        ts.adjustChips(TABLE_ID, 0, -int256(ts.getSeat(TABLE_ID, 0).chips));
        ts.adjustChips(TABLE_ID, 1, -int256(ts.getSeat(TABLE_ID, 1).chips));
        assertEq(ts.getSeat(TABLE_ID, 0).chips, 0, "ALICE all-in (chips 0)");
        assertEq(ts.getSeat(TABLE_ID, 1).chips, 0, "BOB all-in (chips 0)");

        uint8[] memory allSeats = new uint8[](2);
        allSeats[0] = 0; allSeats[1] = 1;
        ts.voidHand(TABLE_ID, "decrypt-timeout", allSeats, new uint8[](0));
        vm.stopPrank();

        // POST-FIX: refund restores a positive stack for BOTH → survivors exist,
        // so the table is not wedged with everyone eliminated.
        assertEq(ts.getSeat(TABLE_ID, 0).chips, SMALL_BLIND, "ALICE refunded contribution (survivor)");
        assertEq(ts.getSeat(TABLE_ID, 1).chips, BIG_BLIND,   "BOB refunded contribution (survivor)");
        // Neither seat was eliminated (no zero-survivor terminal).
        assertEq(ts.eliminationOrder(TABLE_ID).length, 0, "no seat eliminated -> no zero-survivor brick");
        assertEq(uint256(ts.handsPlayed(TABLE_ID)), 1, "hand counted");

        // The tournament is recoverable: a fresh hand starts cleanly.
        vm.prank(SYS); ts.startHand(TABLE_ID);
        assertEq(uint256(ts.getTable(TABLE_ID).handNumber), 2, "next hand starts - no brick");
    }

    /// @notice The TERMINAL variant the internal adversarial verify (HIGH, PoC
    ///         PASSED) found my first #46 cut MISSED: a 3rd-consecutive all-table
    ///         boycott yields voidHand with offenders==eliminate==allSeats. Pass 2
    ///         refunds every seat, but Pass 3 then zeroes every seat (3rd-strike
    ///         elimination) → survivors==0. Pre-rescue `_completeHand` fired
    ///         NEITHER the single-survivor nor the MAX_HANDS branch → no finalize,
    ///         no parked ranking, handsPlayed>0 wedges cancelIfUnderseated → the
    ///         prize pool locked forever. The `survivors == 0` rescue branch in
    ///         `_completeHand` now finalizes by elimination-order so the escrow
    ///         ALWAYS drains. (Reachable live via expireDecrypt on a community
    ///         card: holeOwner==0 so no seat is exempt, and consecutiveDecrypt-
    ///         Timeouts persists across hands.)
    function test_46_allEliminate3rdStrike_finalizesNotBrick() public {
        _createTournamentMin(2, 6);
        _bindTable(6, MIN_BUY);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        vm.prank(ADMIN); tourney.start(TID);

        _seat(ALICE, 0, MIN_BUY, aliceAgent);
        _seat(BOB,   1, MIN_BUY, bobAgent);

        vm.startPrank(SYS);
        ts.startHand(TABLE_ID); // blinds posted
        // 3rd-strike: every occupied seat is an offender AND in the eliminate set
        // (the exact output of DecryptSystem._slashBoycotters at streak==3 on a
        // community card, holeOwner==0).
        uint8[] memory all = new uint8[](2);
        all[0] = 0; all[1] = 1;
        vm.recordLogs();
        ts.voidHand(TABLE_ID, "decrypt-timeout", all, all);
        vm.stopPrank();

        // Every seat busted (Pass 2 refund undone by Pass 3 elimination).
        assertEq(ts.getSeat(TABLE_ID, 0).chips, 0, "ALICE eliminated (3rd strike)");
        assertEq(ts.getSeat(TABLE_ID, 1).chips, 0, "BOB eliminated (3rd strike)");

        // Zero-survivor rescue: finalize fired by elimination-order (NOT a brick).
        assertTrue(
            _hasLog(vm.getRecordedLogs(), keccak256("TournamentFinalized(bytes32,uint256[])")),
            "zero-survivor terminal finalizes (no lock)"
        );
        assertEq(ts.pendingFinalizeTournament(TABLE_ID), bytes32(0), "finalize succeeded inline (not parked)");

        // The prize pool drains in full — funds never lock (HC#2).
        assertEq(token.balanceOf(address(tourney)), 2 * ENTRY, "escrow holds 2 entry fees");
        uint256 bobBefore = token.balanceOf(BOB);
        uint256 aliceBefore = token.balanceOf(ALICE);
        // Elimination order LIFO: BOB (seat1, recorded last) ranks above ALICE.
        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        assertEq(token.balanceOf(BOB)   - bobBefore,   1_400_000, "BOB rank0 70% of pool");
        assertEq(token.balanceOf(ALICE) - aliceBefore,   600_000, "ALICE rank1 30% of pool");
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero - no fund-lock");
    }
}
