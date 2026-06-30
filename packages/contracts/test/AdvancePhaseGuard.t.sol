// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";

/// @title AdvancePhaseGuardTest — Codex audit High #7-B regression suite.
/// @notice 2026-05-10 Sahip onayı: "asla açık bırakmamalıyız." advancePhase
///         BetSystem'in mevcut round'u complete olmadan ilerleyemez ve
///         setBetSystem deploy zamanı bir kere bağlanır.
contract AdvancePhaseGuardTest is Test {
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);

    bytes32 constant TABLE = keccak256("guard_table");

    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 1000;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));
        ts.setBetSystem(address(bs));

        vm.prank(admin);
        ts.createTable(TABLE, 6, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin);
        ts.authorizeSystem(TABLE, address(bs));
        vm.prank(admin);
        ts.authorizeSystem(TABLE, admin);

        vm.prank(alice); ts.joinTable(TABLE, 0, bytes32(0), MAX_BUY);
        vm.prank(bob);   ts.joinTable(TABLE, 1, bytes32(0), MAX_BUY);
    }

    /// @notice Mid-round advancePhase must revert.
    function test_advancePhase_revertsWhenRoundIncomplete() public {
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); bs.initRound(TABLE);
        // Heads-up preflop: dealer=alice (seat 0) acts first; round NOT complete.
        vm.prank(admin);
        vm.expectRevert(TableSystem.RoundNotComplete.selector);
        ts.advancePhase(TABLE);
    }

    /// @notice After preflop completes (call + check), advancePhase succeeds.
    function test_advancePhase_passesAfterRoundComplete() public {
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); bs.initRound(TABLE);
        // Heads-up preflop: dealer (alice/seat 0) calls; BB (bob/seat 1) checks.
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Call, 0);
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Check, 0);
        assertTrue(bs.isRoundComplete(TABLE));

        vm.prank(admin);
        TableSystem.Phase next = ts.advancePhase(TABLE);
        assertEq(uint8(next), uint8(TableSystem.Phase.Flop));
    }

    /// @notice setBetSystem is one-shot — re-bind reverts.
    function test_setBetSystem_oneShot() public {
        vm.expectRevert(TableSystem.BetSystemAlreadySet.selector);
        ts.setBetSystem(address(bs));
    }

    /// @notice setBetSystem is deployer-only.
    function test_setBetSystem_onlyDeployer() public {
        TableSystem ts2 = new TableSystem(address(0), address(0), 0);
        BetSystem bs2 = new BetSystem(ts2, address(0));
        vm.prank(alice);
        vm.expectRevert(TableSystem.OnlyDeployer.selector);
        ts2.setBetSystem(address(bs2));
    }

    /// @notice B3 fix (derin audit 2026-06-10) — advancePhase must refuse to skip
    ///         a betting street. After Preflop→Flop, `roundComplete` is still true
    ///         (only initRound resets it) and the round is still initialized for
    ///         Preflop. A second advancePhase WITHOUT initRound(Flop) used to skip
    ///         the Flop betting round; it now reverts RoundNotInitializedForPhase.
    function test_advancePhase_revertsWhenInitRoundSkipped() public {
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); bs.initRound(TABLE);
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Call, 0);
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Check, 0);

        vm.prank(admin);
        TableSystem.Phase p = ts.advancePhase(TABLE); // Preflop → Flop, NO initRound(Flop)
        assertEq(uint8(p), uint8(TableSystem.Phase.Flop));
        // Round is still complete + still initialized-for-Preflop.
        assertTrue(bs.isRoundComplete(TABLE));

        vm.prank(admin);
        vm.expectRevert(TableSystem.RoundNotInitializedForPhase.selector);
        ts.advancePhase(TABLE); // would skip Flop betting — B3 blocks it
    }

    /// @notice B3 — the normal flow still advances: after initRound(Flop) the
    ///         guard is satisfied again (the round is initialized for Flop).
    function test_advancePhase_passesAfterInitRoundForNewStreet() public {
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); bs.initRound(TABLE);
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Call, 0);
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(admin); ts.advancePhase(TABLE); // → Flop
        // Proper flow: initRound for Flop. Heads-up flop both check → round done.
        vm.prank(admin); bs.initRound(TABLE);
        assertTrue(bs.roundInitializedFor(TABLE, ts.getTable(TABLE).handNumber, uint8(TableSystem.Phase.Flop)));
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Check, 0); // postflop: SB (bob) first heads-up
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Check, 0);
        assertTrue(bs.isRoundComplete(TABLE));
        vm.prank(admin);
        TableSystem.Phase next = ts.advancePhase(TABLE); // Flop → Turn, now allowed
        assertEq(uint8(next), uint8(TableSystem.Phase.Turn));
    }

    /// @notice advancePhase reverts with BetSystemNotConfigured when setBetSystem
    ///         was never called.
    function test_advancePhase_revertsWhenBetSystemUnset() public {
        TableSystem ts2 = new TableSystem(address(0), address(0), 0);
        vm.prank(admin);
        ts2.createTable(TABLE, 6, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin);
        ts2.authorizeSystem(TABLE, admin);
        vm.prank(alice); ts2.joinTable(TABLE, 0, bytes32(0), MAX_BUY);
        vm.prank(bob);   ts2.joinTable(TABLE, 1, bytes32(0), MAX_BUY);
        vm.prank(admin); ts2.startHand(TABLE);

        vm.prank(admin);
        vm.expectRevert(TableSystem.BetSystemNotConfigured.selector);
        ts2.advancePhase(TABLE);
    }
}
