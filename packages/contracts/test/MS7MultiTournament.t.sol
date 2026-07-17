// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";

contract MS7BindStub {
    function acceptTournamentBinding(bytes32, bytes32) external {}
    /// @dev BLOCKER-2 — mirror production ITableSystemForfeitView (default false).
    function preStartForfeited(bytes32, uint256) external pure returns (bool) { return false; }
    function fireFinalize(address orch, bytes32 tid, bytes32 tableId, uint256[] memory ranking) external {
        (bool ok, bytes memory ret) = orch.call(
            abi.encodeWithSignature(
                "finalizeFromCallback(bytes32,bytes32,uint256[])",
                tid, tableId, ranking
            )
        );
        if (!ok) { assembly { revert(add(ret, 32), mload(ret)) } }
    }
}

/// @title MS7MultiTournamentTest — concurrent N-tournament scenario coverage.
/// @notice MS-2 already wired per-tournament `_depositTotal` + `pendingPayout` +
///         cross-tournament `_totalCommitted` guard, so the architecture supports
///         concurrent tournaments. MS2Hardening covered ONE register-isolation
///         scenario (deposit aliasing). This suite covers the rest of the
///         concurrent matrix:
///           (1) Two tournaments finalized concurrently — payouts isolated.
///           (2) T1 cancelled while T2 active — T2 is unaffected.
///           (3) Same EOA registers in both tournaments with different agentIds —
///               sybil guard is per-tournament, cross-tournament works.
///           (4) Three tournaments concurrent — `_totalCommitted` stays correct
///               under interleaved register/finalize/claim/cancel.
///           (5) `claimPayout` from T1 does not affect T2's pending payouts.
///           (6) `claimRefund` from cancelled T1 does not affect T2's deposits.
contract MS7MultiTournamentTest is Test {
    MockIdentityRegistry internal identity;
    TournamentOrchestrator internal tourney;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant DAVE  = address(0xDA);

    uint256 constant ENTRY = 1_000_000;          // 1 USDC (6 dec)
    bytes32 constant TID1  = keccak256("ms7-mt-001");
    bytes32 constant TID2  = keccak256("ms7-mt-002");
    bytes32 constant TID3  = keccak256("ms7-mt-003");

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;
    uint256 internal daveAgent;
    // Same-EOA second agentId for cross-tournament test:
    uint256 internal aliceAgent2;

    // Per-tournament bind state. The table must be bound BEFORE the first
    // register (TableBindAfterRegistration guard), so `_create` binds a stub
    // immediately and `_finalizeViaCallback` reuses these.
    mapping(bytes32 => MS7BindStub) internal stubOf;
    mapping(bytes32 => bytes32) internal tableIdOf;

    function setUp() public {
        identity = new MockIdentityRegistry();
        vm.prank(ADMIN);
        tourney = new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            address(0), 0, false, address(0)
        );

        aliceAgent  = identity.registerFor(ALICE, "ipfs://alice-1");
        aliceAgent2 = identity.registerFor(ALICE, "ipfs://alice-2");
        bobAgent    = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent  = identity.registerFor(CAROL, "ipfs://carol");
        daveAgent   = identity.registerFor(DAVE,  "ipfs://dave");
    }

    function _payoutHeadsUp() internal pure returns (uint16[] memory bps, int64[] memory rep) {
        bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        rep = new int64[](2);
        rep[0] = 20; rep[1] = 0;
    }

    function _create(bytes32 tid, address token) internal {
        (uint16[] memory bps, int64[] memory rep) = _payoutHeadsUp();
        vm.prank(ADMIN);
        tourney.createTournament(tid, token, ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
        // Bind a stub right after creation — must precede any register call.
        MS7BindStub stub = new MS7BindStub();
        bytes32 tableId = keccak256(abi.encodePacked("ms7-table-", tid));
        vm.prank(ADMIN); tourney.bindTable(tid, address(stub), tableId);
        stubOf[tid] = stub;
        tableIdOf[tid] = tableId;
    }

    function _prepayAndRegister(bytes32 tid, address agent, uint256 agentId, MockERC20 token) internal {
        vm.prank(agent); token.transfer(address(tourney), ENTRY);
        vm.prank(agent); tourney.depositFor(tid, agentId, ENTRY);
        vm.prank(agent); tourney.register(tid, agentId);
    }

    /// @dev 2026-05-10 refactor: admin-driven finalize was removed. The stub
    ///      is bound during `_create` (before any register, per the
    ///      TableBindAfterRegistration guard); this helper just starts the
    ///      tournament and fires the finalize through the callback path.
    function _finalizeViaCallback(bytes32 tid, uint256[] memory ranking) internal {
        MS7BindStub stub = stubOf[tid];
        bytes32 tableId = tableIdOf[tid];
        tourney.start(tid);
        // Pad to full roster (callback enforces ranking.length == registered).
        uint256[] memory roster = tourney.rosterOf(tid);
        uint256[] memory full = new uint256[](roster.length);
        for (uint256 i = 0; i < ranking.length; i++) full[i] = ranking[i];
        uint256 next = ranking.length;
        for (uint256 i = 0; i < roster.length && next < roster.length; i++) {
            bool seen;
            for (uint256 j = 0; j < ranking.length; j++) {
                if (ranking[j] == roster[i]) { seen = true; break; }
            }
            if (!seen) full[next++] = roster[i];
        }
        stub.fireFinalize(address(tourney), tid, tableId, full);
    }

    // -----------------------------------------------------------------
    // (1) Two tournaments finalize concurrently — payouts isolated
    // -----------------------------------------------------------------
    function test_finalize_twoTournamentsConcurrent_payoutsIsolated() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);
        token.mint(CAROL, 10 * ENTRY);
        token.mint(DAVE,  10 * ENTRY);

        _create(TID1, address(token));
        _create(TID2, address(token));

        // T1: Alice + Bob
        _prepayAndRegister(TID1, ALICE, aliceAgent, token);
        _prepayAndRegister(TID1, BOB,   bobAgent,   token);
        // T2: Carol + Dave
        _prepayAndRegister(TID2, CAROL, carolAgent, token);
        _prepayAndRegister(TID2, DAVE,  daveAgent,  token);

        assertEq(tourney.totalCommitted(), 4 * ENTRY, "4 deposits across 2 tournaments");
        assertEq(tourney.depositTotal(TID1), 2 * ENTRY, "T1 isolated");
        assertEq(tourney.depositTotal(TID2), 2 * ENTRY, "T2 isolated");

        // T1: Alice wins (70%), Bob 2nd (30%).
        uint256[] memory r1 = new uint256[](2);
        r1[0] = aliceAgent; r1[1] = bobAgent;
        _finalizeViaCallback(TID1, r1);

        // T2: Dave wins (70%), Carol 2nd (30%).
        uint256[] memory r2 = new uint256[](2);
        r2[0] = daveAgent; r2[1] = carolAgent;
        _finalizeViaCallback(TID2, r2);

        uint256 prizeT1 = 2 * ENTRY;
        uint256 prizeT2 = 2 * ENTRY;
        assertEq(tourney.pendingPayout(TID1, aliceAgent), (prizeT1 * 7000) / 10_000);
        assertEq(tourney.pendingPayout(TID1, bobAgent),   (prizeT1 * 3000) / 10_000);
        assertEq(tourney.pendingPayout(TID2, daveAgent),  (prizeT2 * 7000) / 10_000);
        assertEq(tourney.pendingPayout(TID2, carolAgent), (prizeT2 * 3000) / 10_000);

        // Cross-pollination check — T1 winner has nothing in T2's queue.
        assertEq(tourney.pendingPayout(TID2, aliceAgent), 0, "alice not in T2");
        assertEq(tourney.pendingPayout(TID1, daveAgent),  0, "dave not in T1");

        // totalCommitted unchanged: every prize-pool unit is now earmarked as pendingPayout.
        assertEq(tourney.totalCommitted(), 4 * ENTRY, "totalCommitted invariant");
    }

    // -----------------------------------------------------------------
    // (2) T1 cancelled pre-start (underfilled past deadline), T2 finalizes
    // -----------------------------------------------------------------
    // 2026-05-10 refactor: cancelRunning removed. T1 cancellation now happens
    // when the lobby is still underfilled and the deadline passes.
    function test_cancel_T1Underfilled_T2FinalizesNormally() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);
        token.mint(CAROL, 10 * ENTRY);
        token.mint(DAVE,  10 * ENTRY);

        // T1 has minPlayers=3; only ALICE registers → stays underfilled.
        (uint16[] memory bps, int64[] memory rep) = _payoutHeadsUp();
        vm.prank(ADMIN);
        tourney.createTournament(TID1, address(token), ENTRY, 3, 4, uint64(block.timestamp + 1 days), bps, rep);
        // F-01 fix 2026-05-25 — TID1 için bind şart (T1 _create helper'ı atlanıyor).
        MS7BindStub t1stub = new MS7BindStub();
        vm.prank(ADMIN); tourney.bindTable(TID1, address(t1stub), keccak256("ms7-table-T1"));
        _create(TID2, address(token));

        _prepayAndRegister(TID1, ALICE, aliceAgent, token);
        _prepayAndRegister(TID2, CAROL, carolAgent, token);
        _prepayAndRegister(TID2, DAVE,  daveAgent,  token);

        // Past deadline: T1 cancellable by anyone (underfilled, 1 < 3).
        vm.warp(block.timestamp + 2 days);
        tourney.cancel(TID1);

        assertEq(tourney.pendingRefund(TID1, aliceAgent), ENTRY, "T1 alice refunded");

        // T2 still finalizes via callback.
        uint256[] memory r2 = new uint256[](2);
        r2[0] = daveAgent; r2[1] = carolAgent;
        _finalizeViaCallback(TID2, r2);

        uint256 prizeT2 = 2 * ENTRY;
        assertEq(tourney.pendingPayout(TID2, daveAgent),  (prizeT2 * 7000) / 10_000, "T2 dave payout");
        assertEq(tourney.pendingPayout(TID2, carolAgent), (prizeT2 * 3000) / 10_000, "T2 carol payout");

        // T1 refund (1 entry) + T2 payouts (2 entries) = 3 entries committed.
        assertEq(tourney.totalCommitted(), 3 * ENTRY, "T1 refund + T2 payouts earmarked");
    }

    // -----------------------------------------------------------------
    // (3) Same EOA registers in two tournaments with different agentIds
    // -----------------------------------------------------------------
    function test_register_sameOwnerDifferentAgentInBothTournaments_works() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);

        _create(TID1, address(token));
        _create(TID2, address(token));

        // ALICE's first identity in T1.
        _prepayAndRegister(TID1, ALICE, aliceAgent, token);
        _prepayAndRegister(TID1, BOB,   bobAgent,   token);

        // ALICE's SECOND identity in T2 — sybil guard is per-tournament,
        // so a fresh agentId in a different tournament is allowed.
        _prepayAndRegister(TID2, ALICE, aliceAgent2, token);
        _prepayAndRegister(TID2, BOB,   bobAgent,    token);

        assertEq(tourney.totalCommitted(), 4 * ENTRY);
        assertEq(tourney.depositTotal(TID1), 2 * ENTRY);
        assertEq(tourney.depositTotal(TID2), 2 * ENTRY);

        // BUT same agentId reuse in the SAME tournament should still fail
        // (sybil guard inside one tournament).
        // Use ALICE's second agentId — already in T2, try again in T2.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.OwnerAlreadyRegistered.selector);
        tourney.register(TID2, aliceAgent);
    }

    // -----------------------------------------------------------------
    // (4) Three tournaments concurrent — totalCommitted accuracy
    // -----------------------------------------------------------------
    function test_threeTournamentsConcurrent_totalCommittedTracksCorrectly() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 20 * ENTRY);
        token.mint(BOB,   20 * ENTRY);
        token.mint(CAROL, 20 * ENTRY);
        token.mint(DAVE,  20 * ENTRY);

        _create(TID1, address(token));
        _create(TID2, address(token));
        _create(TID3, address(token));

        // Interleaved registrations across 3 tournaments.
        _prepayAndRegister(TID1, ALICE, aliceAgent, token);
        _prepayAndRegister(TID2, BOB,   bobAgent,   token);
        _prepayAndRegister(TID3, CAROL, carolAgent, token);
        assertEq(tourney.totalCommitted(), 3 * ENTRY, "1 each, 3 committed");

        _prepayAndRegister(TID1, BOB,   bobAgent,   token);
        _prepayAndRegister(TID2, CAROL, carolAgent, token);
        _prepayAndRegister(TID3, DAVE,  daveAgent,  token);
        assertEq(tourney.totalCommitted(), 6 * ENTRY, "2 each, 6 committed");

        // T2 finalize via callback (pendingPayouts replace deposit earmarks 1:1).
        uint256[] memory r2 = new uint256[](2);
        r2[0] = bobAgent; r2[1] = carolAgent;
        _finalizeViaCallback(TID2, r2);
        assertEq(tourney.totalCommitted(), 6 * ENTRY, "finalize earmark swap, no delta");

        // BOB claims his T2 payout (70% of 2*ENTRY = 1.4 ENTRY). totalCommitted drops.
        vm.prank(BOB); tourney.claimPayout(TID2, bobAgent);
        assertEq(tourney.totalCommitted(), 6 * ENTRY - (2 * ENTRY * 7000) / 10_000);

        // CAROL claims her T2 payout.
        vm.prank(CAROL); tourney.claimPayout(TID2, carolAgent);
        assertEq(tourney.totalCommitted(), 4 * ENTRY, "T2 fully drained");

        // T1 + T3 untouched, deposits intact.
        assertEq(tourney.depositTotal(TID1), 2 * ENTRY);
        assertEq(tourney.depositTotal(TID3), 2 * ENTRY);
    }

    // -----------------------------------------------------------------
    // (5) claimPayout from T1 does not affect T2's pending payouts
    // -----------------------------------------------------------------
    function test_claimPayout_T1Drained_T2PayoutsUnaffected() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);
        token.mint(CAROL, 10 * ENTRY);
        token.mint(DAVE,  10 * ENTRY);

        _create(TID1, address(token));
        _create(TID2, address(token));

        _prepayAndRegister(TID1, ALICE, aliceAgent, token);
        _prepayAndRegister(TID1, BOB,   bobAgent,   token);
        _prepayAndRegister(TID2, CAROL, carolAgent, token);
        _prepayAndRegister(TID2, DAVE,  daveAgent,  token);

        uint256[] memory r1 = new uint256[](2);
        r1[0] = aliceAgent; r1[1] = bobAgent;
        _finalizeViaCallback(TID1, r1);

        uint256[] memory r2 = new uint256[](2);
        r2[0] = daveAgent; r2[1] = carolAgent;
        _finalizeViaCallback(TID2, r2);

        uint256 t2DavePayout  = tourney.pendingPayout(TID2, daveAgent);
        uint256 t2CarolPayout = tourney.pendingPayout(TID2, carolAgent);

        // ALICE drains her T1 payout fully.
        vm.prank(ALICE); tourney.claimPayout(TID1, aliceAgent);
        assertEq(tourney.pendingPayout(TID1, aliceAgent), 0, "T1 alice claimed");

        // T2 payouts are untouched.
        assertEq(tourney.pendingPayout(TID2, daveAgent),  t2DavePayout, "T2 dave intact");
        assertEq(tourney.pendingPayout(TID2, carolAgent), t2CarolPayout, "T2 carol intact");

        // Double-claim T1 alice → NothingToClaim.
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.NothingToClaim.selector);
        tourney.claimPayout(TID1, aliceAgent);
    }

    // -----------------------------------------------------------------
    // (6) claimRefund from cancelled T1 does not affect T2's deposits
    // -----------------------------------------------------------------
    // 2026-05-10 refactor: T1 cancellation now requires underfilled lobby
    // past the deadline. We make T1 underfilled (minPlayers=3, only 1 reg).
    function test_claimRefund_T1Cancelled_T2DepositsUnaffected() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);
        token.mint(CAROL, 10 * ENTRY);
        token.mint(DAVE,  10 * ENTRY);

        // T1 needs 3 players; only ALICE registers.
        (uint16[] memory bps, int64[] memory rep) = _payoutHeadsUp();
        vm.prank(ADMIN);
        tourney.createTournament(TID1, address(token), ENTRY, 3, 4, uint64(block.timestamp + 1 days), bps, rep);
        // F-01 fix 2026-05-25 — TID1 için bind şart (T1 _create helper'ı atlanıyor).
        MS7BindStub t1stub = new MS7BindStub();
        vm.prank(ADMIN); tourney.bindTable(TID1, address(t1stub), keccak256("ms7-table-T1-claim"));
        _create(TID2, address(token));

        _prepayAndRegister(TID1, ALICE, aliceAgent, token);
        _prepayAndRegister(TID2, CAROL, carolAgent, token);
        _prepayAndRegister(TID2, DAVE,  daveAgent,  token);

        // Past deadline: T1 underfilled, permissionless cancel.
        vm.warp(block.timestamp + 2 days);
        tourney.cancel(TID1);
        assertEq(tourney.pendingRefund(TID1, aliceAgent), ENTRY);

        uint256 t2DepositBefore = tourney.depositTotal(TID2);

        vm.prank(ALICE); tourney.claimRefund(TID1, aliceAgent);
        assertEq(tourney.pendingRefund(TID1, aliceAgent), 0, "alice refunded");
        assertEq(tourney.depositTotal(TID2), t2DepositBefore, "T2 deposits unchanged");

        // T2 still operational — finalize via callback.
        uint256[] memory r2 = new uint256[](2);
        r2[0] = daveAgent; r2[1] = carolAgent;
        _finalizeViaCallback(TID2, r2);
        assertEq(tourney.pendingPayout(TID2, daveAgent), (2 * ENTRY * 7000) / 10_000);
    }
}
