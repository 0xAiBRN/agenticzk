// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";

/// @title F1MultiTokenInvariantTest — audit 2026-05-08 fix coverage.
/// @notice Pre-F1 the orchestrator tracked obligations as a single uint256
///         `_totalCommitted`. With concurrent CHIP + USDC tournaments the
///         deposit-aliasing check (currentBalance >= _totalCommitted + amount)
///         could allow a CHIP balance to satisfy a USDC commitment because
///         the contract only summed across tokens. F1 split the storage into
///         `_totalCommittedByToken[IERC20]`. These tests lock in the correct
///         per-token isolation.
contract F1MultiTokenInvariantTest is Test {
    MockIdentityRegistry internal identity;
    TournamentOrchestrator internal tourney;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    bytes32 internal constant TID_A = bytes32(uint256(0xA1));
    bytes32 internal constant TID_B = bytes32(uint256(0xB1));
    uint256 internal constant ENTRY = 1 ether;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        vm.prank(ADMIN);
        tourney = new TournamentOrchestrator(
            address(identity),
            address(0),  // validationRegistry
            address(0),  // houseTreasury
            0,           // HOUSE_RAKE_BPS
            0,           // ORGANIZER_RAKE_BPS
            false,       // isPublicUsdcOnly
            address(0),  // publicUsdcAddress
            address(0),  // protocolRegistry (gate disabled)
            0,           // protocolVersion
            false,       // freeMode
            address(0)   // pointsRegistry
        );
        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent = identity.registerFor(BOB, "ipfs://bob");
    }

    function _payouts() internal pure returns (uint16[] memory bps, int64[] memory rep) {
        bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        rep = new int64[](2);
        rep[0] = 20; rep[1] = 0;
    }

    function _create(bytes32 tid, address token) internal {
        (uint16[] memory bps, int64[] memory rep) = _payouts();
        vm.prank(ADMIN);
        tourney.createTournament(
            tid, token, ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), // registrationDeadline
            bps, rep
        );
    }

    /// @notice CHIP deposit must NOT satisfy a USDC commitment. Pre-F1 the
    ///         orchestrator's currentBalance check summed across both tokens;
    ///         this test would have passed with cross-token aliasing then,
    ///         and now the second `depositFor` correctly reverts because
    ///         the USDC slot has zero free headroom.
    function test_depositFor_chipBalanceCannotCoverUsdcCommitment() public {
        MockERC20 chip = new MockERC20();
        MockERC20 usdc = new MockERC20();
        chip.mint(ALICE, 10 * ENTRY);
        // ALICE has zero USDC.

        _create(TID_A, address(chip));
        _create(TID_B, address(usdc));

        // Legitimate CHIP deposit on T_A (rakeToken/legacy view tracks chip).
        vm.prank(ALICE); chip.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID_A, aliceAgent, ENTRY);

        // Per-token bookkeeping: CHIP committed, USDC empty.
        assertEq(tourney.totalCommittedByToken(IERC20(address(chip))), ENTRY, "chip committed");
        assertEq(tourney.totalCommittedByToken(IERC20(address(usdc))), 0, "usdc empty");

        // ALICE has no USDC → depositFor on T_B must revert. Pre-F1 a buggy
        // implementation that summed across tokens could see the CHIP balance
        // as "free" headroom and let this through. Post-F1 it must fail.
        vm.expectRevert();
        vm.prank(ALICE); tourney.depositFor(TID_B, aliceAgent, ENTRY);
    }

    /// @notice Two tournaments using DIFFERENT tokens both succeed
    ///         independently. Per-token committed totals stay isolated.
    function test_perToken_isolation_chipAndUsdcConcurrent() public {
        MockERC20 chip = new MockERC20();
        MockERC20 usdc = new MockERC20();
        chip.mint(ALICE, 10 * ENTRY);
        usdc.mint(BOB, 10 * ENTRY);

        _create(TID_A, address(chip));
        _create(TID_B, address(usdc));

        vm.prank(ALICE); chip.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID_A, aliceAgent, ENTRY);

        vm.prank(BOB); usdc.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID_B, bobAgent, ENTRY);

        assertEq(tourney.totalCommittedByToken(IERC20(address(chip))), ENTRY, "chip committed");
        assertEq(tourney.totalCommittedByToken(IERC20(address(usdc))), ENTRY, "usdc committed");
        assertEq(tourney.depositTotal(TID_A), ENTRY, "T_A balance correct");
        assertEq(tourney.depositTotal(TID_B), ENTRY, "T_B balance correct");
    }

    /// @notice Withdrawing a deposit drops the per-token committed total
    ///         only for that token; cross-token totals are untouched.
    function test_withdrawPendingDeposit_perTokenAccountingDecrement() public {
        MockERC20 chip = new MockERC20();
        MockERC20 usdc = new MockERC20();
        chip.mint(ALICE, 10 * ENTRY);
        usdc.mint(BOB, 10 * ENTRY);

        _create(TID_A, address(chip));
        _create(TID_B, address(usdc));

        vm.prank(ALICE); chip.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID_A, aliceAgent, ENTRY);
        vm.prank(BOB); usdc.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID_B, bobAgent, ENTRY);

        // Withdraw chip side; usdc side untouched.
        vm.prank(ALICE); tourney.withdrawPendingDeposit(TID_A, aliceAgent);

        assertEq(tourney.totalCommittedByToken(IERC20(address(chip))), 0, "chip drained");
        assertEq(tourney.totalCommittedByToken(IERC20(address(usdc))), ENTRY, "usdc untouched");
    }
}
