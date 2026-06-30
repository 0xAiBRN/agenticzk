// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ShowdownSystem} from "../src/systems/ShowdownSystem.sol";

/// @title ShowdownSystemTest - single pot + side pot showdown resolution tests
/// @dev Card encoding matches HandEval: id = suit*13 + rank, rank 0=2..12=A, suit 0..3.
contract ShowdownSystemTest is Test {
    ShowdownSystem showdown;

    // Rank / suit constants
    uint8 constant DEUCE = 0;
    uint8 constant THREE = 1;
    uint8 constant FOUR  = 2;
    uint8 constant FIVE  = 3;
    uint8 constant SIX   = 4;
    uint8 constant SEVEN = 5;
    uint8 constant EIGHT = 6;
    uint8 constant NINE  = 7;
    uint8 constant TEN   = 8;
    uint8 constant JACK  = 9;
    uint8 constant QUEEN = 10;
    uint8 constant KING  = 11;
    uint8 constant ACE   = 12;
    uint8 constant C = 0;
    uint8 constant D = 1;
    uint8 constant H = 2;
    uint8 constant S = 3;

    function setUp() public {
        showdown = new ShowdownSystem();
    }

    function card(uint8 rank, uint8 suit) internal pure returns (uint8) {
        return suit * 13 + rank;
    }

    function _community() internal pure returns (uint8[5] memory c) {
        // Board: 2♥ 5♥ 6♠ 8♦ T♣ — ranks {0, 3, 4, 6, 8} with no two consecutive pairs that
        // could combine with common hole cards (44/77/99/JJ/QQ/KK/AA/23) to create unwanted
        // straights or two-pair. No pocket pair improves to trips either.
        c[0] = card(DEUCE, H);
        c[1] = card(FIVE, H);
        c[2] = card(SIX, S);
        c[3] = card(EIGHT, D);
        c[4] = card(TEN, C);
    }

    // ---------------------------------------------------------------
    // Single pot (no side pots)
    // ---------------------------------------------------------------

    function test_singlePot_soleWinner() public view {
        // 2 players, same contribution. P0 has AA, P1 has KK. P0 wins.
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 100;
        contrib[1] = 100;
        bool[] memory folded = new bool[](2);

        (uint256[] memory payouts,) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        assertEq(payouts[0], 200);
        assertEq(payouts[1], 0);
    }

    function test_singlePot_splitOnTie() public view {
        // Both players hold 77 — tie, split 200/2 = 100 each.
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(SEVEN, C), card(SEVEN, D)];
        hole[1] = [card(SEVEN, H), card(SEVEN, S)];
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 100;
        contrib[1] = 100;
        bool[] memory folded = new bool[](2);

        (uint256[] memory payouts,) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        assertEq(payouts[0], 100);
        assertEq(payouts[1], 100);
    }

    function test_singlePot_dustGoesToFirstWinner() public view {
        // Odd pot, 3-way tie → dust to first winner index.
        // Construct: all three get same hand quality via community pairs.
        // Community: 5♥ 8♦ J♣ Q♠ 2♥. Give all three players 44 (different suits).
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(FOUR, C), card(FOUR, D)];
        hole[1] = [card(NINE, C), card(NINE, D)]; // P1: 99, strongest pair
        hole[2] = [card(NINE, H), card(NINE, S)]; // P2: also 99, tie with P1
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 101;
        contrib[1] = 101;
        contrib[2] = 101;
        bool[] memory folded = new bool[](3);

        (uint256[] memory payouts,) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        // Total pot = 303. P0 loses. P1 and P2 tie. Share = 151, dust = 1 goes to P1.
        assertEq(payouts[0], 0);
        assertEq(payouts[1], 152); // share 151 + dust 1
        assertEq(payouts[2], 151);
    }

    function test_singlePot_foldedGetsNothing() public view {
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(ACE, C), card(ACE, D)];    // Strongest but folded
        hole[1] = [card(KING, C), card(KING, D)];
        hole[2] = [card(DEUCE, C), card(THREE, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 100;
        contrib[1] = 100;
        contrib[2] = 100;
        bool[] memory folded = new bool[](3);
        folded[0] = true;

        (uint256[] memory payouts,) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        assertEq(payouts[0], 0);      // folded — contributes 100 but wins nothing
        assertEq(payouts[1], 300);    // wins total pot
        assertEq(payouts[2], 0);
    }

    function test_singlePot_allButOneFolded_winsAll() public view {
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(DEUCE, C), card(THREE, D)];
        hole[2] = [card(FOUR, C), card(FIVE, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 50;
        contrib[1] = 50;
        contrib[2] = 50;
        bool[] memory folded = new bool[](3);
        folded[0] = true;
        folded[2] = true;

        (uint256[] memory payouts,) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        assertEq(payouts[1], 150); // sole active wins all regardless of hand strength
    }

    // ---------------------------------------------------------------
    // Revert paths
    // ---------------------------------------------------------------

    function test_revert_zeroPlayers() public {
        uint8[2][] memory hole = new uint8[2][](0);
        uint256[] memory contrib = new uint256[](0);
        bool[] memory folded = new bool[](0);
        vm.expectRevert(ShowdownSystem.ZeroPlayers.selector);
        showdown.resolveSinglePot(hole, _community(), contrib, folded);
    }

    function test_revert_lengthMismatch() public {
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](3);
        bool[] memory folded = new bool[](2);
        vm.expectRevert(ShowdownSystem.LengthMismatch.selector);
        showdown.resolveSinglePot(hole, _community(), contrib, folded);
    }

    function test_revert_allFolded() public {
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 100;
        contrib[1] = 100;
        bool[] memory folded = new bool[](2);
        folded[0] = true;
        folded[1] = true;
        vm.expectRevert(ShowdownSystem.AllPlayersFolded.selector);
        showdown.resolveSinglePot(hole, _community(), contrib, folded);
    }

    // ---------------------------------------------------------------
    // Side pots
    // ---------------------------------------------------------------

    function test_sidePot_shortStackWinsMainOnly() public view {
        // P0 all-in 50 with AA (best hand), P1 bets 200 with KK, P2 calls 200 with QQ.
        // Contributions: [50, 200, 200].
        // Main pot (cap 50): 50*3 = 150. Eligible: all three. P0 wins (best hand) = 150.
        // Side pot (cap 200): (200-50)*2 = 300. Eligible: P1, P2. P1 wins (KK > QQ) = 300.
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        hole[2] = [card(QUEEN, C), card(QUEEN, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 50;
        contrib[1] = 200;
        contrib[2] = 200;
        bool[] memory folded = new bool[](3);

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 150);
        assertEq(payouts[1], 300);
        assertEq(payouts[2], 0);
    }

    function test_sidePot_shortStackLoses_mainGoesToNext() public view {
        // P0 all-in 50 with 72o (trash), P1 bets 200 with AA, P2 calls 200 with KK.
        // Main: 150, winner P1 (AA is best). Side: 300, winner P1.
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(SEVEN, C), card(DEUCE, D)];
        hole[1] = [card(ACE, C), card(ACE, D)];
        hole[2] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 50;
        contrib[1] = 200;
        contrib[2] = 200;
        bool[] memory folded = new bool[](3);

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 0);
        assertEq(payouts[1], 450); // main 150 + side 300
        assertEq(payouts[2], 0);
    }

    function test_sidePot_threeTierStack() public view {
        // Three different all-in amounts: P0=20, P1=60, P2=120, P3=120.
        // Hands: P0=AA, P1=KK, P2=QQ, P3=JJ (strictly ranked).
        // Main pot (cap 20): 20*4 = 80. Eligible all 4. P0 wins AA = 80.
        // Second tier (cap 60): (60-20)*3 = 120. Eligible P1,P2,P3. P1 wins KK = 120.
        // Third tier (cap 120): (120-60)*2 = 120. Eligible P2,P3. P2 wins QQ = 120.
        uint8[2][] memory hole = new uint8[2][](4);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        hole[2] = [card(QUEEN, C), card(QUEEN, D)];
        hole[3] = [card(JACK, D), card(JACK, S)]; // J♣ is on board, use J♦ + J♠
        uint256[] memory contrib = new uint256[](4);
        contrib[0] = 20;
        contrib[1] = 60;
        contrib[2] = 120;
        contrib[3] = 120;
        bool[] memory folded = new bool[](4);

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 80);
        assertEq(payouts[1], 120);
        assertEq(payouts[2], 120);
        assertEq(payouts[3], 0);
    }

    function test_sidePot_tieInMainPot_split() public view {
        // P0 all-in 50 with AA♣♦. P1 also has AA♥♠ but contrib 200. P2 contrib 200 with KK.
        // Actually both P0 and P1 have AA → tie on main pot. P1 still takes side pot alone.
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(ACE, H), card(ACE, S)];
        hole[2] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 50;
        contrib[1] = 200;
        contrib[2] = 200;
        bool[] memory folded = new bool[](3);

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        // Main pot 150, split between P0 and P1 (75 each).
        // Side pot 300, only P1 and P2 eligible. P1 wins AA > KK = 300.
        assertEq(payouts[0], 75);
        assertEq(payouts[1], 375); // 75 main share + 300 side
        assertEq(payouts[2], 0);
    }

    function test_sidePot_foldedContributesButCantWin() public view {
        // P0 bet 100 then folded. P1 all-in 50 AA. P2 bet 200 KK.
        // Contributions: [100, 50, 200], folded: [true, false, false].
        // Main pot (cap 50): P0 contributes 50 + P1 50 + P2 50 = 150. Eligible: P1, P2 (non-folded with c>=50). P1 wins AA.
        // Second tier (cap 100): P0 contributes 100-50=50 + P2 100-50=50 = 100. Eligible: P2 (non-folded with c>=100). P2 wins.
        // Third tier (cap 200): P2 contributes 200-100=100. Eligible P2 alone. P2 wins.
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(DEUCE, S), card(THREE, C)]; // folded, doesn't matter
        hole[1] = [card(ACE, C), card(ACE, D)];
        hole[2] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 100;
        contrib[1] = 50;
        contrib[2] = 200;
        bool[] memory folded = new bool[](3);
        folded[0] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 0);
        assertEq(payouts[1], 150);
        assertEq(payouts[2], 200); // 100 second + 100 third
    }

    function test_sidePot_singlePotEquivalence() public view {
        // When all contributions equal and no one folded, side pot ≡ single pot.
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 100;
        contrib[1] = 100;
        bool[] memory folded = new bool[](2);

        (uint256[] memory payoutsSingle,) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        (uint256[] memory payoutsSide,) = showdown.resolveSidePots(hole, _community(), contrib, folded);

        assertEq(payoutsSingle[0], payoutsSide[0]);
        assertEq(payoutsSingle[1], payoutsSide[1]);
    }

    function test_sidePot_totalPayoutEqualsTotalPot() public view {
        uint8[2][] memory hole = new uint8[2][](4);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        hole[2] = [card(QUEEN, C), card(QUEEN, D)];
        hole[3] = [card(JACK, D), card(JACK, S)];
        uint256[] memory contrib = new uint256[](4);
        contrib[0] = 20;
        contrib[1] = 60;
        contrib[2] = 120;
        contrib[3] = 150;
        bool[] memory folded = new bool[](4);

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);

        uint256 totalPaid = payouts[0] + payouts[1] + payouts[2] + payouts[3];
        uint256 totalContrib = contrib[0] + contrib[1] + contrib[2] + contrib[3];
        assertEq(totalPaid, totalContrib);
    }

    // ---------------------------------------------------------------
    // Scores array returned reflects hand rankings
    // ---------------------------------------------------------------

    function test_scoresArrayPopulated() public view {
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 100;
        contrib[1] = 100;
        bool[] memory folded = new bool[](2);

        (, uint32[] memory scores) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        assertGt(scores[0], scores[1]);
    }

    function test_scores_foldedPlayerIsZero() public view {
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(ACE, C), card(ACE, D)];
        hole[1] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 100;
        contrib[1] = 100;
        bool[] memory folded = new bool[](2);
        folded[0] = true;

        (, uint32[] memory scores) = showdown.resolveSinglePot(hole, _community(), contrib, folded);
        assertEq(scores[0], 0);
        assertGt(scores[1], 0);
    }

    // ---------------------------------------------------------------
    // SP-1 — uncalled-bet return when the STRICT-max contributor is folded
    // (C-02 forfeit / eliminated). Money above the highest NON-folded
    // contribution (maxNF) was never matched by a live opponent, so it
    // returns to whoever posted it — NOT to the showdown winner.
    // Derin audit 2026-06-13 (4-lens workflow + Codex); Sahip 2026-06-13
    // economic decision: uncalled excess returns to its owner.
    // ---------------------------------------------------------------

    function test_sidePot_foldedStrictMax_headsUp_returnsUncalled() public view {
        // P0 forfeiter (folded) over-bet 200; P1 sole non-folded caller 100.
        // maxNF=100 -> contested 200 to P1, uncalled 100 returns to P0.
        // (Before SP-1 this paid [0,300] — the winner grabbed P0's uncalled 100.)
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(DEUCE, C), card(THREE, D)]; // folded, never scored
        hole[1] = [card(ACE, C), card(ACE, D)];     // sole active winner
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 200;
        contrib[1] = 100;
        bool[] memory folded = new bool[](2);
        folded[0] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 100, "P0 reclaims its uncalled 100");
        assertEq(payouts[1], 200, "P1 wins only the contested 200");
        assertEq(payouts[0] + payouts[1], 300, "conservation");
    }

    function test_sidePot_foldedStrictMax_3h_lowerAllIn() public view {
        // P0 forfeiter over-bet 300; P1 & P2 both all-in 100, P1 (KK) > P2 (QQ).
        // maxNF=100 -> contested 300 to P1; uncalled 200 returns to P0.
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(DEUCE, C), card(THREE, D)]; // folded
        hole[1] = [card(KING, C), card(KING, D)];
        hole[2] = [card(QUEEN, C), card(QUEEN, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 300;
        contrib[1] = 100;
        contrib[2] = 100;
        bool[] memory folded = new bool[](3);
        folded[0] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 200, "P0 reclaims uncalled 200");
        assertEq(payouts[1], 300, "P1 (KK) wins contested pot");
        assertEq(payouts[2], 0,   "P2 loses");
        assertEq(payouts[0] + payouts[1] + payouts[2], 500, "conservation");
    }

    function test_sidePot_multiFoldedAbove_distinct_perSeatReturn() public view {
        // TWO folded players above the lone non-folded caller. Each reclaims
        // its OWN excess — the winner must NOT grab the (100,250] band (it was
        // posted by the folded players themselves, never contested by P2).
        // contrib=[300 fold, 250 fold, 100 win], maxNF=100, remainder 350.
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(DEUCE, C), card(THREE, D)]; // folded
        hole[1] = [card(FOUR, C), card(FIVE, D)];   // folded
        hole[2] = [card(ACE, C), card(ACE, D)];     // sole active winner
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 300;
        contrib[1] = 250;
        contrib[2] = 100;
        bool[] memory folded = new bool[](3);
        folded[0] = true;
        folded[1] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 200, "P0 reclaims 300-100");
        assertEq(payouts[1], 150, "P1 reclaims 250-100 (NOT gifted to winner)");
        assertEq(payouts[2], 300, "P2 wins only the contested 100-band pot");
        assertEq(payouts[0] + payouts[1] + payouts[2], 650, "conservation");
    }

    function test_sidePot_multiFoldedAbove_4p_withLiveTier() public view {
        // Two folded over-bettors + a real contested tier between two live
        // seats. contrib=[300 fold, 270 fold, 200 win, 200 lose], maxNF=200.
        // Level-200 four-way pot = 800 to best live hand (P2 KK > P3 QQ);
        // uncalled remainder 170 returns per-seat: P0 100, P1 70.
        uint8[2][] memory hole = new uint8[2][](4);
        hole[0] = [card(DEUCE, C), card(THREE, D)]; // folded
        hole[1] = [card(FOUR, C), card(FIVE, D)];   // folded
        hole[2] = [card(KING, C), card(KING, D)];   // live winner
        hole[3] = [card(QUEEN, C), card(QUEEN, D)]; // live loser
        uint256[] memory contrib = new uint256[](4);
        contrib[0] = 300;
        contrib[1] = 270;
        contrib[2] = 200;
        contrib[3] = 200;
        bool[] memory folded = new bool[](4);
        folded[0] = true;
        folded[1] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 100, "P0 reclaims 300-200");
        assertEq(payouts[1], 70,  "P1 reclaims 270-200");
        assertEq(payouts[2], 800, "P2 (KK) wins the full contested tier");
        assertEq(payouts[3], 0,   "P3 (QQ) loses");
        assertEq(payouts[0] + payouts[1] + payouts[2] + payouts[3], 970, "conservation");
    }

    function test_sidePot_foldedNotStrictMax_noop() public view {
        // Folder is BELOW the non-folded max -> no uncalled band, fix inert.
        // contrib=[150 fold, 300 win], maxNF=300, remainder 0.
        uint8[2][] memory hole = new uint8[2][](2);
        hole[0] = [card(DEUCE, C), card(THREE, D)]; // folded
        hole[1] = [card(ACE, C), card(ACE, D)];
        uint256[] memory contrib = new uint256[](2);
        contrib[0] = 150;
        contrib[1] = 300;
        bool[] memory folded = new bool[](2);
        folded[0] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 0,   "folded-below keeps nothing (correct forfeit of dead money)");
        assertEq(payouts[1], 450, "winner takes the whole pot");
    }

    function test_sidePot_dustExact_noDivision() public view {
        // Tiny stacks prove the return is exact integer subtraction (no /).
        // contrib=[7 fold, 3 win, 3 lose], maxNF=3 -> P0 reclaims 4 (=7-3).
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(DEUCE, C), card(THREE, D)]; // folded
        hole[1] = [card(ACE, C), card(ACE, D)];
        hole[2] = [card(KING, C), card(KING, D)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 7;
        contrib[1] = 3;
        contrib[2] = 3;
        bool[] memory folded = new bool[](3);
        folded[0] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 4, "P0 reclaims 7-3 exactly, no dust");
        assertEq(payouts[1], 9, "P1 wins the 9-chip contested pot");
        assertEq(payouts[2], 0, "P2 loses");
        assertEq(payouts[0] + payouts[1] + payouts[2], 13, "conservation");
    }

    function test_sidePot_tieWinners_withFoldedOverbet_dustToWinners() public view {
        // Genuine tie among live winners still splits the CONTESTED pot;
        // the folded over-bettor only gets its own uncalled excess back.
        // contrib=[200 fold, 100, 100], P1==P2 (both KK) tie.
        uint8[2][] memory hole = new uint8[2][](3);
        hole[0] = [card(DEUCE, C), card(THREE, D)]; // folded
        hole[1] = [card(KING, C), card(KING, D)];
        hole[2] = [card(KING, H), card(KING, S)];
        uint256[] memory contrib = new uint256[](3);
        contrib[0] = 200;
        contrib[1] = 100;
        contrib[2] = 100;
        bool[] memory folded = new bool[](3);
        folded[0] = true;

        (uint256[] memory payouts,) = showdown.resolveSidePots(hole, _community(), contrib, folded);
        assertEq(payouts[0], 100, "P0 reclaims uncalled 100");
        assertEq(payouts[1], 150, "P1 half of contested 300");
        assertEq(payouts[2], 150, "P2 half of contested 300");
        assertEq(payouts[0] + payouts[1] + payouts[2], 400, "conservation");
    }
}
