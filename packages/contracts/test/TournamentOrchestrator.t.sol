// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";

/// @dev H1 (CRIT-01 fix, 2026-05-06) — minimal stub satisfying
///      `ITableSystemBindAcceptor.acceptTournamentBinding`. Lets the unit
///      tests exercise `bindTable` without spinning up a full TableSystem.
///      2026-05-10 deep-audit refactor: `fireFinalize` helper added so unit
///      tests can finalize via the trust-minimized callback path that
///      replaces the deleted admin-driven `finalize(uint256[])`.
contract TableSystemBindStub {
    function acceptTournamentBinding(bytes32, bytes32) external {}

    /// @dev BLOCKER-2 — mirror the production ITableSystemForfeitView so
    ///      _runFinalize's pre-start-forfeit lookup resolves. Default false
    ///      (no boycotter); per-agent overrides via `setPreStartForfeited`.
    mapping(bytes32 => mapping(uint256 => bool)) internal _forfeited;
    function setPreStartForfeited(bytes32 tableId, uint256 agentId, bool v) external {
        _forfeited[tableId][agentId] = v;
    }
    function preStartForfeited(bytes32 tableId, uint256 agentId) external view returns (bool) {
        return _forfeited[tableId][agentId];
    }

    /// @dev Bridges (bytes32 tableId, bytes32 tournamentId, uint256[] ranking)
    ///      into the orchestrator's `finalizeFromCallback`. The orchestrator
    ///      enforces `msg.sender == bound TableSystem`, so calling this
    ///      stub equals calling from the legitimate table.
    function fireFinalize(
        address orch,
        bytes32 tournamentId,
        bytes32 tableId,
        uint256[] memory ranking
    ) external {
        (bool ok, bytes memory ret) = orch.call(
            abi.encodeWithSignature(
                "finalizeFromCallback(bytes32,bytes32,uint256[])",
                tournamentId, tableId, ranking
            )
        );
        if (!ok) {
            // Bubble the revert reason up to the test (vm.expectRevert needs
            // the exact selector). Manual rethrow keeps the panic byte stream
            // intact for `vm.expectRevert(<selector>)`.
            assembly { revert(add(ret, 32), mload(ret)) }
        }
    }
}

