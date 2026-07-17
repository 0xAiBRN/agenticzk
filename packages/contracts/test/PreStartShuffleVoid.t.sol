// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockShuffleVerifiers} from "./mocks/MockShuffleVerifiers.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @title PreStartShuffleVoidTest - C1 + C2 (pre-mainnet hard audit 2026-05-30)
///        DESIGN 2 regression. The game-fairness core: a shuffle boycott is
///        ALWAYS a PRE-START event (the shuffle chain runs after `initDeal` but
///        BEFORE `startHand`, so the table phase is WaitingForPlayers/Complete,
///        never a live betting phase). The new `TableSystem.voidPreStartShuffle`
///        is the SINGLE dedicated terminal path:
///          - does NOT call `_completeHand` (no HandEnded, no handsPlayed bump),
///          - EXCLUDES the boycotter from the payout ranking (no 2nd-place pay),
///          - outcome (A) 1 honest survivor → `forfeitFinalizeFromCallback`
///            (survivor 100% via the B1b normalize),
///          - outcome (B) 2+ honest survivors → no finalize, deck cleared, the
///            table continues with the reduced roster.
///
/// @dev This file is the C1-owned PreStartShuffleVoid suite (the C3 pre-start
///      tests fold in here). The integration contract drives the REAL DealSystem
///      `_slashShuffleOffender → voidPreStartShuffle` routing end-to-end against
///      a REAL TournamentOrchestrator so the boycott-to-win closure and the
///      Bug-D continuation are proven on the production path, not a stand-in.
///      The unit contract exercises the void guards + the retry-flag routing by
///      calling `voidPreStartShuffle` directly as an authorized system.
contract PreStartShuffleVoidTest is Test {
    // ---- shared crypto fixtures (BabyJubJub generator for the joint-pk split)
    uint256 internal constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 internal constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;

    // ---- integration stack
    DealSystem internal deals;
    TableSystem internal ts;
    TournamentOrchestrator internal tourney;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;
    MockShuffleVerifiers internal shuffleVerifier;

    bytes32 internal constant TID      = keccak256("prestart-void-tournament");
    bytes32 internal constant TABLE_ID = keccak256("prestart-void-table");

    address internal constant ADMIN = address(0xAD);
    uint256 internal constant ENTRY = 1_000_000;

    // players (created in setUp for whichever sizing the test wants)
    address internal pA;
    address internal pB;
    address internal pC;
    uint256 internal agentA;
    uint256 internal agentB;
    uint256 internal agentC;

    // joint-pk material loaded from the production shuffle calldata
    uint256[2] internal PK;
    uint256[2][52] internal INPUT_C1;
    uint256[2][52] internal INPUT_C2;
    uint256[2][52] internal OUT_C1; // round-0 output (mock verifier ignores it)
    uint256[2][52] internal OUT_C2;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        // Zero treasury / zero rake (rake bps args == 0) so the seated pool is
        // the full entryFee * seatedCount and the survivor's normalized 100%
        // equals the entire pool (no rake skim to reason about). Registry gate
        // disabled via trailing (address(0), 0) bootstrap bypass.
        tourney = new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            address(0), 0, false, address(0)
        );
        ts = new TableSystem(address(identity), address(0), 0);
        ts.setBetSystem(address(new MockBetSystem()));

        shuffleVerifier = new MockShuffleVerifiers();
        deals = new DealSystem(
            address(shuffleVerifier),
            address(shuffleVerifier),
            address(shuffleVerifier),
            address(shuffleVerifier),
            address(ts),
            address(0)
        );

        pA = makeAddr("prestart-pA");
        pB = makeAddr("prestart-pB");
        pC = makeAddr("prestart-pC");
        agentA = identity.registerFor(pA, "ipfs://a");
        agentB = identity.registerFor(pB, "ipfs://b");
        agentC = identity.registerFor(pC, "ipfs://c");

        token.mint(pA, 10 * ENTRY);
        token.mint(pB, 10 * ENTRY);
        token.mint(pC, 10 * ENTRY);
        vm.prank(pA); token.approve(address(tourney), type(uint256).max);
        vm.prank(pB); token.approve(address(tourney), type(uint256).max);
        vm.prank(pC); token.approve(address(tourney), type(uint256).max);

        // Pull the production shuffle-encrypt calldata to seed PK + the deck_0
        // ciphertexts AND a valid round-0 output (mock verifier accepts any
        // proof, but we feed real ciphertexts to keep the deck-commit keccak
        // path realistic). Same wiring ShuffleBoycott.t.sol uses.
        string memory shData = vm.readFile("../circuits/build/shuffle_encrypt_n52_calldata.json");
        uint256[] memory shPub = vm.parseJsonUintArray(shData, ".pubSignals");
        require(shPub.length == 418, "shuffle pub length");
        PK[0] = shPub[0];
        PK[1] = shPub[1];
        for (uint256 i = 0; i < 52; i++) {
            uint256 base = i * 2;
            INPUT_C1[i][0] = shPub[2   + base];
            INPUT_C1[i][1] = shPub[2   + base + 1];
            INPUT_C2[i][0] = shPub[106 + base];
            INPUT_C2[i][1] = shPub[106 + base + 1];
            OUT_C1[i][0]   = shPub[210 + base];
            OUT_C1[i][1]   = shPub[210 + base + 1];
            OUT_C2[i][0]   = shPub[314 + base];
            OUT_C2[i][1]   = shPub[314 + base + 1];
        }
    }

    // -------------------------------------------------------------- helpers

    /// @dev Create + bind a tournament, register `n` players, start, seat them.
    ///      Leaves the table ready for `initDeal` (session pks published).
    ///      Returns nothing - the caller drives the shuffle/boycott from here.
    function _bootTournament(uint8 n) internal {
        // payoutBps sized to seat count so the standard (unpruned) finalize
        // length check is satisfied for a normal finish; the forfeit path uses
        // the B1b normalize so a shorter (survivor-only) ranking still pays.
        uint16[] memory bps = new uint16[](n);
        int64[] memory rep  = new int64[](n);
        if (n == 2) {
            bps[0] = 7000; bps[1] = 3000;
            rep[0] = 30; rep[1] = 10;
        } else {
            // 3-slot
            bps[0] = 5000; bps[1] = 3000; bps[2] = 2000;
            rep[0] = 30; rep[1] = 10; rep[2] = 0;
        }
        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), ENTRY, 2, n,
            uint64(block.timestamp + 1 days), bps, rep
        );

        // Bind table BEFORE seating so `joinTable`'s tournament-bound agentId +
        // registration ownership check passes for each seated agent.
        ts.createTable(TABLE_ID, n, 10, 20, 200, 1000);
        ts.authorizeSystem(TABLE_ID, address(deals));
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);

        _prepay(pA, agentA);
        _prepay(pB, agentB);
        if (n == 3) _prepay(pC, agentC);

        vm.prank(ADMIN); tourney.start(TID);

        // Seat each registered agent. chips = 500 (within [200,1000] buy-in).
        _seat(pA, 0, 500, agentA);
        _seat(pB, 1, 500, agentB);
        if (n == 3) _seat(pC, 2, 500, agentC);

        _publishSessionPks(n);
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

    /// @dev Split the joint pk across the seated roster so Σ session pks == PK
    ///      (the MS-4 K4 invariant `initDeal` enforces). For n==2: G, PK-G.
    ///      For n==3: G, G, PK-2G. Each summand is on-curve + in the prime-order
    ///      subgroup (sums of subgroup elements are closed), so publishSessionPk
    ///      accepts them, and Σ == PK.
    function _publishSessionPks(uint8 n) internal {
        if (n == 2) {
            SessionPkPoP.publish(vm, deals, TABLE_ID, pA, 1);
            SessionPkPoP.publish(vm, deals, TABLE_ID, pB, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);
        } else {
            SessionPkPoP.publish(vm, deals, TABLE_ID, pA, 1);
            SessionPkPoP.publish(vm, deals, TABLE_ID, pB, 1);
            SessionPkPoP.publish(vm, deals, TABLE_ID, pC, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 2) % BabyJub.SUBGROUP_ORDER);
        }
    }

    /// @dev Re-seed the deck for the next strike (or the continuation). The
    ///      joint pk is recomputed from the CURRENT roster (eliminated seats
    ///      drop out of `nextHandSeats`). For an unchanged roster Σ == PK; for a
    ///      reduced roster the remaining seats' pks no longer sum to PK, so the
    ///      caller must supply a pk that matches Σ over the live roster - see
    ///      `_initDealCurrentRoster`.
    function _initDealCurrentRoster() internal {
        // Re-derive the joint pk over the live (occupied + chips>0) roster.
        uint8[] memory roster = ts.nextHandSeats(TABLE_ID);
        BabyJub.Point memory acc;
        bool first = true;
        for (uint256 i = 0; i < roster.length; i++) {
            (uint256 x, uint256 y) = _seatSessionPk(roster[i]);
            BabyJub.Point memory p = BabyJub.Point(x, y);
            if (first) { acc = p; first = false; }
            else { acc = BabyJub.add(acc, p); }
        }
        uint256[2] memory jointPk;
        jointPk[0] = acc.x;
        jointPk[1] = acc.y;
        // initDeal must be called by a seated participant or an authorized
        // system; address(this) is authorized below in the continuation test.
        deals.initDeal(TABLE_ID, jointPk, INPUT_C1, INPUT_C2);
    }

    function _seatSessionPk(uint8 seatIdx) internal view returns (uint256 x, uint256 y) {
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, seatIdx);
        (x, y) = deals.sessionPkOf(TABLE_ID, s.player);
    }

    /// @dev Submit round 0 by seat 0 (roster[0]). The mock verifier accepts any
    ///      proof so the proof scalars are arbitrary. After this `d.round == 1`
    ///      and the round-1 deadline is auto-armed on roster[1].
    function _submitRoundZero() internal {
        uint8[] memory roster = deals.handRoster(TABLE_ID);
        address shuffler = ts.getSeat(TABLE_ID, roster[0]).player;
        uint256[2] memory pA_;
        uint256[2][2] memory pB_;
        uint256[2] memory pC_;
        vm.prank(shuffler);
        deals.submitShuffleFirst(TABLE_ID, uint256(1), OUT_C1, OUT_C2, pA_, pB_, pC_);
    }

    /// @dev Drive one expireShuffle strike on the current round-`d.round`
    ///      obligated seat. Warps past the (auto-armed) deadline first.
    function _expireOneStrike() internal {
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        deals.expireShuffle(TABLE_ID);
    }

    function _tournamentPhase() internal view returns (TournamentOrchestrator.Phase phase) {
        (, , , , , , phase, ) = tourney.tournamentOf(TID);
    }

    // ====================================================================
    // TEST 1 - boycott-to-win CLOSED (heads-up, 1 honest survivor)
    // ====================================================================

    /// @notice The mission-critical closure: a heads-up boycotter who refuses to
    ///         shuffle to the 3rd strike is ELIMINATED pre-start and gets NO
    ///         payout; the honest survivor is forfeit-finalized as the SOLE rank
    ///         and receives 100% of the pool. Critically: NO normal hand-win
    ///         event fires, handsPlayed never increments (no MAX_HANDS slot
    ///         consumed), and the survivor is paid the FULL pool, not 70%.
    function test_C1_preStartBoycott_oneHonestSurvivor_forfeitFinalizesSurvivorGets100pct() public {
        _bootTournament(2);

        // handsPlayed is 0 before any hand and must stay 0 across the void.
        assertEq(ts.handsPlayed(TABLE_ID), 0, "handsPlayed starts at 0");

        // 3 consecutive strikes on seat 1 (the round-1 obligated shuffler).
        // Each strike: initDeal (auto-arms seat0) -> seat0 submits round 0
        // (auto-arms seat1) -> warp -> expireShuffle slashes seat1. The deck is
        // cleared after every strike; the streak counter survives.
        for (uint256 strike = 1; strike <= 3; strike++) {
            // Authorize address(this) so it may re-seed the deck between strikes
            // (initDeal requires a seated participant OR an authorized system).
            if (strike == 1) ts.authorizeSystem(TABLE_ID, address(this));
            _initDealCurrentRoster();
            _submitRoundZero();
            assertEq(deals.shuffleRound(TABLE_ID), 1, "round advanced to 1");
            assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 1), strike - 1, "streak before strike");

            if (strike < 3) {
                _expireOneStrike();
                // No elimination yet - phase Complete, deck cleared, table cont.
                assertEq(ts.handsPlayed(TABLE_ID), 0, "handsPlayed stays 0 mid-strike");
                assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 1), strike, "streak incremented");
            }
        }

        // ---- The 3rd strike: eliminate seat 1 -> forfeit-finalize seat 0.
        vm.recordLogs();
        _expireOneStrike();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // PreStartShuffleVoided (NOT a HandEnded/normal win) with the forfeit
        // shape: eliminated, finalized, exactly 1 honest survivor, offender==1.
        bytes32 voidTopic = keccak256(
            "PreStartShuffleVoided(bytes32,uint64,address,uint8,bool,bool,uint8)"
        );
        bytes32 handEndedTopic = keccak256("HandEnded(bytes32,uint64)");
        bool sawVoid;
        bool sawHandEnded;
        bytes memory voidData;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == voidTopic) { sawVoid = true; voidData = logs[i].data; }
            if (logs[i].topics[0] == handEndedTopic) sawHandEnded = true;
        }
        assertTrue(sawVoid, "PreStartShuffleVoided emitted");
        assertTrue(!sawHandEnded, "NO HandEnded - pre-start void is not a played hand");
        // Non-indexed payload: (uint8 offenderSeat, bool eliminated, bool finalized, uint8 honestSurvivors)
        (uint8 offenderSeat, bool elim, bool fin, uint8 survivors) =
            abi.decode(voidData, (uint8, bool, bool, uint8));
        assertEq(offenderSeat, 1, "offenderSeat == 1 (the boycotter)");
        assertTrue(elim, "eliminated == true");
        assertTrue(fin, "finalized == true (1 survivor forfeit-finalize)");
        assertEq(survivors, 1, "honestSurvivors == 1");

        // C2 - handsPlayed never incremented (no MAX_HANDS slot consumed).
        assertEq(ts.handsPlayed(TABLE_ID), 0, "handsPlayed still 0 after forfeit-finalize");

        // Table phase Complete (settled WITHOUT _completeHand).
        assertEq(uint8(ts.getTable(TABLE_ID).phase), uint8(TableSystem.Phase.Complete), "table phase Complete");
        assertEq(uint8(ts.handSettlement(TABLE_ID)), uint8(TableSystem.HandSettlement.Voided), "settlement Voided");

        // Tournament finalized.
        assertEq(uint8(_tournamentPhase()), uint8(TournamentOrchestrator.Phase.Finalized), "tournament Finalized");

        // Survivor (seat 0 = agentA) is the SOLE paid rank - full pool == 2*ENTRY
        // (zero rake fixture), NOT 70%. Boycotter (agentB) gets nothing.
        assertEq(tourney.pendingPayout(TID, agentA), 2 * ENTRY, "survivor paid 100% of the pool");
        assertEq(tourney.pendingPayout(TID, agentB), 0, "boycotter excluded - NO 2nd-place payout");

        // Boycotter recorded in the elimination order (ranked last, no payout).
        uint256[] memory elimOrder = ts.eliminationOrder(TABLE_ID);
        bool boycotterEliminated;
        for (uint256 i = 0; i < elimOrder.length; i++) {
            if (elimOrder[i] == agentB) boycotterEliminated = true;
        }
        assertTrue(boycotterEliminated, "boycotter in elimination order");

        // Solvency: the two entry fees are held, exactly the survivor's payout
        // is owed, escrow drains to zero after the survivor claims.
        assertEq(token.balanceOf(address(tourney)), 2 * ENTRY, "escrow holds 2 entry fees");
        uint256 aBefore = token.balanceOf(pA);
        vm.prank(pA);
        tourney.claimPayout(TID, agentA);
        assertEq(token.balanceOf(pA), aBefore + 2 * ENTRY, "survivor claims the full pool");
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero (HC#2 solvent)");
    }

    // ====================================================================
    // TEST 2 - outcome (B): 3+ seats, 1 eliminated, 2 survivors -> continue
    // ====================================================================

    /// @notice With 2+ honest survivors the void does NOT finalize: the boycotter
    ///         is eliminated, the deck is cleared, and a FRESH initDeal with the
    ///         reduced 2-roster succeeds and play resumes. Crucially the Bug-D
    ///         epoch guard is NOT tripped by the continuation - the fresh initDeal
    ///         re-sets dealHandNumber and a subsequent startHand advances normally.
    function test_C1_preStartBoycott_twoSurvivors_doesNotFinalize_andResettable() public {
        _bootTournament(3);
        ts.authorizeSystem(TABLE_ID, address(this));

        // Drive seat 2 (the round-... wait: roster is [0,1,2]; round 0 -> seat 0,
        // round 1 -> seat 1, round 2 -> seat 2). To boycott seat 2 we must submit
        // rounds 0 and 1 first. Simpler: boycott the round-1 obligated seat 1?
        // The spec wants the BOYCOTTER eliminated while 2 honest survivors remain.
        // We eliminate seat 2 by advancing to round 2 then timing it out 3x.
        for (uint256 strike = 1; strike <= 3; strike++) {
            _initDealCurrentRoster();
            if (strike == 1) assertTrue(ts.handSealed(TABLE_ID), "Bug C - initDeal sealed the table");
            _submitRoundZero();            // round 0 by seat 0 -> d.round=1, arm seat1
            _submitRoundOne();             // round 1 by seat 1 -> d.round=2, arm seat2
            assertEq(deals.shuffleRound(TABLE_ID), 2, "round advanced to 2 (seat2 obligated)");
            assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 2), strike - 1, "seat2 streak");
            if (strike < 3) _expireOneStrike();
        }

        // 3rd strike: eliminate seat 2; seats 0 and 1 remain honest.
        vm.recordLogs();
        _expireOneStrike();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 voidTopic = keccak256(
            "PreStartShuffleVoided(bytes32,uint64,address,uint8,bool,bool,uint8)"
        );
        bool sawVoid; bytes memory voidData;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == voidTopic) { sawVoid = true; voidData = logs[i].data; }
        }
        assertTrue(sawVoid, "PreStartShuffleVoided emitted");
        (uint8 offenderSeat, bool elim, bool fin, uint8 survivors) =
            abi.decode(voidData, (uint8, bool, bool, uint8));
        assertEq(offenderSeat, 2, "offenderSeat == 2");
        assertTrue(elim, "eliminated == true");
        assertTrue(!fin, "finalized == FALSE (2+ survivors)");
        assertEq(survivors, 2, "honestSurvivors == 2");

        // NOT finalized - tournament still Running.
        assertEq(uint8(_tournamentPhase()), uint8(TournamentOrchestrator.Phase.Running), "tournament still Running");
        // C2 - no hand played.
        assertEq(ts.handsPlayed(TABLE_ID), 0, "handsPlayed == 0");
        // Boycotter busted.
        assertEq(ts.getSeat(TABLE_ID, 2).chips, 0, "seat2 chips burned");
        // Table Complete + deck cleared by _clearDeck.
        assertEq(uint8(ts.getTable(TABLE_ID).phase), uint8(TableSystem.Phase.Complete), "table Complete");
        assertEq(deals.shuffleRound(TABLE_ID), 0, "deck cleared (round 0)");
        assertEq(deals.handRoster(TABLE_ID).length, 0, "hand roster cleared");
        assertTrue(!deals.isInitialized(TABLE_ID), "deck not initialized after void");
        assertTrue(!deals.isReadyToStartHand(TABLE_ID), "not start-ready (deck cleared)");

        // Bug C (2026-06-29) — the pre-start void (_slashShuffleOffender → _clearDeck)
        // UNSEALS the table even though it leaves dealHandNumber STALE (still
        // handNumber+1, because _clearDeck does not reset the deal epoch). This is
        // the exact divergence the agent-runner pre-emption guards against (Codex
        // HC#10 re-verify Q1): the dealHandNumber proxy would still read "sealed"
        // here, but the authoritative `handSealed` flag is false, so a fresh join is
        // correctly allowed. tryJoinTable therefore gates on `handSealed`, NOT the
        // proxy.
        assertTrue(!ts.handSealed(TABLE_ID), "Bug C - void unsealed the table");
        assertGt(
            deals.dealHandNumber(TABLE_ID),
            ts.getTable(TABLE_ID).handNumber,
            "Bug C - dealHandNumber stays stale after void (proxy would mis-read as sealed)"
        );

        // ---- Bug-D continuation: a fresh initDeal with the reduced 2-roster
        // succeeds (deck already cleared, _isStartReady false so resetDeal not
        // even needed) and re-sets the deal epoch. Roster shrinks to [0,1].
        _initDealCurrentRoster();
        uint8[] memory newRoster = deals.handRoster(TABLE_ID);
        assertEq(newRoster.length, 2, "fresh roster is the reduced 2 seats");
        assertEq(newRoster[0], 0, "roster[0] == seat0");
        assertEq(newRoster[1], 1, "roster[1] == seat1");

        // Run the reduced 2-roster shuffle chain to completion and START the
        // hand: handNumber increments, deal epoch matched, play resumes. This is
        // the Bug-D guard NOT tripping - isReadyToStartHand must flip true.
        _submitRoundZero();   // round 0 (seat0) -> d.round=1
        _submitRoundLast();   // round 1 (seat1, final) -> d.round=2 == roster.len
        assertEq(deals.shuffleRound(TABLE_ID), 2, "reduced chain complete");
        assertTrue(deals.isReadyToStartHand(TABLE_ID), "Bug-D guard NOT tripped - ready to start");

        uint64 hnBefore = ts.getTable(TABLE_ID).handNumber;
        ts.startHand(TABLE_ID);
        assertEq(ts.getTable(TABLE_ID).handNumber, hnBefore + 1, "handNumber incremented - play resumed");
    }

    // ====================================================================
    // TEST 2b - BLOCKER-2: Outcome-B boycotter EXCLUDED from a later NORMAL
    //           finalize even when payoutBps pays >= ranking.length finishers
    // ====================================================================

    /// @notice The reopened boycott-to-win the adversarial verify caught: after an
    ///         Outcome-B void the eliminated boycotter is pushed into the
    ///         elimination order (so the ranking length still == seated for the
    ///         expectedLen check). With a pay-top-N config (payoutBps=
    ///         [5000,3000,2000] on a 3-seat table) the eventual NORMAL finalize
    ///         builds ranking=[winner, loser, boycotter] of length 3, and a naive
    ///         truncate would queue the boycotter 20% of the pool. The
    ///         `preStartForfeited` flag + `_runFinalize` zeroing must make the
    ///         boycotter's payout EXACTLY 0, rolling its would-be share to rank0.
    function test_BLOCKER2_outcomeB_boycotter_excludedFromNormalFinalizePayout() public {
        _bootTournament(3);
        ts.authorizeSystem(TABLE_ID, address(this));

        // Eliminate seat 2 (agentC) pre-start with 2 honest survivors (Outcome-B).
        for (uint256 strike = 1; strike <= 3; strike++) {
            _initDealCurrentRoster();
            _submitRoundZero();
            _submitRoundOne();
            if (strike < 3) _expireOneStrike();
        }
        _expireOneStrike(); // 3rd strike eliminates seat 2, no finalize (2 survive)

        // The void tagged agentC as a pre-start forfeiter.
        assertTrue(ts.preStartForfeited(TABLE_ID, agentC), "boycotter tagged pre-start forfeiter");
        assertTrue(!ts.preStartForfeited(TABLE_ID, agentA), "survivor A not tagged");
        assertTrue(!ts.preStartForfeited(TABLE_ID, agentB), "survivor B not tagged");
        // Still Running, agentC busted.
        assertEq(uint8(_tournamentPhase()), uint8(TournamentOrchestrator.Phase.Running), "still Running");

        // Resume play with the reduced [0,1] roster and run ONE hand to a normal
        // finish that busts seat 1 (agentB) → _triggerFinalize. The ranking the
        // table builds is [agentA(winner), agentB(loser), agentC(boycotter)] of
        // length 3 == seated, so payoutBps[2]=2000 WOULD pay the boycotter 20%
        // without the exclusion.
        _initDealCurrentRoster();
        _submitRoundZero();
        _submitRoundLast();
        assertTrue(deals.isReadyToStartHand(TABLE_ID), "ready to start reduced hand");
        ts.startHand(TABLE_ID);

        // Bust seat 1 (agentB) and settle → endHand triggers the normal finalize.
        ts.adjustChips(TABLE_ID, 1, -int256(ts.getSeat(TABLE_ID, 1).chips));
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);

        // Tournament finalized via the NORMAL path.
        assertEq(uint8(_tournamentPhase()), uint8(TournamentOrchestrator.Phase.Finalized), "finalized normally");

        // THE FIX: the boycotter (agentC) is at ranking index 2 with payoutBps[2]
        // == 2000, but its payout is ZEROED — it never played a hand.
        assertEq(tourney.pendingPayout(TID, agentC), 0, "BLOCKER-2: boycotter gets NO payout slot");
        // agentA (rank0 winner) and agentB (rank1) are paid; A > B.
        assertGt(tourney.pendingPayout(TID, agentA), 0, "winner paid");
        assertGt(tourney.pendingPayout(TID, agentB), 0, "runner-up paid");
        assertGt(tourney.pendingPayout(TID, agentA), tourney.pendingPayout(TID, agentB), "A > B");

        // SOLVENCY: the freed 20% rolled into rank0 (HARD-04 dust path), so the
        // full pool (3 entry fees, zero rake) is exactly distributed across the
        // two eligible finishers and escrow drains to zero after both claim.
        uint256 pool = 3 * ENTRY;
        assertEq(
            tourney.pendingPayout(TID, agentA) + tourney.pendingPayout(TID, agentB),
            pool,
            "freed boycotter share rolled to rank0 - full pool distributed"
        );
        assertEq(token.balanceOf(address(tourney)), pool, "escrow holds 3 entry fees");
        vm.prank(pA); tourney.claimPayout(TID, agentA);
        vm.prank(pB); tourney.claimPayout(TID, agentB);
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to zero (HC#2 solvent)");
    }

    // ====================================================================
    // TEST 1b - MULTI-BOYCOTTER conservation: 4 seats, TWO pre-start
    //           boycotters eliminated in ONE void, 2 honest survivors play a
    //           normal hand to a finalize. Both boycotter shares roll to rank0
    //           via HARD-04 dust; escrow drains to EXACTLY zero. (re-verify
    //           flagged this combined money invariant as untested.)
    // ====================================================================

    /// @notice The most fragile multi-offender money invariant: a 4-seat
    ///         tournament (payoutBps=[4000,3000,2000,1000], zero rake) where TWO
    ///         seats are eliminated pre-start via a SINGLE voidPreStartShuffle
    ///         (offenders/eliminate length 2). The 2 honest survivors then play
    ///         one normal hand; one busts, the other wins via the standard
    ///         _triggerFinalize whose ranking length == seated == 4. The two
    ///         boycotters MUST receive pendingPayout==0, and their freed shares
    ///         (2000+1000 bps) MUST roll onto rank0 (HARD-04 dust) so the 2 honest
    ///         survivors' payouts sum EXACTLY to the prize pool and escrow drains
    ///         to exactly 0 after both claim. We drive the void directly as an
    ///         authorized system (no shuffle machinery needed) against the REAL
    ///         orchestrator so the conservation is proven on the production money
    ///         path.
    function test_multiBoycotter_bothExcluded_survivorsConserveFullPool() public {
        // ---- 4-seat tournament with the real orchestrator. pD is a fresh
        // player (setUp only mints pA/pB/pC); register + seat all four.
        address pD = makeAddr("prestart-pD");
        uint256 agentD = identity.registerFor(pD, "ipfs://d");
        token.mint(pD, 10 * ENTRY);
        vm.prank(pD); token.approve(address(tourney), type(uint256).max);

        uint16[] memory bps = new uint16[](4);
        bps[0] = 4000; bps[1] = 3000; bps[2] = 2000; bps[3] = 1000;
        int64[] memory rep = new int64[](4);
        rep[0] = 40; rep[1] = 30; rep[2] = 20; rep[3] = 10;

        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), bps, rep
        );

        ts.createTable(TABLE_ID, 4, 10, 20, 200, 1000);
        ts.authorizeSystem(TABLE_ID, address(deals));
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);

        _prepay(pA, agentA);
        _prepay(pB, agentB);
        _prepay(pC, agentC);
        _prepay(pD, agentD);

        vm.prank(ADMIN); tourney.start(TID);

        _seat(pA, 0, 500, agentA);
        _seat(pB, 1, 500, agentB);
        _seat(pC, 2, 500, agentC);
        _seat(pD, 3, 500, agentD);

        // Authorize the test contract to drive the void + the hand directly.
        ts.authorizeSystem(TABLE_ID, address(this));

        // ---- ONE void eliminating BOTH boycotters (seats 2 and 3 -> agentC,
        // agentD). 2 honest survivors remain (seats 0, 1) so the void does NOT
        // finalize (Outcome-B); both boycotters are tagged pre-start forfeiters.
        uint8[] memory offenders = new uint8[](2); offenders[0] = 2; offenders[1] = 3;
        uint8[] memory elim      = new uint8[](2); elim[0]      = 2; elim[1]      = 3;
        ts.voidPreStartShuffle(TABLE_ID, "double-boycott", offenders, elim);

        // Both boycotters tagged + busted, no hand played, tournament Running.
        assertTrue(ts.preStartForfeited(TABLE_ID, agentC), "agentC tagged forfeiter");
        assertTrue(ts.preStartForfeited(TABLE_ID, agentD), "agentD tagged forfeiter");
        assertEq(ts.getSeat(TABLE_ID, 2).chips, 0, "seat2 busted");
        assertEq(ts.getSeat(TABLE_ID, 3).chips, 0, "seat3 busted");
        assertEq(ts.handsPlayed(TABLE_ID), 0, "no hand played by the void");
        assertEq(uint8(_tournamentPhase()), uint8(TournamentOrchestrator.Phase.Running), "still Running");

        // ---- The 2 honest survivors play ONE normal hand; seat 1 busts so
        // seat 0 wins -> _triggerFinalize. Ranking length == seated (4):
        // [seat0 (winner), seat1, seat3, seat2] (elim LIFO).
        ts.startHand(TABLE_ID);
        ts.adjustChips(TABLE_ID, 1, -int256(ts.getSeat(TABLE_ID, 1).chips));
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);

        assertEq(uint8(_tournamentPhase()), uint8(TournamentOrchestrator.Phase.Finalized), "finalized normally");

        // ---- Conservation: BOTH boycotters get exactly 0.
        assertEq(tourney.pendingPayout(TID, agentC), 0, "boycotter C: NO payout");
        assertEq(tourney.pendingPayout(TID, agentD), 0, "boycotter D: NO payout");

        // The 2 honest survivors split the WHOLE pool. With both boycotters
        // zeroed, their freed shares (2000+1000 bps) roll onto rank0 via HARD-04
        // dust: rank0(seat0)=4000+3000+2000+1000 normalized... concretely
        // payouts pre-roll are pool*4000/10000 and pool*3000/10000, the freed
        // pool*3000/10000 rolls to rank0. The exact split is asserted as a sum
        // (rank0 absorbs the dust deterministically).
        uint256 pool = 4 * ENTRY; // zero rake -> full pool distributable
        uint256 payWinner = tourney.pendingPayout(TID, agentA); // seat0, rank0
        uint256 payLoser  = tourney.pendingPayout(TID, agentB); // seat1, rank1
        assertGt(payWinner, 0, "winner paid");
        assertGt(payLoser, 0, "runner-up paid");
        assertGt(payWinner, payLoser, "rank0 > rank1 (dust rolled to rank0)");
        assertEq(
            payWinner + payLoser,
            pool,
            "both freed boycotter shares rolled to rank0 - full pool conserved"
        );

        // ---- Escrow: holds 4 entry fees, drains to EXACTLY zero after both
        // honest survivors claim. The two boycotters have no claim (payout 0).
        assertEq(token.balanceOf(address(tourney)), pool, "escrow holds 4 entry fees");
        vm.prank(pA); tourney.claimPayout(TID, agentA);
        vm.prank(pB); tourney.claimPayout(TID, agentB);
        assertEq(token.balanceOf(address(tourney)), 0, "escrow drains to exactly zero (HC#2 solvent)");
    }

    /// @dev Submit round 1 (mid) by seat 1. inputCommit must equal the running
    ///      chain commitment (round 0's outputCommit == 1). Mock verifier accepts
    ///      the proof; outputCommit advances the chain.
    function _submitRoundOne() internal {
        uint8[] memory roster = deals.handRoster(TABLE_ID);
        address shuffler = ts.getSeat(TABLE_ID, roster[1]).player;
        uint256[2] memory pA_;
        uint256[2][2] memory pB_;
        uint256[2] memory pC_;
        // submitShuffleMid(tableId, inputCommit, outputCommit, outC1, outC2, ...)
        vm.prank(shuffler);
        deals.submitShuffleMid(TABLE_ID, uint256(1), uint256(2), OUT_C1, OUT_C2, pA_, pB_, pC_);
    }

    /// @dev Submit the FINAL round by the last roster seat. inputCommit must
    ///      equal the running chain commitment.
    function _submitRoundLast() internal {
        uint8[] memory roster = deals.handRoster(TABLE_ID);
        uint8 lastSeat = roster[roster.length - 1];
        address shuffler = ts.getSeat(TABLE_ID, lastSeat).player;
        uint256 inputCommit = deals.deckCommitment(TABLE_ID);
        uint256[2] memory pA_;
        uint256[2][2] memory pB_;
        uint256[2] memory pC_;
        vm.prank(shuffler);
        deals.submitShuffleLast(TABLE_ID, inputCommit, OUT_C1, OUT_C2, pA_, pB_, pC_);
    }

    // ====================================================================
    // TEST 3 - voidPreStartShuffle GUARDS (direct authorized-system calls)
    // ====================================================================

    /// @notice NotPreStartWindow: calling the pre-start void while the table is
    ///         in a LIVE betting phase must revert (a mid-hand boycott routes
    ///         through voidHand, never this path).
    function test_voidPreStartShuffle_revertsNotPreStartWindow_inLivePhase() public {
        // Stand-alone table (no DealSystem needed). Authorize the test contract
        // as a system so it may call the void directly + startHand.
        ts.createTable(TABLE_ID, 2, 10, 20, 200, 1000);
        ts.authorizeSystem(TABLE_ID, address(this));
        vm.prank(pA); ts.joinTable(TABLE_ID, 0, bytes32(0), 500);
        vm.prank(pB); ts.joinTable(TABLE_ID, 1, bytes32(0), 500);

        // Drive the table into a live betting phase.
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID); // -> Preflop/Flop (a non-pre-start phase)
        assertTrue(
            ts.getTable(TABLE_ID).phase != TableSystem.Phase.WaitingForPlayers &&
            ts.getTable(TABLE_ID).phase != TableSystem.Phase.Complete,
            "table is in a live betting phase"
        );

        uint8[] memory offenders = new uint8[](1); offenders[0] = 1;
        uint8[] memory none = new uint8[](0);
        vm.expectRevert(TableSystem.NotPreStartWindow.selector);
        ts.voidPreStartShuffle(TABLE_ID, "x", offenders, none);
    }

    /// @notice PreStartEliminateNotSubset: an eliminateSeats entry that is not in
    ///         the offenderSeats list must revert.
    function test_voidPreStartShuffle_revertsEliminateNotSubset() public {
        ts.createTable(TABLE_ID, 2, 10, 20, 200, 1000);
        ts.authorizeSystem(TABLE_ID, address(this));
        vm.prank(pA); ts.joinTable(TABLE_ID, 0, bytes32(0), 500);
        vm.prank(pB); ts.joinTable(TABLE_ID, 1, bytes32(0), 500);
        // phase is WaitingForPlayers (pre-start) - passes the window guard.

        uint8[] memory offenders = new uint8[](1); offenders[0] = 1;
        uint8[] memory badElim   = new uint8[](1); badElim[0]   = 0; // 0 not in offenders
        vm.expectRevert(TableSystem.PreStartEliminateNotSubset.selector);
        ts.voidPreStartShuffle(TABLE_ID, "x", offenders, badElim);
    }

    // ====================================================================
    // TEST 4 - retry-flag routing (no stale forfeit flag mis-route)
    // ====================================================================

    /// @notice A parked FORFEIT finalize must be replayed through the forfeit
    ///         selector, and a subsequently/previously parked NORMAL finalize
    ///         through the normal selector. We bind a RecordingOrchestrator that
    ///         reverts on its FIRST callback (parking it) then succeeds, and
    ///         observe which selector retryTournamentFinalize replays. Order:
    ///         park a FORFEIT, retry it (must hit forfeit), then park a NORMAL
    ///         on a sibling table and retry (must hit normal) - proving the flag
    ///         is set per-park and never bleeds across.
    function test_retryRouting_forfeitThenNormal_replayCorrectSelector() public {
        RecordingOrchestrator rec = new RecordingOrchestrator();

        // ---- Forfeit park on TABLE_ID.
        bytes32 forfeitTable = keccak256("retry-forfeit-table");
        bytes32 forfeitTourn = keccak256("retry-forfeit-tourn");
        ts.createTable(forfeitTable, 2, 10, 20, 200, 1000);
        ts.authorizeSystem(forfeitTable, address(this));
        ts.configureOrchestrator(forfeitTable, address(rec));
        // Bind the tournament id so voidPreStartShuffle's outcome-A branch fires
        // (it requires tournamentOf[table] != 0).
        vm.prank(address(rec));
        ts.acceptTournamentBinding(forfeitTable, forfeitTourn);

        // Seat two players (non-bound check skipped: identity set but agentId 0
        // is rejected only when tournamentOf is set... so we must use real
        // agentIds owned by the joiners and registered in rec.isRegistered).
        rec.setRegistered(forfeitTourn, agentA, true);
        rec.setRegistered(forfeitTourn, agentB, true);
        vm.prank(pA); ts.joinTable(forfeitTable, 0, bytes32(agentA), 500);
        vm.prank(pB); ts.joinTable(forfeitTable, 1, bytes32(agentB), 500);

        // Make the orchestrator revert on the first forfeit callback so the
        // finalize parks with the forfeit flag set.
        rec.setRevertForfeit(true);
        uint8[] memory offenders = new uint8[](1); offenders[0] = 1;
        uint8[] memory elim      = new uint8[](1); elim[0]      = 1;
        ts.voidPreStartShuffle(forfeitTable, "boycott", offenders, elim);

        // Parked as a FORFEIT: ranking is survivor-only (length 1), tournament id
        // recorded, and the flag routes the retry through the forfeit selector.
        assertEq(ts.pendingFinalizeTournament(forfeitTable), forfeitTourn, "forfeit parked");
        uint256[] memory parked = ts.pendingFinalizeRanking(forfeitTable);
        assertEq(parked.length, 1, "survivor-only ranking parked");
        assertEq(parked[0], agentA, "survivor (seat0) parked");

        // Now let the orchestrator succeed and retry: it MUST replay the forfeit
        // selector (a finalizeFromCallback replay would carry a length-1 ranking
        // that the real orchestrator would reject - here we assert the recorder
        // saw the forfeit selector, not the normal one).
        rec.setRevertForfeit(false);
        rec.clearLast();
        ts.retryTournamentFinalize(forfeitTable);
        assertTrue(rec.lastWasForfeit(), "retry replayed the FORFEIT selector");
        assertTrue(!rec.lastWasNormal(), "retry did NOT replay the normal selector");
        // Pending cleared on success.
        assertEq(ts.pendingFinalizeTournament(forfeitTable), bytes32(0), "forfeit pending cleared");

        // ---- Normal park on a SIBLING table - the forfeit flag must NOT leak.
        bytes32 normalTable = keccak256("retry-normal-table");
        bytes32 normalTourn = keccak256("retry-normal-tourn");
        ts.createTable(normalTable, 2, 10, 20, 200, 1000);
        ts.authorizeSystem(normalTable, address(this));
        ts.configureOrchestrator(normalTable, address(rec));
        vm.prank(address(rec));
        ts.acceptTournamentBinding(normalTable, normalTourn);
        rec.setRegistered(normalTourn, agentA, true);
        rec.setRegistered(normalTourn, agentB, true);
        vm.prank(pA); ts.joinTable(normalTable, 0, bytes32(agentA), 500);
        vm.prank(pB); ts.joinTable(normalTable, 1, bytes32(agentB), 500);

        // Drive a NORMAL finalize: start a hand, bust seat 1, settle, endHand ->
        // _triggerFinalize. Make the recorder revert on the normal callback so
        // it parks with the flag explicitly FALSE.
        rec.setRevertNormal(true);
        ts.startHand(normalTable);
        ts.adjustChips(normalTable, 1, -int256(ts.getSeat(normalTable, 1).chips)); // bust seat1
        ts.markSettled(normalTable, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(normalTable);

        assertEq(ts.pendingFinalizeTournament(normalTable), normalTourn, "normal parked");

        // Retry: must replay the NORMAL selector (flag false), never forfeit.
        rec.setRevertNormal(false);
        rec.clearLast();
        ts.retryTournamentFinalize(normalTable);
        assertTrue(rec.lastWasNormal(), "retry replayed the NORMAL selector");
        assertTrue(!rec.lastWasForfeit(), "retry did NOT replay the forfeit selector (no stale flag)");
        assertEq(ts.pendingFinalizeTournament(normalTable), bytes32(0), "normal pending cleared");
    }

    // forge requires the test contract to satisfy onlyAuthorizedSystem calls it
    // makes (initDeal/startHand). No callback impl needed - it never receives a
    // finalize callback (that goes to the bound orchestrator).
}

