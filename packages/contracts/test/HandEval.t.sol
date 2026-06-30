// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {HandEval} from "../src/lib/HandEval.sol";

/// @title HandEvalTest — exhaustive tests for 5-7 card Texas Hold'em evaluator
/// @dev Card encoding: card_id = suit * 13 + rank, where rank 0=2..12=A, suit 0..3.
contract HandEvalHarness {
    function evaluate(uint8[] memory cards) external pure returns (uint32) {
        return HandEval.evaluate(cards);
    }
    function handClass(uint32 score) external pure returns (uint32) {
        return HandEval.handClass(score);
    }
    function tiebreaker(uint32 score) external pure returns (uint32) {
        return HandEval.tiebreaker(score);
    }
}

contract HandEvalTest is Test {
    HandEvalHarness harness;

    // Rank indices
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

    // Suits
    uint8 constant C = 0; // clubs
    uint8 constant D = 1; // diamonds
    uint8 constant H = 2; // hearts
    uint8 constant S = 3; // spades

    // Hand classes from HandEval
    uint32 constant HIGH_CARD       = 0;
    uint32 constant ONE_PAIR        = 1;
    uint32 constant TWO_PAIR        = 2;
    uint32 constant THREE_OF_A_KIND = 3;
    uint32 constant STRAIGHT        = 4;
    uint32 constant FLUSH           = 5;
    uint32 constant FULL_HOUSE      = 6;
    uint32 constant FOUR_OF_A_KIND  = 7;
    uint32 constant STRAIGHT_FLUSH  = 8;

    function setUp() public {
        harness = new HandEvalHarness();
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function card(uint8 rank, uint8 suit) internal pure returns (uint8) {
        return suit * 13 + rank;
    }

    function makeHand5(uint8 a, uint8 b, uint8 c, uint8 d, uint8 e) internal pure returns (uint8[] memory) {
        uint8[] memory h = new uint8[](5);
        h[0] = a; h[1] = b; h[2] = c; h[3] = d; h[4] = e;
        return h;
    }

    function makeHand6(uint8 a, uint8 b, uint8 c, uint8 d, uint8 e, uint8 f) internal pure returns (uint8[] memory) {
        uint8[] memory h = new uint8[](6);
        h[0] = a; h[1] = b; h[2] = c; h[3] = d; h[4] = e; h[5] = f;
        return h;
    }

    function makeHand7(uint8 a, uint8 b, uint8 c, uint8 d, uint8 e, uint8 f, uint8 g)
        internal pure returns (uint8[] memory)
    {
        uint8[] memory h = new uint8[](7);
        h[0] = a; h[1] = b; h[2] = c; h[3] = d; h[4] = e; h[5] = f; h[6] = g;
        return h;
    }

    // ---------------------------------------------------------------
    // 5-card hand class detection (straight-up)
    // ---------------------------------------------------------------

    function test_royalFlush_5card() public view {
        uint8[] memory hand = makeHand5(
            card(TEN, H), card(JACK, H), card(QUEEN, H), card(KING, H), card(ACE, H)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT_FLUSH);
        assertEq(harness.tiebreaker(score), ACE); // top card = A = rank 12
    }

    function test_straightFlush_nonRoyal() public view {
        uint8[] memory hand = makeHand5(
            card(NINE, S), card(TEN, S), card(JACK, S), card(QUEEN, S), card(KING, S)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT_FLUSH);
        assertEq(harness.tiebreaker(score), KING);
    }

    function test_straightFlush_wheel() public view {
        uint8[] memory hand = makeHand5(
            card(ACE, D), card(DEUCE, D), card(THREE, D), card(FOUR, D), card(FIVE, D)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT_FLUSH);
        assertEq(harness.tiebreaker(score), FIVE); // wheel top = 5 = rank 3
    }

    function test_fourOfAKind() public view {
        uint8[] memory hand = makeHand5(
            card(KING, C), card(KING, D), card(KING, H), card(KING, S), card(DEUCE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FOUR_OF_A_KIND);
        // tiebreaker: (KING << 4) | DEUCE = 0xB0 | 0x0 = 0xB0
        assertEq(harness.tiebreaker(score), (uint32(KING) << 4) | uint32(DEUCE));
    }

    function test_fullHouse() public view {
        uint8[] memory hand = makeHand5(
            card(QUEEN, C), card(QUEEN, D), card(QUEEN, H), card(FIVE, C), card(FIVE, D)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FULL_HOUSE);
        assertEq(harness.tiebreaker(score), (uint32(QUEEN) << 4) | uint32(FIVE));
    }

    function test_flush() public view {
        uint8[] memory hand = makeHand5(
            card(ACE, H), card(JACK, H), card(EIGHT, H), card(FIVE, H), card(DEUCE, H)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FLUSH);
        // top5 of this suit: A, J, 8, 5, 2 = 12,9,6,3,0
        uint32 expected = (uint32(ACE) << 16) | (uint32(JACK) << 12) | (uint32(EIGHT) << 8)
                         | (uint32(FIVE) << 4) | uint32(DEUCE);
        assertEq(harness.tiebreaker(score), expected);
    }

    function test_straight() public view {
        uint8[] memory hand = makeHand5(
            card(SIX, C), card(SEVEN, D), card(EIGHT, H), card(NINE, S), card(TEN, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT);
        assertEq(harness.tiebreaker(score), TEN);
    }

    function test_straight_wheel() public view {
        uint8[] memory hand = makeHand5(
            card(ACE, C), card(DEUCE, D), card(THREE, H), card(FOUR, S), card(FIVE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT);
        assertEq(harness.tiebreaker(score), FIVE);
    }

    function test_straight_broadway() public view {
        uint8[] memory hand = makeHand5(
            card(TEN, C), card(JACK, D), card(QUEEN, H), card(KING, S), card(ACE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT);
        assertEq(harness.tiebreaker(score), ACE);
    }

    function test_threeOfAKind() public view {
        uint8[] memory hand = makeHand5(
            card(SEVEN, C), card(SEVEN, D), card(SEVEN, H), card(KING, S), card(DEUCE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), THREE_OF_A_KIND);
        // tiebreaker: (trips << 8) | top2 kickers
        uint32 expected = (uint32(SEVEN) << 8) | (uint32(KING) << 4) | uint32(DEUCE);
        assertEq(harness.tiebreaker(score), expected);
    }

    function test_twoPair() public view {
        uint8[] memory hand = makeHand5(
            card(JACK, C), card(JACK, D), card(FOUR, H), card(FOUR, S), card(ACE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), TWO_PAIR);
        uint32 expected = (uint32(JACK) << 8) | (uint32(FOUR) << 4) | uint32(ACE);
        assertEq(harness.tiebreaker(score), expected);
    }

    function test_onePair() public view {
        uint8[] memory hand = makeHand5(
            card(NINE, C), card(NINE, D), card(ACE, H), card(SEVEN, S), card(THREE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), ONE_PAIR);
        uint32 expected = (uint32(NINE) << 12) | (uint32(ACE) << 8) | (uint32(SEVEN) << 4) | uint32(THREE);
        assertEq(harness.tiebreaker(score), expected);
    }

    function test_highCard() public view {
        uint8[] memory hand = makeHand5(
            card(ACE, C), card(KING, D), card(NINE, H), card(SEVEN, S), card(THREE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), HIGH_CARD);
        uint32 expected = (uint32(ACE) << 16) | (uint32(KING) << 12) | (uint32(NINE) << 8)
                         | (uint32(SEVEN) << 4) | uint32(THREE);
        assertEq(harness.tiebreaker(score), expected);
    }

    // ---------------------------------------------------------------
    // Cross-class ordering (tier is respected)
    // ---------------------------------------------------------------

    function test_classOrder() public view {
        uint32 royalFlush = harness.evaluate(makeHand5(
            card(TEN, H), card(JACK, H), card(QUEEN, H), card(KING, H), card(ACE, H)
        ));
        uint32 quads = harness.evaluate(makeHand5(
            card(KING, C), card(KING, D), card(KING, H), card(KING, S), card(DEUCE, C)
        ));
        uint32 fullHouse = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(ACE, H), card(KING, C), card(KING, D)
        ));
        uint32 flush = harness.evaluate(makeHand5(
            card(ACE, H), card(JACK, H), card(EIGHT, H), card(FIVE, H), card(DEUCE, H)
        ));
        uint32 straight = harness.evaluate(makeHand5(
            card(SIX, C), card(SEVEN, D), card(EIGHT, H), card(NINE, S), card(TEN, C)
        ));
        uint32 trips = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(ACE, H), card(KING, S), card(DEUCE, C)
        ));
        uint32 twoPair = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(KING, H), card(KING, S), card(DEUCE, C)
        ));
        uint32 onePair = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(KING, H), card(QUEEN, S), card(JACK, C)
        ));
        uint32 highCard = harness.evaluate(makeHand5(
            card(ACE, C), card(KING, D), card(QUEEN, H), card(JACK, S), card(NINE, C)
        ));

        assertGt(royalFlush, quads);
        assertGt(quads, fullHouse);
        assertGt(fullHouse, flush);
        assertGt(flush, straight);
        assertGt(straight, trips);
        assertGt(trips, twoPair);
        assertGt(twoPair, onePair);
        assertGt(onePair, highCard);
    }

    // ---------------------------------------------------------------
    // Within-class tiebreakers
    // ---------------------------------------------------------------

    function test_straight_higherWins() public view {
        uint32 tenHigh = harness.evaluate(makeHand5(
            card(SIX, C), card(SEVEN, D), card(EIGHT, H), card(NINE, S), card(TEN, C)
        ));
        uint32 aceHigh = harness.evaluate(makeHand5(
            card(TEN, C), card(JACK, D), card(QUEEN, H), card(KING, S), card(ACE, C)
        ));
        assertGt(aceHigh, tenHigh);
    }

    function test_straight_wheelIsLowest() public view {
        uint32 wheel = harness.evaluate(makeHand5(
            card(ACE, C), card(DEUCE, D), card(THREE, H), card(FOUR, S), card(FIVE, C)
        ));
        uint32 sixHigh = harness.evaluate(makeHand5(
            card(DEUCE, C), card(THREE, D), card(FOUR, H), card(FIVE, S), card(SIX, C)
        ));
        // wheel top rank = 3 (5), six-high top rank = 4 (6). Six-high should win.
        assertGt(sixHigh, wheel);
    }

    function test_fullHouse_tripsRankFirst() public view {
        uint32 kingsFullOfTwos = harness.evaluate(makeHand5(
            card(KING, C), card(KING, D), card(KING, H), card(DEUCE, S), card(DEUCE, C)
        ));
        uint32 tensFullOfAces = harness.evaluate(makeHand5(
            card(TEN, C), card(TEN, D), card(TEN, H), card(ACE, S), card(ACE, C)
        ));
        assertGt(kingsFullOfTwos, tensFullOfAces);
    }

    function test_fullHouse_pairRankBreaksTie() public view {
        uint32 kingsFullOfTwos = harness.evaluate(makeHand5(
            card(KING, C), card(KING, D), card(KING, H), card(DEUCE, S), card(DEUCE, C)
        ));
        // Same trips rank (K), but full house of K over A
        uint32 kingsFullOfAces = harness.evaluate(makeHand6(
            card(KING, C), card(KING, D), card(KING, H), card(ACE, S), card(ACE, C), card(DEUCE, D)
        ));
        assertGt(kingsFullOfAces, kingsFullOfTwos);
    }

    function test_flush_topCardWins() public view {
        uint32 aceFlush = harness.evaluate(makeHand5(
            card(ACE, H), card(DEUCE, H), card(THREE, H), card(FOUR, H), card(SIX, H)
        ));
        uint32 kingFlush = harness.evaluate(makeHand5(
            card(KING, S), card(QUEEN, S), card(JACK, S), card(NINE, S), card(SEVEN, S)
        ));
        assertGt(aceFlush, kingFlush);
    }

    function test_twoPair_highPairWins() public view {
        uint32 aaKK = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(KING, H), card(KING, S), card(DEUCE, C)
        ));
        uint32 kkQQ = harness.evaluate(makeHand5(
            card(KING, C), card(KING, D), card(QUEEN, H), card(QUEEN, S), card(ACE, C)
        ));
        assertGt(aaKK, kkQQ);
    }

    function test_onePair_kickerWins() public view {
        uint32 aaKicker_K = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(KING, H), card(FIVE, S), card(DEUCE, C)
        ));
        uint32 aaKicker_Q = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, S), card(QUEEN, H), card(FIVE, D), card(DEUCE, H)
        ));
        assertGt(aaKicker_K, aaKicker_Q);
    }

    function test_highCard_topThenKickers() public view {
        uint32 aceHighKing = harness.evaluate(makeHand5(
            card(ACE, C), card(KING, D), card(NINE, H), card(SEVEN, S), card(THREE, C)
        ));
        uint32 aceHighQueen = harness.evaluate(makeHand5(
            card(ACE, H), card(QUEEN, D), card(NINE, S), card(SEVEN, H), card(THREE, D)
        ));
        assertGt(aceHighKing, aceHighQueen);
    }

    // ---------------------------------------------------------------
    // 7-card best-5 selection
    // ---------------------------------------------------------------

    function test_7card_bestHand_flushOverStraight() public view {
        // 7 cards: 5 of hearts (flush) + 2 that complete a straight off-suit
        uint8[] memory hand = makeHand7(
            card(ACE, H), card(JACK, H), card(EIGHT, H), card(FIVE, H), card(DEUCE, H),
            card(SIX, C), card(SEVEN, D)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FLUSH);
    }

    function test_7card_threePairs_picksTopTwo() public view {
        // Three pairs: A-A, K-K, Q-Q + J kicker. Best = AAKK J.
        uint8[] memory hand = makeHand7(
            card(ACE, C), card(ACE, D), card(KING, H), card(KING, S),
            card(QUEEN, C), card(QUEEN, D), card(JACK, H)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), TWO_PAIR);
        uint32 expected = (uint32(ACE) << 8) | (uint32(KING) << 4) | uint32(QUEEN);
        assertEq(harness.tiebreaker(score), expected);
    }

    function test_7card_tripsAndPair_becomesFullHouse() public view {
        uint8[] memory hand = makeHand7(
            card(SEVEN, C), card(SEVEN, D), card(SEVEN, H),
            card(KING, S), card(KING, C),
            card(THREE, D), card(DEUCE, S)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FULL_HOUSE);
        assertEq(harness.tiebreaker(score), (uint32(SEVEN) << 4) | uint32(KING));
    }

    function test_7card_doubleTrips_becomesFullHouse() public view {
        // Two trips: 77744 4 + random. Actually 7,7,7 and 4,4,4 = 6 cards + 1.
        uint8[] memory hand = makeHand7(
            card(SEVEN, C), card(SEVEN, D), card(SEVEN, H),
            card(FOUR, C), card(FOUR, D), card(FOUR, H),
            card(DEUCE, S)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FULL_HOUSE);
        // Highest trips (7) as trips, second trips (4) used as pair
        assertEq(harness.tiebreaker(score), (uint32(SEVEN) << 4) | uint32(FOUR));
    }

    function test_7card_straightFromSparseRanks() public view {
        // 7 cards, straight hidden: 2,5,4,7,3,K,6 → 3-4-5-6-7 straight
        uint8[] memory hand = makeHand7(
            card(DEUCE, C), card(FIVE, D), card(FOUR, H),
            card(SEVEN, S), card(THREE, C), card(KING, D), card(SIX, H)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT);
        assertEq(harness.tiebreaker(score), SEVEN);
    }

    function test_7card_aceHighStraightPreferredOverWheel() public view {
        // If both wheel and 10-J-Q-K-A present (7 cards with A, K, Q, J, T, 2, 3),
        // we cannot form wheel (no 4, no 5) — use a different scenario:
        // A, 2, 3, 4, 5 wheel vs A, K, Q, J, T broadway — contradicts (need 10 unique ranks).
        // With 7 cards only A is duplicated: A,2,3,4,5,T,J = wheel + no broadway.
        //                  A,T,J,Q,K,2,3 = broadway only (no 4, no 5).
        // Sensible test: A-2-3-4-5-6-7 → pick 3-7 straight (seven-high), not wheel.
        uint8[] memory hand = makeHand7(
            card(ACE, C), card(DEUCE, D), card(THREE, H), card(FOUR, S),
            card(FIVE, C), card(SIX, D), card(SEVEN, H)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT);
        assertEq(harness.tiebreaker(score), SEVEN); // seven-high beats wheel
    }

    function test_7card_royalFlushWithDistractors() public view {
        uint8[] memory hand = makeHand7(
            card(TEN, H), card(JACK, H), card(QUEEN, H), card(KING, H), card(ACE, H),
            card(DEUCE, C), card(THREE, D)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT_FLUSH);
        assertEq(harness.tiebreaker(score), ACE);
    }

    function test_7card_straightFlushOverFourOfAKind() public view {
        // 5,6,7,8,9 of hearts (straight flush) + two 9s off-suit.
        // But wait, 9 already in SF. So: SF 5-9 hearts + 5♠ + 5♦ (pair not quad; avoid collision).
        // Actual: 5h,6h,7h,8h,9h + 5s + 5d = straight flush (9-high) + full house would lose.
        uint8[] memory hand = makeHand7(
            card(FIVE, H), card(SIX, H), card(SEVEN, H), card(EIGHT, H), card(NINE, H),
            card(FIVE, S), card(FIVE, D)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT_FLUSH);
        assertEq(harness.tiebreaker(score), NINE);
    }

    function test_7card_sixCardStraightUsesTopFive() public view {
        // 6 consecutive ranks 4-9 + 2 extras → straight 9-high
        uint8[] memory hand = makeHand7(
            card(FOUR, C), card(FIVE, D), card(SIX, H), card(SEVEN, S),
            card(EIGHT, C), card(NINE, D), card(DEUCE, S)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), STRAIGHT);
        assertEq(harness.tiebreaker(score), NINE);
    }

    function test_7card_flushBiggerThanStraight() public view {
        // 5 hearts making a flush + off-suit cards that could make a straight
        uint8[] memory hand = makeHand7(
            card(ACE, H), card(NINE, H), card(EIGHT, H), card(FIVE, H), card(DEUCE, H),
            card(TEN, S), card(JACK, D)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FLUSH);
    }

    function test_7card_tripsBeatTwoPair() public view {
        uint8[] memory hand = makeHand7(
            card(ACE, C), card(ACE, D), card(ACE, H),
            card(KING, S), card(KING, C),
            card(FIVE, D), card(DEUCE, H)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FULL_HOUSE);
    }

    // ---------------------------------------------------------------
    // Input validation
    // ---------------------------------------------------------------

    function test_revert_tooFewCards() public {
        uint8[] memory hand = new uint8[](4);
        hand[0] = card(ACE, C); hand[1] = card(KING, D); hand[2] = card(QUEEN, H); hand[3] = card(JACK, S);
        vm.expectRevert(HandEval.InvalidCardCount.selector);
        harness.evaluate(hand);
    }

    function test_revert_tooManyCards() public {
        uint8[] memory hand = new uint8[](8);
        hand[0] = card(ACE, C); hand[1] = card(KING, D); hand[2] = card(QUEEN, H);
        hand[3] = card(JACK, S); hand[4] = card(TEN, C); hand[5] = card(NINE, D);
        hand[6] = card(EIGHT, H); hand[7] = card(SEVEN, S);
        vm.expectRevert(HandEval.InvalidCardCount.selector);
        harness.evaluate(hand);
    }

    function test_revert_invalidCard() public {
        uint8[] memory hand = makeHand5(52, 1, 2, 3, 4);
        vm.expectRevert(abi.encodeWithSelector(HandEval.InvalidCard.selector, uint8(52)));
        harness.evaluate(hand);
    }

    function test_revert_duplicateCard() public {
        uint8[] memory hand = makeHand5(
            card(ACE, C), card(ACE, C), card(KING, D), card(QUEEN, H), card(JACK, S)
        );
        vm.expectRevert(abi.encodeWithSelector(HandEval.DuplicateCard.selector, card(ACE, C)));
        harness.evaluate(hand);
    }

    // ---------------------------------------------------------------
    // Equality & ordering semantics
    // ---------------------------------------------------------------

    function test_sameHandSameSuits_scoresEqual() public view {
        // Exact same hand, different call sites
        uint32 a = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(KING, H), card(KING, S), card(QUEEN, C)
        ));
        uint32 b = harness.evaluate(makeHand5(
            card(KING, S), card(ACE, D), card(QUEEN, C), card(KING, H), card(ACE, C)
        ));
        assertEq(a, b);
    }

    function test_sameHandDifferentSuits_scoresEqual() public view {
        // Suits should not matter (except for flush detection)
        uint32 a = harness.evaluate(makeHand5(
            card(ACE, C), card(ACE, D), card(KING, H), card(KING, S), card(QUEEN, C)
        ));
        uint32 b = harness.evaluate(makeHand5(
            card(ACE, S), card(ACE, H), card(KING, D), card(KING, C), card(QUEEN, D)
        ));
        assertEq(a, b);
    }

    // ---------------------------------------------------------------
    // Gas profile
    // ---------------------------------------------------------------

    function test_gasProfile_5card() public {
        uint8[] memory hand = makeHand5(
            card(TEN, H), card(JACK, H), card(QUEEN, H), card(KING, H), card(ACE, H)
        );
        uint256 startGas = gasleft();
        harness.evaluate(hand);
        uint256 used = startGas - gasleft();
        emit log_named_uint("HandEval 5-card gas", used);
        assertLt(used, 120_000);
    }

    function test_gasProfile_7card() public {
        uint8[] memory hand = makeHand7(
            card(TEN, H), card(JACK, H), card(QUEEN, H), card(KING, H), card(ACE, H),
            card(DEUCE, C), card(THREE, D)
        );
        uint256 startGas = gasleft();
        harness.evaluate(hand);
        uint256 used = startGas - gasleft();
        emit log_named_uint("HandEval 7-card gas", used);
        assertLt(used, 150_000);
    }

    // ---------------------------------------------------------------
    // MS-3 audit T07 — edge case regression coverage
    // ---------------------------------------------------------------

    /// @dev Two sets of trips in a 7-card hand collapse to a full house
    ///      (high trips + low trips treated as pair). Audit T07 flagged this
    ///      path; verify the histogram-based path resolves it correctly.
    function test_threeOfAKindPlusThreeOfAKind_isFullHouse_T07() public view {
        uint8[] memory hand = makeHand7(
            card(ACE, H), card(ACE, D), card(ACE, S),
            card(KING, H), card(KING, D), card(KING, S),
            card(SEVEN, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), FULL_HOUSE, "trips+trips = full house");
        // Tiebreaker: high trips (A=12) << 4 | low trips as pair (K=11).
        assertEq(harness.tiebreaker(score), (uint32(ACE) << 4) | uint32(KING));
    }

    /// @dev Two trips of identical rank cannot exist in standard poker (only
    ///      4 suits per rank → max 4 of a kind, not 6). Skip — invariant
    ///      already covered by FOUR_OF_A_KIND path detection above.

    /// @dev Royal flush (T-J-Q-K-A of one suit) must outrank any lower
    ///      straight flush. Both register as STRAIGHT_FLUSH class; the
    ///      tiebreaker (top rank) decides. Audit T07 raised concern that
    ///      royal might not be ordered above e.g. 9-K straight flush.
    function test_royalFlush_outranksLowerStraightFlush_T07() public view {
        uint8[] memory royal = makeHand5(
            card(TEN, H), card(JACK, H), card(QUEEN, H), card(KING, H), card(ACE, H)
        );
        uint8[] memory nineHigh = makeHand5(
            card(NINE, S), card(TEN, S), card(JACK, S), card(QUEEN, S), card(KING, S)
        );
        uint32 royalScore = harness.evaluate(royal);
        uint32 nineHighScore = harness.evaluate(nineHigh);
        assertGt(royalScore, nineHighScore, "royal > king-high straight flush");
        assertEq(harness.handClass(royalScore), STRAIGHT_FLUSH);
        assertEq(harness.handClass(nineHighScore), STRAIGHT_FLUSH);
        assertEq(harness.tiebreaker(royalScore), ACE);
        assertEq(harness.tiebreaker(nineHighScore), KING);
    }

    /// @dev Royal flush vs wheel straight flush. Wheel = A-2-3-4-5; top rank
    ///      is the 5 (rank 3). Royal must outrank.
    function test_royalFlush_outranksWheelStraightFlush_T07() public view {
        uint8[] memory royal = makeHand5(
            card(TEN, H), card(JACK, H), card(QUEEN, H), card(KING, H), card(ACE, H)
        );
        uint8[] memory wheel = makeHand5(
            card(ACE, D), card(DEUCE, D), card(THREE, D), card(FOUR, D), card(FIVE, D)
        );
        assertGt(harness.evaluate(royal), harness.evaluate(wheel), "royal > wheel SF");
    }

    /// @dev 7-card hand with three pairs collapses to TWO_PAIR using the top
    ///      two pairs; the third pair contributes a single kicker (the higher
    ///      of its two cards is folded into the rank bitmap, so _topNRanks(.,1)
    ///      still picks the right card). Audit T07 flagged the encoding.
    function test_threePairs_topTwoAsPairs_thirdAsKicker_T07() public view {
        uint8[] memory hand = makeHand7(
            card(ACE, H), card(ACE, D),
            card(KING, H), card(KING, D),
            card(QUEEN, H), card(QUEEN, D),
            card(SEVEN, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), TWO_PAIR, "three pairs = two pair");
        // Tiebreaker layout: highPair << 8 | lowPair << 4 | kicker.
        // highPair=A=12, lowPair=K=11, kicker=Q=10 (third pair counts as
        // single highest non-paired rank in the remaining bitmap).
        uint32 expected = (uint32(ACE) << 8) | (uint32(KING) << 4) | uint32(QUEEN);
        assertEq(harness.tiebreaker(score), expected, "AA-KK-Q kicker");
    }

    /// @dev Adversarial: three pairs + a non-pair kicker that ranks ABOVE the
    ///      third pair. Confirm the kicker beats the third pair when it's
    ///      higher (i.e. _topNRanks really picks the highest remaining rank).
    function test_threePairs_kickerAboveThirdPair_T07() public view {
        // Pairs: 7s, 6s, 5s. Kicker: A. The A must be picked, not the 7.
        uint8[] memory hand = makeHand7(
            card(SEVEN, H), card(SEVEN, D),
            card(SIX, H),   card(SIX, D),
            card(FIVE, H),  card(FIVE, D),
            card(ACE, C)
        );
        uint32 score = harness.evaluate(hand);
        assertEq(harness.handClass(score), TWO_PAIR);
        uint32 expected = (uint32(SEVEN) << 8) | (uint32(SIX) << 4) | uint32(ACE);
        assertEq(harness.tiebreaker(score), expected, "77-66-A kicker");
    }

    // ---------------------------------------------------------------
    // MS-6 — property-based fuzz
    // ---------------------------------------------------------------

    /// @dev Pick 7 distinct cards from `seed` via a Fisher–Yates-style
    ///      reservoir over all 52 ids — guarantees no DuplicateCard revert.
    function _drawSeven(uint256 seed) internal pure returns (uint8[] memory hand) {
        uint8[] memory deck = new uint8[](52);
        for (uint8 i = 0; i < 52; i++) deck[i] = i;
        // Partial Fisher-Yates: only need the first 7 swaps.
        for (uint8 i = 0; i < 7; i++) {
            uint256 j = (uint256(keccak256(abi.encode(seed, i))) % (52 - i)) + i;
            (deck[i], deck[j]) = (deck[j], deck[i]);
        }
        hand = new uint8[](7);
        for (uint8 i = 0; i < 7; i++) hand[i] = deck[i];
    }

    function testFuzz_handClassInRange(uint256 seed) public view {
        uint8[] memory hand = _drawSeven(seed);
        uint32 score = harness.evaluate(hand);
        uint32 cls = harness.handClass(score);
        assertLe(cls, STRAIGHT_FLUSH, "class > STRAIGHT_FLUSH");
    }

    function testFuzz_evaluation_isDeterministic(uint256 seed) public view {
        uint8[] memory hand = _drawSeven(seed);
        uint32 a = harness.evaluate(hand);
        uint32 b = harness.evaluate(hand);
        assertEq(a, b, "evaluate not deterministic");
    }

    function testFuzz_permutationInvariance(uint256 seed) public view {
        uint8[] memory hand = _drawSeven(seed);
        uint32 baseline = harness.evaluate(hand);

        // Reverse the hand — the score must be identical (evaluator looks at
        // multisets / bitmaps, not card order).
        uint8[] memory reversed = new uint8[](7);
        for (uint8 i = 0; i < 7; i++) reversed[i] = hand[6 - i];
        assertEq(harness.evaluate(reversed), baseline, "reverse changes score");

        // Cyclic-shift by 3 — same multiset.
        uint8[] memory shifted = new uint8[](7);
        for (uint8 i = 0; i < 7; i++) shifted[i] = hand[(i + 3) % 7];
        assertEq(harness.evaluate(shifted), baseline, "cyclic shift changes score");
    }
}