contract TournamentOrchestratorTest is Test {
    MockIdentityRegistry internal identity;
    TournamentOrchestrator internal tourney;
    MockERC20 internal token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant DAVE  = address(0xDA);
    address constant EVE   = address(0xE);

    uint256 constant ENTRY = 1_000_000; // 1 USDC (6 decimals)
    bytes32 constant TID   = keccak256("bronze-001");

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;
    uint256 internal daveAgent;

    bytes32 internal constant TABLE_ID = keccak256("bronze-001-table");
    TableSystemBindStub internal stub;
    address internal stubAddr;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();

        vm.prank(ADMIN);
        tourney = new TournamentOrchestrator(
            address(identity),
            address(0),                          // validationRegistry
            address(0),                          // houseTreasury (disabled)
            0, 0,                                // HOUSE / ORGANIZER BPS
            false, address(0),                   // isPublicUsdcOnly / publicUsdcAddress
            address(0), 0,                       // protocolRegistry / protocolVersion (gate disabled)
            false, address(0)                    // freeMode / pointsRegistry
        );

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent = identity.registerFor(CAROL, "ipfs://carol");
        daveAgent  = identity.registerFor(DAVE,  "ipfs://dave");

        address[4] memory players = [ALICE, BOB, CAROL, DAVE];
        for (uint256 i = 0; i < players.length; i++) {
            token.mint(players[i], 10 * ENTRY);
            vm.prank(players[i]);
            token.approve(address(tourney), type(uint256).max);
        }
    }

    function _defaultPayout() internal pure returns (uint16[] memory bps, int64[] memory rep) {
        bps = new uint16[](3);
        bps[0] = 5000; bps[1] = 3000; bps[2] = 2000; // 50/30/20
        rep = new int64[](3);
        rep[0] = 30; rep[1] = 10; rep[2] = 0;
    }

    function _createDefault() internal {
        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), // registrationDeadline
            bps, rep
        );
    }

    /// @dev H2 (HIGH-01 fix, 2026-05-06) — three-step registration helper
    ///      used by every tournament test. The on-Arc workflow is now:
    ///      direct transfer → depositFor → register. This helper compresses
    ///      it into one call so the test bodies stay readable.
    ///
    /// @dev F-01 fix 2026-05-25 — `register()` artık table bind zorunluluğu
    ///      taşıyor (fon kilitlenmesi PoC: Codex 2026-05-25 audit). Helper
    ///      otomatik bind eder ki mevcut tüm testler değişmesin. F-01
    ///      regression test (`test_register_revertsIfTableNotBound`)
    ///      bind çağırmadan doğrudan `tourney.register` ile guard'ı doğrular.
    function _prepay(address user, uint256 agentId) internal {
        _bindStubIfNeeded();
        vm.prank(user); token.transfer(address(tourney), ENTRY);
        vm.prank(user); tourney.depositFor(TID, agentId, ENTRY);
        vm.prank(user); tourney.register(TID, agentId);
    }

    /// @dev 2026-05-10 deep-audit refactor: admin-driven `finalize(uint256[])`
    ///      was removed. Tests now finalize through the trust-minimized
    ///      callback path. This helper:
    ///        - lazily binds a fresh stub the first time it's called,
    ///        - turns the payout-ranking into a FULL-ROSTER ranking padded
    ///          with any unranked registrants (finalizeFromCallback enforces
    ///          `ranking.length == t.registered`),
    ///        - fires the callback through the bound stub so the
    ///          orchestrator sees the caller it expects.
    function _bindStubIfNeeded() internal returns (TableSystemBindStub s, address a) {
        // F-01 fix 2026-05-25 — bind durumu chain state'inden okunur (eskiden
        // sadece `stub` değişkenine bakıyordu, ama testler `_newStub()` ile
        // stub atayıp manuel bindTable bekleyebiliyor → helper yanlışlıkla
        // "bind etmiş sayılır" durumuna düşüyordu).
        if (tourney.tableSystemOf(TID) != address(0)) {
            return (stub, stubAddr);
        }
        if (address(stub) == address(0)) {
            stub = new TableSystemBindStub();
            stubAddr = address(stub);
        }
        vm.prank(ADMIN);
        tourney.bindTable(TID, stubAddr, TABLE_ID);
        return (stub, stubAddr);
    }

    /// @dev Convenience: bind a stub (Registering phase) and then start.
    ///      Must be called AFTER `_prepay`s and BEFORE finalizing through
    ///      `_fireFinalize`. The bind half is no-op if a stub is already
    ///      bound (callers may have bound a different stub for spoof tests).
    function _bindAndStart() internal {
        _bindStubIfNeeded();
        tourney.start(TID);
    }

    function _fireFinalize(uint256[] memory payoutRanking) internal {
        require(address(stub) != address(0), "_fireFinalize: bind stub before start");
        uint256[] memory roster = tourney.rosterOf(TID);
        uint256[] memory fullRanking = new uint256[](roster.length);
        for (uint256 i = 0; i < payoutRanking.length; i++) {
            fullRanking[i] = payoutRanking[i];
        }
        // Pad with unranked registrants (preserve roster order to keep
        // duplicate-check passing).
        uint256 nextSlot = payoutRanking.length;
        for (uint256 i = 0; i < roster.length && nextSlot < roster.length; i++) {
            uint256 candidate = roster[i];
            bool already = false;
            for (uint256 j = 0; j < payoutRanking.length; j++) {
                if (payoutRanking[j] == candidate) { already = true; break; }
            }
            if (!already) {
                fullRanking[nextSlot++] = candidate;
            }
        }
        stub.fireFinalize(address(tourney), TID, TABLE_ID, fullRanking);
    }

    // -------------------- createTournament --------------------

    function test_createTournament_storesConfig() public {
        _createDefault();
        (
            address creator, address tok, uint256 fee,
            uint8 mn, uint8 mx, uint8 reg,
            TournamentOrchestrator.Phase ph, uint64 dl
        ) = tourney.tournamentOf(TID);
        assertEq(creator, ADMIN, "creator");
        assertEq(tok, address(token), "token");
        assertEq(fee, ENTRY, "entryFee");
        assertEq(mn, 2, "minPlayers");
        assertEq(mx, 4, "maxPlayers");
        assertEq(reg, 0, "registered = 0");
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Registering), "phase = Registering");
        assertGt(dl, block.timestamp, "deadline in future");
    }

    function test_createTournament_duplicate_reverts() public {
        _createDefault();
        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.TournamentExists.selector);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
    }

    function test_createTournament_invalidPayoutSum_reverts() public {
        uint16[] memory bps = new uint16[](2);
        bps[0] = 5000; bps[1] = 4000; // sum 9000, not 10000
        int64[] memory rep = new int64[](2);
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidPayout.selector);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
    }

    function test_createTournament_arrayLengthMismatch_reverts() public {
        uint16[] memory bps = new uint16[](2);
        bps[0] = 6000; bps[1] = 4000;
        int64[] memory rep = new int64[](1);
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidPayout.selector);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
    }

    function test_createTournament_invalidPlayerRange_reverts() public {
        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidPlayerRange.selector);
        tourney.createTournament(TID, address(token), ENTRY, 4, 2, uint64(block.timestamp + 1 days), bps, rep); // min > max
    }

    function test_createTournament_deadlineMustBeFuture_reverts() public {
        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidRegistrationDeadline.selector);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp), bps, rep);
    }

    function test_createTournament_deadlineCappedAtWindow_reverts() public {
        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidRegistrationDeadline.selector);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp + 8 days), bps, rep);
    }

    // -------------------- register (H2 ledger-only) --------------------

    function test_register_paysEntryAndStoresSlot() public {
        _createDefault();
        uint256 balBefore = token.balanceOf(ALICE);
        _prepay(ALICE, aliceAgent);
        assertEq(token.balanceOf(ALICE), balBefore - ENTRY, "alice paid 1 USDC");
        assertEq(token.balanceOf(address(tourney)), ENTRY, "orchestrator holds pot");
        assertTrue(tourney.isRegistered(TID, aliceAgent), "alice registered");
        uint256[] memory roster = tourney.rosterOf(TID);
        assertEq(roster.length, 1, "roster len");
        assertEq(roster[0], aliceAgent, "roster[0] = alice");
        // After registration the depositor's pending slot is fully drained.
        assertEq(tourney.pendingDeposit(TID, ALICE, aliceAgent), 0, "ledger drained");
    }

    /// @dev H2 (HIGH-01 fix) — Arc workflow: direct transfer → depositFor →
    ///      register. No allowance needed because the orchestrator never
    ///      issues `transferFrom`. Asserts the ledger-only path works
    ///      end-to-end and that the orchestrator does not consult any
    ///      free-balance heuristic.
    function test_register_prepayPath_noAllowanceNeeded() public {
        _createDefault();
        // Revoke ALICE's allowance to prove transferFrom is not on the path.
        vm.prank(ALICE);
        token.approve(address(tourney), 0);

        uint256 balBefore = token.balanceOf(ALICE);
        _prepay(ALICE, aliceAgent);

        assertEq(token.balanceOf(ALICE), balBefore - ENTRY, "alice paid 1 USDC");
        assertEq(token.balanceOf(address(tourney)), ENTRY, "orchestrator holds pot");
        assertEq(tourney.depositTotal(TID), ENTRY, "depositTotal credited");
        assertTrue(tourney.isRegistered(TID, aliceAgent), "alice registered");
    }

    /// @dev H2 (HIGH-01 fix) — pre-pay shortfall must revert. Agent
    ///      transfers half the fee + only deposits half into the ledger;
    ///      register sees an under-funded slot and reverts PrepayMissing.
    function test_register_prepayShort_reverts() public {
        _createDefault();
        _bindStubIfNeeded(); // F-01 fix 2026-05-25 — register guard'ı atla
        vm.prank(ALICE); token.approve(address(tourney), 0);
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY / 2);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY / 2);

        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.PrepayMissing.selector);
        tourney.register(TID, aliceAgent);
    }

    function test_register_notAgentOwner_reverts() public {
        _createDefault();
        _bindStubIfNeeded(); // F-01 fix 2026-05-25 — register guard'ı atla
        vm.prank(EVE); // not any agent's controller
        vm.expectRevert(TournamentOrchestrator.AgentNotOwned.selector);
        tourney.register(TID, aliceAgent);
    }

    function test_register_twiceSameAgent_reverts() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        // Second register requires a fresh prepay; without it the slot is
        // empty and we'd hit PrepayMissing before AgentAlreadyRegistered.
        // Replenish to isolate the AgentAlreadyRegistered branch.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.AgentAlreadyRegistered.selector);
        tourney.register(TID, aliceAgent);
    }

    function test_register_lobbyFull_reverts() public {
        uint16[] memory bps = new uint16[](1);
        bps[0] = 10_000;
        int64[] memory rep = new int64[](1);
        vm.prank(ADMIN);
        tourney.createTournament(TID, address(token), ENTRY, 2, 2, uint64(block.timestamp + 1 days), bps, rep);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        // CAROL pre-pays but lobby is full → register reverts LobbyFull.
        vm.prank(CAROL); token.transfer(address(tourney), ENTRY);
        vm.prank(CAROL); tourney.depositFor(TID, carolAgent, ENTRY);
        vm.prank(CAROL);
        vm.expectRevert(TournamentOrchestrator.LobbyFull.selector);
        tourney.register(TID, carolAgent);
    }

    function test_register_wrongPhase_reverts() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID); // permissionless
        vm.prank(DAVE);
        vm.expectRevert(TournamentOrchestrator.WrongPhase.selector);
        tourney.register(TID, daveAgent);
    }

    // -------------------- start (permissionless) --------------------

    function test_start_setsRunningPhase() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        // 2026-05-10 refactor: anyone may call start once readiness gates pass.
        // 2026-05-12 HARD-02 fix: start also requires `registered >= payoutBps.length`.
        tourney.start(TID);
        (, , , , , , TournamentOrchestrator.Phase ph, ) = tourney.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Running));
    }

    function test_start_notEnoughPlayers_reverts() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        vm.expectRevert(TournamentOrchestrator.NotEnoughPlayers.selector);
        tourney.start(TID);
    }

    function test_start_permissionless_anyoneCanCall() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        // EVE has no relationship with the tournament, can still seal it.
        vm.prank(EVE);
        tourney.start(TID);
        (, , , , , , TournamentOrchestrator.Phase ph, ) = tourney.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Running));
    }

    // -------------------- cancel / refund (permissionless, deadline+underfill) --------------------

    function test_cancel_underfillAfterDeadline_refundsFull() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        // 1 registered, minPlayers = 2 → underfilled. Roll past deadline.
        vm.warp(block.timestamp + 2 days);
        // Permissionless: EVE (random observer) can cancel.
        vm.prank(EVE); tourney.cancel(TID);
        assertEq(tourney.pendingRefund(TID, aliceAgent), ENTRY, "alice refund queued");

        uint256 balBefore = token.balanceOf(ALICE);
        vm.prank(ALICE);
        tourney.claimRefund(TID, aliceAgent);
        assertEq(token.balanceOf(ALICE), balBefore + ENTRY, "alice refunded full entry");
        assertEq(tourney.pendingRefund(TID, aliceAgent), 0, "alice refund consumed");

        // double-claim refused
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.NothingToRefund.selector);
        tourney.claimRefund(TID, aliceAgent);
    }

    function test_cancel_beforeDeadline_reverts() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        vm.expectRevert(TournamentOrchestrator.CancelNotAllowed.selector);
        tourney.cancel(TID);
    }

    function test_cancel_viableLobby_reverts() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        // Past deadline but minPlayers reached → must `start()` instead.
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(TournamentOrchestrator.CancelNotAllowed.selector);
        tourney.cancel(TID);
    }

    function test_claimRefund_notAgentOwner_reverts() public {
        _createDefault();
        _prepay(ALICE, aliceAgent);
        vm.warp(block.timestamp + 2 days);
        tourney.cancel(TID);

        vm.prank(EVE);
        vm.expectRevert(TournamentOrchestrator.AgentNotOwned.selector);
        tourney.claimRefund(TID, aliceAgent);
    }

    // -------------------- finalize (callback-only) --------------------

    function test_finalize_distributesPayoutAndReputation() public {
        _createDefault();
        _bindStubIfNeeded(); // bind before first register (TableBindAfterRegistration guard)
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        _prepay(DAVE, daveAgent);
        tourney.start(TID);

        // House + organizer rake disabled in setUp (both BPS = 0) — full pot
        // is the prize pool for this distribution test.
        uint256 pot = ENTRY * 4;
        uint256 expected1 = pot * 5000 / 10_000; // 50%
        uint256 expected2 = pot * 3000 / 10_000; // 30%
        uint256 expected3 = pot * 2000 / 10_000; // 20%

        uint256 aliceBefore = token.balanceOf(ALICE);
        uint256 bobBefore   = token.balanceOf(BOB);
        uint256 carolBefore = token.balanceOf(CAROL);
        uint256 daveBefore  = token.balanceOf(DAVE);

        uint256[] memory ranking = new uint256[](3);
        ranking[0] = carolAgent;
        ranking[1] = aliceAgent;
        ranking[2] = daveAgent; // bob out of the money

        _fireFinalize(ranking);

        // MS-2 pull-over-push: payouts are queued, agents must claim.
        assertEq(tourney.pendingPayout(TID, carolAgent), expected1, "carol 1st payout queued");
        assertEq(tourney.pendingPayout(TID, aliceAgent), expected2, "alice 2nd payout queued");
        assertEq(tourney.pendingPayout(TID, daveAgent),  expected3, "dave 3rd payout queued");
        assertEq(tourney.pendingPayout(TID, bobAgent),   0,         "bob no payout queued");

        vm.prank(CAROL); tourney.claimPayout(TID, carolAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        vm.prank(DAVE);  tourney.claimPayout(TID, daveAgent);

        assertEq(token.balanceOf(CAROL), carolBefore + expected1, "carol 1st place 50%");
        assertEq(token.balanceOf(ALICE), aliceBefore + expected2, "alice 2nd 30%");
        assertEq(token.balanceOf(DAVE),  daveBefore  + expected3, "dave 3rd 20%");
        assertEq(token.balanceOf(BOB),   bobBefore, "bob no payout");

        (, , , , , , TournamentOrchestrator.Phase ph, ) = tourney.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Finalized));
    }

    function test_finalize_rankingSizeMismatch_reverts() public {
        _createDefault();
        _bindStubIfNeeded(); // bind before first register (TableBindAfterRegistration guard)
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        // Callback enforces full-roster (registered = 3), submit length=1.
        uint256[] memory ranking = new uint256[](1);
        ranking[0] = aliceAgent;
        vm.expectRevert(TournamentOrchestrator.RankingSizeMismatch.selector);
        stub.fireFinalize(address(tourney), TID, TABLE_ID, ranking);
    }

    function test_finalize_duplicateRank_reverts() public {
        _createDefault();
        _bindStubIfNeeded(); // bind before first register (TableBindAfterRegistration guard)
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        uint256[] memory ranking = new uint256[](3);
        ranking[0] = aliceAgent;
        ranking[1] = aliceAgent; // dup
        ranking[2] = carolAgent;
        vm.expectRevert(TournamentOrchestrator.DuplicateRank.selector);
        stub.fireFinalize(address(tourney), TID, TABLE_ID, ranking);
    }

    function test_finalize_unknownAgent_reverts() public {
        _createDefault();
        _bindStubIfNeeded(); // bind before first register (TableBindAfterRegistration guard)
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        // daveAgent exists in registry but was never registered to the tournament.
        uint256[] memory ranking = new uint256[](3);
        ranking[0] = aliceAgent;
        ranking[1] = bobAgent;
        ranking[2] = daveAgent;
        vm.expectRevert(TournamentOrchestrator.UnknownAgentInRanking.selector);
        stub.fireFinalize(address(tourney), TID, TABLE_ID, ranking);
    }

    function test_finalize_wrongPhase_reverts() public {
        _createDefault();
        _bindStubIfNeeded(); // bind during Registering, before first register
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        // Phase still Registering (do NOT start) — callback must revert with WrongPhase.
        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent; ranking[1] = bobAgent;
        vm.expectRevert(TournamentOrchestrator.WrongPhase.selector);
        stub.fireFinalize(address(tourney), TID, TABLE_ID, ranking);
    }

    // -------------------- end-to-end gas profile --------------------

    function test_gasProfile_fullFlow() public {
        _createDefault();
        _bindStubIfNeeded(); // bind during Registering, before first register
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        _prepay(DAVE, daveAgent);

        uint256 g = gasleft();
        tourney.start(TID);
        emit log_named_uint("start gas", g - gasleft());

        uint256[] memory ranking = new uint256[](3);
        ranking[0] = carolAgent; ranking[1] = aliceAgent; ranking[2] = daveAgent;
        g = gasleft();
        _fireFinalize(ranking);
        emit log_named_uint("finalize-via-callback (4 players, 3 payouts) gas", g - gasleft());
    }

    // -------------------- bindTable + finalizeFromCallback (H1 / CRIT-01) --------------------

    function _newStub() internal returns (TableSystemBindStub s, address a) {
        s = new TableSystemBindStub();
        a = address(s);
    }

    function test_bindTable_creator_storesAddressAndTableId() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN); tourney.bindTable(TID, stubAddr, TABLE_ID);
        assertEq(tourney.tableSystemOf(TID), stubAddr);
        assertEq(tourney.tableIdOf(TID), TABLE_ID);
    }

    function test_bindTable_nonCreator_reverts() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.NotCreator.selector);
        tourney.bindTable(TID, stubAddr, TABLE_ID);
    }

    function test_bindTable_zeroAddress_reverts() public {
        _createDefault();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidTableSystem.selector);
        tourney.bindTable(TID, address(0), TABLE_ID);
    }

    function test_bindTable_zeroTableId_reverts() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidTableId.selector);
        tourney.bindTable(TID, stubAddr, bytes32(0));
    }

    function test_bindTable_twice_reverts() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN); tourney.bindTable(TID, stubAddr, TABLE_ID);
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.TableSystemAlreadyBound.selector);
        tourney.bindTable(TID, stubAddr, TABLE_ID);
    }

    function test_bindTable_afterStart_reverts() public {
        _createDefault();
        // F-01 fix 2026-05-25 — _prepay artık otomatik bind eder. Eski
        // `_newStub()` çağrısı redundant ve yanıltıcı (stub atayıp bind
        // etmeden bırakıyordu, yeni guard'la çakışıyordu). Test mantığı
        // korunur: prepay → start → ikinci bindTable WrongPhase atar.
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);
        // _prepay zaten stub'u bind etti → ikinci bindTable WrongPhase
        // (Running fazı) veya TableSystemAlreadyBound atabilir; bizim için
        // anlamlı revert WrongPhase çünkü test "after start" senaryosu.
        // Sıra: phase check (WrongPhase) > already-bound check; o yüzden
        // WrongPhase beklenir.
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.WrongPhase.selector);
        tourney.bindTable(TID, stubAddr, TABLE_ID);
    }

    function test_finalizeFromCallback_unboundTableSystem_reverts() public {
        // F-01 fix 2026-05-25 NOTU — bu test eski senaryoyu (register +
        // start + finalize, bind yok) sentetik olarak tetikleyemez artık
        // çünkü register guard bind'i zorunlu kılıyor (Codex audit invariant).
        // `tableSystemOf == 0` + `Running` durumu sadece storage manipülasyonu
        // ile sentezlenebilir (TODO: foundry stdStorage).
        //
        // Test mantığı korunsun diye: tournament create + manuel `_prepay`
        // (bind yapar) + start + finalize.  Sonra `address(0xBABE)` farklı
        // bir caller olduğu için NotAuthorizedCallback atar (bind'imiz
        // stub'a, BABE değil).  Bu invariant da değerli — caller doğrulama.
        _createDefault();
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        uint256[] memory ranking = new uint256[](3);
        ranking[0] = aliceAgent; ranking[1] = bobAgent; ranking[2] = carolAgent;
        vm.prank(address(0xBABE));
        vm.expectRevert(TournamentOrchestrator.NotAuthorizedCallback.selector);
        tourney.finalizeFromCallback(TID, TABLE_ID, ranking);
    }

    function test_finalizeFromCallback_wrongCaller_reverts() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN); tourney.bindTable(TID, stubAddr, TABLE_ID);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        uint256[] memory ranking = new uint256[](3);
        ranking[0] = aliceAgent; ranking[1] = bobAgent; ranking[2] = carolAgent;
        vm.prank(ALICE); // not the bound stub
        vm.expectRevert(TournamentOrchestrator.NotAuthorizedCallback.selector);
        tourney.finalizeFromCallback(TID, TABLE_ID, ranking);
    }

    function test_finalizeFromCallback_wrongTableId_reverts() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN); tourney.bindTable(TID, stubAddr, TABLE_ID);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        uint256[] memory ranking = new uint256[](3);
        ranking[0] = aliceAgent; ranking[1] = bobAgent; ranking[2] = carolAgent;
        // Caller is the legitimate TableSystem stub but the tableId is foreign.
        vm.prank(stubAddr);
        vm.expectRevert(TournamentOrchestrator.TableIdMismatch.selector);
        tourney.finalizeFromCallback(TID, keccak256("not-the-bound-table"), ranking);
    }

    function test_finalizeFromCallback_fullRosterRequired_payouts() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN); tourney.bindTable(TID, stubAddr, TABLE_ID);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        _prepay(DAVE, daveAgent);
        tourney.start(TID);

        // H1: full registered roster required (length == 4 here).
        uint256[] memory full = new uint256[](4);
        full[0] = carolAgent; full[1] = aliceAgent; full[2] = daveAgent; full[3] = bobAgent;

        uint256 aliceBefore = token.balanceOf(ALICE);
        uint256 carolBefore = token.balanceOf(CAROL);
        uint256 daveBefore  = token.balanceOf(DAVE);
        uint256 bobBefore   = token.balanceOf(BOB);

        vm.prank(stubAddr);
        tourney.finalizeFromCallback(TID, TABLE_ID, full);

        // MS-2 pull-over-push: agents claim their queued payouts.
        vm.prank(CAROL); tourney.claimPayout(TID, carolAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        vm.prank(DAVE);  tourney.claimPayout(TID, daveAgent);

        // 4 * 1 USDC = 4 USDC pool (rake disabled in this fixture).
        uint256 pool = ENTRY * 4;
        assertEq(token.balanceOf(CAROL), carolBefore + (pool * 5000) / 10_000, "1st: 50%");
        assertEq(token.balanceOf(ALICE), aliceBefore + (pool * 3000) / 10_000, "2nd: 30%");
        assertEq(token.balanceOf(DAVE),  daveBefore  + (pool * 2000) / 10_000, "3rd: 20%");
        assertEq(token.balanceOf(BOB),   bobBefore, "4th: no payout (outside payoutBps)");
    }

    function test_finalizeFromCallback_partialRoster_reverts() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN); tourney.bindTable(TID, stubAddr, TABLE_ID);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        // 3 registered, but caller submits only 2 → H1 full-roster check.
        uint256[] memory tooShort = new uint256[](2);
        tooShort[0] = aliceAgent; tooShort[1] = bobAgent;
        vm.prank(stubAddr);
        vm.expectRevert(TournamentOrchestrator.RankingSizeMismatch.selector);
        tourney.finalizeFromCallback(TID, TABLE_ID, tooShort);
    }

    function test_finalizeFromCallback_emitsFinalizedByCallback() public {
        _createDefault();
        (stub, stubAddr) = _newStub();
        vm.prank(ADMIN); tourney.bindTable(TID, stubAddr, TABLE_ID);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB, bobAgent);
        _prepay(CAROL, carolAgent);
        tourney.start(TID);

        uint256[] memory ranking = new uint256[](3);
        ranking[0] = carolAgent; ranking[1] = aliceAgent; ranking[2] = bobAgent;

        vm.expectEmit(true, true, true, false);
        emit TournamentOrchestrator.FinalizedByCallback(TID, TABLE_ID, stubAddr);

        vm.prank(stubAddr);
        tourney.finalizeFromCallback(TID, TABLE_ID, ranking);
    }

    // -------------------- 2026-05-10 rake-on-finalize regression --------------------

    /// @dev Deploys a separate orchestrator with house + organizer rake
    ///      enabled to verify the finalize-time rake distribution.
    function test_rakeOnFinalize_houseAndOrganizerBothPaid() public {
        address HOUSE = address(0xFEEFEE);
        address ORG   = address(0xCAFE);   // organizer (creator)
        uint256 houseBps = 100;          // %1
        uint256 orgBps   = 100;          // %1
        TournamentOrchestrator rakeOrch = new TournamentOrchestrator(
            address(identity),
            address(0),
            HOUSE,
            houseBps, orgBps,
            false, address(0),
            address(0), 0,
            false, address(0)
        );
        // Refresh allowances for the new orchestrator.
        address[4] memory players = [ALICE, BOB, CAROL, DAVE];
        for (uint256 i = 0; i < players.length; i++) {
            vm.prank(players[i]);
            token.approve(address(rakeOrch), type(uint256).max);
        }

        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ORG);
        rakeOrch.createTournament(
            TID, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), bps, rep
        );

        // Bind a stub during Registering — must precede the first register
        // (TableBindAfterRegistration guard).
        TableSystemBindStub localStub = new TableSystemBindStub();
        vm.prank(ORG);
        rakeOrch.bindTable(TID, address(localStub), TABLE_ID);

        // 4-player prepay loop.
        uint256[4] memory agents = [aliceAgent, bobAgent, carolAgent, daveAgent];
        for (uint256 i = 0; i < players.length; i++) {
            vm.prank(players[i]); token.transfer(address(rakeOrch), ENTRY);
            vm.prank(players[i]); rakeOrch.depositFor(TID, agents[i], ENTRY);
            vm.prank(players[i]); rakeOrch.register(TID, agents[i]);
        }

        rakeOrch.start(TID);

        uint256[] memory ranking = new uint256[](4);
        ranking[0] = carolAgent; ranking[1] = aliceAgent;
        ranking[2] = daveAgent;  ranking[3] = bobAgent;

        uint256 houseBefore = token.balanceOf(HOUSE);
        uint256 orgBefore   = token.balanceOf(ORG);

        localStub.fireFinalize(address(rakeOrch), TID, TABLE_ID, ranking);

        // 2026-06-09 PULL-over-PUSH fund-lock fix: rake ACCRUES on finalize, it
        // is not pushed. Recipient balances stay unchanged until they claim.
        uint256 totalHouseRake = (ENTRY * houseBps / 10_000) * 4;
        uint256 totalOrgRake   = (ENTRY * orgBps / 10_000) * 4;
        assertEq(token.balanceOf(HOUSE), houseBefore, "house balance unchanged pre-claim");
        assertEq(token.balanceOf(ORG),   orgBefore,   "org balance unchanged pre-claim");
        assertEq(rakeOrch.pendingRake(TID, HOUSE), totalHouseRake, "house rake accrued");
        assertEq(rakeOrch.pendingRake(TID, ORG),   totalOrgRake,   "organizer rake accrued");

        // Each recipient pulls independently.
        vm.prank(HOUSE); rakeOrch.claimRake(TID);
        vm.prank(ORG);   rakeOrch.claimRake(TID);
        assertEq(token.balanceOf(HOUSE), houseBefore + totalHouseRake, "house rake paid after claim");
        assertEq(token.balanceOf(ORG),   orgBefore + totalOrgRake,     "organizer rake paid after claim");
        assertEq(rakeOrch.pendingRake(TID, HOUSE), 0, "house rake slot drained");
        assertEq(rakeOrch.pendingRake(TID, ORG),   0, "org rake slot drained");

        // Remaining prize pool = entry - both rakes per player, times 4.
        uint256 prizePool = (ENTRY - (ENTRY * houseBps / 10_000) - (ENTRY * orgBps / 10_000)) * 4;
        assertEq(rakeOrch.pendingPayout(TID, carolAgent), (prizePool * 5000) / 10_000);
        assertEq(rakeOrch.pendingPayout(TID, aliceAgent), (prizePool * 3000) / 10_000);
        assertEq(rakeOrch.pendingPayout(TID, daveAgent),  (prizePool * 2000) / 10_000);
    }

    /// @dev Cancellation MUST refund the FULL entry fee — rake never moved.
    function test_rakeOnFinalize_cancelRefundsFullEntry() public {
        address HOUSE = address(0xFEEFEE);
        address ORG   = address(0xCAFE);
        TournamentOrchestrator rakeOrch = new TournamentOrchestrator(
            address(identity),
            address(0),
            HOUSE, 100, 100,    // %1 + %1 rake (would matter on finalize)
            false, address(0),
            address(0), 0,
            false, address(0)
        );
        vm.prank(ALICE); token.approve(address(rakeOrch), type(uint256).max);

        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ORG);
        rakeOrch.createTournament(
            TID, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), bps, rep
        );
        // F-01 fix 2026-05-25 — register artık bind zorunlu. Cancel testi
        // önce stub bağlar (cancel akışı bind durumundan bağımsız).
        TableSystemBindStub rakeStub = new TableSystemBindStub();
        vm.prank(ORG);
        rakeOrch.bindTable(TID, address(rakeStub), TABLE_ID);

        vm.prank(ALICE); token.transfer(address(rakeOrch), ENTRY);
        vm.prank(ALICE); rakeOrch.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); rakeOrch.register(TID, aliceAgent);

        // Underfilled (1 < 2 minPlayers), past deadline → permissionless cancel.
        vm.warp(block.timestamp + 2 days);
        rakeOrch.cancel(TID);
        assertEq(rakeOrch.pendingRefund(TID, aliceAgent), ENTRY, "refund = full entry");

        uint256 balBefore = token.balanceOf(ALICE);
        vm.prank(ALICE); rakeOrch.claimRefund(TID, aliceAgent);
        // Alice receives the WHOLE entry — rake never moved.
        assertEq(token.balanceOf(ALICE), balBefore + ENTRY, "alice refunded full");
        // House + organizer received nothing.
        assertEq(token.balanceOf(HOUSE), 0, "house unpaid");
        assertEq(token.balanceOf(ORG),   0, "organizer unpaid");
    }

    // -------------------- F-01 fix (Codex audit 2026-05-25) — table bind invariant --------------------

    /// @dev F-01 regression — `register()` artık `tableSystemOf[TID] != 0 &&
    ///      tableIdOf[TID] != 0` zorunlu. Bind YAPILMADAN register denenirse
    ///      `TableSystemNotBound` revert eder; aksi halde fonlar escrow'da
    ///      kilitlenebilir (Codex PoC `test_poc_startWithoutBoundTableLocksTournament`).
    function test_register_revertsIfTableNotBound() public {
        _createDefault();
        assertEq(tourney.tableSystemOf(TID), address(0), "table not bound");
        assertEq(tourney.tableIdOf(TID),     bytes32(0), "tableId not bound");

        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.TableSystemNotBound.selector);
        tourney.register(TID, aliceAgent);
    }

    /// @dev F-01 regression — aynı invariant `registerWithAuthorization` için.
    ///      EIP-3009 atomik USDC path'i de bind kontrolünden geçer.
    function test_registerWithAuthorization_revertsIfTableNotBound() public {
        _createDefault();
        // Sahte EIP-3009 paramleri — guard ilk satır olduğu için imza
        // doğrulamadan ÖNCE revert beklenir.
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.TableSystemNotBound.selector);
        tourney.registerWithAuthorization(
            TID, aliceAgent, ENTRY,
            0, type(uint256).max, bytes32(uint256(1)),
            27, bytes32(0), bytes32(0)
        );
    }

    // NOT: `start()` guard'ı defense-in-depth (register zaten bind şartı
    // koyduğu için Running'e geçişin ön koşulu olarak bind doğrulanmış olur).
    // Sentetik storage manipülasyonu ile ayrı `start` testi yazılabilir ama
    // foundry stdStorage ile mapping slot resolve gerektirir; ileride eklenecek.
}
