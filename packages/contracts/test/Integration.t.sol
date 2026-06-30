// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {ShowdownSystem} from "../src/systems/ShowdownSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title IntegrationTest — end-to-end smoke: TableSystem + BetSystem + ShowdownSystem
/// @dev
///   Two flavors of test:
///   (A) "mock bet" tests walk a hand through join → startHand → fake bets via direct
///       `adjustChips` + `addHandContribution` calls. Exists primarily to exercise the
///       TableSystem authorization pattern and to show the pot-settlement surface.
///   (B) "real flow" tests wire a live BetSystem into TableSystem and drive each round
///       through actual Fold / Check / Call / Raise actions — this is the flow that
///       tournament-runner will use in production.
contract IntegrationTest is Test {
    TableSystem ts;
    ShowdownSystem sd;
    BetSystem bs;

    address admin = address(0xA);
    address betMock = address(0xBEEF); // stand-in for BetSystem (authorized mutator, used in mock tests)
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address carol = address(0xCA201);
    address dave  = address(0xDA7E);

    bytes32 constant TABLE = keccak256("integration_table");

    // Card helpers (mirror HandEval encoding: id = suit*13 + rank, rank 0=2..12=A)
    uint8 constant C = 0; uint8 constant D = 1; uint8 constant H = 2; uint8 constant S = 3;
    uint8 constant FIVE = 3; uint8 constant SIX = 4; uint8 constant EIGHT = 6;
    uint8 constant TEN = 8; uint8 constant QUEEN = 10; uint8 constant KING = 11; uint8 constant ACE = 12;
    uint8 constant DEUCE = 0;

    function _card(uint8 rank, uint8 suit) internal pure returns (uint8) {
        return suit * 13 + rank;
    }

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        sd = new ShowdownSystem();
        bs = new BetSystem(ts, address(0));
        // 2026-05-10 — High #7-B advancePhase guard. Bu fixture (A) bypass +
        // (B) real-flow karışıyor; bypass testleri BetSystem state'ini init
        // etmediği için guard'ı her zaman true dönen mock'a bağlıyoruz.
        // Real-flow testleri yine gerçek `bs` üzerinden act() yapar; guard'ın
        // gerçek-bağlanmış davranışı `AdvancePhaseGuard.t.sol` regression
        // suite'inde ayrıca doğrulanır.
        ts.setBetSystem(address(new MockBetSystem()));

        vm.prank(admin);
        ts.createTable(TABLE, 6, 10, 20, 200, 2000);
        // Authorize both the mock mutator (for legacy mock tests) and the live BetSystem.
        vm.prank(admin);
        ts.authorizeSystem(TABLE, betMock);
        vm.prank(admin);
        ts.authorizeSystem(TABLE, address(bs));
        // F-01 — test contract acts as an authorized system for direct startHand.
        vm.prank(admin);
        ts.authorizeSystem(TABLE, address(this));

        vm.prank(alice);  ts.joinTable(TABLE, 0, bytes32(0), 1000);
        vm.prank(bob);    ts.joinTable(TABLE, 1, bytes32(0), 1000);
        vm.prank(carol);  ts.joinTable(TABLE, 2, bytes32(0), 1000);
        vm.prank(dave);   ts.joinTable(TABLE, 3, bytes32(0), 1000);
    }

    /// @notice Full hand: all 4 players ante up equally, river shows A-A vs K-K vs Q-Q vs J-J.
    ///         Showdown pays AA all the pot. Chips applied to TableSystem.
    function test_endToEndHand_uniformBet() public {
        vm.startPrank(betMock);
        ts.startHand(TABLE);

        // Skip through phases — in reality BetSystem would drive this after each round.
        // We fake "every player bet 100 total" by calling adjustChips + addHandContribution.
        uint256 totalBet = 100;
        for (uint8 s = 0; s < 4; s++) {
            // Already posted blinds in startHand; top up to 100 total contribution.
            TableSystem.Seat memory seat = ts.getSeat(TABLE, s);
            uint256 remaining = totalBet - seat.handContribution;
            ts.adjustChips(TABLE, s, -int256(remaining));
            ts.addHandContribution(TABLE, s, remaining);
        }

        ts.advancePhase(TABLE); // Flop
        ts.advancePhase(TABLE); // Turn
        ts.advancePhase(TABLE); // River
        ts.advancePhase(TABLE); // Showdown

        vm.stopPrank();

        // Build showdown inputs from TableSystem state
        uint8[2][] memory holes = new uint8[2][](4);
        holes[0] = [_card(ACE, C),   _card(ACE, D)];   // alice
        holes[1] = [_card(KING, C),  _card(KING, D)];  // bob
        holes[2] = [_card(QUEEN, C), _card(QUEEN, D)]; // carol
        holes[3] = [_card(DEUCE, C), _card(DEUCE, D)]; // dave (weakest)

        uint8[5] memory community;
        community[0] = _card(FIVE, H);
        community[1] = _card(EIGHT, D);
        community[2] = _card(SIX, S);
        community[3] = _card(TEN, C);
        community[4] = _card(DEUCE, H);
        // Note: dave's DEUCE + DEUCE on board → trips deuces

        uint256[] memory contributions = new uint256[](4);
        bool[] memory folded = new bool[](4);
        for (uint8 s = 0; s < 4; s++) {
            contributions[s] = ts.getSeat(TABLE, s).handContribution;
            folded[s] = ts.getSeat(TABLE, s).folded;
        }

        (uint256[] memory payouts,) = sd.resolveSinglePot(holes, community, contributions, folded);

        // Dave wins with trips deuces (2s over AA pair, KK pair, QQ pair)
        assertGt(payouts[3], 0);
        assertEq(payouts[0], 0);
        assertEq(payouts[1], 0);
        assertEq(payouts[2], 0);
        assertEq(payouts[3], 400); // total pot = 4 * 100

        // Apply payouts to TableSystem (settle)
        vm.startPrank(betMock);
        for (uint8 s = 0; s < 4; s++) {
            if (payouts[s] > 0) {
                ts.adjustChips(TABLE, s, int256(payouts[s]));
            }
        }
        ts.markSettled(TABLE, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE);
        vm.stopPrank();

        // Final chip accounting: alice/bob/carol lost 100, dave gained 300 (net of his 100 contribution)
        assertEq(ts.getSeat(TABLE, 0).chips, 900);
        assertEq(ts.getSeat(TABLE, 1).chips, 900);
        assertEq(ts.getSeat(TABLE, 2).chips, 900);
        assertEq(ts.getSeat(TABLE, 3).chips, 1300);

        // Invariant: chips conserved
        uint256 totalChips =
            ts.getSeat(TABLE, 0).chips +
            ts.getSeat(TABLE, 1).chips +
            ts.getSeat(TABLE, 2).chips +
            ts.getSeat(TABLE, 3).chips;
        assertEq(totalChips, 4000); // 4 players × 1000 initial buy-in
    }

    /// @notice Hand where Alice folds, Bob goes all-in, Carol calls, Dave folds.
    ///         Demonstrates side-pot scenario via contributions[] encoding.
    function test_endToEndHand_sidePotScenario() public {
        vm.startPrank(betMock);
        ts.startHand(TABLE);

        // Alice folds preflop — keeps blind contribution (she posted something as SB/BB)
        ts.setSeatFlag(TABLE, 0, TableSystem.SeatFlag.Folded, true);
        // Dave folds
        ts.setSeatFlag(TABLE, 3, TableSystem.SeatFlag.Folded, true);
        // Bob all-in 500 (has 1000 starting, contribute 500)
        {
            TableSystem.Seat memory bobSeat = ts.getSeat(TABLE, 1);
            uint256 pay = 500 - bobSeat.handContribution;
            ts.adjustChips(TABLE, 1, -int256(pay));
            ts.addHandContribution(TABLE, 1, pay);
            ts.setSeatFlag(TABLE, 1, TableSystem.SeatFlag.AllIn, true);
        }
        // Carol calls 500
        {
            TableSystem.Seat memory carolSeat = ts.getSeat(TABLE, 2);
            uint256 pay = 500 - carolSeat.handContribution;
            ts.adjustChips(TABLE, 2, -int256(pay));
            ts.addHandContribution(TABLE, 2, pay);
        }

        ts.advancePhase(TABLE); // Flop
        ts.advancePhase(TABLE); // Turn
        ts.advancePhase(TABLE); // River
        ts.advancePhase(TABLE); // Showdown
        vm.stopPrank();

        uint8[2][] memory holes = new uint8[2][](4);
        holes[0] = [_card(DEUCE, C), _card(DEUCE, D)]; // folded, any
        holes[1] = [_card(ACE, C),   _card(ACE, D)];   // bob AA
        holes[2] = [_card(KING, C),  _card(KING, D)];  // carol KK
        holes[3] = [_card(QUEEN, C), _card(QUEEN, D)]; // folded

        uint8[5] memory community;
        community[0] = _card(FIVE, H);
        community[1] = _card(EIGHT, D);
        community[2] = _card(SIX, S);
        community[3] = _card(TEN, C);
        community[4] = _card(EIGHT, H);
        // board has 8-pair, doesn't help anyone's pocket rank

        uint256[] memory contributions = new uint256[](4);
        bool[] memory folded = new bool[](4);
        for (uint8 s = 0; s < 4; s++) {
            contributions[s] = ts.getSeat(TABLE, s).handContribution;
            folded[s] = ts.getSeat(TABLE, s).folded;
        }

        (uint256[] memory payouts,) = sd.resolveSidePots(holes, community, contributions, folded);

        // Bob AA > Carol KK → Bob wins total pot
        assertEq(payouts[0], 0);
        assertEq(payouts[2], 0);
        assertEq(payouts[3], 0);
        assertGt(payouts[1], contributions[1]); // net gain

        uint256 total = payouts[0] + payouts[1] + payouts[2] + payouts[3];
        uint256 totalContrib = contributions[0] + contributions[1] + contributions[2] + contributions[3];
        assertEq(total, totalContrib);
    }

    // ---------------------------------------------------------------
    // (B) Real flow tests — BetSystem drives actual betting rounds
    // ---------------------------------------------------------------

    /// @dev Small helper: build showdown inputs from TableSystem state.
    function _snapshotState()
        internal
        view
        returns (uint256[] memory contributions, bool[] memory folded)
    {
        contributions = new uint256[](4);
        folded = new bool[](4);
        for (uint8 s = 0; s < 4; s++) {
            contributions[s] = ts.getSeat(TABLE, s).handContribution;
            folded[s] = ts.getSeat(TABLE, s).folded;
        }
    }

    /// @notice 4-player hand driven by BetSystem end-to-end.
    ///         Preflop: everyone calls BB, BB checks option. Flop/Turn/River: check-around.
    ///         Showdown: board trips-2s gives dave (pocket 22) the pot over AA/KK/QQ.
    ///
    /// Seat layout after setUp (4 players, seats 0-3, max=6):
    ///   - dealerButton → seat 0 (alice)
    ///   - SB seat 1 (bob, posts 10)
    ///   - BB seat 2 (carol, posts 20)
    ///   - UTG / first actor seat 3 (dave)
    function test_e2eBet_uniformCallCheckAround() public {
        ts.startHand(TABLE); // F-01 — test contract is the authorized caller
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)

        // Preflop action order: dave → alice → bob → carol
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Call, 0);   // call 20
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Call, 0);   // call 20
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Call, 0);   // SB → 20, pays 10 more
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Check, 0);  // BB option: check

        assertTrue(bs.getRound(TABLE).roundComplete, "preflop should complete");

        // Flop
        ts.advancePhase(TABLE); // F-01 — test contract is authorized
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)
        // Postflop order: bob → carol → dave → alice (first eligible left of dealer)
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Check, 0);
        assertTrue(bs.getRound(TABLE).roundComplete, "flop should complete");

        // Turn
        ts.advancePhase(TABLE); // F-01 — test contract is authorized
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Check, 0);

        // River
        ts.advancePhase(TABLE); // F-01 — test contract is authorized
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Check, 0);

        ts.advancePhase(TABLE); // F-01 — test contract is authorized // → Showdown

        // Contribution sanity: each paid 20 (BB), total pot 80.
        for (uint8 s = 0; s < 4; s++) {
            assertEq(ts.getSeat(TABLE, s).handContribution, 20);
            assertEq(ts.getSeat(TABLE, s).chips, 980);
        }

        uint8[2][] memory holes = new uint8[2][](4);
        holes[0] = [_card(ACE, C),   _card(ACE, D)];   // alice pair of AA
        holes[1] = [_card(KING, C),  _card(KING, D)];  // bob KK
        holes[2] = [_card(QUEEN, C), _card(QUEEN, D)]; // carol QQ
        holes[3] = [_card(DEUCE, C), _card(DEUCE, D)]; // dave trips w/ board 2

        uint8[5] memory community;
        community[0] = _card(FIVE,  H);
        community[1] = _card(EIGHT, D);
        community[2] = _card(SIX,   S);
        community[3] = _card(TEN,   C);
        community[4] = _card(DEUCE, H); // gives dave trips 2s

        (uint256[] memory contributions, bool[] memory folded) = _snapshotState();
        (uint256[] memory payouts, ) = sd.resolveSinglePot(holes, community, contributions, folded);

        assertEq(payouts[0], 0);
        assertEq(payouts[1], 0);
        assertEq(payouts[2], 0);
        assertEq(payouts[3], 80);

        // F-01 — test contract is the authorized caller for the settle path.
        for (uint8 s = 0; s < 4; s++) {
            if (payouts[s] > 0) ts.adjustChips(TABLE, s, int256(payouts[s]));
        }
        ts.markSettled(TABLE, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE);

        assertEq(ts.getSeat(TABLE, 0).chips, 980);
        assertEq(ts.getSeat(TABLE, 1).chips, 980);
        assertEq(ts.getSeat(TABLE, 2).chips, 980);
        assertEq(ts.getSeat(TABLE, 3).chips, 1060);
        assertEq(
            ts.getSeat(TABLE, 0).chips + ts.getSeat(TABLE, 1).chips +
            ts.getSeat(TABLE, 2).chips + ts.getSeat(TABLE, 3).chips,
            4000
        );
    }

    /// @notice Real flow: preflop raise causes two folds, then a raise battle postflop.
    ///         Carol (AA) beats Dave (KK) — board brick.
    function test_e2eBet_preflopRaiseThenFolds() public {
        ts.startHand(TABLE); // F-01 — test contract is the authorized caller
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)

        // Preflop: dave UTG raises 60 total (increment 40, >= minRaise=20).
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Raise, 60);
        // alice folds (loses nothing — dealer, no blind).
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Fold, 0);
        // bob folds (keeps SB 10 contributed).
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Fold, 0);
        // carol BB already has 20; calls by paying 40 more → contrib 60.
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Call, 0);

        assertTrue(bs.getRound(TABLE).roundComplete);
        assertEq(ts.getSeat(TABLE, 2).handContribution, 60);
        assertEq(ts.getSeat(TABLE, 3).handContribution, 60);

        // Flop
        ts.advancePhase(TABLE); // F-01 — test contract is authorized
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)
        // Postflop first eligible from dealer=0: 1 bob folded, 2 carol ok.
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Raise, 100); // opens the flop
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Call, 0);
        assertTrue(bs.getRound(TABLE).roundComplete);

        // Turn: both check
        ts.advancePhase(TABLE); // F-01 — test contract is authorized
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Check, 0);

        // River: both check
        ts.advancePhase(TABLE); // F-01 — test contract is authorized
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Check, 0);
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Check, 0);

        ts.advancePhase(TABLE); // F-01 — test contract is authorized // → Showdown

        // Contribution accounting: alice 0 (folded pre-blind), bob 10 (SB), carol 160, dave 160.
        assertEq(ts.getSeat(TABLE, 0).handContribution, 0);
        assertEq(ts.getSeat(TABLE, 1).handContribution, 10);
        assertEq(ts.getSeat(TABLE, 2).handContribution, 160);
        assertEq(ts.getSeat(TABLE, 3).handContribution, 160);
        assertTrue(ts.getSeat(TABLE, 0).folded);
        assertTrue(ts.getSeat(TABLE, 1).folded);

        uint8[2][] memory holes = new uint8[2][](4);
        holes[0] = [_card(DEUCE, C), _card(DEUCE, D)]; // folded (irrelevant)
        holes[1] = [_card(DEUCE, H), _card(DEUCE, S)]; // folded (irrelevant)
        holes[2] = [_card(ACE,   C), _card(ACE,   D)]; // carol AA
        holes[3] = [_card(KING,  C), _card(KING,  D)]; // dave KK

        // Use a board with no pair and no connectors for AA/KK (distinct ranks, no straight).
        uint8[5] memory community;
        community[0] = _card(DEUCE, H);
        community[1] = _card(FIVE,  D);
        community[2] = _card(SIX,   S);
        community[3] = _card(EIGHT, C);
        community[4] = _card(TEN,   H);

        (uint256[] memory contributions, bool[] memory folded) = _snapshotState();
        (uint256[] memory payouts, ) = sd.resolveSidePots(holes, community, contributions, folded);

        // Carol wins everything: pot = 0 + 10 + 160 + 160 = 330.
        assertEq(payouts[0], 0);
        assertEq(payouts[1], 0);
        assertEq(payouts[2], 330);
        assertEq(payouts[3], 0);

        // F-01 — test contract is the authorized caller for the settle path.
        for (uint8 s = 0; s < 4; s++) {
            if (payouts[s] > 0) ts.adjustChips(TABLE, s, int256(payouts[s]));
        }
        ts.markSettled(TABLE, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE);

        assertEq(ts.getSeat(TABLE, 0).chips, 1000); // never paid
        assertEq(ts.getSeat(TABLE, 1).chips, 990);  // lost SB
        assertEq(ts.getSeat(TABLE, 2).chips, 1170); // 840 + 330
        assertEq(ts.getSeat(TABLE, 3).chips, 840);  // 1000 - 160
        assertEq(
            ts.getSeat(TABLE, 0).chips + ts.getSeat(TABLE, 1).chips +
            ts.getSeat(TABLE, 2).chips + ts.getSeat(TABLE, 3).chips,
            4000
        );
    }

    /// @notice Real flow with a true side pot: dave short-stacked, shoves all-in preflop,
    ///         alice re-raises past him, bob+carol fold. Dave wins main pot (AA > KK),
    ///         alice scoops the side.
    function test_e2eBet_allInWithSidePot() public {
        // Reseat dave with a 300-chip stack. (setUp left phase in WaitingForPlayers.)
        vm.prank(dave); ts.leaveTable(TABLE);
        vm.prank(dave); ts.joinTable(TABLE, 3, bytes32(0), 300);

        ts.startHand(TABLE); // F-01 — test contract is the authorized caller
        bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)

        // Preflop: dave shoves to 300 (all-in). Increment 280 -> v1 minRaise = 280.
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Raise, 300);
        assertTrue(ts.getSeat(TABLE, 3).allIn, "dave should be all-in");
        assertEq(ts.getSeat(TABLE, 3).chips, 0);

        // alice re-raises to 600 (isolates). Increment 300 >= classical minRaise 280.
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Raise, 600);
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Fold, 0);
        vm.prank(carol); bs.act(TABLE, BetSystem.Action.Fold, 0);

        assertTrue(bs.getRound(TABLE).roundComplete);

        // Flop/Turn/River: alice is the sole non-folded non-all-in player, so
        // there is no opponent left to bet against. 2026-06-04 — initRound now
        // opens each post-flop street ALREADY complete (all-in run-out / check-
        // down) instead of stalling on a phantom check. The hand simply runs
        // out to showdown; contributions are unchanged (a check moves 0 chips).
        for (uint256 i = 0; i < 3; i++) {
            ts.advancePhase(TABLE); // F-01 — test contract is authorized
            bs.initRound(TABLE); // Finding-2 — initRound via authorized system (test contract)
            assertTrue(
                bs.getRound(TABLE).roundComplete,
                "all-in run-out auto-completes each street (no phantom action)"
            );
            assertEq(ts.getTable(TABLE).currentActor, type(uint8).max, "no actor on an auto-completed street");
        }

        ts.advancePhase(TABLE); // F-01 — test contract is authorized // → Showdown

        assertEq(ts.getSeat(TABLE, 0).handContribution, 600);
        assertEq(ts.getSeat(TABLE, 1).handContribution, 10);
        assertEq(ts.getSeat(TABLE, 2).handContribution, 20);
        assertEq(ts.getSeat(TABLE, 3).handContribution, 300);

        uint8[2][] memory holes = new uint8[2][](4);
        holes[0] = [_card(KING,  C), _card(KING,  D)]; // alice KK
        holes[1] = [_card(DEUCE, C), _card(DEUCE, D)]; // bob folded
        holes[2] = [_card(DEUCE, H), _card(DEUCE, S)]; // carol folded
        holes[3] = [_card(ACE,   C), _card(ACE,   D)]; // dave AA (all-in)

        uint8[5] memory community;
        community[0] = _card(FIVE,  H);
        community[1] = _card(SIX,   D);
        community[2] = _card(EIGHT, S);
        community[3] = _card(TEN,   C);
        community[4] = _card(QUEEN, H);

        (uint256[] memory contributions, bool[] memory folded) = _snapshotState();
        (uint256[] memory payouts, ) = sd.resolveSidePots(holes, community, contributions, folded);

        // Tier 1 @ 300: pot = min(600,300)+min(10,300)+min(20,300)+min(300,300) = 300+10+20+300 = 630
        //   Eligible non-folded with contrib>=300: dave, alice. Dave AA > alice KK. Dave 630.
        // Tier 2 @ 600: additional = 300 (alice's 300 over 300). Eligible: alice alone. Alice 300.
        assertEq(payouts[0], 300);
        assertEq(payouts[1], 0);
        assertEq(payouts[2], 0);
        assertEq(payouts[3], 630);

        // Sum of payouts equals total contributions.
        uint256 totalPot = contributions[0] + contributions[1] + contributions[2] + contributions[3];
        assertEq(payouts[0] + payouts[1] + payouts[2] + payouts[3], totalPot);
        assertEq(totalPot, 930);

        // F-01 — test contract is the authorized caller for the settle path.
        for (uint8 s = 0; s < 4; s++) {
            if (payouts[s] > 0) ts.adjustChips(TABLE, s, int256(payouts[s]));
        }
        ts.markSettled(TABLE, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE);

        assertEq(ts.getSeat(TABLE, 0).chips, 700);  // 500 + 200
        assertEq(ts.getSeat(TABLE, 1).chips, 990);  // lost SB
        assertEq(ts.getSeat(TABLE, 2).chips, 980);  // lost BB
        assertEq(ts.getSeat(TABLE, 3).chips, 630);  // all-in + main pot win
        // Conservation: 3×1000 + 300 = 3300 (dave short-stacked)
        assertEq(
            ts.getSeat(TABLE, 0).chips + ts.getSeat(TABLE, 1).chips +
            ts.getSeat(TABLE, 2).chips + ts.getSeat(TABLE, 3).chips,
            3300
        );
    }
}
