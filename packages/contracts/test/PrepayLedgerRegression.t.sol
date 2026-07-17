// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MinimalTableSystemStub} from "./helpers/MinimalTableSystemStub.sol";

/// @title PrepayLedgerRegression — H2 (HIGH-01) fix regression suite.
/// @notice Asserts the depositor-bound ledger semantics added 2026-05-06
///         in response to Codex's HIGH-01 finding (free-balance prepay
///         could be cannibalized by a third-party register). The new
///         `pendingDeposit[tournamentId][depositor][agentId]` slot makes
///         each prepay traceable to its depositor; register can only spend
///         the slot owned by msg.sender for the agentId being registered.
contract PrepayLedgerRegressionTest is Test {
    TournamentOrchestrator internal tourney;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);

    bytes32 constant TID  = keccak256("prepay-ledger-tournament");
    uint256 constant ENTRY = 1_000_000;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        tourney  = new TournamentOrchestrator(
            address(identity),
            address(0),                  // validationRegistry
            address(0),                  // houseTreasury
            0, 0,                        // HOUSE / ORGANIZER BPS
            false, address(0),           // isPublicUsdcOnly / publicUsdcAddress
            address(0), 0,               // protocolRegistry / protocolVersion (gate disabled)
            false, address(0)            // freeMode / pointsRegistry
        );

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");

        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);

        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        vm.prank(ADMIN);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
        // F-01 fix 2026-05-25 — register guard'ı geçmek için table bind şart.
        MinimalTableSystemStub stub = new MinimalTableSystemStub();
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(stub), keccak256("prepay-ledger-test-table"));
    }

    // ------------------------------------------------------------------
    // Front-run: A's transfer cannot be consumed by B's register
    // ------------------------------------------------------------------

    function test_aliceTransfer_bobRegister_revertsPrepayMissing() public {
        // ALICE moves USDC into the orchestrator (direct transfer pattern,
        // legacy Arc Bug 1 mitigation). BOB attempts to register without
        // depositing — pendingDeposit[TID][BOB][bobAgent] is 0 → revert.
        vm.prank(ALICE);
        token.transfer(address(tourney), ENTRY);

        vm.prank(BOB);
        vm.expectRevert(TournamentOrchestrator.PrepayMissing.selector);
        tourney.register(TID, bobAgent);
    }

    function test_aliceTransfer_bobDepositForOwn_succeeds() public {
        // ALICE's transfer is "loose" until SOMEONE accounts for it via
        // depositFor. BOB cannot reach into ALICE's wallet, but he CAN
        // grab a sliver of the orchestrator's free balance for HIS own
        // agentId — this is the documented residual front-run risk.
        // The test pins that semantics so future refactors do not silently
        // close it (or open it further).
        vm.prank(ALICE);
        token.transfer(address(tourney), ENTRY);

        // BOB credits his own slot with ALICE's loose transfer.
        vm.prank(BOB);
        tourney.depositFor(TID, bobAgent, ENTRY);

        assertEq(tourney.pendingDeposit(TID, BOB, bobAgent), ENTRY);
        assertEq(tourney.pendingDeposit(TID, ALICE, aliceAgent), 0);

        // BOB can now register (legitimately, from his slot).
        vm.prank(BOB);
        tourney.register(TID, bobAgent);
        assertTrue(tourney.isRegistered(TID, bobAgent));

        // ALICE can NO LONGER recover via depositFor (free balance drained
        // — orchestrator balance is exactly _totalCommitted now).
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.DepositInsufficient.selector);
        tourney.depositFor(TID, aliceAgent, ENTRY);

        // She also cannot withdraw (her slot was never funded).
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.NothingToWithdraw.selector);
        tourney.withdrawPendingDeposit(TID, aliceAgent);
    }

    // ------------------------------------------------------------------
    // Withdraw: depositor can pull back unconsumed funds at any phase.
    // ------------------------------------------------------------------

    function test_withdrawPendingDeposit_returnsFundsToDepositor() public {
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);

        uint256 balBefore = token.balanceOf(ALICE);
        vm.prank(ALICE);
        tourney.withdrawPendingDeposit(TID, aliceAgent);

        assertEq(token.balanceOf(ALICE), balBefore + ENTRY, "alice got funds back");
        assertEq(tourney.pendingDeposit(TID, ALICE, aliceAgent), 0, "slot drained");
        assertEq(tourney.totalCommitted(), 0, "no obligation");
    }

    function test_withdrawPendingDeposit_emptySlot_reverts() public {
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.NothingToWithdraw.selector);
        tourney.withdrawPendingDeposit(TID, aliceAgent);
    }

    // ------------------------------------------------------------------
    // depositFor must move enough free balance — partial transfer reverts.
    // ------------------------------------------------------------------

    function test_depositFor_withoutEnoughTransfer_reverts() public {
        // Half-payment: ALICE only transfers ENTRY/2 but tries to claim ENTRY.
        vm.prank(ALICE);
        token.transfer(address(tourney), ENTRY / 2);

        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.DepositInsufficient.selector);
        tourney.depositFor(TID, aliceAgent, ENTRY);
    }

    function test_depositFor_zeroAmount_reverts() public {
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.DepositAmountZero.selector);
        tourney.depositFor(TID, aliceAgent, 0);
    }

    // ------------------------------------------------------------------
    // Cross-tournament isolation: depositing for T1 cannot be drained by
    // a register against T2 — proven by orchestrator's _totalCommitted
    // accounting.
    // ------------------------------------------------------------------

    function test_depositFor_T1_doesNotSatisfyT2Register() public {
        bytes32 TID2 = keccak256("second-tournament");
        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        vm.prank(ADMIN);
        tourney.createTournament(TID2, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
        // F-01 fix 2026-05-25 — TID2 için de bind şart.
        MinimalTableSystemStub stub2 = new MinimalTableSystemStub();
        vm.prank(ADMIN);
        tourney.bindTable(TID2, address(stub2), keccak256("prepay-ledger-test-t2"));

        // ALICE deposits into T1.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);

        // BOB tries to register for T2 — his pendingDeposit[T2][BOB][bobAgent]
        // is 0; the orchestrator balance is ENTRY but it's earmarked for
        // ALICE's T1 slot. Register reverts PrepayMissing.
        vm.prank(BOB);
        vm.expectRevert(TournamentOrchestrator.PrepayMissing.selector);
        tourney.register(TID2, bobAgent);

        // BOB cannot even depositFor T2 because the free balance is 0.
        vm.prank(BOB);
        vm.expectRevert(TournamentOrchestrator.DepositInsufficient.selector);
        tourney.depositFor(TID2, bobAgent, ENTRY);

        // Once BOB transfers his own funds, T2 register works cleanly,
        // T1's deposit stays earmarked for ALICE.
        vm.prank(BOB); token.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID2, bobAgent, ENTRY);
        vm.prank(BOB); tourney.register(TID2, bobAgent);

        assertEq(tourney.totalCommitted(), 2 * ENTRY, "T1 + T2 obligations");
        assertEq(tourney.pendingDeposit(TID,  ALICE, aliceAgent), ENTRY, "T1 slot intact");
        assertEq(tourney.pendingDeposit(TID2, BOB,   bobAgent),   0,     "T2 slot consumed by register");
    }

    // ------------------------------------------------------------------
    // depositFor wrong phase: must be Registering.
    // ------------------------------------------------------------------

    function test_depositFor_wrongPhase_reverts() public {
        // Move tournament to Running by registering minPlayers.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); tourney.register(TID, aliceAgent);
        vm.prank(BOB);   token.transfer(address(tourney), ENTRY);
        vm.prank(BOB);   tourney.depositFor(TID, bobAgent, ENTRY);
        vm.prank(BOB);   tourney.register(TID, bobAgent);
        vm.prank(ADMIN); tourney.start(TID);

        // After start, depositFor reverts WrongPhase.
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.WrongPhase.selector);
        tourney.depositFor(TID, aliceAgent, ENTRY);
    }
}
