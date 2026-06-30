// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {HandEval} from "../lib/HandEval.sol";

/// @title ShowdownSystem - Texas Hold'em showdown resolution
/// @notice Pure winner-determination + pot distribution (handles split pot and side pot).
/// @dev No storage reads/writes — takes full showdown input, returns payouts. Wiring to
///      table state happens in TableSystem which calls this and updates chip balances.
///
///      Side pot algorithm:
///      - Non-folded players define tier boundaries (unique contribution levels, ascending).
///      - Each tier pot = sum over all players of (min(contrib_i, tier) - prev_tier).
///      - Tier eligibility: non-folded players whose contribution >= tier level.
///      - Within tier, best hand wins; split pot on tie (deterministic dust to first winner).
contract ShowdownSystem {
    error ZeroPlayers();
    error LengthMismatch();
    error AllPlayersFolded();
    /// @notice MS-5 D4 (audit, 2026-05-04) — defensive revert when a side-pot
    ///         tier has no eligible non-zero score. Previously a silent return
    ///         left tier dust unallocated; with the pull-over-push payout
    ///         pattern (MS-2) that dust would sit forever in the orchestrator's
    ///         residual balance. Tripping this error means HandEval returned 0
    ///         for every eligible player in the tier — almost certainly a
    ///         HandEval regression, not a legitimate game state.
    error EmptySidePotTier();

    event Resolved(
        uint256 indexed tableId,
        uint256[] payouts,
        uint32[] scores
    );

    /// @notice Single-pot showdown (no side pots). Assumes all non-folded players matched final bet.
    /// @param holeCards per-player 2-card array
    /// @param community 5 community cards
    /// @param contributions per-player chip contribution to the pot
    /// @param folded per-player fold flag
    function resolveSinglePot(
        uint8[2][] memory holeCards,
        uint8[5] memory community,
        uint256[] memory contributions,
        bool[] memory folded
    ) public pure returns (uint256[] memory payouts, uint32[] memory scores) {
        uint256 n = holeCards.length;
        if (n == 0) revert ZeroPlayers();
        if (contributions.length != n || folded.length != n) revert LengthMismatch();

        scores = new uint32[](n);
        payouts = new uint256[](n);

        uint256 totalPot = 0;
        for (uint256 i = 0; i < n; i++) totalPot += contributions[i];

        // Evaluate non-folded hands
        uint32 maxScore = 0;
        bool anyActive = false;
        for (uint256 i = 0; i < n; i++) {
            if (folded[i]) continue;
            anyActive = true;
            scores[i] = HandEval.evaluate(_assemble7(holeCards[i], community));
            if (scores[i] > maxScore) maxScore = scores[i];
        }
        if (!anyActive) revert AllPlayersFolded();

        // Count winners and split
        uint256 winnerCount = 0;
        for (uint256 i = 0; i < n; i++) {
            if (!folded[i] && scores[i] == maxScore) winnerCount++;
        }
        uint256 share = totalPot / winnerCount;
        uint256 dust = totalPot - share * winnerCount;

        bool dustAssigned = false;
        for (uint256 i = 0; i < n; i++) {
            if (!folded[i] && scores[i] == maxScore) {
                payouts[i] = share;
                if (!dustAssigned) {
                    payouts[i] += dust;
                    dustAssigned = true;
                }
            }
        }
    }

    /// @notice Side-pot aware showdown. Needed when >=1 player went all-in mid-hand.
    function resolveSidePots(
        uint8[2][] memory holeCards,
        uint8[5] memory community,
        uint256[] memory contributions,
        bool[] memory folded
    ) public pure returns (uint256[] memory payouts, uint32[] memory scores) {
        uint256 n = holeCards.length;
        if (n == 0) revert ZeroPlayers();
        if (contributions.length != n || folded.length != n) revert LengthMismatch();

        scores = new uint32[](n);
        payouts = new uint256[](n);

        // Evaluate non-folded
        bool anyActive = false;
        for (uint256 i = 0; i < n; i++) {
            if (folded[i]) continue;
            anyActive = true;
            scores[i] = HandEval.evaluate(_assemble7(holeCards[i], community));
        }
        if (!anyActive) revert AllPlayersFolded();

        uint256[] memory sortedIdx = _sortNonFoldedByContribution(contributions, folded);
        uint256 prevLevel = 0;

        for (uint256 t = 0; t < sortedIdx.length; t++) {
            uint256 tierLevel = contributions[sortedIdx[t]];
            if (tierLevel <= prevLevel) continue;

            uint256 tierPot = _computeTierPot(contributions, prevLevel, tierLevel);
            _distributeTier(scores, folded, contributions, payouts, tierLevel, tierPot);

            prevLevel = tierLevel;
        }

        // SP-1 fix (derin audit 2026-06-13, 4-lens workflow + Codex; Sahip
        // 2026-06-13 ekonomik kararı: uncalled = sahibine iade). Side-pot
        // tier'ları YALNIZ non-folded katkı seviyelerinden kurulur (bkz.
        // _sortNonFoldedByContribution), bu yüzden EN YÜKSEK non-folded
        // katkının (maxNF) ÜSTÜNDEKİ herhangi bir katkı bandı hiçbir tier'a
        // girmez ve burada `remainder` olarak kalır. Tanım gereği hiçbir
        // non-folded oyuncu o seviyeye çip koymamıştır (bir non-folded
        // koltuğun kendi maksimumu zaten maxNF'tir) → bu para UNCALLED'dır:
        // canlı hiçbir rakip onu karşılamadı. Kanonik poker kuralı (TDA #53):
        // uncalled bahis, sonradan fold / owner-share forfeit (C-02) /
        // eleme olsa bile onu yatıran oyuncuya geri döner. Eski kod bu artığı
        // en güçlü non-folded ele HEDİYE ediyordu — bu, forfeit eden bir
        // over-bettor'ı sessizce SLASH'liyor (C-02 tasarımı "default loss,
        // NOT a slash — Sahip 2026-05-27" ile çelişiyor) ve kazananı hiç
        // karşılığı yatırılmamış parayla fazla ödüllendiriyordu. Her koltuğa
        // maxNF üstündeki KENDİ fazlasını iade et. Korunum bölme OLMADAN, dust
        // OLMADAN tamdır:
        //   Σ_i max(0, c_i − maxNF) == Σ_i c_i − Σ_i min(c_i, maxNF)
        //                           == totalContrib − totalPaid == remainder.
        uint256 totalContrib = 0;
        uint256 totalPaid = 0;
        for (uint256 i = 0; i < n; i++) {
            totalContrib += contributions[i];
            totalPaid += payouts[i];
        }
        if (totalPaid < totalContrib) {
            uint256 maxNF = 0;
            for (uint256 i = 0; i < n; i++) {
                if (!folded[i] && contributions[i] > maxNF) maxNF = contributions[i];
            }
            // anyActive (fonksiyon girişinde doğrulandı) ≥1 non-folded koltuk
            // garantiler → maxNF > 0; yalnız folded/eliminated koltuklar onu
            // aşabilir. ShowdownInvoker.sol payouts[i]>0 olan HER index'i
            // (folded dahil) roster[i]'ye adjustChips ile öder, dolayısıyla
            // folded-koltuğa iade ek bir invoker değişikliği olmadan ulaşır.
            for (uint256 i = 0; i < n; i++) {
                if (contributions[i] > maxNF) {
                    payouts[i] += contributions[i] - maxNF; // uncalled bet -> yatıran
                }
            }
        }
    }

    function _computeTierPot(
        uint256[] memory contributions,
        uint256 prevLevel,
        uint256 tierLevel
    ) private pure returns (uint256 pot) {
        uint256 n = contributions.length;
        for (uint256 i = 0; i < n; i++) {
            uint256 c = contributions[i];
            if (c > prevLevel) {
                uint256 cap = c > tierLevel ? tierLevel : c;
                pot += cap - prevLevel;
            }
        }
    }

    function _distributeTier(
        uint32[] memory scores,
        bool[] memory folded,
        uint256[] memory contributions,
        uint256[] memory payouts,
        uint256 tierLevel,
        uint256 tierPot
    ) private pure {
        uint256 n = scores.length;
        uint32 tierMax = 0;
        for (uint256 i = 0; i < n; i++) {
            if (_eligible(folded[i], contributions[i], tierLevel) && scores[i] > tierMax) {
                tierMax = scores[i];
            }
        }
        // MS-5 D4 — was: silent return → tier dust stuck in orchestrator
        // residual after pull-over-push (MS-2). Now reverts so HandEval
        // regressions surface immediately. The legitimate "all eligible
        // folded" path is filtered by `anyActive` in `resolveSinglePot` /
        // `resolveSidePots` upstream — reaching here with tierMax==0 means
        // every eligible player got score 0 from HandEval, which violates
        // HandEval's "min rank = HighCard > 0" invariant.
        if (tierMax == 0) revert EmptySidePotTier();

        uint256 winCount = 0;
        for (uint256 i = 0; i < n; i++) {
            if (_eligible(folded[i], contributions[i], tierLevel) && scores[i] == tierMax) winCount++;
        }

        uint256 share = tierPot / winCount;
        uint256 dust = tierPot - share * winCount;

        bool dustAssigned = false;
        for (uint256 i = 0; i < n; i++) {
            if (_eligible(folded[i], contributions[i], tierLevel) && scores[i] == tierMax) {
                payouts[i] += share;
                if (!dustAssigned) {
                    payouts[i] += dust;
                    dustAssigned = true;
                }
            }
        }
    }

    function _eligible(bool foldedI, uint256 contribI, uint256 tierLevel) private pure returns (bool) {
        return !foldedI && contribI >= tierLevel;
    }

    // ---------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------

    function _assemble7(uint8[2] memory hole, uint8[5] memory community)
        private pure returns (uint8[] memory cards)
    {
        cards = new uint8[](7);
        cards[0] = hole[0];
        cards[1] = hole[1];
        cards[2] = community[0];
        cards[3] = community[1];
        cards[4] = community[2];
        cards[5] = community[3];
        cards[6] = community[4];
    }

    /// @dev Insertion sort (O(N^2), fine for N <= 8 poker tables).
    function _sortNonFoldedByContribution(
        uint256[] memory contributions,
        bool[] memory folded
    ) private pure returns (uint256[] memory idx) {
        uint256 n = contributions.length;
        uint256 activeCount = 0;
        for (uint256 i = 0; i < n; i++) {
            if (!folded[i]) activeCount++;
        }
        idx = new uint256[](activeCount);
        uint256 k = 0;
        for (uint256 i = 0; i < n; i++) {
            if (!folded[i]) { idx[k++] = i; }
        }
        for (uint256 i = 1; i < activeCount; i++) {
            uint256 cur = idx[i];
            uint256 curVal = contributions[cur];
            uint256 j = i;
            while (j > 0 && contributions[idx[j - 1]] > curVal) {
                idx[j] = idx[j - 1];
                j--;
            }
            idx[j] = cur;
        }
    }
}
