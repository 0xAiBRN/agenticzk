// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title B1bPayoutNormalizeTest — regression coverage for DESIGN 1 (B1b)
///        payout-normalize: `_runFinalize` now accepts a ranking SHORTER than
///        `t.payoutBps.length` (post-prune seated count) and renormalizes the
///        bps over the ACTUAL finishers (`usedBps = Σ payoutBps[0..slots)`),
///        keeping HARD-04 dust-to-rank0 and the unpruned happy-path identity.
///
/// @dev   Self-contained fixture mirroring CodexMainnetReadiness20260526Test's
///        setUp style (real TableSystem + TournamentOrchestrator +
///        MockIdentityRegistry + MockBetSystem) but parametrized on `entryFee`
///        and bps so the dust / single-survivor edge cases can be exercised.
///        The orchestrator is constructed with the 9-arg signature
///        and a ZERO protocolRegistry (`address(0), 0`) so the versioning gate
///        is bypassed (bootstrap), and with zero rake / zero treasury so the
///        WHOLE seated pool is distributable (prizePool ==
///        perPlayerPrize·seatedCount, perPlayerPrize == entryFee).
contract B1bPayoutNormalizeTest is Test {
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

    bytes32 constant TID  = keccak256("b1b-tournament");
    bytes32 constant TABLE_ID = keccak256("b1b-table");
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
        // 9-arg constructor; trailing (address(0), 0) keeps the
        // ProtocolRegistry version gate disabled (bootstrap bypass).
        tourney  = new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            address(0), 0, false, address(0)
        );
        ts = new TableSystem(address(identity), address(0), 0);
        ts.setBetSystem(address(new MockBetSystem()));

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent = identity.registerFor(CAROL, "ipfs://carol");
        daveAgent  = identity.registerFor(DAVE,  "ipfs://dave");

        address[4] memory players = [ALICE, BOB, CAROL, DAVE];
        for (uint i; i < 4; i++) {
            token.mint(players[i], 100_000_000);
        }
    }

    // ------------------------------------------------------------- helpers

    /// @dev Parametrized create. `bps`/`rep` length picks the payout-slot count
    ///      (3-slot for the prune-shrink cases, 2-slot for single-survivor).
    function _createTournament(
        uint256 entryFee,
        uint8 minPlayers,
        uint8 maxPlayers,
        uint16[] memory bps,
        int64[] memory rep
    ) internal {
        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), entryFee, minPlayers, maxPlayers,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    function _bps3(uint16 a, uint16 b, uint16 c) internal pure returns (uint16[] memory bps) {
        bps = new uint16[](3);
        bps[0] = a; bps[1] = b; bps[2] = c;
    }

    function _rep3() internal pure returns (int64[] memory rep) {
        rep = new int64[](3);
        rep[0] = 30; rep[1] = 20; rep[2] = 10;
    }

    function _bps2(uint16 a, uint16 b) internal pure returns (uint16[] memory bps) {
        bps = new uint16[](2);
        bps[0] = a; bps[1] = b;
    }

    function _rep2() internal pure returns (int64[] memory rep) {
        rep = new int64[](2);
        rep[0] = 30; rep[1] = 10;
    }

    function _bindTable(uint8 maxSeats) internal {
        ts.createTable(TABLE_ID, maxSeats, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.authorizeSystem(TABLE_ID, SYS);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);
    }

    function _approveAll() internal {
        address[4] memory players = [ALICE, BOB, CAROL, DAVE];
        for (uint i; i < 4; i++) {
            vm.prank(players[i]);
            token.approve(address(tourney), type(uint256).max);
        }
    }

    function _prepay(address user, uint256 agentId, uint256 entryFee) internal {
        vm.prank(user); token.transfer(address(tourney), entryFee);
        vm.prank(user); tourney.depositFor(TID, agentId, entryFee);
        vm.prank(user); tourney.register(TID, agentId);
    }

    function _seat(address who, uint8 seatIdx, uint256 chips, uint256 agentId) internal {
        vm.prank(who);
        ts.joinTable(TABLE_ID, seatIdx, bytes32(agentId), chips);
    }

    /// @dev Run a single hand where `bustSeat` is zeroed out mid-hand so the
    ///      OTHER seated player is the sole survivor and the orchestrator's
    ///      single-survivor finalize callback fires with ranking
    ///      [survivor, ...elim] (verified against TableSystem._triggerFinalize).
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

    /// @dev Read the tournament phase via the public `tournamentOf` tuple
    ///      (phase is the 7th element). Returns the raw enum.
    function _phase() internal view returns (TournamentOrchestrator.Phase phase) {
        (, , , , , , phase, ) = tourney.tournamentOf(TID);
    }

    function _scanFinalized(Vm.Log[] memory logs) internal pure returns (bool) {
        for (uint i; i < logs.length; i++) {
            if (logs[i].topics[0] == keccak256("TournamentFinalized(bytes32,uint256[])")) {
                return true;
            }
        }
        return false;
    }

    // ===========================================================
    // 1 — Pruned no-show: 3-slot payoutBps, seated ranking length 2
    //     finalizes WITHOUT OOB panic and renormalizes over usedBps=8000.
    // ===========================================================

    /// @notice B1b core regression. payoutBps.length==3 but only 2 seat (the
    ///         3rd registrant is pruned by `expireUnseated`), so the finalize
    ///         callback ranking is length 2 < 3. PRE-FIX the truncate loop
    ///         copied payoutBps.length(3) entries out of a length-2 ranking →
    ///         array OOB panic 0x32, parking the callback in Phase.Running
    ///         forever. POST-FIX `_runFinalize` accepts the shorter ranking,
    ///         renormalizes the bps over usedBps = 5000+3000 = 8000, and the
    ///         two finishers split the FULL seated pool; the 3rd (unused) slot
    ///         strands nothing. Escrow drains to zero (HC#2 solvency).
    function test_B1b_prunedNoShow_normalizesAndFinalizesNoOOB() public {
        uint256 entry = 1_000_000;
        _createTournament(entry, 2, 3, _bps3(5000, 3000, 2000), _rep3());
        _bindTable(6);
        _approveAll();

        _prepay(ALICE, aliceAgent, entry);
        _prepay(BOB,   bobAgent,   entry);
        _prepay(CAROL, carolAgent, entry);

        vm.prank(ADMIN); tourney.start(TID);

        // Only ALICE + BOB sit; CAROL is the no-show.
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        // Prune CAROL: registered 3, unseatedExpired -> 1, expectedRankingLength
        // shrinks to seated count 2 while payoutBps.length stays 3.
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        tourney.expireUnseated(TID, carolAgent);
        assertEq(tourney.expectedRankingLength(TID), 2, "ranking shrank to seated count 2");

        // ALICE busts -> BOB sole survivor -> single-survivor finalize fires
        // with ranking [BOB, ALICE] (length 2). PRE-FIX: panic 0x32.
        vm.recordLogs();
        _runFullHandWithMidBust(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_scanFinalized(logs), "TournamentFinalized must fire (no OOB park)");

        // Tournament left Running -> Finalized (not stuck), callback NOT parked.
        assertTrue(_phase() == TournamentOrchestrator.Phase.Finalized, "phase Finalized");
        assertEq(ts.pendingFinalizeTournament(TABLE_ID), bytes32(0), "callback not parked");

        // prizePool = 2*entry = 2_000_000 (no rake/treasury).
        // usedBps = 5000+3000 = 8000.
        //   BOB   (rank0, 5000) = 2_000_000*5000/8000 = 1_250_000
        //   ALICE (rank1, 3000) = 2_000_000*3000/8000 =   750_000
        assertEq(tourney.pendingPayout(TID, bobAgent),   1_250_000, "BOB 5000/8000 of full pool");
        assertEq(tourney.pendingPayout(TID, aliceAgent),   750_000, "ALICE 3000/8000 of full pool");

        // Drain everything: both finishers + CAROL no-show refund.
        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        vm.prank(CAROL); tourney.claimRefund(TID, carolAgent);

        assertEq(tourney.pendingRefund(TID, carolAgent), 0, "CAROL refund drained");
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero (HC#2 solvent)");
    }

    // ===========================================================
    // 1b — COMBINED: boycotter + no-show prune. The single most fragile
    //      money invariant - it composes BLOCKER-1 seatedCount sizing +
    //      B1b normalize (length-1 forfeit ranking) + expireUnseated refund +
    //      BLOCKER-2 boycotter zeroing. All in one finalize; escrow MUST drain
    //      to exactly zero. (re-verify flagged this as untested.)
    // ===========================================================

    /// @notice 3-seat tournament, 3 registered. CAROL is a registered NO-SHOW
    ///         pruned via expireUnseated (refunded entryFee via pendingRefund).
    ///         Of the 2 SEATED, ALICE (seat 0) is a pre-start shuffle BOYCOTTER
    ///         eliminated by voidPreStartShuffle, leaving BOB (seat 1) the SOLE
    ///         honest survivor → Outcome-A forfeitFinalize. seatedCount sizing
    ///         (BLOCKER-1) makes the pool 2*entry (NOT 3*entry — CAROL's fee is
    ///         earmarked for her refund). The length-1 survivor ranking (B1b)
    ///         pays BOB 100% of the seated pool. The boycotter (BLOCKER-2) gets
    ///         0. Total escrow (3 entry fees) drains to EXACTLY zero after BOB
    ///         claims his payout AND CAROL claims her refund.
    function test_B1b_boycotterPlusNoShowPrune_conservesAndDrainsToZero() public {
        uint256 entry = 1_000_000;
        // minPlayers=2 so pruning CAROL (remaining=2) is allowed; 3-slot bps.
        _createTournament(entry, 2, 3, _bps3(5000, 3000, 2000), _rep3());
        _bindTable(6);
        _approveAll();

        _prepay(ALICE, aliceAgent, entry);
        _prepay(BOB,   bobAgent,   entry);
        _prepay(CAROL, carolAgent, entry);

        vm.prank(ADMIN); tourney.start(TID);

        // Only ALICE + BOB sit; CAROL is the registered no-show.
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        // ---- Prune CAROL (must happen while phase is Running, BEFORE the void
        // forfeit-finalizes). seatedCount becomes registered(3)-unseated(1)=2.
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        tourney.expireUnseated(TID, carolAgent);
        assertEq(tourney.expectedRankingLength(TID), 2, "expected ranking == seated 2");
        assertEq(tourney.pendingRefund(TID, carolAgent), entry, "CAROL refund queued == entryFee");

        // ---- ALICE (seat 0) is the pre-start boycotter. Drive the void as the
        // authorized system (SYS). One honest survivor (BOB) remains → the void
        // routes Outcome-A forfeitFinalizeFromCallback (survivor-only length-1
        // ranking). No shuffle machinery needed; the void is the terminal path.
        uint8[] memory offenders = new uint8[](1); offenders[0] = 0;
        uint8[] memory elim      = new uint8[](1); elim[0]      = 0;
        vm.prank(SYS);
        ts.voidPreStartShuffle(TABLE_ID, "boycott", offenders, elim);

        // Boycotter tagged + finalized via forfeit path.
        assertTrue(ts.preStartForfeited(TABLE_ID, aliceAgent), "ALICE tagged pre-start forfeiter");
        assertTrue(_phase() == TournamentOrchestrator.Phase.Finalized, "phase Finalized (forfeit)");

        // ---- Money conservation:
        //   pool = perPlayerPrize * seatedCount = entry * 2 (zero rake).
        //   BOB (sole survivor, length-1 ranking, usedBps==payoutBps[0]) = 100%.
        uint256 seatedPool = 2 * entry;
        assertEq(tourney.pendingPayout(TID, bobAgent), seatedPool, "BOB gets 100% of the SEATED pool");
        // Boycotter excluded entirely.
        assertEq(tourney.pendingPayout(TID, aliceAgent), 0, "boycotter ALICE: NO payout");

        // ---- Total escrow (3 entry fees) drains to EXACTLY zero after BOB
        // claims his payout AND CAROL claims her no-show refund. This is the
        // combined invariant: the no-show fee was held for the refund (not
        // double-counted into the pool), and the boycotter's fee funds BOB.
        assertEq(token.balanceOf(address(tourney)), 3 * entry, "escrow holds 3 entry fees");
        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);
        vm.prank(CAROL); tourney.claimRefund(TID, carolAgent);
        assertEq(tourney.pendingRefund(TID, carolAgent), 0, "CAROL refund drained");
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to EXACTLY zero (HC#2 solvent)");
    }

    // ===========================================================
    // 2 — Dust-to-rank0: odd entry fee forces an integer-division remainder;
    //     rank0 absorbs it so sum(payouts) == prizePool exactly.
    // ===========================================================

    /// @notice HARD-04 under normalize. ENTRY=999_999 (odd) so prizePool =
    ///         2*999_999 = 1_999_998. usedBps = 5000+3000 = 8000.
    ///           BOB   floor(1_999_998*5000/8000) = 1_249_998
    ///           ALICE floor(1_999_998*3000/8000) =   749_999
    ///           Σ allocated = 1_999_997 -> remainder 1 -> added to rank0 (BOB).
    ///         Assert BOB == prizePool - ALICE (rank0 absorbs the dust) and
    ///         the two payouts sum to prizePool exactly (nothing stranded).
    function test_B1b_dustToRank0_sumEqualsPrizePoolExactly() public {
        uint256 entry = 999_999; // odd -> forces a rounding remainder
        _createTournament(entry, 2, 3, _bps3(5000, 3000, 2000), _rep3());
        _bindTable(6);
        _approveAll();

        _prepay(ALICE, aliceAgent, entry);
        _prepay(BOB,   bobAgent,   entry);
        _prepay(CAROL, carolAgent, entry);

        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        tourney.expireUnseated(TID, carolAgent);

        _runFullHandWithMidBust(0); // ALICE busts -> ranking [BOB, ALICE]

        uint256 prizePool = 2 * entry; // 1_999_998
        uint256 bobPay   = tourney.pendingPayout(TID, bobAgent);
        uint256 alicePay = tourney.pendingPayout(TID, aliceAgent);

        // Exact computed values (traced against _runFinalize usedBps=8000).
        assertEq(alicePay,  749_999, "ALICE floor(3000/8000) of 1_999_998");
        assertEq(bobPay,  1_249_999, "BOB floor(5000/8000) + dust remainder(1)");

        // HARD-04: rank0 absorbs the remainder so the split is exact.
        assertEq(bobPay, prizePool - alicePay, "rank0 absorbs remainder");
        assertEq(bobPay + alicePay, prizePool, "sum(payouts) == prizePool exactly (no dust stranded)");

        // Drain to zero — proves the dust is claimable, not locked.
        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        vm.prank(CAROL); tourney.claimRefund(TID, carolAgent);
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero (dust not stranded)");
    }

    // ===========================================================
    // 3 — Single-survivor length-1: a 2-slot payoutBps collapsed to one paid
    //     slot pays the survivor 100% of the pool (prizePool*7000/7000 + dust).
    // ===========================================================

    /// @notice C1 forfeit path reachability for B1b normalize. Drive a length-1
    ///         survivor ranking directly through the dedicated
    ///         `forfeitFinalizeFromCallback` (pranked as the bound TableSystem).
    ///         payoutBps = [7000, 3000], slots == 1, usedBps == payoutBps[0] ==
    ///         7000, so the survivor gets prizePool*7000/7000 = 100% of the
    ///         (still seatedCount=2-sized) pool; the excluded boycotter's entry
    ///         fee funds it. No divide-by-zero (usedBps>0), no OOB.
    function test_B1b_singleSurvivorLength1_paysFullPool() public {
        uint256 entry = 1_000_000;
        _createTournament(entry, 2, 2, _bps2(7000, 3000), _rep2());
        _bindTable(6);
        _approveAll();

        _prepay(ALICE, aliceAgent, entry);
        _prepay(BOB,   bobAgent,   entry);

        vm.prank(ADMIN); tourney.start(TID);
        // Both seat; BOB is the honest survivor, ALICE the excluded boycotter.
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        // Survivor-only ranking of length 1 (BOB). The boycotter (ALICE) is
        // intentionally excluded — seatedCount stays 2 so the pool is 2*entry.
        uint256[] memory survivor = new uint256[](1);
        survivor[0] = bobAgent;

        vm.recordLogs();
        vm.prank(address(ts)); // msg.sender must be the bound TableSystem
        tourney.forfeitFinalizeFromCallback(TID, TABLE_ID, survivor);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_scanFinalized(logs), "TournamentFinalized fires on forfeit finalize");
        assertTrue(_phase() == TournamentOrchestrator.Phase.Finalized, "phase Finalized");

        // prizePool = 2*entry = 2_000_000. slots==1, usedBps == 7000.
        //   BOB = 2_000_000*7000/7000 = 2_000_000 (100%). No remainder -> no dust.
        uint256 fullPool = 2 * entry;
        assertEq(tourney.pendingPayout(TID, bobAgent), fullPool, "survivor gets 100% of pool");
        // Boycotter excluded from payout entirely.
        assertEq(tourney.pendingPayout(TID, aliceAgent), 0, "excluded boycotter gets nothing");

        // Survivor drains the whole pool -> escrow to zero (HC#2 solvent).
        vm.prank(BOB); tourney.claimPayout(TID, bobAgent);
        assertEq(token.balanceOf(address(tourney)), 0, "survivor drains full pool, escrow zero");
    }

    // ===========================================================
    // 4 — Unpruned identity: full-roster ranking (length == payoutBps.length)
    //     pays the SAME amounts as the pre-normalize /10_000 form.
    // ===========================================================

    /// @notice Guard against happy-path behavior change. With NO prune the
    ///         seated ranking length (2) equals payoutBps.length (2), so
    ///         usedBps == 10_000 (the configurePayout sum invariant) and the
    ///         normalize divisor reduces to the OLD /10_000 exactly:
    ///           BOB   (7000) = 2_000_000*7000/10000 = 1_400_000
    ///           ALICE (3000) = 2_000_000*3000/10000 =   600_000
    ///         identical to the legacy split — proving normalize does not
    ///         alter the unpruned happy path.
    function test_B1b_unprunedIdentity_matchesLegacySplit() public {
        uint256 entry = 1_000_000;
        _createTournament(entry, 2, 2, _bps2(7000, 3000), _rep2());
        _bindTable(6);
        _approveAll();

        _prepay(ALICE, aliceAgent, entry);
        _prepay(BOB,   bobAgent,   entry);

        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);

        // No prune. ALICE busts -> ranking [BOB, ALICE] length 2 == payoutBps.length.
        _runFullHandWithMidBust(0);

        assertTrue(_phase() == TournamentOrchestrator.Phase.Finalized, "phase Finalized");
        // usedBps == 10_000 -> identical to old /10_000 split.
        assertEq(tourney.pendingPayout(TID, bobAgent),   1_400_000, "BOB 7000/10000 (legacy identity)");
        assertEq(tourney.pendingPayout(TID, aliceAgent),   600_000, "ALICE 3000/10000 (legacy identity)");
        assertEq(
            tourney.pendingPayout(TID, bobAgent) + tourney.pendingPayout(TID, aliceAgent),
            2 * entry,
            "full pool distributed (usedBps==10000)"
        );

        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero");
    }

    // ===========================================================
    // 5 — createTournament guard: payoutBps[0]==0 reverts InvalidPayout.
    // ===========================================================

    /// @notice The permanent fix for the usedBps==0 divide-by-zero: rank0 (the
    ///         winner) must ALWAYS be a paying slot. A config whose first slot
    ///         is zero (e.g. [0, 10000]) sums to 10_000 (passing the old sum
    ///         guard) but would make usedBps==0 panic the slots==1 forfeit
    ///         finalize, so createTournament now rejects it up front.
    function test_B1b_createTournament_rejectsZeroRank0Bps() public {
        uint16[] memory bps = _bps2(0, 10_000); // sum==10_000 but rank0==0
        int64[] memory rep = _rep2();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidPayout.selector);
        tourney.createTournament(
            TID, address(token), 1_000_000, 2, 2,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    /// @notice Control: a non-degenerate config with the SAME sum but a
    ///         positive rank0 ([7000, 3000]) is accepted — confirms the guard
    ///         keys specifically on payoutBps[0]==0, not on the sum.
    function test_B1b_createTournament_acceptsPositiveRank0Bps() public {
        _createTournament(1_000_000, 2, 2, _bps2(7000, 3000), _rep2());
        // creator set -> tournament exists in Registering phase.
        assertTrue(_phase() == TournamentOrchestrator.Phase.Registering, "created in Registering");
    }

    /// @notice SHOULD-FIX interior-zero (adversarial verify 2026-05-30) — a
    ///         LISTED payout slot must pay. [5000, 0, 5000] sums to 10_000 and
    ///         has a positive rank0 (passing the old guards) but the interior
    ///         slot pays a real finisher nothing — a selectable economic
    ///         surprise. createTournament now rejects ANY zero slot.
    function test_interiorZeroPayoutBps_rejected() public {
        uint16[] memory bps = _bps3(5000, 0, 5000); // sum==10_000, rank0>0, interior==0
        int64[] memory rep = _rep3();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidPayout.selector);
        tourney.createTournament(
            TID, address(token), 1_000_000, 2, 3,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    /// @notice A trailing-zero slot ([6000, 4000, 0]) is also rejected — every
    ///         listed slot must pay (a zero tail slot is a no-op payout entry
    ///         that misrepresents the pay-depth).
    function test_trailingZeroPayoutBps_rejected() public {
        uint16[] memory bps = _bps3(6000, 4000, 0);
        int64[] memory rep = _rep3();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidPayout.selector);
        tourney.createTournament(
            TID, address(token), 1_000_000, 2, 3,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    /// @notice Control: an all-positive 3-slot config ([5000,3000,2000]) is
    ///         accepted — the interior-zero guard keys on per-slot >0, not the sum.
    function test_allPositivePayoutBps_accepted() public {
        _createTournament(1_000_000, 2, 3, _bps3(5000, 3000, 2000), _rep3());
        assertTrue(_phase() == TournamentOrchestrator.Phase.Registering, "created in Registering");
    }

    // ===========================================================
    // 6 — D5-A: Outcome-B (pre-start boycotter → genuine NORMAL finalize) with
    //     rake > 0. The default fixture orchestrator is zero-rake; this test
    //     stands up a SEPARATE rake>0 orchestrator (house=100bps + org=100bps =
    //     2%, treasury non-zero) so the boycotter-exclusion + HARD-04 freed-share
    //     roll-up is proven on the rake-skimmed money path too. Drives the REAL
    //     void→endHand→_triggerFinalize chain (prank only to act as the bound
    //     TableSystem / authorized SYS — finalizeFromCallback is NEVER pranked).
    // ===========================================================

    /// @notice 3-seat rake>0 tournament. ALICE (seat 0) is a pre-start shuffle
    ///         boycotter eliminated by voidPreStartShuffle, leaving BOB + CAROL as
    ///         2 honest survivors → Outcome-B (no finalize, phase Complete). The
    ///         two survivors then play one normal hand; CAROL busts → BOB sole
    ///         survivor → _triggerFinalize with ranking [BOB, CAROL, ALICE]
    ///         (length 3 == seated). payoutBps=[7000,1000,2000] so ALICE would
    ///         occupy rank2 (2000) — but she is payout-INELIGIBLE
    ///         (_preStartForfeitedAgent), so her slot is zeroed and the freed
    ///         2000 bps rolls onto rank0 (BOB) via HARD-04 dust.
    ///
    ///         Rake (2% on 3 seated): perPlayerPrize = entry - 2% = 980_000,
    ///         prizePool = 980_000*3 = 2_940_000; usedBps = 10_000.
    ///           BOB   raw  = 2_940_000*7000/10000 = 2_058_000
    ///           CAROL raw  = 2_940_000*1000/10000 =   294_000
    ///           ALICE raw  = 2_940_000*2000/10000 =   588_000 -> ZEROED
    ///           freed 588_000 -> rank0 -> BOB = 2_646_000 (== pool*9000/10000).
    ///         Money conservation: BOB + CAROL + houseRake(30_000) +
    ///         orgRake(30_000) == 3*entry.
    function test_B1b_outcomeB_preStartForfeit_normalFinalize_rakeVariant() public {
        uint256 entry = 1_000_000;
        address treasury = makeAddr("house-treasury");

        // Separate rake>0 orchestrator: house=100bps + org=100bps (2% total),
        // non-zero treasury, zero protocolRegistry (gate bypass).
        TournamentOrchestrator rakeTourney = new TournamentOrchestrator(
            address(identity), address(0),
            treasury, 100, 100, false, address(0),
            address(0), 0, false, address(0)
        );

        // Create + bind a fresh table to the rake orchestrator.
        vm.prank(ADMIN);
        rakeTourney.createTournament(
            TID, address(token), entry, 2, 3,
            uint64(block.timestamp + 1 days), _bps3(7000, 1000, 2000), _rep3()
        );
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.authorizeSystem(TABLE_ID, SYS);
        ts.configureOrchestrator(TABLE_ID, address(rakeTourney));
        vm.prank(ADMIN);
        rakeTourney.bindTable(TID, address(ts), TABLE_ID);

        // Approvals + prepay through the rake orchestrator.
        address[3] memory players = [ALICE, BOB, CAROL];
        uint256[3] memory agents = [aliceAgent, bobAgent, carolAgent];
        for (uint i; i < 3; i++) {
            vm.prank(players[i]); token.approve(address(rakeTourney), type(uint256).max);
            vm.prank(players[i]); token.transfer(address(rakeTourney), entry);
            vm.prank(players[i]); rakeTourney.depositFor(TID, agents[i], entry);
            vm.prank(players[i]); rakeTourney.register(TID, agents[i]);
        }

        vm.prank(ADMIN); rakeTourney.start(TID);

        // All three seat — NO no-show prune here (seatedCount == 3).
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);
        _seat(CAROL, 2, 500, carolAgent);

        // ALICE (seat 0) is the pre-start boycotter. With 2 honest survivors
        // remaining (BOB, CAROL) the void routes Outcome-B: NO finalize.
        uint8[] memory offenders = new uint8[](1); offenders[0] = 0;
        uint8[] memory elim      = new uint8[](1); elim[0]      = 0;
        vm.prank(SYS);
        ts.voidPreStartShuffle(TABLE_ID, "boycott", offenders, elim);

        assertTrue(ts.preStartForfeited(TABLE_ID, aliceAgent), "ALICE tagged pre-start forfeiter");
        assertTrue(_rakePhase(rakeTourney) == TournamentOrchestrator.Phase.Running, "Outcome-B: still Running");

        // The 2 survivors play one normal hand; CAROL (seat 2) busts → BOB sole
        // survivor → _triggerFinalize. ranking == [BOB, CAROL, ALICE].
        vm.recordLogs();
        _runFullHandWithMidBust(2);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_scanFinalized(logs), "TournamentFinalized fires via NORMAL path");
        assertTrue(_rakePhase(rakeTourney) == TournamentOrchestrator.Phase.Finalized, "phase Finalized");

        // ---- Rake>0 payout assertions.
        uint256 prizePool = 2_940_000;          // 980_000 * 3 (2% rake skimmed)
        uint256 bobPay    = rakeTourney.pendingPayout(TID, bobAgent);
        uint256 carolPay  = rakeTourney.pendingPayout(TID, carolAgent);

        assertEq(rakeTourney.pendingPayout(TID, aliceAgent), 0, "boycotter ALICE: NO payout (excluded)");
        assertEq(carolPay, 294_000, "CAROL rank1 == pool*1000/10000");
        assertEq(bobPay,   2_646_000, "BOB rank0 == pool*(7000+2000)/10000 (freed share rolled up)");
        assertEq(bobPay + carolPay, prizePool, "Sigma payouts == prizePool exactly (Alice 0)");

        // ---- Money conservation across the rake skim: payouts + house rake
        // (treasury) + organizer rake (creator==ADMIN) == 3 entry fees.
        uint256 houseRake = 30_000;             // 10_000/seat * 3
        uint256 orgRake   = 30_000;             // 10_000/seat * 3
        // 2026-06-09 PULL-over-PUSH fund-lock fix: rake ACCRUES on finalize; the
        // recipient balances stay flat until claimRake. ADMIN (creator) and
        // treasury both start with zero token balance.
        assertEq(token.balanceOf(treasury), 0, "house balance unchanged pre-claim");
        assertEq(token.balanceOf(ADMIN), 0, "creator balance unchanged pre-claim");
        assertEq(rakeTourney.pendingRake(TID, treasury), houseRake, "house rake accrued");
        assertEq(rakeTourney.pendingRake(TID, ADMIN), orgRake, "organizer rake accrued");
        assertEq(
            bobPay + carolPay + houseRake + orgRake,
            3 * entry,
            "full conservation: payouts + rake == 3 entry fees"
        );

        // ---- Escrow drains to zero only after ALL pulls (payouts + both rakes).
        // The pull-rake fix keeps the rake escrowed until claimRake, so the two
        // payout claims alone leave exactly house+org rake behind.
        vm.prank(BOB);   rakeTourney.claimPayout(TID, bobAgent);
        vm.prank(CAROL); rakeTourney.claimPayout(TID, carolAgent);
        assertEq(token.balanceOf(address(rakeTourney)), houseRake + orgRake, "rake still escrowed pre-claim");
        vm.prank(treasury); rakeTourney.claimRake(TID);
        vm.prank(ADMIN);    rakeTourney.claimRake(TID);
        assertEq(token.balanceOf(treasury), houseRake, "house rake settled after claim");
        assertEq(token.balanceOf(ADMIN), orgRake, "organizer rake settled after claim");
        assertEq(token.balanceOf(address(rakeTourney)), 0, "escrow drains to zero (HC#2 solvent)");
    }

    /// @dev Read the tournament phase from a SPECIFIC orchestrator (the rake
    ///      variant uses its own instance, not the fixture `tourney`).
    function _rakePhase(TournamentOrchestrator orch)
        internal
        view
        returns (TournamentOrchestrator.Phase phase)
    {
        (, , , , , , phase, ) = orch.tournamentOf(TID);
    }
}
