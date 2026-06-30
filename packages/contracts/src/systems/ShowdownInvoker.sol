// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {BabyJub} from "../lib/BabyJub.sol";
import {CardPointLookup} from "../lib/CardPointLookup.sol";
import {DealSystem} from "./DealSystem.sol";
import {DecryptSystem} from "./DecryptSystem.sol";
import {TableSystem} from "./TableSystem.sol";
import {ShowdownSystem} from "./ShowdownSystem.sol";

/// @title ShowdownInvoker - On-chain Texas Hold'em showdown resolution.
/// @notice Single entry point that, once a table has reached `Phase.Showdown`
///         and every active hole-card owner has called
///         DecryptSystem.submitOwnerShareForShowdown, recovers all required
///         plaintexts on-chain (BabyJub Σ-shares + lookup), evaluates hands
///         via ShowdownSystem.resolveSidePots (tier-aware payout — handles
///         all-in stacks of unequal size correctly; B3.7.F-2 / Hold'em uyum
///         G2), applies payouts via TableSystem.adjustChips, and ends the
///         hand via TableSystem.endHand.
///
/// @dev    Trust-minimization (HC#9 strict): no party — including this
///         contract's caller — submits any card identity. Card identities
///         come from `CardPointLookup.cardIdOf[BabyJub.key(M)]` where
///         M = c2 − Σshares is computed from immutable on-chain values
///         (deck ciphertext + each player's published share). Owner shares
///         are bound by the same Groth16 DLEQ proof used for non-owner
///         shares, so an owner cannot lie about their secret-key share
///         either. A missing owner share or a recovered point that doesn't
///         hit the canonical lookup table reverts — the contract refuses to
///         settle on a corrupted deck.
///
///         The card-identity convention here:
///           - CardPointLookup returns identity ∈ {1..52}
///           - HandEval expects card ∈ {0..51}  (`suit*13 + rank`)
///           - Adapter: `card = identity - 1`
///
///         Authorization: ShowdownInvoker must be `authorize`d on
///         TableSystem (via `authorizeSystem`) so it can call adjustChips
///         and endHand. This is wired in DeployMVT.s.sol.
contract ShowdownInvoker {
    using BabyJub for BabyJub.Point;

    DealSystem      public immutable dealSystem;
    DecryptSystem   public immutable decryptSystem;
    TableSystem     public immutable tableSystem;
    ShowdownSystem  public immutable showdownSystem;
    CardPointLookup public immutable cardLookup;

    error NotInShowdown();
    error MissingOwnerShare(uint8 cardIdx);
    error PlaintextNotInDeck(uint8 cardIdx);
    error TableHasNoPlayers();
    /// @notice C3 fix (derin audit 2026-06-10) — the card-point lookup table was
    ///         never finalized (`lock()` not called / incomplete `setCards`).
    ///         An unlocked table can return identity 0 for legitimate cards,
    ///         which would surface as a confusing `PlaintextNotInDeck` brick
    ///         with funds on the table. Fail clearly + early instead.
    error CardLookupNotLocked();
    /// @notice A2 fix (derin audit 2026-06-10) — the same dealt card identity
    ///         was recovered twice across the showdown (non-folded hole cards +
    ///         community). The ZK shuffle proves a re-encryption of the dealt
    ///         deck and the (now fixed) permutation circuit forbids duplication,
    ///         but the showdown previously only checked each card is IN the deck
    ///         (identity != 0), never that the dealt set is DISTINCT. This is the
    ///         on-chain defense-in-depth that makes a duplicated card
    ///         unevaluatable even if a future circuit/setup regression slipped
    ///         a non-canonical deck through.
    error DuplicateCardDealt(uint8 card);
    /// @notice Raised by `_recoverPlaintext` when the non-owner share count
    ///         for `cardIdx` is below the required threshold. Distinguishes
    ///         "reveal incomplete" from the legacy `PlaintextNotInDeck`
    ///         (which fired downstream after summing a silent (0,0) into
    ///         Σshares). Claude 2026-05-25 P0 audit fix.
    error ShareThresholdNotMet(uint8 cardIdx, uint8 actual, uint8 required);

    /// @notice 2026-05-10 — Codex audit Medium #10 fix: payouts[i]'nin hangi
    ///         seat'e ait olduğunu off-chain consumer'lar (analyzer, frontend
    ///         observer) handRoster view'ını ek RPC çağrısıyla almak yerine
    ///         doğrudan event'ten okuyabilsin. Önceki signature payouts'u
    ///         yayınlıyordu ama eşleştirme indeksi (handRoster) emit edilmiyordu
    ///         → sparse roster (eliminasyon sonrası) durumunda raw seat varsayımı
    ///         attribution'ı kaydırıyordu.
    event ShowdownInvoked(
        bytes32 indexed tableId,
        uint64  indexed handNumber,
        uint8[] roster,
        uint8[2][] holeCards,
        uint8[5]  community,
        uint256[] payouts
    );

    constructor(
        address dealSystem_,
        address decryptSystem_,
        address tableSystem_,
        address showdownSystem_,
        address cardLookup_
    ) {
        dealSystem      = DealSystem(dealSystem_);
        decryptSystem   = DecryptSystem(decryptSystem_);
        tableSystem     = TableSystem(tableSystem_);
        showdownSystem  = ShowdownSystem(showdownSystem_);
        cardLookup      = CardPointLookup(cardLookup_);
    }

    /// @notice Resolve a hand once the table is in Showdown and all required
    ///         shares (community = N, hole owner = 1, hole non-owner = N-1)
    ///         have been published. Idempotency: caller responsibility — a
    ///         second invocation will revert via TableSystem.endHand /
    ///         phase guard. Anyone can call.
    function invokeShowdown(bytes32 tableId) external {
        TableSystem.Table memory tbl = tableSystem.getTable(tableId);
        if (tbl.phase != TableSystem.Phase.Showdown) revert NotInShowdown();
        // C3 fix (derin audit 2026-06-10) — fail clearly if the card-point table
        // was never finalized, instead of a confusing PlaintextNotInDeck brick
        // with funds on the table.
        if (!cardLookup.locked()) revert CardLookupNotLocked();

        uint8[] memory roster = dealSystem.handRoster(tableId);
        uint8 N = uint8(roster.length);
        if (N == 0) revert TableHasNoPlayers();

        uint8[2][] memory holeCards;
        uint256[]  memory contributions;
        bool[]     memory folded;
        (holeCards, contributions, folded) = _buildShowdownInputs(tableId, roster, N);

        // B2 fix (derin audit 2026-06-04, Codex-confirmed) — zero-active-seat
        // rescue. Every seat that reaches showdown carries a single remaining
        // decrypt obligation: its hole-card OWNER share. `expireOwnerShare`
        // force-folds a seat that withholds it (C-02). If EVERY non-folded seat
        // forfeits (mass crash, or a mutual-grief heads-up final where both
        // peers expire each other), `_buildShowdownInputs` marks them all folded
        // → `resolveSidePots` reverts `AllPlayersFolded` → `invokeShowdown` can
        // NEVER succeed and the table bricks in Showdown forever (no other exit:
        // advancePhase reverts ShowdownRequiresInvoker, the cards are already
        // revealed so expireDecrypt is blocked, handsPlayed never advances so
        // MAX_HANDS can't auto-finalize). The escrowed prize pool locks; the
        // HC#10 proof event `TournamentFinalized` never fires.
        //
        // Rescue: when no seat is active, void the hand NO-FAULT — refund every
        // seat its own contribution. This is chip-conserving (no pool burn, so
        // no zero-survivor terminal — Codex's critical refinement over a naive
        // all-offender void, which `TableSystem.voidHand` would leave
        // undistributed when `honestCount == 0`), it sets settlement=Voided +
        // endHand so `handsPlayed` advances and the tournament can still
        // finalize, and it does NOT weaken the C-02 deterrent: a SINGLE forfeit
        // keeps ≥1 honest revealer → `anyActive` stays true → the normal pot
        // resolution runs and the forfeiter still takes its default loss. We
        // decide this BEFORE the (expensive, ZK) community recovery because a
        // no-fault void needs no plaintext cards — and in the all-forfeit case
        // every seat folded via the forfeit `continue` so no hole recovery ran
        // either, making the rescue fully ZK-independent.
        bool anyActive = false;
        for (uint8 i = 0; i < N; i++) {
            if (!folded[i]) { anyActive = true; break; }
        }
        if (!anyActive) {
            uint8[] memory none = new uint8[](0);
            tableSystem.voidHand(tableId, "showdown-all-owner-share-forfeit", none, none);
            return;
        }

        uint8[5] memory community = _recoverCommunity(tableId, roster, N);

        // A2 fix (derin audit 2026-06-10) — deck-wide card uniqueness. Each
        // recovered card is already checked to be IN the 52-card lookup
        // (identity != 0 in _recoverHole / _recoverCommunity), but nothing
        // asserted the dealt cards are DISTINCT. Paired with the (now closed)
        // A1 permutation gap a shuffler could duplicate a card and win a rigged
        // hand. Enforce here that every dealt card (non-folded hole cards + the
        // 5 community cards) is unique before HandEval scores anything — a
        // duplicate aborts the showdown rather than paying out a forged hand.
        // Card encodings are identity-1 ∈ [0,51], so a uint64 bitmask is exact.
        {
            uint64 seen = 0;
            for (uint8 i = 0; i < N; i++) {
                if (folded[i]) continue; // (0,0) placeholder, never scored
                uint8 c0 = holeCards[i][0];
                uint8 c1 = holeCards[i][1];
                uint64 b0 = uint64(1) << c0;
                if (seen & b0 != 0) revert DuplicateCardDealt(c0);
                seen |= b0;
                uint64 b1 = uint64(1) << c1;
                if (seen & b1 != 0) revert DuplicateCardDealt(c1);
                seen |= b1;
            }
            for (uint8 k = 0; k < 5; k++) {
                uint64 bc = uint64(1) << community[k];
                if (seen & bc != 0) revert DuplicateCardDealt(community[k]);
                seen |= bc;
            }
        }

        (uint256[] memory payouts, ) = showdownSystem.resolveSidePots(
            holeCards, community, contributions, folded
        );

        for (uint8 i = 0; i < N; i++) {
            if (payouts[i] > 0) {
                tableSystem.adjustChips(tableId, roster[i], int256(payouts[i]));
            }
        }

        emit ShowdownInvoked(tableId, tbl.handNumber, roster, holeCards, community, payouts);

        // 2026-05-10 — Codex audit High #3 fix: pot showdown ile dağıtıldı,
        // settlement state'i SettledByShowdown'a işaretle. endHand bu state'i
        // okuyup HandNotSettled guard'ından geçecek.
        tableSystem.markSettled(tableId, TableSystem.HandSettlement.SettledByShowdown);
        tableSystem.endHand(tableId);
    }

    // ------------------------------------------------------------------ helpers

    function _buildShowdownInputs(bytes32 tableId, uint8[] memory roster, uint8 N)
        internal
        view
        returns (uint8[2][] memory holeCards, uint256[] memory contributions, bool[] memory folded)
    {
        holeCards     = new uint8[2][](N);
        contributions = new uint256[](N);
        folded        = new bool[](N);

        for (uint8 i = 0; i < N; i++) {
            TableSystem.Seat memory seat = tableSystem.getSeat(tableId, roster[i]);
            contributions[i] = seat.handContribution;
            // Treat eliminated-but-still-seated players (chips=0 → !inHand at
            // startHand) as folded for showdown purposes: they hold no
            // hole-card share and ShowdownSystem skips folded entries during
            // score evaluation. This also covers the natural folded case.
            folded[i] = seat.folded || !seat.inHand;

            if (!folded[i]) {
                // C-02 fix (Codex mainnet-readiness audit 2026-05-26) — if
                // either of this seat's hole cards has been forfeited via
                // `DecryptSystem.expireOwnerShare`, treat the seat as a
                // forced fold. The contested pot is split among players
                // who DID reveal; the forfeiting seat keeps its remaining
                // chip stack (default loss, NOT a slash — Sahip 2026-05-27).
                // Closes the "losing player withholds owner share to freeze
                // the table" strategic-veto exploit.
                uint8 cardIdx1 = i;
                uint8 cardIdx2 = i + N;
                if (
                    decryptSystem.ownerShareForfeited(tableId, cardIdx1) ||
                    decryptSystem.ownerShareForfeited(tableId, cardIdx2)
                ) {
                    folded[i] = true;
                    // holeCards[i] stays (0, 0) — ShowdownSystem skips
                    // folded entries during score evaluation, so the
                    // forfeit kart never enters the score path.
                    continue;
                }
                // Layout: cardIdx i = first hole for slot i; cardIdx i+N = second hole.
                holeCards[i][0] = _cardEncodingFromIdentity(_recoverHole(tableId, roster, N, cardIdx1));
                holeCards[i][1] = _cardEncodingFromIdentity(_recoverHole(tableId, roster, N, cardIdx2));
            }
            // Skipped: holeCards[i] stays (0, 0); ShowdownSystem skips folded entries.
        }
    }

    function _recoverCommunity(bytes32 tableId, uint8[] memory roster, uint8 N)
        internal
        view
        returns (uint8[5] memory cards)
    {
        // Texas Hold'em deal layout — community slots after the 2N hole block:
        //   2N+0       burn (skipped)
        //   2N+1..3    flop
        //   2N+4       burn
        //   2N+5       turn
        //   2N+6       burn
        //   2N+7       river
        uint8 holeEnd = N * 2;
        uint8[5] memory idxs;
        idxs[0] = holeEnd + 1;
        idxs[1] = holeEnd + 2;
        idxs[2] = holeEnd + 3;
        idxs[3] = holeEnd + 5;
        idxs[4] = holeEnd + 7;

        for (uint256 i = 0; i < 5; i++) {
            uint8 cardIdx = idxs[i];
            BabyJub.Point memory M = _recoverPlaintext(tableId, roster, N, cardIdx, type(uint8).max);
            uint8 identity = cardLookup.cardIdOf(BabyJub.key(M));
            if (identity == 0) revert PlaintextNotInDeck(cardIdx);
            cards[i] = _cardEncodingFromIdentity(identity);
        }
    }

    function _recoverHole(bytes32 tableId, uint8[] memory roster, uint8 N, uint256 cardIdx256)
        internal
        view
        returns (uint8 identity)
    {
        // E3 (audit 2026-05-08) — explicit truncation guard. cardIdx is
        // bounded by the 52-card deck; uint8 silently truncates anything
        // ≥ 256, so a malformed caller would otherwise alias card index
        // 256 → 0 and pass the "card not in deck" check on the wrong card.
        if (cardIdx256 > 51) revert PlaintextNotInDeck(uint8(cardIdx256 & 0xFF));
        uint8 cardIdx = uint8(cardIdx256);
        if (!decryptSystem.ownerShareSubmitted(tableId, cardIdx)) {
            revert MissingOwnerShare(cardIdx);
        }
        uint8 ownerSlot = uint8(cardIdx256 % N);

        BabyJub.Point memory M = _recoverPlaintext(tableId, roster, N, cardIdx, ownerSlot);
        identity = cardLookup.cardIdOf(BabyJub.key(M));
        if (identity == 0) revert PlaintextNotInDeck(cardIdx);
    }

    /// @notice Compute M = c2 − Σshares for `cardIdx`. If `ownerSlot` ==
    ///         type(uint8).max, treat as community (N standard shares).
    ///         Otherwise treat as hole (N-1 standard shares + 1 owner share
    ///         at roster[ownerSlot]).
    function _recoverPlaintext(
        bytes32 tableId,
        uint8[] memory roster,
        uint8 N,
        uint8 cardIdx,
        uint8 ownerSlot
    ) internal view returns (BabyJub.Point memory M) {
        // Claude 2026-05-25 P0 audit — threshold guard. Each missing
        // contributor's getShare(...) returns (0,0); summing those zero
        // points into Σshares produces a corrupted M and triggers a
        // misleading PlaintextNotInDeck revert. The honest mode of failure
        // is "reveal incomplete" — surface it as ShareThresholdNotMet so the
        // caller (orchestrator, MCP preflight) can diagnose without
        // simulating the BabyJub math. Mirrors the `ownerShareSubmitted`
        // guard already in `_recoverHole`. shareCount() counts ONLY non-
        // owner shares — community needs N, hole needs N-1.
        uint8 required = ownerSlot == type(uint8).max ? N : uint8(N - 1);
        uint8 actual = decryptSystem.shareCount(tableId, cardIdx);
        if (actual < required) revert ShareThresholdNotMet(cardIdx, actual, required);

        BabyJub.Point[] memory shares = new BabyJub.Point[](N);
        for (uint8 i = 0; i < N; i++) {
            uint256 sx;
            uint256 sy;
            if (i == ownerSlot) {
                (sx, sy) = decryptSystem.getOwnerShare(tableId, cardIdx);
            } else {
                address contrib = tableSystem.getSeat(tableId, roster[i]).player;
                (sx, sy) = decryptSystem.getShare(tableId, cardIdx, contrib);
            }
            shares[i] = BabyJub.Point(sx, sy);
        }
        BabyJub.Point memory acc = BabyJub.sum(shares);

        (, , uint256 c2x, uint256 c2y) = dealSystem.cardCiphertext(tableId, cardIdx);
        M = BabyJub.sub(BabyJub.Point(c2x, c2y), acc);
    }

    /// @dev CardPointLookup identity (1..52) → HandEval card (0..51).
    function _cardEncodingFromIdentity(uint8 identity) internal pure returns (uint8) {
        return identity - 1;
    }
}
