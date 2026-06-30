// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title HandEval - Texas Hold'em 5-7 card hand evaluator (histogram-based)
/// @notice On-chain poker hand evaluator. Returns packed uint32 score where higher = stronger hand.
/// @dev
///   Score layout (uint32):
///     bits 20..23: hand class (0=HighCard, 1=OnePair, 2=TwoPair, 3=ThreeOfAKind,
///                              4=Straight, 5=Flush, 6=FullHouse, 7=FourOfAKind, 8=StraightFlush)
///     bits  0..19: tiebreaker (up to 5 x 4-bit rank values, most significant first, zero-padded)
///
///   Card encoding:
///     id = suit * 13 + rank
///     rank: 0=2, 1=3, ..., 11=K, 12=A
///     suit: 0..3 (arbitrary — spades/hearts/diamonds/clubs ordering does not affect evaluation)
///
///   Wheel (A-2-3-4-5) is a straight with top rank 3 (the 5). A straight flush wheel follows the
///   same rule (top rank 3).
library HandEval {
    // ---------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------
    error InvalidCardCount();
    error InvalidCard(uint8 card);
    error DuplicateCard(uint8 card);

    // ---------------------------------------------------------------
    // Hand classes (high nibble of score)
    // ---------------------------------------------------------------
    uint32 internal constant HIGH_CARD       = 0;
    uint32 internal constant ONE_PAIR        = 1;
    uint32 internal constant TWO_PAIR        = 2;
    uint32 internal constant THREE_OF_A_KIND = 3;
    uint32 internal constant STRAIGHT        = 4;
    uint32 internal constant FLUSH           = 5;
    uint32 internal constant FULL_HOUSE      = 6;
    uint32 internal constant FOUR_OF_A_KIND  = 7;
    uint32 internal constant STRAIGHT_FLUSH  = 8;

    // ---------------------------------------------------------------
    // Public API
    // ---------------------------------------------------------------

    /// @notice Evaluate 5-7 cards, return packed score.
    /// @param cards variable length (5-7) card IDs
    function evaluate(uint8[] memory cards) internal pure returns (uint32) {
        uint256 n = cards.length;
        if (n < 5 || n > 7) revert InvalidCardCount();

        uint8[13] memory rankCount;
        uint8[4] memory suitCount;
        uint16[4] memory suitBitmap; // per-suit rank bitmap
        uint16 rankBitmap;
        uint64 seen;

        for (uint256 i = 0; i < n; i++) {
            uint8 card = cards[i];
            if (card >= 52) revert InvalidCard(card);
            uint64 bit = uint64(1) << card;
            if (seen & bit != 0) revert DuplicateCard(card);
            seen |= bit;

            uint8 suit = card / 13;
            uint8 rank = card % 13;
            rankCount[rank]++;
            suitCount[suit]++;
            rankBitmap |= uint16(1) << rank;
            suitBitmap[suit] |= uint16(1) << rank;
        }

        uint8 flushSuit = _flushSuit(suitCount);

        // Straight flush (checked only on the flush suit — at most one suit ever has >= 5 cards)
        if (flushSuit != 255) {
            uint8 sfHigh = _findStraight(suitBitmap[flushSuit]);
            if (sfHigh != 255) {
                return (STRAIGHT_FLUSH << 20) | uint32(sfHigh);
            }
        }

        // Four of a kind
        uint8 quadsRank = _firstRankWithCount(rankCount, 4);
        if (quadsRank != 255) {
            uint8 kicker = _topRankExcept(rankBitmap, quadsRank);
            return (FOUR_OF_A_KIND << 20) | (uint32(quadsRank) << 4) | uint32(kicker);
        }

        // Full house (trips + pair, or trips + second trips treated as pair)
        uint8 tripsRank = _firstRankWithCount(rankCount, 3);
        if (tripsRank != 255) {
            uint8 pairRank = _firstPairExcept(rankCount, tripsRank);
            if (pairRank != 255) {
                return (FULL_HOUSE << 20) | (uint32(tripsRank) << 4) | uint32(pairRank);
            }
        }

        // Flush (no straight flush)
        if (flushSuit != 255) {
            return (FLUSH << 20) | _topNRanks(suitBitmap[flushSuit], 5);
        }

        // Straight
        uint8 strHigh = _findStraight(rankBitmap);
        if (strHigh != 255) {
            return (STRAIGHT << 20) | uint32(strHigh);
        }

        // Three of a kind (trips was detected, but no pair for full house)
        if (tripsRank != 255) {
            uint16 remaining = rankBitmap & ~(uint16(1) << tripsRank);
            return (THREE_OF_A_KIND << 20) | (uint32(tripsRank) << 8) | _topNRanks(remaining, 2);
        }

        // Pairs
        (uint8 highPair, uint8 lowPair) = _topTwoPairs(rankCount);

        if (highPair != 255 && lowPair != 255) {
            uint16 remaining = rankBitmap & ~(uint16(1) << highPair) & ~(uint16(1) << lowPair);
            return (TWO_PAIR << 20)
                | (uint32(highPair) << 8)
                | (uint32(lowPair) << 4)
                | _topNRanks(remaining, 1);
        }
        if (highPair != 255) {
            uint16 remaining = rankBitmap & ~(uint16(1) << highPair);
            return (ONE_PAIR << 20) | (uint32(highPair) << 12) | _topNRanks(remaining, 3);
        }

        // High card
        return (HIGH_CARD << 20) | _topNRanks(rankBitmap, 5);
    }

    // ---------------------------------------------------------------
    // Decoders (helpers for consumers)
    // ---------------------------------------------------------------

    function handClass(uint32 score) internal pure returns (uint32) {
        return score >> 20;
    }

    function tiebreaker(uint32 score) internal pure returns (uint32) {
        return score & 0xFFFFF;
    }

    // ---------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------

    function _flushSuit(uint8[4] memory suitCount) private pure returns (uint8) {
        for (uint8 s = 0; s < 4; s++) {
            if (suitCount[s] >= 5) return s;
        }
        return 255;
    }

    /// @dev Find the top card of the highest straight in a 13-bit rank bitmap.
    ///      Handles the wheel (A-2-3-4-5 → returns rank 3, the 5).
    ///      Returns 255 if no straight.
    function _findStraight(uint16 bits) private pure returns (uint8) {
        // Regular straights: top rank from 12 (ace-high) down to 4 (six-high)
        for (uint8 top = 12; top >= 4; top--) {
            uint16 mask = uint16(0x1F) << (top - 4);
            if ((bits & mask) == mask) return top;
            if (top == 4) break;
        }
        // Wheel: A (bit 12) + 2,3,4,5 (bits 0-3). Top card is rank 3 (the 5).
        uint16 wheelMask = (uint16(1) << 12) | uint16(0xF);
        if ((bits & wheelMask) == wheelMask) return 3;
        return 255;
    }

    /// @dev Highest rank set in bitmap, or 255 if empty.
    function _topRank(uint16 bits) private pure returns (uint8) {
        for (uint8 r = 12; r != 255; ) {
            if ((bits & (uint16(1) << r)) != 0) return r;
            unchecked { r--; }
        }
        return 255;
    }

    function _topRankExcept(uint16 bits, uint8 excluded) private pure returns (uint8) {
        return _topRank(bits & ~(uint16(1) << excluded));
    }

    /// @dev Pack the top-N ranks set in bitmap into a 4-bit-per-slot left-aligned value.
    function _topNRanks(uint16 bits, uint8 n) private pure returns (uint32 result) {
        uint8 filled = 0;
        for (uint8 r = 12; r != 255 && filled < n; ) {
            if ((bits & (uint16(1) << r)) != 0) {
                result = (result << 4) | uint32(r);
                filled++;
            }
            unchecked { r--; }
        }
    }

    function _firstRankWithCount(uint8[13] memory rankCount, uint8 target) private pure returns (uint8) {
        for (uint8 r = 12; r != 255; ) {
            if (rankCount[r] == target) return r;
            unchecked { r--; }
        }
        return 255;
    }

    function _firstPairExcept(uint8[13] memory rankCount, uint8 excluded) private pure returns (uint8) {
        for (uint8 r = 12; r != 255; ) {
            if (r != excluded && rankCount[r] >= 2) return r;
            unchecked { r--; }
        }
        return 255;
    }

    function _topTwoPairs(uint8[13] memory rankCount) private pure returns (uint8 high, uint8 low) {
        high = 255;
        low = 255;
        for (uint8 r = 12; r != 255; ) {
            if (rankCount[r] == 2) {
                if (high == 255) high = r;
                else if (low == 255) { low = r; break; }
            }
            unchecked { r--; }
        }
    }
}
