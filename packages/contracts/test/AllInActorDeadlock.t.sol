// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";

/// @title AllInActorDeadlock — regression for the heads-up SB-all-in brick.
/// @notice 2026-06-04. A short stack that posts its last chips as the small
///         blind goes all-in (TableSystem `_postBlind`: chips hit zero ⇒
///         allIn). `startHand` nonetheless names that seat `currentActor`
///         (heads-up dealer acts first preflop). Before the fix, `initRound`
///         armed an action deadline on that all-in seat, and EVERY rail
///         reverted on it:
///           - commitAction        -> AlreadyFoldedOrAllIn
///           - expireAction/Reveal  -> NoCurrentActor
///         so no transaction from any party could advance the table — a pure
///         contract-level brick that no runner could rescue. Because a
///         tournament naturally funnels to heads-up with a short stack, this
///         made `TournamentFinalized` effectively unreachable (proven live:
///         smoke-v2-realfix-2026-06-04 Hand 4, on-chain currentActor=0 allIn).
///
///         The fix in `BetSystem.initRound` restores the invariant
///         "open round ⇒ currentActor is actionable": it advances the queued
///         actor past all-in/folded seats and, when a single actor remains who
///         already matched the high bet, ends the round straight to showdown
///         (an all-in confrontation / postflop check-down) instead of stalling
///         on a phantom option.
///
///         The fixture wires the REAL BetSystem as the table's bet system so
///         `advancePhase`'s round-complete guard and postflop transitions
///         exercise production logic end-to-end.
contract AllInActorDeadlockTest is Test {
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE); // seat 0 — dealer/SB in heads-up
    address bob   = address(0xB0B);   // seat 1 — BB in heads-up
    address carol = address(0xCA201); // seat 2

    bytes32 constant TID = keccak256("allin_actor_table");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MINBUY = BB * 10; // createTable floor (200)
    uint8   constant MAX = 6;
    uint8   constant NONE = type(uint8).max;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));
        ts.setBetSystem(address(bs)); // real round-complete guard for advancePhase
        vm.prank(admin);
        ts.createTable(TID, MAX, SB, BB, MINBUY, 100000);
        vm.prank(admin);
        ts.authorizeSystem(TID, address(bs));
        vm.prank(admin);
        ts.authorizeSystem(TID, admin); // admin drives startHand/advancePhase + adjustChips
    }

    /// @dev Seat a player whose stack equals `finalChips`. A real short stack is
    ///      produced by chip loss mid-tournament, not at join time (the buy-in
    ///      floor forbids tiny buy-ins), so we join at the floor and then
    ///      `adjustChips` down — exactly the on-chain shape that triggers a
    ///      blind-all-in late in a tournament.
    function _join(address who, uint8 seat, uint256 finalChips) internal {
        uint256 buyIn = finalChips >= MINBUY ? finalChips : MINBUY;
        vm.prank(who);
        ts.joinTable(TID, seat, bytes32(0), buyIn);
        if (finalChips < buyIn) {
            vm.prank(admin);
            ts.adjustChips(TID, seat, -int256(buyIn - finalChips));
        }
    }

    function _startPreflop() internal {
        vm.prank(admin);
        ts.startHand(TID);
        vm.prank(admin);
        bs.initRound(TID);
    }

    function _actor() internal view returns (uint8) {
        return ts.getTable(TID).currentActor;
    }

    function _seat(uint8 i) internal view returns (TableSystem.Seat memory) {
        return ts.getSeat(TID, i);
    }

    // ── 1) THE regression: heads-up SB-all-in must not brick ─────────────────
    function test_headsUpSbAllIn_doesNotBrick() public {
        _join(alice, 0, SB);   // exactly the small blind -> posts SB all-in
        _join(bob, 1, 1000);
        _startPreflop();

        assertTrue(_seat(0).allIn, "alice all-in from SB");
        assertEq(_seat(1).currentBet, BB, "bob (BB) matched the high bet");

        BetSystem.RoundState memory r = bs.getRound(TID);
        // bob already matched the high bet and alice is all-in -> no live
        // decision -> the round ends to showdown rather than stalling.
        assertTrue(r.roundComplete, "round auto-completes (no brick)");
        assertEq(_actor(), NONE, "currentActor cleared, not stuck on all-in seat");
        assertEq(bs.actionDeadline(TID), 0, "no deadline armed on an all-in seat");
    }

    // ── 2) Sole actionable still OWES a call -> stays open + is expirable ──────
    function test_soleActionableOwesCall_staysOpen_andExpirable() public {
        _join(alice, 0, 1000); // dealer/SB, deep — the lone actionable seat
        _join(bob, 1, BB);     // BB exactly -> posts BB all-in
        _startPreflop();

        assertTrue(_seat(1).allIn, "bob all-in from BB");
        BetSystem.RoundState memory r = bs.getRound(TID);
        assertFalse(r.roundComplete, "alice still owes the call -> open");

        uint8 a = _actor();
        assertEq(a, 0, "actor is the actionable SB (alice), not the all-in BB");
        TableSystem.Seat memory s = _seat(a);
        assertTrue(s.inHand && !s.folded && !s.allIn, "open-round actor is actionable");

        // Liveness rail must work on the (correctly) actionable actor.
        vm.warp(block.timestamp + 61);
        bs.expireAction(TID); // must NOT revert (pre-fix it never reached here)
        BetSystem.RoundState memory r2 = bs.getRound(TID);
        assertTrue(r2.roundComplete, "expire defaulted alice -> sole survivor -> hand ends");
    }

    // ── 3) Normal heads-up: no premature completion, deadline armed ──────────
    function test_normalHeadsUp_opensNormally() public {
        _join(alice, 0, 1000);
        _join(bob, 1, 1000);
        _startPreflop();

        BetSystem.RoundState memory r = bs.getRound(TID);
        assertFalse(r.roundComplete, "normal hand stays open for live play");
        assertEq(_actor(), 0, "SB (alice) acts first preflop heads-up");
        assertGt(bs.actionDeadline(TID), 0, "deadline armed for the actionable actor");
    }

    // ── 4) Postflop check-down: sole actionable vs all-ins -> auto-complete ───
    function test_postflopSoleActionable_checkDownAutoCompletes() public {
        _join(alice, 0, 1000); // dealer / UTG — the only deep stack
        _join(bob, 1, SB);     // SB seat, chips==SB -> posts SB all-in
        _join(carol, 2, BB);   // BB seat, chips==BB -> posts BB all-in
        _startPreflop();

        // 3-handed: dealer=0, SB=1, BB=2, firstActor=UTG=0 (alice).
        assertTrue(_seat(1).allIn && _seat(2).allIn, "both blinds all-in");
        assertEq(_actor(), 0, "alice (UTG) to act - owes the call");

        // alice calls the BB; she is the only actionable seat -> preflop done.
        vm.prank(alice);
        bs.act(TID, BetSystem.Action.Call, 0);
        assertTrue(bs.getRound(TID).roundComplete, "preflop completes once lone actor matched");

        // Advance to the flop and open the new betting round.
        vm.prank(admin);
        ts.advancePhase(TID);
        assertEq(uint8(ts.getTable(TID).phase), uint8(TableSystem.Phase.Flop), "now on the flop");
        vm.prank(admin);
        bs.initRound(TID);

        // Flop: alice is the only non-all-in seat and owes nothing (currentBet
        // 0 == r.currentBet 0). No opponent left to bet against -> check-down.
        BetSystem.RoundState memory rf = bs.getRound(TID);
        assertTrue(rf.roundComplete, "flop check-down auto-completes (no phantom option)");
        assertEq(_actor(), NONE, "no actor armed on an auto-completed street");
        assertEq(bs.actionDeadline(TID), 0, "no deadline armed on a check-down street");
    }

    // ── 5) Invariant sweep: an OPEN round never points at a non-actionable seat
    function test_openRoundActorAlwaysActionable_headsUpVariants() public {
        // Variant A: SB all-in, BB deep (round completes — covered by test 1).
        // Variant B: SB deep, BB all-in for less than a full BB (partial blind):
        //   the high bet is still BB; alice owes a real call -> stays open with
        //   an actionable actor.
        _join(alice, 0, 1000);
        _join(bob, 1, SB - 1); // can't even cover the SB-sized stack -> all-in for < BB
        _startPreflop();

        assertTrue(_seat(1).allIn, "bob all-in posting a partial blind");
        BetSystem.RoundState memory r = bs.getRound(TID);
        if (!r.roundComplete) {
            uint8 a = _actor();
            assertTrue(a != NONE, "open round must have an actor");
            TableSystem.Seat memory s = _seat(a);
            assertTrue(
                s.inHand && !s.folded && !s.allIn,
                "open-round currentActor must be actionable (the invariant)"
            );
        }
    }
}