/// @title RecordingOrchestrator - minimal callback stand-in that records which
///        selector retryTournamentFinalize replayed and can be toggled to revert
///        on the first attempt of each path (so the finalize parks).
contract RecordingOrchestrator {
    bool public revertForfeit;
    bool public revertNormal;
    bool public lastWasForfeit;
    bool public lastWasNormal;
    mapping(bytes32 => mapping(uint256 => bool)) public registered;

    function setRevertForfeit(bool v) external { revertForfeit = v; }
    function setRevertNormal(bool v) external { revertNormal = v; }
    function clearLast() external { lastWasForfeit = false; lastWasNormal = false; }
    function setRegistered(bytes32 tournamentId, uint256 agentId, bool v) external {
        registered[tournamentId][agentId] = v;
    }

    function isRegistered(bytes32 tournamentId, uint256 agentId) external view returns (bool) {
        return registered[tournamentId][agentId];
    }

    function finalizeFromCallback(bytes32, bytes32, uint256[] calldata) external {
        if (revertNormal) revert("normal-revert");
        lastWasNormal = true;
    }

    function forfeitFinalizeFromCallback(bytes32, bytes32, uint256[] calldata) external {
        if (revertForfeit) revert("forfeit-revert");
        lastWasForfeit = true;
    }
}
