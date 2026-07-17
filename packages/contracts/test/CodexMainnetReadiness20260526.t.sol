// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title CodexMainnetReadiness20260526Test — regression coverage for the
///        three contract findings in the 2026-05-26 mainnet-readiness audit
///        (Codex deep-audit) + the related Claude P1-1 MAX_HANDS finding.
/// @dev   Mirrors `TournamentCallback.t.sol` setup style. Real TableSystem +
///        TournamentOrchestrator + MockIdentityRegistry. The bound-table /
///        register / start flow is reused so the regressions exercise the
///        exact code paths that the audit reports against.
contract CodexMainnetReadiness20260526Test is Test {
    TableSystem internal ts;
    TournamentOrchestrator internal tourney;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant DAVE  = address(0xDA);
    address constant SYS   = address(0x5EAFE7E);

    bytes32 constant TID  = keccak256("cmr-tournament");
    bytes32 constant TABLE_ID = keccak256("cmr-table");
    uint256 constant ENTRY = 1_000_000;
    uint256 constant SMALL_BLIND = 10;
    uint256 constant BIG_BLIND   = 20;
    uint256 constant MIN_BUY    = 200;
    uint256 constant MAX_BUY    = 1000;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;
    uint256 internal daveAgent;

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
        daveAgent  = identity.registerFor(DAVE,  "ipfs://dave");

        address[4] memory players = [ALICE, BOB, CAROL, DAVE];
        for (uint i; i < 4; i++) {
            token.mint(players[i], 10 * ENTRY);
            vm.prank(players[i]);
            token.approve(address(tourney), type(uint256).max);
        }
    }

    // ------------------------------------------------------- helpers

    function _createTournament(uint8 maxPlayers) internal {
        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        rep[0] = 30; rep[1] = 10;
        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), ENTRY, 2, maxPlayers,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    function _bindTable(uint8 maxSeats) internal {
        ts.createTable(TABLE_ID, maxSeats, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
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

    function _runFullHandNoBust() internal {
        vm.startPrank(SYS);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
    }

    // ===========================================================
    // C-01 — Registered no-show finalization lock
    // ===========================================================

    /// @notice Happy path: 3 register, 2 seat, 1 no-show. After
    ///         UNSEATED_GRACE_PERIOD elapses anyone may `expireUnseated`
    ///         on the no-show agent. The seated 2 then finalize via the
    ///         standard single-survivor callback.
    function test_C01_noShowAgentExpiredAndTournamentFinalizes() public {
        _createTournament(3);
        _bindTable(6);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);

        vm.prank(ADMIN); tourney.start(TID);

        // Only ALICE and BOB sit; CAROL is the no-show.
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        // Before the seat deadline expires, expire is rejected.
        vm.expectRevert(TournamentOrchestrator.SeatDeadlineNotElapsed.selector);
        tourney.expireUnseated(TID, carolAgent);

        // Honest seated agent cannot be expired even after deadline.
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        vm.expectRevert(TournamentOrchestrator.AgentAlreadySeated.selector);
        tourney.expireUnseated(TID, aliceAgent);

        // Prune the no-show. Refund queued, ranking length shrinks.
        vm.recordLogs();
        tourney.expireUnseated(TID, carolAgent);
        Vm.Log[] memory expireLogs = vm.getRecordedLogs();
        bool seenExpire = false;
        for (uint i; i < expireLogs.length; i++) {
            if (expireLogs[i].topics[0] == keccak256("AgentExpiredUnseated(bytes32,uint256,address,uint256)")) {
                seenExpire = true; break;
            }
        }
        assertTrue(seenExpire, "AgentExpiredUnseated should fire");

        assertEq(tourney.pendingRefund(TID, carolAgent), ENTRY, "no-show refund queued");
        assertEq(tourney.expectedRankingLength(TID), 2, "ranking length shrunk to seated count");

        // Now run a hand where ALICE busts; BOB is sole survivor.
        // The standard finalize callback fires with ranking.length==2,
        // matching the post-prune expectedRankingLength.
        vm.recordLogs();
        _runFullHandWithMidBust(0);
        Vm.Log[] memory finLogs = vm.getRecordedLogs();
        bool seenFinalized = false;
        for (uint i; i < finLogs.length; i++) {
            if (finLogs[i].topics[0] == keccak256("TournamentFinalized(bytes32,uint256[])")) {
                seenFinalized = true; break;
            }
        }
        assertTrue(seenFinalized, "TournamentFinalized must fire post-prune");

        // CAROL still gets her refund via claimRefund — the no-show path
        // is full-refund (no rake).
        uint256 balBefore = token.balanceOf(CAROL);
        vm.prank(CAROL);
        tourney.claimRefund(TID, carolAgent);
        assertEq(token.balanceOf(CAROL), balBefore + ENTRY, "no-show refund paid out");
    }

    /// @notice BLOCKER-1 (pre-mainnet hard audit 2026-05-30, D2-01) — co-claim
    ///         solvency. The original C-01 test claims ONLY the no-show refund
    ///         in isolation, so it never observes the double-counted entry fee.
    ///         Here ALL parties claim — both seated finalists (claimPayout) AND
    ///         the pruned no-show (claimRefund, drained LAST). Pre-fix the pool
    ///         was sized off `t.registered` (3) instead of seated (2), so
    ///         obligations (pool 3·ENTRY + refund 1·ENTRY = 4·ENTRY) exceeded
    ///         the 3·ENTRY escrow and the final claimRefund underflowed
    ///         `_totalCommittedByToken` (panic 0x11). Post-fix the pool is sized
    ///         off `seated = registered - unseatedExpired`, so every party is
    ///         paid and the escrow drains to exactly zero (HC#2).
    function test_BLOCKER1_coClaimSolvency_seatedPoolSizing() public {
        _createTournament(3);
        _bindTable(6);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);

        vm.prank(ADMIN); tourney.start(TID);

        // ALICE + BOB sit; CAROL is the no-show.
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        tourney.expireUnseated(TID, carolAgent);
        assertEq(tourney.expectedRankingLength(TID), 2, "ranking shrunk to seated count");

        // ALICE busts -> BOB sole survivor -> finalize fires (ranking [BOB,ALICE]).
        _runFullHandWithMidBust(0);

        // SOLVENCY INVARIANT — no rake/treasury/analyzer in this fixture, so
        // nothing leaves on finalize: the escrow holds exactly the 3 entry fees.
        // Pre-fix it OWES 4·ENTRY against this 3·ENTRY balance.
        assertEq(token.balanceOf(address(tourney)), 3 * ENTRY, "escrow holds 3 entry fees post-finalize");

        uint256 bobBefore   = token.balanceOf(BOB);
        uint256 aliceBefore = token.balanceOf(ALICE);
        uint256 carolBefore = token.balanceOf(CAROL);

        // Seated finalists paid from a SEATED-sized pool (2·ENTRY):
        //   BOB rank0 7000bps = 1_400_000 · ALICE rank1 3000bps = 600_000.
        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        // No-show refund drained LAST — the exact ordering that underflowed pre-fix.
        vm.prank(CAROL); tourney.claimRefund(TID, carolAgent);

        assertEq(token.balanceOf(BOB)   - bobBefore,   1_400_000, "BOB payout = 70% of seated pool");
        assertEq(token.balanceOf(ALICE) - aliceBefore,   600_000, "ALICE payout = 30% of seated pool");
        assertEq(token.balanceOf(CAROL) - carolBefore, ENTRY,     "CAROL full no-show refund");

        // Every obligation paid, escrow fully drained → solvent (HC#2).
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero - solvent");
        assertEq(
            (token.balanceOf(BOB) - bobBefore)
                + (token.balanceOf(ALICE) - aliceBefore)
                + (token.balanceOf(CAROL) - carolBefore),
            3 * ENTRY,
            "sum of all claims == total deposited"
        );
    }

    /// @notice Cannot expire below minPlayers. With min=2 and 3 registered,
    ///         if both ALICE+BOB are no-shows, only one can be pruned
    ///         (registered drops 3→2 = minPlayers), the second prune
    ///         must revert.
    function test_C01_cannotExpireBelowMinPlayers() public {
        _createTournament(3);
        _bindTable(6);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);

        vm.prank(ADMIN); tourney.start(TID);
        _seat(CAROL, 0, 500, carolAgent);

        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        tourney.expireUnseated(TID, aliceAgent);
        // registered=3, expired=1, remaining=2. min=2. Next prune drops to 1.
        vm.expectRevert(TournamentOrchestrator.CannotExpireBelowMinPlayers.selector);
        tourney.expireUnseated(TID, bobAgent);
    }

    /// @notice C1 (hard audit 2026-06-03 + Codex cross-validate) — the fund-lock
    ///         the prune-revert test ABOVE only HALF-documented: once the no-show
    ///         can't be pruned and < minPlayers are seated, the entry fees were
    ///         stranded forever (no hand can start, cancel is Registering-only,
    ///         cancelRunning was removed). `cancelIfUnderseated` recovers them.
    ///         This asserts FUND RECOVERABILITY, not just the revert.
    function test_C01_cancelIfUnderseated_recoversLockedFunds() public {
        _createTournament(6); // minPlayers fixed at 2 in _createTournament
        _bindTable(6);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        vm.prank(ADMIN); tourney.start(TID); // Running, seatDeadline armed
        _seat(ALICE, 0, 500, aliceAgent);    // only ALICE seats; BOB crashes/no-show

        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);

        // The LOCK: the no-show cannot be pruned (remaining 2-0-1=1 < min 2).
        vm.expectRevert(TournamentOrchestrator.CannotExpireBelowMinPlayers.selector);
        tourney.expireUnseated(TID, bobAgent);

        // RECOVERY: permissionless cancelIfUnderseated (only 1 seated < min 2,
        // handsPlayed==0). Anyone may call — use a random address.
        vm.prank(address(0xBEEF));
        tourney.cancelIfUnderseated(TID);

        // Full refund queued for BOTH still-registered agents (rake never moved).
        assertEq(tourney.pendingRefund(TID, aliceAgent), ENTRY, "ALICE full refund queued");
        assertEq(tourney.pendingRefund(TID, bobAgent), ENTRY, "BOB full refund queued");

        // The KEY assertion: funds are actually RECOVERABLE (not just queued).
        uint256 aliceBefore = token.balanceOf(ALICE);
        uint256 bobBefore   = token.balanceOf(BOB);
        vm.prank(ALICE); tourney.claimRefund(TID, aliceAgent);
        vm.prank(BOB);   tourney.claimRefund(TID, bobAgent);
        assertEq(token.balanceOf(ALICE), aliceBefore + ENTRY, "ALICE recovered her entry fee");
        assertEq(token.balanceOf(BOB),   bobBefore + ENTRY,   "BOB recovered his entry fee");
    }

    /// @notice C1 guard — a VIABLE tournament (>= minPlayers seated) cannot be
    ///         cancelled-as-underseated; a hand can field, so play must proceed.
    function test_C01_cancelIfUnderseated_revertsWhenViable() public {
        _createTournament(6);
        _bindTable(6);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB, 1, 500, bobAgent); // both seat → 2 >= minPlayers → viable
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        vm.expectRevert(TournamentOrchestrator.TournamentStillViable.selector);
        tourney.cancelIfUnderseated(TID);
    }

    /// @notice C1 guard — cannot recover before the seat deadline elapses (an
    ///         agent may still be about to sit).
    function test_C01_cancelIfUnderseated_revertsBeforeDeadline() public {
        _createTournament(6);
        _bindTable(6);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        // no skip — still inside the seat-deadline grace window
        vm.expectRevert(TournamentOrchestrator.SeatDeadlineNotElapsed.selector);
        tourney.cancelIfUnderseated(TID);
    }

    /// @notice C1 guard (handsPlayed gate) — once a hand has COMPLETED the
    ///         finalize path (single-survivor / MAX_HANDS) owns the resolution;
    ///         cancelIfUnderseated must NOT pre-empt a payable outcome with a
    ///         refund-to-all, even past the seat deadline.
    function test_C01_cancelIfUnderseated_revertsAfterHandPlayed() public {
        _createTournament(6);
        _bindTable(6);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB, 1, 500, bobAgent);
        _runFullHandNoBust(); // handsPlayed = 1, both survive
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        vm.expectRevert(TournamentOrchestrator.TournamentStillViable.selector);
        tourney.cancelIfUnderseated(TID);
    }

    // ===========================================================
    // C-03 — Finalize callback retry
    // ===========================================================

    /// @notice Force the callback to revert by skipping `bindTable`'s
    ///         reverse-binding, then verify the parked ranking and the
    ///         permissionless retry path. (We bind at the table side
    ///         but mutate tournament state so the orchestrator's check
    ///         fails on first try, then heal it before retry.)
    function test_C03_finalizeCallbackRetryAfterPrune() public {
        _createTournament(3);
        _bindTable(6);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);

        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        // CAROL never sits. Run a hand where ALICE busts → BOB wins. The
        // callback ranking.length == 2 BUT registered=3 (no prune yet) —
        // orchestrator rejects with RankingSizeMismatch. Catch parks
        // ranking for retry.
        _runFullHandWithMidBust(0);

        assertEq(ts.pendingFinalizeTournament(TABLE_ID), TID, "pending finalize queued");
        uint256[] memory parked = ts.pendingFinalizeRanking(TABLE_ID);
        assertEq(parked.length, 2, "parked ranking has 2 entries");

        // Heal the orchestrator by pruning CAROL.
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        tourney.expireUnseated(TID, carolAgent);

        // Anyone retries. Success clears the pending state.
        tourney.expireUnseated; // touch tourney to ensure compile
        vm.prank(address(0xBEEF));
        ts.retryTournamentFinalize(TABLE_ID);
        assertEq(ts.pendingFinalizeTournament(TABLE_ID), bytes32(0), "pending cleared on retry success");

        // BOB has a pending payout (1st place). ALICE 2nd, CAROL refunded.
        assertGt(tourney.pendingPayout(TID, bobAgent), 0, "winner payout queued");
    }

    /// @notice Retry on a table with no pending finalize reverts.
    function test_C03_retryWithoutPendingReverts() public {
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        vm.expectRevert(TableSystem.NoPendingFinalize.selector);
        ts.retryTournamentFinalize(TABLE_ID);
    }

    // ===========================================================
    // MAX_HANDS — auto-finalize by chip-stack ranking
    // ===========================================================

    /// @notice TableSystem advertises a 100-hand per-tournament cap.
    function test_maxHands_constantExposed() public view {
        assertEq(ts.MAX_HANDS_PER_TOURNAMENT(), 100);
    }

    /// @notice handsPlayed increments on every settled hand for a
    ///         tournament-bound table.
    function test_maxHands_counterIncrementsOnSettledHands() public {
        _createTournament(2);
        _bindTable(6);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        assertEq(ts.handsPlayed(TABLE_ID), 0);
        _runFullHandNoBust();
        assertEq(ts.handsPlayed(TABLE_ID), 1);
        _runFullHandNoBust();
        assertEq(ts.handsPlayed(TABLE_ID), 2);
    }

    /// @notice Auto-finalize fires once handsPlayed >= cap with >1 survivors.
    ///         We fast-forward `handsPlayed` directly via `vm.store` (slot
    ///         14 per `forge inspect TableSystem storage-layout`) so the
    ///         test stays under a millisecond instead of running 99 cycles
    ///         of the full hand-flow. The chip-stack ranking path is
    ///         identical regardless of how the counter reached the cap.
    function test_maxHands_autoFinalizeWhenCapHitWithMultipleSurvivors() public {
        _createTournament(2);
        _bindTable(6);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        // BOB has fewer chips than ALICE so ranking is deterministic:
        // [ALICE_AGENT, BOB_AGENT].
        _seat(BOB,   1, 300, bobAgent);

        // Storage write: `handsPlayed[TABLE_ID] = MAX_HANDS_PER_TOURNAMENT - 1`.
        // Slot 15 from `forge inspect TableSystem storage-layout --via-ir`.
        uint256 handsPlayedSlot = 15;
        bytes32 mappingSlot = keccak256(abi.encode(TABLE_ID, handsPlayedSlot));
        vm.store(address(ts), mappingSlot, bytes32(uint256(ts.MAX_HANDS_PER_TOURNAMENT() - 1)));
        assertEq(ts.handsPlayed(TABLE_ID), ts.MAX_HANDS_PER_TOURNAMENT() - 1);

        // Run one more settled hand. Counter increments to cap; the
        // chip-stack ranking path fires with survivors==2.
        vm.recordLogs();
        _runFullHandNoBust();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawMaxHands = false;
        bool sawFinalized = false;
        for (uint i; i < logs.length; i++) {
            if (logs[i].topics[0] == keccak256("TournamentFinalizeByMaxHands(bytes32,bytes32,uint64,uint8)")) {
                sawMaxHands = true;
            }
            if (logs[i].topics[0] == keccak256("TournamentFinalized(bytes32,uint256[])")) {
                sawFinalized = true;
            }
        }
        assertTrue(sawMaxHands, "max-hands finalize trigger fired");
        assertTrue(sawFinalized, "tournament finalized post cap");

        // ALICE ranked 1st (more chips). BOB 2nd.
        assertGt(tourney.pendingPayout(TID, aliceAgent), 0, "ALICE 1st place payout");
        assertGt(tourney.pendingPayout(TID, bobAgent), 0, "BOB 2nd place payout");
        assertGt(
            tourney.pendingPayout(TID, aliceAgent),
            tourney.pendingPayout(TID, bobAgent),
            "ALICE earns more than BOB"
        );
    }
}
