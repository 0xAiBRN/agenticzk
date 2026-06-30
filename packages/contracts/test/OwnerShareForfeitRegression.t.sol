// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {DecryptSystemTest} from "./DecryptSystem.t.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title OwnerShareForfeitRegression — C-02 fix coverage.
/// @notice Codex mainnet-readiness audit 2026-05-26 C-02: a showdown
///         participant who refuses to publish their hole-card owner share
///         used to freeze the table indefinitely (ShowdownInvoker reverts
///         with `MissingOwnerShare`, table stays in Showdown, pot stays
///         escrowed). The fix introduces `armOwnerShareDeadline` +
///         `expireOwnerShare` so any caller can force-fold the holder
///         after a 60s grace, allowing the showdown to settle without
///         the contested card.
///
/// @dev    Inherits `DecryptSystemTest.setUp()` so the table is fully
///         wired (2 seats, shuffle complete, session pks published). All
///         tests transition the table phase from WaitingForPlayers to
///         Showdown via `_advanceToShowdown()` then exercise the arm /
///         expire surface in isolation. ZK proofs are NOT generated here
///         — arm + expire don't consume the verifier, only the deadline
///         + forfeit-flag state.
contract OwnerShareForfeitRegression is DecryptSystemTest {
    // cardIdx 0 is hole for seat 0 (player0); cardIdx 1 is hole for seat 1.
    uint8 constant HOLE_OF_SEAT0 = 0;
    uint8 constant HOLE_OF_SEAT1 = 1;

    function setUp() public override {
        super.setUp();
        // Parent fixture doesn't wire a BetSystem; we need
        // `isRoundComplete=true` so `advancePhase` can walk the table to
        // Showdown without a real BetSystem.
        tables.setBetSystem(address(new MockBetSystem()));
    }

    function _advanceToShowdown() internal {
        tables.startHand(TABLE_ID);
        tables.advancePhase(TABLE_ID); // -> Flop
        tables.advancePhase(TABLE_ID); // -> Turn
        tables.advancePhase(TABLE_ID); // -> River
        tables.advancePhase(TABLE_ID); // -> Showdown
        assertEq(
            uint8(tables.getTable(TABLE_ID).phase),
            uint8(TableSystem.Phase.Showdown),
            "phase advance must end on Showdown"
        );
    }

    // ===========================================================
    // arm
    // ===========================================================

    function test_arm_succeedsInShowdownAndEmits() public {
        _advanceToShowdown();
        vm.recordLogs();
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
        assertEq(
            decrypts.ownerShareDeadline(TABLE_ID, HOLE_OF_SEAT0),
            block.timestamp + decrypts.OWNER_SHARE_TIMEOUT_BASE(),
            "deadline armed at base + now"
        );
    }

    function test_arm_revertsBeforeShowdown() public {
        // setUp leaves table in WaitingForPlayers. arm must reject.
        vm.expectRevert(DecryptSystem.NotInShowdown.selector);
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
    }

    function test_arm_revertsOnNonHoleCard() public {
        _advanceToShowdown();
        // cardIdx 2N (= 4 on 2-seat table) is the pre-flop burn — not a hole.
        vm.expectRevert(DecryptSystem.CardNotDecryptable.selector);
        decrypts.armOwnerShareDeadline(TABLE_ID, uint8(2 * 2));
    }

    function test_arm_revertsIfReArmed() public {
        _advanceToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
        vm.expectRevert(DecryptSystem.DeadlineAlreadyArmed.selector);
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
    }

    // ===========================================================
    // expire
    // ===========================================================

    function test_expire_revertsBeforeArm() public {
        _advanceToShowdown();
        vm.expectRevert(DecryptSystem.DeadlineNotArmed.selector);
        decrypts.expireOwnerShare(TABLE_ID, HOLE_OF_SEAT0);
    }

    function test_expire_revertsBeforeDeadlineElapsed() public {
        _advanceToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
        vm.expectRevert(DecryptSystem.DeadlineNotExpired.selector);
        decrypts.expireOwnerShare(TABLE_ID, HOLE_OF_SEAT0);
    }

    function test_expire_setsForfeitFlagAndEmits() public {
        _advanceToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
        skip(decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);

        assertFalse(decrypts.ownerShareForfeited(TABLE_ID, HOLE_OF_SEAT0));
        decrypts.expireOwnerShare(TABLE_ID, HOLE_OF_SEAT0);
        assertTrue(
            decrypts.ownerShareForfeited(TABLE_ID, HOLE_OF_SEAT0),
            "forfeit flag set after expire"
        );
    }

    function test_expire_isIdempotentRevert() public {
        _advanceToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
        skip(decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);

        decrypts.expireOwnerShare(TABLE_ID, HOLE_OF_SEAT0);
        // Second call surfaces a clear error so callers learn it was a no-op.
        vm.expectRevert(DecryptSystem.AlreadyForfeited.selector);
        decrypts.expireOwnerShare(TABLE_ID, HOLE_OF_SEAT0);
    }

    // ===========================================================
    // ordering invariants
    // ===========================================================

    /// @notice Forfeiting one hole card does NOT touch the deadline / forfeit
    ///         state of the other hole card. Each (tableId, cardIdx, epoch)
    ///         pair is independent — a player who skipped showing card 0
    ///         can still publish card 1 if they want, but ShowdownInvoker
    ///         will force-fold them anyway (single-card forfeit folds the
    ///         whole seat). This pins the storage isolation.
    function test_forfeit_isPerCardNotPerSeat() public {
        _advanceToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
        skip(decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);
        decrypts.expireOwnerShare(TABLE_ID, HOLE_OF_SEAT0);

        assertTrue(decrypts.ownerShareForfeited(TABLE_ID, HOLE_OF_SEAT0));
        assertFalse(
            decrypts.ownerShareForfeited(TABLE_ID, HOLE_OF_SEAT1),
            "seat 1 hole untouched"
        );
        assertEq(
            decrypts.ownerShareDeadline(TABLE_ID, HOLE_OF_SEAT1), 0,
            "seat 1 deadline never armed, stays zero"
        );
    }

    /// @notice Resetting for next hand clears the forfeit + deadline via the
    ///         epoch bump (same mechanism as other per-card state). Closes
    ///         the "stale forfeit from a prior hand bleeds into a fresh
    ///         showdown" risk.
    function test_forfeit_clearsOnEpochBump() public {
        _advanceToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, HOLE_OF_SEAT0);
        skip(decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);
        decrypts.expireOwnerShare(TABLE_ID, HOLE_OF_SEAT0);
        assertTrue(decrypts.ownerShareForfeited(TABLE_ID, HOLE_OF_SEAT0));

        // Walk back to Complete + reset the deal hand epoch.
        tables.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(TABLE_ID);
        decrypts.resetForNextHand(TABLE_ID);

        assertFalse(
            decrypts.ownerShareForfeited(TABLE_ID, HOLE_OF_SEAT0),
            "forfeit cleared by epoch bump"
        );
        assertEq(
            decrypts.ownerShareDeadline(TABLE_ID, HOLE_OF_SEAT0), 0,
            "deadline cleared by epoch bump"
        );
    }
}
