// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {MockReputationRegistry} from "../src/mocks/MockReputationRegistry.sol";

/// @title ReputationRegistryWiringTest — MS-5 K5 on-chain registry wiring.
/// @notice Verifies that BetSystem propagates `ReputationDelta` events into
///         a real on-chain `recordDelta` call when wired with a non-zero
///         registry address — and that the legacy event-only path still
///         works when the registry is unset (Faz 1 backward compatibility).
///
///         DecryptSystem follows the identical pattern; one focused test on
///         BetSystem's `expireAction` path covers the helper's behaviour.
contract ReputationRegistryWiringTest is Test {
    TableSystem ts;
    BetSystem bs;
    MockReputationRegistry repu;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address carol = address(0xCA201);

    bytes32 constant TID = keccak256("repu_table");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 2000;
    uint8   constant MAX_SEATS = 6;

    function setUp() public {
        repu = new MockReputationRegistry();
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(repu));

        vm.prank(admin);
        ts.createTable(TID, MAX_SEATS, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin); ts.authorizeSystem(TID, address(bs));
        vm.prank(admin); ts.authorizeSystem(TID, admin);

        _join(alice, 0, 1000);
        _join(bob,   1, 1000);
        _join(carol, 2, 1000);

        vm.prank(admin);
        ts.startHand(TID);
        vm.prank(admin);
        bs.initRound(TID);
    }

    function _join(address player, uint8 seat, uint256 stack) private {
        vm.prank(player);
        ts.joinTable(TID, seat, bytes32(0), stack);
    }

    /// @notice Single timeout → single -10 entry under "action-timeout" tag.
    function test_expireAction_writesDeltaToRegistry() public {
        // Pre-state: empty log.
        assertEq(repu.entryCount(), 0, "registry should start empty");

        // Alice is currentActor preflop with bet pending → expireAction folds.
        vm.warp(block.timestamp + 61);
        bs.expireAction(TID);

        // Mock registry must have one entry: alice, -10, action-timeout.
        assertEq(repu.entryCount(), 1, "exactly one delta written");
        MockReputationRegistry.DeltaEntry memory e = repu.entryAt(0);
        assertEq(e.agent, alice, "delta target is alice");
        assertEq(e.delta, int64(-10), "delta is -10");
        assertEq(e.reasonTag, bs.REPUTATION_REASON_ACTION_TIMEOUT(), "reason tag");
        assertEq(e.sender, address(bs), "sender is BetSystem");

        // Cumulative accumulator mirrors the entry.
        assertEq(repu.cumulativeDelta(alice), int128(-10), "cumulative delta -10");
    }

    /// @notice Sanity: a BetSystem deployed with address(0) registry skips the
    ///         on-chain write entirely (no entries logged anywhere). Confirms
    ///         the legacy event-only mode is preserved when MS-5 K5 is not
    ///         opted into.
    function test_zeroRegistry_skipsOnChainWrite() public {
        BetSystem bareBs = new BetSystem(ts, address(0));
        // Wire bare BetSystem onto a fresh table so it can drive a hand.
        bytes32 tid2 = keccak256("bare-table");
        vm.prank(admin); ts.createTable(tid2, MAX_SEATS, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin); ts.authorizeSystem(tid2, address(bareBs));
        vm.prank(admin); ts.authorizeSystem(tid2, admin);
        vm.prank(alice); ts.joinTable(tid2, 0, bytes32(0), 1000);
        vm.prank(bob);   ts.joinTable(tid2, 1, bytes32(0), 1000);
        vm.prank(carol); ts.joinTable(tid2, 2, bytes32(0), 1000);
        vm.prank(admin); ts.startHand(tid2);
        vm.prank(admin); bareBs.initRound(tid2);

        uint256 beforeEntries = repu.entryCount();

        vm.warp(block.timestamp + 61);
        bareBs.expireAction(tid2);

        // bareBs.reputationRegistry == address(0) → no write. The shared
        // mock registry must be untouched.
        assertEq(repu.entryCount(), beforeEntries, "zero-registry path must skip recordDelta");
    }
}
