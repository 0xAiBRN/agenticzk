// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";

/// @title CommitRevealTest — MS-5 K2 commit-reveal MEV protection.
/// @notice Validates the on-chain state-machine of commit-reveal mode without
///         attempting to assert mempool-level secrecy (off-chain property).
///         Coverage:
///           - default-off mode: commit/reveal endpoints reject; act() works
///           - opt-in: act() reverts; commit+reveal succeeds
///           - hash-mismatch / wrong-committer / no-pending → typed reverts
///           - missed reveal → expireReveal defaults the action with same
///             slashing weight as expireAction (K5 streak shared)
contract CommitRevealTest is Test {
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address carol = address(0xCA201);

    bytes32 constant TID = keccak256("commit_reveal_table");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 2000;
    uint8   constant MAX_SEATS = 6;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));

        vm.prank(admin); ts.createTable(TID, MAX_SEATS, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin); ts.authorizeSystem(TID, address(bs));
        vm.prank(admin); ts.authorizeSystem(TID, admin);

        vm.prank(alice); ts.joinTable(TID, 0, bytes32(0), 1000);
        vm.prank(bob);   ts.joinTable(TID, 1, bytes32(0), 1000);
        vm.prank(carol); ts.joinTable(TID, 2, bytes32(0), 1000);
        // Finding-2/7 — `setCommitReveal` is now setup-only (handNumber == 0).
        // setUp stops before `startHand`; each test calls `_startHand()` (and,
        // for commit-reveal coverage, `_enableCommitReveal()` BEFORE it).
    }

    /// @dev Enable commit-reveal — must run before the hand starts (setup-only).
    function _enableCommitReveal() private {
        vm.prank(admin);
        bs.setCommitReveal(TID, true);
    }

    /// @dev Start the first hand + init the preflop round.
    function _startHand() private {
        vm.prank(admin); ts.startHand(TID);
        vm.prank(admin); bs.initRound(TID);
    }

    // --------------------------------------------------------- default off

    function test_default_actStillWorks() public {
        // Sanity: default-off, act() works as before. Alice (preflop currentActor
        // with BB=20 to call) folds.
        _startHand();
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Fold, 0);
        TableSystem.Seat memory s = ts.getSeat(TID, 0);
        assertTrue(s.folded, "alice folded via legacy act()");
    }

    function test_default_commitRejected() public {
        _startHand();
        bytes32 h = keccak256("anything");
        vm.prank(alice);
        vm.expectRevert(BetSystem.CommitRevealNotEnabled.selector);
        bs.commitAction(TID, h);
    }

    function test_default_revealRejected() public {
        _startHand();
        vm.prank(alice);
        vm.expectRevert(BetSystem.CommitRevealNotEnabled.selector);
        bs.revealAction(TID, BetSystem.Action.Fold, 0, bytes32(0));
    }

    // --------------------------------------------------------- opt-in path

    function test_enabled_actReverts() public {
        _enableCommitReveal();
        _startHand();
        vm.prank(alice);
        vm.expectRevert(BetSystem.CommitRevealRequired.selector);
        bs.act(TID, BetSystem.Action.Fold, 0);
    }

    function test_enabled_commitReveal_happyPath_fold() public {
        _enableCommitReveal();
        _startHand();

        TableSystem.Table memory t = ts.getTable(TID);
        bytes32 salt = keccak256("alice-secret-salt");
        bytes32 hash = bs.commitHashFor(
            TID, t.handNumber, alice, /*currentBet=*/ BB, BetSystem.Action.Fold, /*amount=*/ 0, salt
        );

        vm.prank(alice);
        bs.commitAction(TID, hash);
        assertEq(bs.pendingCommit(TID), hash, "commit stored");
        assertEq(bs.pendingCommitter(TID), alice, "committer recorded");
        assertGt(bs.commitDeadline(TID), 0, "deadline armed");

        // Reveal in the very next call (no warp needed).
        vm.prank(alice);
        bs.revealAction(TID, BetSystem.Action.Fold, 0, salt);

        // Pending slot cleared + alice folded + currentActor advanced.
        assertEq(bs.pendingCommit(TID), bytes32(0), "pending cleared");
        assertEq(bs.pendingCommitter(TID), address(0), "committer cleared");
        TableSystem.Seat memory aliceSeat = ts.getSeat(TID, 0);
        assertTrue(aliceSeat.folded, "alice folded via reveal");
        TableSystem.Table memory t2 = ts.getTable(TID);
        assertEq(t2.currentActor, 1, "actor advanced to bob");
    }

    function test_enabled_revealWithoutCommit_reverts() public {
        _enableCommitReveal();
        _startHand();
        vm.prank(alice);
        vm.expectRevert(BetSystem.NoCommitPending.selector);
        bs.revealAction(TID, BetSystem.Action.Fold, 0, bytes32(0));
    }

    function test_enabled_wrongSalt_reverts() public {
        _enableCommitReveal();
        _startHand();

        TableSystem.Table memory t = ts.getTable(TID);
        bytes32 goodSalt = keccak256("good");
        bytes32 hash = bs.commitHashFor(
            TID, t.handNumber, alice, BB, BetSystem.Action.Fold, 0, goodSalt
        );
        vm.prank(alice); bs.commitAction(TID, hash);

        // Reveal with a different salt → mismatch.
        vm.prank(alice);
        vm.expectRevert(BetSystem.CommitRevealMismatch.selector);
        bs.revealAction(TID, BetSystem.Action.Fold, 0, keccak256("bad-salt"));
    }

    function test_enabled_foreignCommitter_cannotOverwrite() public {
        _enableCommitReveal();
        _startHand();

        TableSystem.Table memory t = ts.getTable(TID);
        bytes32 hashA = bs.commitHashFor(
            TID, t.handNumber, alice, BB, BetSystem.Action.Fold, 0, bytes32("s1")
        );
        vm.prank(alice); bs.commitAction(TID, hashA);

        // bob tries to overwrite — but bob isn't currentActor anyway, so the
        // earlier `NotYourTurn` check fires first. Use a different angle:
        // alice can re-commit (same committer), foreign should fail at the
        // currentActor check before reaching CommitAlreadyPending.
        bytes32 hashAprime = bs.commitHashFor(
            TID, t.handNumber, alice, BB, BetSystem.Action.Check, 0, bytes32("s2")
        );
        vm.prank(alice); bs.commitAction(TID, hashAprime);
        assertEq(bs.pendingCommit(TID), hashAprime, "same committer can re-commit");

        // bob attempting commit → NotYourTurn (alice is still currentActor).
        vm.prank(bob);
        vm.expectRevert(BetSystem.NotYourTurn.selector);
        bs.commitAction(TID, bytes32("anything"));
    }

    // --------------------------------------------------------- expireReveal

    function test_enabled_expireReveal_betPending_folds() public {
        _enableCommitReveal();
        _startHand();

        TableSystem.Table memory t = ts.getTable(TID);
        bytes32 hash = bs.commitHashFor(
            TID, t.handNumber, alice, BB, BetSystem.Action.Fold, 0, bytes32("s")
        );
        vm.prank(alice); bs.commitAction(TID, hash);

        // Warp past REVEAL_TIMEOUT_BASE (60s) and expire.
        vm.warp(block.timestamp + 61);
        bs.expireReveal(TID);

        TableSystem.Seat memory aliceSeat = ts.getSeat(TID, 0);
        assertTrue(aliceSeat.folded, "alice auto-folded on missed reveal (bet pending)");
        assertEq(bs.pendingCommit(TID), bytes32(0), "pending cleared");
        TableSystem.Table memory t2 = ts.getTable(TID);
        assertEq(t2.currentActor, 1, "actor advanced");

        // K5 streak: first miss → counter incremented.
        assertEq(bs.consecutiveTimeouts(TID, 0), 1, "consecutiveTimeouts++");
    }

    function test_enabled_expireReveal_beforeDeadline_reverts() public {
        _enableCommitReveal();
        _startHand();

        TableSystem.Table memory t = ts.getTable(TID);
        bytes32 hash = bs.commitHashFor(
            TID, t.handNumber, alice, BB, BetSystem.Action.Fold, 0, bytes32("s")
        );
        vm.prank(alice); bs.commitAction(TID, hash);

        vm.expectRevert(BetSystem.RevealNotExpired.selector);
        bs.expireReveal(TID);
    }

    function test_enabled_expireReveal_noPending_reverts() public {
        _enableCommitReveal();
        _startHand();
        vm.expectRevert(BetSystem.NoCommitPending.selector);
        bs.expireReveal(TID);
    }
}
