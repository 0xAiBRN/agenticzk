// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {ReentrantToken, IReentrancyTarget} from "./mocks/adversarial/ReentrantToken.sol";
import {TransferFalseToken} from "./mocks/adversarial/TransferFalseToken.sol";

/// @dev Local stub used to drive finalize through the trust-minimized
///      callback path (admin-driven `finalize(uint256[])` was removed in the
///      2026-05-10 deep-audit refactor).
contract LocalBindStub {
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

/// @title MS2HardeningTest — adversarial harness for the 5 financial fixes
///        applied to TournamentOrchestrator in MS-2.
/// @notice One negative test per fix:
///         (1) Reentrancy via ERC-777-style hook: claim is single-shot, second
///             nested claim must revert NothingToClaim (CEI pull-over-push).
///         (2) Non-standard ERC-20 returning false: claimPayout must revert
///             TransferFailed instead of silently losing funds (SafeERC20).
///         (3) Sybil: same EOA cannot register two distinct agentIds in the
///             same tournament (OwnerAlreadyRegistered).
///         (4) Deposit aliasing: deposit credited to T1 cannot satisfy a
///             register call against T2 sharing the same orchestrator
///             (totalCommitted check).
///         (5) Running-phase cancel: admin can cancel a stalled tournament,
///             remaining registrants get refunds queued.
contract MS2HardeningTest is Test {
    MockIdentityRegistry internal identity;
    TournamentOrchestrator internal tourney;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);

    uint256 constant ENTRY = 1_000_000;          // 1 USDC (6 dec)
    bytes32 constant TID   = keccak256("ms2-hardening-001");
    bytes32 constant TID2  = keccak256("ms2-hardening-002");

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        vm.prank(ADMIN);
        tourney = new TournamentOrchestrator(
            address(identity), address(0), // identity / validationRegistry
            address(0),              // houseTreasury
            0, 0,                    // HOUSE / ORGANIZER BPS
            false, address(0),       // isPublicUsdcOnly / publicUsdcAddress
            address(0), 0,           // protocolRegistry / protocolVersion (gate disabled)
            false, address(0)        // freeMode / pointsRegistry
        );

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent = identity.registerFor(CAROL, "ipfs://carol");
    }

    function _defaultPayout() internal pure returns (uint16[] memory bps, int64[] memory rep) {
        bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000; // 70/30 (heads-up)
        rep = new int64[](2);
        rep[0] = 20; rep[1] = 0;
    }

    // -----------------------------------------------------------------
    // (1) Reentrancy via ERC-777-style transfer hook
    // -----------------------------------------------------------------
    function test_claimPayout_reentrancyAttempt_secondClaimReverts() public {
        ReentrantToken r = new ReentrantToken();
        r.mint(ALICE, 10 * ENTRY);
        r.mint(BOB,   10 * ENTRY);

        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        tourney.createTournament(TID, address(r), ENTRY, 2, 2, uint64(block.timestamp + 1 days), bps, rep);

        // Bind a local stub so finalize can route through the callback path.
        // bindTable must happen BEFORE the first register (TableBindAfterRegistration guard).
        LocalBindStub stub = new LocalBindStub();
        bytes32 tableId = keccak256("ms2-reentry-table");
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(stub), tableId);

        // Pre-pay path: ALICE/BOB transfer entry fee directly, then register.
        vm.prank(ALICE); r.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); tourney.register(TID, aliceAgent);
        vm.prank(BOB);   r.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID, bobAgent, ENTRY);
        vm.prank(BOB); tourney.register(TID, bobAgent);

        tourney.start(TID);

        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent;
        ranking[1] = bobAgent;
        stub.fireFinalize(address(tourney), TID, tableId, ranking);

        // Wire ALICE as attacker, target = orchestrator, callback = claimPayout(aliceAgent).
        // The hook fires once when the orchestrator transfers payout to ALICE.
        // It will attempt a nested claimPayout for the same agent — must revert
        // NothingToClaim because pendingPayout was zeroed BEFORE the transfer (CEI).
        r.setReentryConfig(ALICE, IReentrancyTarget(address(tourney)), TID, aliceAgent);

        uint256 aliceBefore = r.balanceOf(ALICE);
        vm.prank(ALICE);
        tourney.claimPayout(TID, aliceAgent);

        // The nested call must have failed (reentry attempted, returned false).
        assertTrue(r.reentryFired(),       "hook fired during transfer");
        // ALICE got paid exactly once — payout drained, no double-spend.
        uint256 expectedPayout = (ENTRY * 2 * 7000) / 10_000;
        assertEq(r.balanceOf(ALICE), aliceBefore + expectedPayout, "single payout only");
        assertEq(tourney.pendingPayout(TID, aliceAgent), 0, "pending payout zeroed");
    }

    // -----------------------------------------------------------------
    // (2) Non-standard ERC-20 returning false from transfer
    // -----------------------------------------------------------------
    function test_claimPayout_transferReturnsFalse_revertsTransferFailed() public {
        TransferFalseToken f = new TransferFalseToken();
        f.mint(ALICE, 10 * ENTRY);
        f.mint(BOB,   10 * ENTRY);

        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        tourney.createTournament(TID, address(f), ENTRY, 2, 2, uint64(block.timestamp + 1 days), bps, rep);

        // bindTable must happen BEFORE the first register (TableBindAfterRegistration guard).
        LocalBindStub stub2 = new LocalBindStub();
        bytes32 tableId2 = keccak256("ms2-transferfalse-table");
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(stub2), tableId2);

        vm.prank(ALICE); f.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); tourney.register(TID, aliceAgent);
        vm.prank(BOB);   f.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID, bobAgent, ENTRY);
        vm.prank(BOB); tourney.register(TID, bobAgent);

        tourney.start(TID);

        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent;
        ranking[1] = bobAgent;
        stub2.fireFinalize(address(tourney), TID, tableId2, ranking);

        // Arm the token to fail the next transfer — claimPayout must revert.
        f.setFailNext(true);
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.TransferFailed.selector);
        tourney.claimPayout(TID, aliceAgent);

        // pendingPayout was zeroed inside the function; the revert reverts the
        // entire tx, so storage rolls back. ALICE can retry once token behaves.
        assertGt(tourney.pendingPayout(TID, aliceAgent), 0, "claim rolled back, payout still owed");
    }

    // -----------------------------------------------------------------
    // (3) Sybil: same EOA, multiple agentIds, single tournament
    // -----------------------------------------------------------------
    function test_register_sameOwnerSecondAgentId_revertsOwnerAlreadyRegistered() public {
        // Mint a SECOND agentId to ALICE.
        uint256 aliceAgent2 = identity.registerFor(ALICE, "ipfs://alice-sock");

        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        vm.prank(ALICE); token.approve(address(tourney), type(uint256).max);

        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
        // F-01 fix 2026-05-25 — register guard'ı geçmek için bind şart.
        LocalBindStub _bs = new LocalBindStub();
        vm.prank(ADMIN); tourney.bindTable(TID, address(_bs), keccak256("ms2-same-owner-second"));

        // First registration succeeds.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); tourney.register(TID, aliceAgent);
        assertTrue(tourney.isOwnerRegistered(TID, ALICE), "owner flagged after first register");

        // Second registration with a DIFFERENT agentId — same EOA — must revert.
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.OwnerAlreadyRegistered.selector);
        tourney.register(TID, aliceAgent2);
    }

    // -----------------------------------------------------------------
    // (4) Deposit aliasing across concurrent tournaments
    // -----------------------------------------------------------------
    function test_register_depositAliasing_T2RegisterFailsWithoutOwnDeposit() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);

        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        tourney.createTournament(TID,  address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
        vm.prank(ADMIN);
        tourney.createTournament(TID2, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
        // F-01 fix 2026-05-25 — register guard her tournament için.
        LocalBindStub _bs1 = new LocalBindStub();
        LocalBindStub _bs2 = new LocalBindStub();
        vm.prank(ADMIN); tourney.bindTable(TID,  address(_bs1), keccak256("ms2-aliasing-t1"));
        vm.prank(ADMIN); tourney.bindTable(TID2, address(_bs2), keccak256("ms2-aliasing-t2"));

        // ALICE pre-pays into the orchestrator and registers for T1.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); tourney.register(TID, aliceAgent);
        assertEq(tourney.totalCommitted(), ENTRY, "T1 deposit fully committed");

        // H2 (HIGH-01 fix, 2026-05-06) — BOB tries to register for T2
        // WITHOUT his own pre-pay. The orchestrator balance is `ENTRY`
        // (from T1) but ALICE's pendingDeposit slot owns it, so BOB's
        // ledger lookup against `pendingDeposit[T2][BOB][bobAgent]`
        // returns 0 → register reverts PrepayMissing. T1's deposit did
        // NOT satisfy T2's register requirement; the depositor-bound
        // ledger additionally guarantees BOB cannot spend ALICE's slot.
        vm.prank(BOB);
        vm.expectRevert(TournamentOrchestrator.PrepayMissing.selector);
        tourney.register(TID2, bobAgent);

        // Now BOB pre-pays for T2 properly; register succeeds, T1's deposit
        // stays earmarked, totals add up cleanly.
        vm.prank(BOB); token.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID2, bobAgent, ENTRY);
        vm.prank(BOB); tourney.register(TID2, bobAgent);
        assertEq(tourney.totalCommitted(), 2 * ENTRY, "two tournaments, two committed deposits");
        assertEq(tourney.depositTotal(TID),  ENTRY, "T1 isolated");
        assertEq(tourney.depositTotal(TID2), ENTRY, "T2 isolated");
    }

    // -----------------------------------------------------------------
    // (5) Permissionless cancel — 2026-05-10 deep-audit refactor.
    // -----------------------------------------------------------------
    // `cancelRunning` was removed (stalled hands resolve via MS-1 force-fold +
    // decrypt-expiry + trust-minimized finalize-callback). `cancel` is now
    // permissionless and only valid Past-deadline + underfilled.
    function test_cancel_permissionless_underfilledAfterDeadline_fullRefund() public {
        MockERC20 token = new MockERC20();
        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);

        (uint16[] memory bps, int64[] memory rep) = _defaultPayout();
        vm.prank(ADMIN);
        tourney.createTournament(TID, address(token), ENTRY, 3, 4, uint64(block.timestamp + 1 days), bps, rep);
        // F-01 fix 2026-05-25 — register guard'ı geçmek için bind şart.
        LocalBindStub _bs = new LocalBindStub();
        vm.prank(ADMIN); tourney.bindTable(TID, address(_bs), keccak256("ms2-cancel-test"));

        // Only ALICE + BOB register; minPlayers = 3 → underfilled.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); tourney.register(TID, aliceAgent);
        vm.prank(BOB); token.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID, bobAgent, ENTRY);
        vm.prank(BOB); tourney.register(TID, bobAgent);

        // Before deadline: cancel reverts.
        vm.expectRevert(TournamentOrchestrator.CancelNotAllowed.selector);
        tourney.cancel(TID);

        // Past deadline + underfilled: permissionless cancel works.
        vm.warp(block.timestamp + 2 days);
        vm.prank(CAROL); // random observer
        tourney.cancel(TID);

        (, , , , , , TournamentOrchestrator.Phase ph, ) = tourney.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Cancelled), "phase=Cancelled");

        // Each registrant has FULL entry fee queued (rake never moved).
        assertEq(tourney.pendingRefund(TID, aliceAgent), ENTRY, "alice refund queued");
        assertEq(tourney.pendingRefund(TID, bobAgent),   ENTRY, "bob refund queued");

        uint256 aliceBefore = token.balanceOf(ALICE);
        vm.prank(ALICE); tourney.claimRefund(TID, aliceAgent);
        assertEq(token.balanceOf(ALICE), aliceBefore + ENTRY, "alice received full refund");
    }
}
