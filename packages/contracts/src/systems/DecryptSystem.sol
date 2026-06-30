// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {DealSystem} from "./DealSystem.sol";
import {TableSystem} from "./TableSystem.sol";
import {IReputationRegistry} from "../interfaces/IReputationRegistry.sol";
import {BabyJub} from "../lib/BabyJub.sol";

/// @dev Snarkjs auto-exported Groth16 verifier for elgamal_decrypt.circom.
///      Public signals layout (6): pk[2] + c1[2] + d[2].
interface IDecryptVerifier {
    function verifyProof(
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint256[6] calldata pubSignals
    ) external view returns (bool);
}

/// @title DecryptSystem - Partial-decryption share collector for encrypted decks.
/// @notice Each agent publishes their share d_i = sk_i * c1 for a given card,
///         accompanied by an ElGamalDecryptShare proof that binds d_i to a
///         committed pk_i. Once the per-card threshold is met, `RevealReady`
///         fires and off-chain listeners can recover the plaintext point
///         m = c2 - Σd_i.
///
/// @dev Per-card threshold (B3.7.A — real mental poker):
///         - Hole cards (cardIdx < 2N where N = hand roster seats): threshold = N-1.
///           The hole-card owner is contract-blocked from submitting their own share
///           on-chain. Owner combines the N-1 published shares with their privately
///           held (sk_owner * c1) off-chain to recover plaintext. A 3rd-party
///           observer with N-1 shares but no sk_owner cannot recover the card
///           (BabyJub DLP holds).
///         - Community cards (flop/turn/river slots): threshold = N. Plaintext
///           public once threshold met.
///         - Burn / unused slots: threshold = 0 (submission rejected outright).
///
///      Texas Hold'em deal layout enforced by `_dealRoleOf`:
///         cardIdx 0..2N-1   → hole, owner = roster[cardIdx % N]
///         cardIdx 2N        → burn (pre-flop)
///         cardIdx 2N+1..+3  → flop community
///         cardIdx 2N+4      → burn (pre-turn)
///         cardIdx 2N+5      → turn community
///         cardIdx 2N+6      → burn (pre-river)
///         cardIdx 2N+7      → river community
///         cardIdx >= 2N+8   → unused
///
///      Plaintext-point summation is deliberately kept off-chain (MVT). A
///      Solidity BabyJub add would add ~80K gas per share and isn't needed for
///      mental-poker fairness: the proofs bound to pk_i + c1 are sufficient
///      for cryptographic soundness.
contract DecryptSystem {
    enum CardRole { Unused, Hole, Burn, Community }

    DealSystem public immutable dealSystem;
    TableSystem public immutable tableSystem;
    IDecryptVerifier public immutable verifier;
    /// @notice MS-5 K5 — optional ERC-8004 ReputationRegistry. address(0) =
    ///         legacy event-only mode. Same fail-safe pattern as BetSystem.
    IReputationRegistry public immutable reputationRegistry;

    /// @notice MS-5 K5 — pre-hashed reason tags written to the on-chain
    ///         registry. Mirrors the legacy `ReputationDelta` reason strings.
    bytes32 public constant REPUTATION_REASON_DECRYPT_TIMEOUT = keccak256("decrypt-timeout");
    bytes32 public constant REPUTATION_REASON_SLASHED_3_DECRYPT_TIMEOUT = keccak256("slashed-3-decrypt-timeout");

    /// @notice MS-1 G11 base decrypt-share timeout (seconds). Anyone may
    ///         arm a deadline via `armDecryptDeadline`; once it elapses,
    ///         `expireDecrypt` slashes the boycotting agents and voids the
    ///         hand so the table doesn't freeze.
    uint64 public constant DECRYPT_TIMEOUT_BASE = 60;

    /// @notice C-02 fix — hole-card owner showdown share timeout (seconds).
    ///         A showdown participant has this long to publish their own
    ///         hole-card share once any caller arms the deadline. Mirrors
    ///         `DECRYPT_TIMEOUT_BASE` for the standard N-1 share collection,
    ///         intentionally short because the owner already holds their
    ///         own secret and the share is a single proof generation.
    uint64 public constant OWNER_SHARE_TIMEOUT_BASE = 60;

    /// @notice MS-1 K5 — number of consecutive decrypt boycotts that trigger
    ///         the heavy slash (mirrors BetSystem.SLASH_TIMEOUT_THRESHOLD).
    ///         Counter resets on any successful share submission by the same
    ///         seat. Cross-system aggregation lives in MS-5 ReputationRegistry.
    uint8 public constant SLASH_TIMEOUT_THRESHOLD = 3;

    /// @dev Per-table hand epoch (B3.7.F-1). Incremented by `resetForNextHand`
    ///      so every per-card mapping below is implicitly scoped to the current
    ///      hand. This makes reset O(1) (no per-cardIdx iteration), and immune
    ///      to roster changes (eliminated seats, leaveTable, etc.) — old shares
    ///      simply live in a stale epoch sub-mapping that nothing reads.
    mapping(bytes32 => uint32) public handEpoch;

    /// @notice MS-1 G11 — per-card decrypt deadline (epoch-scoped, like
    ///         `_shares`). Zero means "not armed yet". Re-armed transparently
    ///         on each new hand because the epoch sub-key changes.
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => uint64))) private _decryptDeadline;

    /// @notice MS-1 K5 — per-(table, seat) consecutive decrypt-boycott streak.
    ///         Persists across hands; reset by any successful share submission
    ///         from the same seat.
    mapping(bytes32 => mapping(uint8 => uint8)) public consecutiveDecryptTimeouts;

    // tableId => cardIdx => epoch => contributor => submitted d (point).
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => mapping(address => uint256[2])))) private _shares;
    // tableId => cardIdx => epoch => number of distinct contributors.
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => uint8))) private _shareCount;
    // tableId => cardIdx => epoch => already revealed?
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => bool))) private _revealed;

    // Hole-owner showdown shares (B3.7.E). Stored in a parallel mapping so the
    // B3.7.A invariant — "owner cannot submit via the standard path" — stays
    // intact for normal play; this slot is only writable when the table has
    // entered Showdown and is read by ShowdownInvoker.
    // tableId => cardIdx => epoch => owner d (point).
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => uint256[2]))) private _ownerShares;
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => bool))) private _ownerShareSubmitted;

    /// @notice C-02 fix (Codex mainnet-readiness audit 2026-05-26) —
    ///         per-(table, hole-card, epoch) deadline for hole-card owner
    ///         to publish their showdown share. Anyone may arm in
    ///         `Phase.Showdown`; first arm wins (re-arm reverts with
    ///         `DeadlineAlreadyArmed`). Zero means "not armed yet".
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => uint64))) private _ownerShareDeadline;
    /// @notice C-02 fix — set by `expireOwnerShare` once the owner-share
    ///         deadline elapses without a submission. ShowdownInvoker
    ///         treats the holding seat as a forced-fold for that card,
    ///         so the showdown proceeds without the missing kart and the
    ///         pot is distributed among players who DID reveal. Forfeit
    ///         is per-card: forfeiting either of a seat's two hole cards
    ///         forces that seat out of showdown evaluation.
    ///
    ///         Per Sahip 2026-05-27 decision: this is forced default loss,
    ///         NOT a punitive slash — the seat keeps its remaining chip
    ///         stack and can sit the next hand. The only thing they lose
    ///         is the contested pot, which would have been lost anyway
    ///         had they shown a worse hand. Strategic veto is closed.
    mapping(bytes32 => mapping(uint8 => mapping(uint32 => bool))) private _ownerShareForfeited;

    error DealNotInitialized();
    error InvalidCard();
    error InvalidProof();
    error DuplicateContributor();
    error AlreadyRevealed();
    error HoleOwnerCannotSubmit();
    error CardNotDecryptable();
    error TableHasNoPlayers();
    error NotInShowdown();
    error NotHoleOwner();
    error OwnerShareAlreadySubmitted();
    error ResetNotAllowedYet();
    error NotAuthorized();
    error DeadlineNotArmed();
    error DeadlineNotExpired();
    error DeadlineAlreadyArmed();
    /// @notice 2026-05-10 — Codex audit High #8 fix. Shuffle round'ları
    ///         tamamlanmadan decrypt share submit edilmeye çalışıldı; sonraki
    ///         `submitShuffle` ciphertext'i mutate ederse erken share stale
    ///         olur (Σ d_i = c2 - m hesabı kırılır). Tüm roster.length round
    ///         bitmeden decrypt başlamamalı.
    error ShuffleNotComplete();
    /// @notice MS-4 B (replay protection) — `msg.sender` has not registered a
    ///         per-table session pk via `DealSystem.publishSessionPk`. Random
    ///         outside addresses cannot inject shares.
    error SessionPkNotPublished();
    /// @notice MS-4 B (replay protection) — `contributorPk` does not match the
    ///         caller's registered session pk. Forwarding another agent's
    ///         (pk, d, proof) tuple under one's own sender is rejected.
    error ContributorPkMismatch();
    /// @notice C-02A (audit codextest2 2026-05-08) — caller is not in the
    ///         current `DealSystem.handRoster`. Off-roster (eliminated,
    ///         never-seated) addresses with a published session pk cannot
    ///         pad the decrypt threshold.
    error NotInHandRoster();
    /// @notice C-02B (audit codextest2 2026-05-08) — submission/arm rejected
    ///         because the table phase has not advanced to the corresponding
    ///         betting street. Hole shares require >= Preflop, flop >= Flop,
    ///         turn >= Turn, river >= River.
    error PhaseTooEarly();
    /// @notice Audit-2026-05-14 P0-2 — `d` (partial decrypt share) point is
    ///         not on the BabyJubJub curve. The Groth16 circuit binds
    ///         `d == sk · c1` arithmetically but does NOT constrain `d` to
    ///         the curve equation, so a malicious agent could pass arbitrary
    ///         `(x, y)` if the SNARK is replayed under a forged sk. Cheap
    ///         on-curve guard (~5K gas, pure addmod/mulmod) closes the
    ///         off-curve injection vector. `c1`'s subgroup membership is
    ///         already guaranteed by the shuffle pipeline (BabyJub.add only
    ///         produces in-subgroup outputs), so a per-share
    ///         `isInPrimeOrderSubgroup` (~570K gas) is not needed here.
    ///         Reference: ../../.../.audit/2026-05-14_22-50_full-audit.md P0.2
    ///         + .research/.../agent-ekosistemi-audit-input.md Hexens torsion
    ///         attack class.
    error OffCurveShare();
    error EmptyDecryptBatch();
    error DecryptBatchLengthMismatch();
    /// @notice C-02 fix — `expireOwnerShare` called twice for the same
    ///         (tableId, cardIdx, epoch). First call already set the
    ///         forfeit flag; second is a no-op so we surface it.
    error AlreadyForfeited();

    event PartialShareSubmitted(
        bytes32 indexed tableId,
        uint8 indexed cardIdx,
        address indexed contributor,
        uint256 dX,
        uint256 dY,
        uint8 sharesCollected
    );
    event RevealReady(bytes32 indexed tableId, uint8 indexed cardIdx, uint256 c2X, uint256 c2Y);
    event OwnerShareSubmitted(
        bytes32 indexed tableId,
        uint8 indexed cardIdx,
        address indexed owner,
        uint256 dX,
        uint256 dY
    );
    /// @notice C-02 fix — hole-card owner showdown share deadline armed.
    ///         After this UNIX timestamp anyone may call
    ///         `expireOwnerShare(tableId, cardIdx)` to force-fold the
    ///         holding seat for this hand.
    event OwnerShareDeadlineArmed(
        bytes32 indexed tableId,
        uint8 indexed cardIdx,
        address indexed by,
        uint64 deadline
    );
    /// @notice C-02 fix — hole-card owner missed their share deadline; the
    ///         holding seat is force-folded for showdown evaluation. The
    ///         seat keeps its remaining chip stack — this is default-loss,
    ///         NOT a slash (Sahip 2026-05-27).
    event OwnerShareForfeited(
        bytes32 indexed tableId,
        uint8 indexed cardIdx,
        uint8 indexed holeSlot,
        address owner
    );
    event DecryptReset(bytes32 indexed tableId, address indexed by, uint8 rosterSize);
    /// @notice MS-1 G11 — share-collection deadline armed for `cardIdx`. Anyone
    ///         may arm; first arm wins (subsequent arms revert with
    ///         DeadlineAlreadyArmed). Cleared every new hand by epoch bump.
    event DecryptDeadlineArmed(
        bytes32 indexed tableId,
        uint8 indexed cardIdx,
        address indexed by,
        uint64 deadline
    );
    /// @notice MS-1 G11 — emitted for every roster member that withheld their
    ///         decrypt share when `expireDecrypt` consumed an expired deadline.
    ///         Hole-card owner is excluded because they're contract-blocked
    ///         from submitting on the standard path.
    event DecryptBoycott(
        bytes32 indexed tableId,
        uint8 indexed cardIdx,
        uint8 indexed seatIdx,
        address player
    );
    /// @notice MS-1 G11 / MS-5 K5 hook — same imza as BetSystem so off-chain
    ///         reputation aggregators consume both event sources uniformly.
    event ReputationDelta(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        int64 delta,
        string reason
    );
    /// @notice MS-1 K5 — fired when `consecutiveDecryptTimeouts` reaches the
    ///         threshold. Same imza as BetSystem.Slashed so MS-5 can index a
    ///         single topic across both sources.
    event Slashed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        uint8 timeoutCount,
        string reason
    );

    /// @param dealSystem_           Required DealSystem.
    /// @param verifier_             Required ElGamalDecryptShare Groth16 verifier.
    /// @param tableSystem_          Required TableSystem.
    /// @param reputationRegistry_   Optional ERC-8004 ReputationRegistry.
    ///                              Pass address(0) for event-only mode.
    constructor(
        address dealSystem_,
        address verifier_,
        address tableSystem_,
        address reputationRegistry_
    ) {
        dealSystem = DealSystem(dealSystem_);
        verifier = IDecryptVerifier(verifier_);
        tableSystem = TableSystem(tableSystem_);
        reputationRegistry = IReputationRegistry(reputationRegistry_);
    }

    /// @notice MS-5 K5 — emitted when an on-chain reputation write throws.
    event ReputationWriteFailed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        bytes32 reasonTag,
        bytes reason
    );

    function _recordReputation(
        bytes32 tableId,
        uint8 seatIdx,
        address player,
        int64 delta,
        bytes32 reasonTag
    ) private {
        if (address(reputationRegistry) == address(0)) return;
        try reputationRegistry.recordDelta(player, delta, reasonTag) {
        } catch (bytes memory reason) {
            emit ReputationWriteFailed(tableId, seatIdx, reasonTag, reason);
        }
    }

    /// @notice Submit a partial-decryption share for one card.
    /// @param tableId         deal identifier (must be initDeal'd)
    /// @param cardIdx         0..DECK_SIZE-1
    /// @param contributorPk   agent's committed public key (bound into proof)
    /// @param d               partial share = sk_contrib * c1 (bound into proof)
    /// @param pA,pB,pC        Groth16 proof points
    function submitPartialDecryptShare(
        bytes32 tableId,
        uint8 cardIdx,
        uint256[2] calldata contributorPk,
        uint256[2] calldata d,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) external {
        if (!dealSystem.isInitialized(tableId)) revert DealNotInitialized();
        if (cardIdx >= dealSystem.DECK_SIZE()) revert InvalidCard();
        // Audit-2026-05-14 P0-2 — `d` BabyJubJub on-curve guard. Reject off-curve
        // share before any verifier work (cheap, ~5K gas).
        if (!BabyJub.isOnCurve(BabyJub.Point(d[0], d[1]))) revert OffCurveShare();
        // 2026-05-10 — Codex audit High #8 fix: tüm roster üyeleri shuffle
        // round'larını tamamlamadan decrypt share kabul edilmemeli. Aksi
        // halde sonraki submitShuffle ciphertext mutate ederse erken share
        // (m_old = c2_old - Σ d_i) sonraki round'larda anlamını yitirir.
        if (dealSystem.shuffleRound(tableId) != dealSystem.handRoster(tableId).length) {
            revert ShuffleNotComplete();
        }
        uint32 ep = handEpoch[tableId];
        if (_revealed[tableId][cardIdx][ep]) revert AlreadyRevealed();
        if (_shares[tableId][cardIdx][ep][msg.sender][0] != 0 ||
            _shares[tableId][cardIdx][ep][msg.sender][1] != 0) revert DuplicateContributor();

        // MS-4 B (replay protection) — caller must own the contributorPk they
        // claim. Without this, an attacker could replay another agent's valid
        // (pk, d, proof) tuple under their own sender, double-counting a share
        // and corrupting m = c2 - Σ d_i.
        _enforceContributorPkBinding(tableId, contributorPk);

        // Threshold + hole-owner enforcement live in a helper to keep this
        // function below Yul's stack-too-deep limit (no via-ir).
        uint8 threshold = _classifyAndAuthorize(tableId, cardIdx, msg.sender);

        _verifyAndStore(tableId, cardIdx, contributorPk, d, pA, pB, pC, threshold, ep);

        // MS-1 K5 — successful submission resets the consecutive-decrypt-timeout
        // streak for the caller's seat. Only resets when there's a streak to
        // clear (avoids redundant SSTORE on the happy path).
        (uint8 callerSeat, bool hasSeat) = tableSystem.seatOf(tableId, msg.sender);
        if (hasSeat && consecutiveDecryptTimeouts[tableId][callerSeat] != 0) {
            consecutiveDecryptTimeouts[tableId][callerSeat] = 0;
        }
    }

    /// @notice Submit this caller's partial-decryption shares for several cards in one tx.
    /// @dev Intended for flop reveal: the same agent can submit three community-card
    ///      proofs atomically while every proof is still verified on chain.
    function submitPartialDecryptShares(
        bytes32 tableId,
        uint8[] calldata cardIdxs,
        uint256[2] calldata contributorPk,
        uint256[2][] calldata d,
        uint256[2][] calldata pA,
        uint256[2][2][] calldata pB,
        uint256[2][] calldata pC
    ) external {
        uint256 n = cardIdxs.length;
        if (n == 0) revert EmptyDecryptBatch();
        if (d.length != n || pA.length != n || pB.length != n || pC.length != n) {
            revert DecryptBatchLengthMismatch();
        }
        if (!dealSystem.isInitialized(tableId)) revert DealNotInitialized();
        if (dealSystem.shuffleRound(tableId) != dealSystem.handRoster(tableId).length) {
            revert ShuffleNotComplete();
        }
        _enforceContributorPkBinding(tableId, contributorPk);

        uint32 ep = handEpoch[tableId];
        for (uint256 i = 0; i < n; i++) {
            _submitPartialDecryptShareAtEpoch(
                tableId,
                cardIdxs[i],
                contributorPk,
                d[i],
                pA[i],
                pB[i],
                pC[i],
                ep
            );
        }

        (uint8 callerSeat, bool hasSeat) = tableSystem.seatOf(tableId, msg.sender);
        if (hasSeat && consecutiveDecryptTimeouts[tableId][callerSeat] != 0) {
            consecutiveDecryptTimeouts[tableId][callerSeat] = 0;
        }
    }

    /// @notice Hole-card owner reveals their own share at Showdown (B3.7.E).
    ///         The standard `submitPartialDecryptShare` path blocks owners
    ///         (B3.7.A privacy invariant); this endpoint is the only way to
    ///         pierce that block, and only while the table is in Showdown.
    ///         The same DLEQ proof — d = sk · c1 — is verified against the
    ///         committed `contributorPk`, so an owner cannot lie about their
    ///         secret-key share.
    function submitOwnerShareForShowdown(
        bytes32 tableId,
        uint8 cardIdx,
        uint256[2] calldata contributorPk,
        uint256[2] calldata d,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) external {
        if (!dealSystem.isInitialized(tableId)) revert DealNotInitialized();
        if (cardIdx >= dealSystem.DECK_SIZE()) revert InvalidCard();
        // Audit-2026-05-14 P0-2 — `d` BabyJubJub on-curve guard. Same rationale
        // as `submitPartialDecryptShare`: SNARK does not constrain `d` to the
        // curve, so off-curve injection must be blocked at the contract layer.
        if (!BabyJub.isOnCurve(BabyJub.Point(d[0], d[1]))) revert OffCurveShare();
        uint32 ep = handEpoch[tableId];
        if (_ownerShareSubmitted[tableId][cardIdx][ep]) revert OwnerShareAlreadySubmitted();

        if (tableSystem.getTable(tableId).phase != TableSystem.Phase.Showdown) {
            revert NotInShowdown();
        }

        // Must be an actual hole card AND the caller must be its owner.
        uint8[] memory roster = dealSystem.handRoster(tableId);
        uint8 N = uint8(roster.length);
        if (N == 0) revert TableHasNoPlayers();
        (CardRole role, uint8 slot) = _dealRoleOf(cardIdx, N);
        if (role != CardRole.Hole) revert CardNotDecryptable();
        if (msg.sender != tableSystem.getSeat(tableId, roster[slot]).player) {
            revert NotHoleOwner();
        }

        // MS-4 B (replay protection) — owner must claim their own session pk.
        // The `NotHoleOwner` check above already pins `msg.sender` to the
        // hole-card seat, but we still enforce contributorPk == sessionPkOf(sender)
        // so the DLEQ proof's pk signal is bound to the on-chain audit trail
        // (no off-curve / second-channel pk substitution).
        _enforceContributorPkBinding(tableId, contributorPk);

        // Re-use the same DLEQ verifier path as standard shares.
        _verifyOwnerShare(tableId, cardIdx, contributorPk, d, pA, pB, pC);

        _ownerShares[tableId][cardIdx][ep][0] = d[0];
        _ownerShares[tableId][cardIdx][ep][1] = d[1];
        _ownerShareSubmitted[tableId][cardIdx][ep] = true;

        emit OwnerShareSubmitted(tableId, cardIdx, msg.sender, d[0], d[1]);
    }

    /// @notice C-02 fix (Codex mainnet-readiness audit 2026-05-26) — arm
    ///         a deadline for the hole-card owner to publish their
    ///         showdown share. Anyone may arm. First arm wins; re-arm
    ///         reverts with `DeadlineAlreadyArmed`. Cleared automatically
    ///         next hand via the epoch bump. Closes the "losing player
    ///         withholds owner share to freeze the table" strategic-veto
    ///         exploit.
    function armOwnerShareDeadline(bytes32 tableId, uint8 cardIdx) external {
        if (!dealSystem.isInitialized(tableId)) revert DealNotInitialized();
        if (cardIdx >= dealSystem.DECK_SIZE()) revert InvalidCard();
        if (tableSystem.getTable(tableId).phase != TableSystem.Phase.Showdown) {
            revert NotInShowdown();
        }
        uint8[] memory roster = dealSystem.handRoster(tableId);
        uint8 N = uint8(roster.length);
        if (N == 0) revert TableHasNoPlayers();
        (CardRole role, ) = _dealRoleOf(cardIdx, N);
        if (role != CardRole.Hole) revert CardNotDecryptable();

        uint32 ep = handEpoch[tableId];
        if (_ownerShareSubmitted[tableId][cardIdx][ep]) revert OwnerShareAlreadySubmitted();
        if (_ownerShareDeadline[tableId][cardIdx][ep] != 0) revert DeadlineAlreadyArmed();

        uint64 deadline = uint64(block.timestamp) + OWNER_SHARE_TIMEOUT_BASE;
        _ownerShareDeadline[tableId][cardIdx][ep] = deadline;
        emit OwnerShareDeadlineArmed(tableId, cardIdx, msg.sender, deadline);
    }

    /// @notice C-02 fix — expire the hole-card owner's deadline once
    ///         elapsed without submission. Anyone may call. Sets the
    ///         `_ownerShareForfeited` flag for this (tableId, cardIdx,
    ///         epoch); ShowdownInvoker reads this and treats the holding
    ///         seat as a forced fold for showdown evaluation. Idempotent:
    ///         a second call after forfeit reverts with `AlreadyForfeited`.
    ///         The owner keeps their remaining chip stack — this is
    ///         default loss, NOT a slash (Sahip 2026-05-27 decision).
    function expireOwnerShare(bytes32 tableId, uint8 cardIdx) external {
        if (!dealSystem.isInitialized(tableId)) revert DealNotInitialized();
        if (cardIdx >= dealSystem.DECK_SIZE()) revert InvalidCard();

        uint32 ep = handEpoch[tableId];
        uint64 deadline = _ownerShareDeadline[tableId][cardIdx][ep];
        if (deadline == 0) revert DeadlineNotArmed();
        if (block.timestamp < deadline) revert DeadlineNotExpired();
        if (_ownerShareSubmitted[tableId][cardIdx][ep]) revert OwnerShareAlreadySubmitted();
        if (_ownerShareForfeited[tableId][cardIdx][ep]) revert AlreadyForfeited();

        uint8[] memory roster = dealSystem.handRoster(tableId);
        uint8 N = uint8(roster.length);
        if (N == 0) revert TableHasNoPlayers();
        (CardRole role, uint8 holeSlot) = _dealRoleOf(cardIdx, N);
        if (role != CardRole.Hole) revert CardNotDecryptable();

        _ownerShareForfeited[tableId][cardIdx][ep] = true;
        address owner_ = tableSystem.getSeat(tableId, roster[holeSlot]).player;
        emit OwnerShareForfeited(tableId, cardIdx, holeSlot, owner_);
    }

    /// @notice C-02 view — ShowdownInvoker reads this to decide whether to
    ///         skip the hole card's contribution and treat the holding
    ///         seat as a forced fold. Per-epoch so old-hand forfeits don't
    ///         bleed into new hands.
    function ownerShareForfeited(bytes32 tableId, uint8 cardIdx) external view returns (bool) {
        return _ownerShareForfeited[tableId][cardIdx][handEpoch[tableId]];
    }

    /// @notice C-02 view — current deadline for owner share submission.
    ///         Zero before arm or after epoch bump.
    function ownerShareDeadline(bytes32 tableId, uint8 cardIdx) external view returns (uint64) {
        return _ownerShareDeadline[tableId][cardIdx][handEpoch[tableId]];
    }

    /// @notice Bump the per-hand epoch so all per-card share state (shares,
    ///         shareCount, revealed, ownerShare, ownerShareSubmitted) becomes
    ///         logically empty for the next hand without touching 52 storage
    ///         slots. Companion to `DealSystem.resetDealForNextHand`
    ///         (B3.7.F-1, Hold'em uyum G1).
    /// @dev    Guards:
    ///           - `TableSystem.phase == Complete` (set by `endHand`).
    ///           - Caller must be an authorized system on the table
    ///             (HandFlowRouter) — Finding-2 removed the admin EOA branch.
    ///         O(1) gas — single SSTORE on `handEpoch[tableId]`. Old-epoch
    ///         storage is permanently dead but never read again, so no
    ///         correctness or privacy concern; refunds from clean-up don't
    ///         apply at MVT scale.
    function resetForNextHand(bytes32 tableId) external {
        TableSystem.Table memory tbl = tableSystem.getTable(tableId);
        if (tbl.phase != TableSystem.Phase.Complete) revert ResetNotAllowedYet();
        // Finding-2 (pre-mainnet audit 2026-05-21) — authorized systems only
        // (HandFlowRouter). Table admin EOA runtime branch removed (HC#9).
        if (!tableSystem.isAuthorized(tableId, msg.sender)) {
            revert NotAuthorized();
        }
        unchecked { handEpoch[tableId] += 1; }
        emit DecryptReset(tableId, msg.sender, uint8(dealSystem.handRoster(tableId).length));
    }

    // ---------------------------------------------------------------
    // MS-1 G11 — boycott countermeasure
    // ---------------------------------------------------------------

    /// @notice Arm a per-card decrypt deadline. Anyone may call. Idempotent
    ///         in the sense that re-arming the same (tableId, cardIdx, epoch)
    ///         tuple reverts — the first arm wins and locks the timer for the
    ///         hand. Resets automatically for the next hand because the epoch
    ///         sub-key changes.
    /// @dev    The card must belong to a class that actually requires shares
    ///         (Hole or Community). Burn / Unused slots reject the arm — there
    ///         would be nothing to expire.
    function armDecryptDeadline(bytes32 tableId, uint8 cardIdx) external {
        if (!dealSystem.isInitialized(tableId)) revert DealNotInitialized();
        if (cardIdx >= dealSystem.DECK_SIZE()) revert InvalidCard();

        uint8 N = uint8(dealSystem.handRoster(tableId).length);
        if (N == 0) revert TableHasNoPlayers();
        (CardRole role, ) = _dealRoleOf(cardIdx, N);
        if (role != CardRole.Hole && role != CardRole.Community) revert CardNotDecryptable();

        // C-02B (audit codextest2 2026-05-08) — community kart için ilgili
        // street'ten önce arm reddedilir (WaitingForPlayers'da bir aktörün
        // decrypt timer'ı tetikleyip diğerlerini default-fold/slash'a
        // sürüklemesini engeller). Hole için arm her zaman serbest — hole
        // share'leri owner share + Showdown gate ile zaten korunuyor.
        if (role == CardRole.Community) {
            TableSystem.Phase phase = tableSystem.getTable(tableId).phase;
            uint16 ci = uint16(cardIdx);
            uint16 holeEnd = uint16(N) * 2;
            // Flop slots are holeEnd+1..holeEnd+3 (NOT the burn at holeEnd, NOT
            // holeEnd+4). Explicit lower bound keeps the burn/unused slot below
            // the flop window out of the Flop branch.
            if (ci >= holeEnd + 1 && ci <= holeEnd + 3) {
                if (uint8(phase) < uint8(TableSystem.Phase.Flop)) revert PhaseTooEarly();
            } else if (ci == holeEnd + 5) {
                if (uint8(phase) < uint8(TableSystem.Phase.Turn)) revert PhaseTooEarly();
            } else if (ci == holeEnd + 7) {
                if (uint8(phase) < uint8(TableSystem.Phase.River)) revert PhaseTooEarly();
            }
        }

        uint32 ep = handEpoch[tableId];
        if (_revealed[tableId][cardIdx][ep]) revert AlreadyRevealed();
        if (_decryptDeadline[tableId][cardIdx][ep] != 0) revert DeadlineAlreadyArmed();

        uint64 deadline = uint64(block.timestamp) + DECRYPT_TIMEOUT_BASE;
        _decryptDeadline[tableId][cardIdx][ep] = deadline;
        emit DecryptDeadlineArmed(tableId, cardIdx, msg.sender, deadline);
    }

    /// @notice Consume an expired decrypt deadline. Anyone may call. Iterates
    ///         the roster, slashes every contributor that hasn't published a
    ///         share for `cardIdx` (hole-card owner exempt — contract-blocked
    ///         on the standard submission path), and voids the hand so the
    ///         table doesn't freeze. Refunds run inside `TableSystem.voidHand`.
    /// @dev    Emits `DecryptBoycott` + `ReputationDelta(-10)` per offender,
    ///         then `TableSystem.voidHand(tableId, "decrypt-timeout")`. Caller
    ///         doesn't have to be the hole-card owner — any party can rescue
    ///         a frozen table.
    function expireDecrypt(bytes32 tableId, uint8 cardIdx) external {
        if (!dealSystem.isInitialized(tableId)) revert DealNotInitialized();
        if (cardIdx >= dealSystem.DECK_SIZE()) revert InvalidCard();

        uint32 ep = handEpoch[tableId];
        uint64 deadline = _decryptDeadline[tableId][cardIdx][ep];
        if (deadline == 0) revert DeadlineNotArmed();
        if (block.timestamp < deadline) revert DeadlineNotExpired();
        if (_revealed[tableId][cardIdx][ep]) revert AlreadyRevealed();

        uint8[] memory roster = dealSystem.handRoster(tableId);
        uint8 N = uint8(roster.length);
        if (N == 0) revert TableHasNoPlayers();

        (CardRole role, uint8 holeSlot) = _dealRoleOf(cardIdx, N);
        if (role != CardRole.Hole && role != CardRole.Community) revert CardNotDecryptable();

        address holeOwner = (role == CardRole.Hole)
            ? tableSystem.getSeat(tableId, roster[holeSlot]).player
            : address(0);

        (uint8[] memory offenders, uint8[] memory eliminate) =
            _slashBoycotters(tableId, cardIdx, ep, roster, holeOwner);

        // Mark the deadline consumed so a re-call after voidHand-clears would
        // need a fresh arm in the next hand (epoch bump handles that).
        _decryptDeadline[tableId][cardIdx][ep] = 0;

        // F-02 — void the hand: boycotters forfeit their contribution to the
        // honest seats, and a third consecutive timeout eliminates them.
        // Refund + forfeit run inside the call. DecryptSystem must be
        // authorized on the table (admin grants this once at table setup).
        tableSystem.voidHand(tableId, "decrypt-timeout", offenders, eliminate);
    }

    /// @notice View the currently-armed deadline for `cardIdx` in this hand.
    ///         Returns 0 when no deadline is armed (or it was consumed/expired
    ///         by `expireDecrypt`).
    function decryptDeadline(bytes32 tableId, uint8 cardIdx) external view returns (uint64) {
        return _decryptDeadline[tableId][cardIdx][handEpoch[tableId]];
    }

    /// @dev Roster walk extracted to keep `expireDecrypt`'s frame under the
    ///      stack-too-deep limit (no via-ir).
    /// @dev F-02 — returns the boycotting seats (`offenders`, forfeit their
    ///      contribution) and the subset (`eliminate`) that hit the consecutive
    ///      decrypt-timeout threshold and must be removed from the tournament.
    function _slashBoycotters(
        bytes32 tableId,
        uint8 cardIdx,
        uint32 ep,
        uint8[] memory roster,
        address holeOwner
    ) private returns (uint8[] memory offenders, uint8[] memory eliminate) {
        uint8[] memory offTmp = new uint8[](roster.length);
        uint8[] memory elimTmp = new uint8[](roster.length);
        uint256 offCount = 0;
        uint256 elimCount = 0;
        for (uint256 i = 0; i < roster.length; i++) {
            uint8 seatIdx = roster[i];
            address player = tableSystem.getSeat(tableId, seatIdx).player;
            if (player == holeOwner) continue;
            uint256[2] storage existing = _shares[tableId][cardIdx][ep][player];
            if (existing[0] != 0 || existing[1] != 0) continue;

            emit DecryptBoycott(tableId, cardIdx, seatIdx, player);
            emit ReputationDelta(tableId, seatIdx, -10, "decrypt-timeout");
            _recordReputation(tableId, seatIdx, player, -10, REPUTATION_REASON_DECRYPT_TIMEOUT);

            uint8 streak = consecutiveDecryptTimeouts[tableId][seatIdx] + 1;
            consecutiveDecryptTimeouts[tableId][seatIdx] = streak;
            offTmp[offCount++] = seatIdx;
            if (streak >= SLASH_TIMEOUT_THRESHOLD) {
                emit Slashed(tableId, seatIdx, streak, "slashed-3-decrypt-timeout");
                emit ReputationDelta(tableId, seatIdx, -50, "slashed-3-decrypt-timeout");
                _recordReputation(tableId, seatIdx, player, -50, REPUTATION_REASON_SLASHED_3_DECRYPT_TIMEOUT);
                elimTmp[elimCount++] = seatIdx;
            }
        }
        // Trim the work arrays to the exact offender / eliminate counts so the
        // slices handed to `voidHand` carry no trailing garbage seats.
        offenders = new uint8[](offCount);
        for (uint256 i = 0; i < offCount; i++) offenders[i] = offTmp[i];
        eliminate = new uint8[](elimCount);
        for (uint256 i = 0; i < elimCount; i++) eliminate[i] = elimTmp[i];
    }

    function _verifyOwnerShare(
        bytes32 tableId,
        uint8 cardIdx,
        uint256[2] calldata contributorPk,
        uint256[2] calldata d,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) private view {
        uint256[6] memory sig;
        (uint256 c1x, uint256 c1y, , ) = dealSystem.cardCiphertext(tableId, cardIdx);
        sig[0] = contributorPk[0];
        sig[1] = contributorPk[1];
        sig[2] = c1x;
        sig[3] = c1y;
        sig[4] = d[0];
        sig[5] = d[1];
        if (!verifier.verifyProof(pA, pB, pC, sig)) revert InvalidProof();
    }

    /// @dev MS-4 B — bind caller to their registered session pk. Reverts when
    ///      the caller has not published a session pk for this table or the
    ///      submitted `contributorPk` doesn't match it.
    function _enforceContributorPkBinding(
        bytes32 tableId,
        uint256[2] calldata contributorPk
    ) private view {
        (uint256 expectedX, uint256 expectedY) = dealSystem.sessionPkOf(tableId, msg.sender);
        if (expectedX == 0 && expectedY == 0) revert SessionPkNotPublished();
        if (contributorPk[0] != expectedX || contributorPk[1] != expectedY) {
            revert ContributorPkMismatch();
        }
    }

    function _submitPartialDecryptShareAtEpoch(
        bytes32 tableId,
        uint8 cardIdx,
        uint256[2] calldata contributorPk,
        uint256[2] calldata d,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint32 ep
    ) private {
        if (cardIdx >= dealSystem.DECK_SIZE()) revert InvalidCard();
        if (!BabyJub.isOnCurve(BabyJub.Point(d[0], d[1]))) revert OffCurveShare();
        if (_revealed[tableId][cardIdx][ep]) revert AlreadyRevealed();
        if (_shares[tableId][cardIdx][ep][msg.sender][0] != 0 ||
            _shares[tableId][cardIdx][ep][msg.sender][1] != 0) revert DuplicateContributor();

        uint8 threshold = _classifyAndAuthorize(tableId, cardIdx, msg.sender);
        _verifyAndStore(tableId, cardIdx, contributorPk, d, pA, pB, pC, threshold, ep);
    }

    function _classifyAndAuthorize(bytes32 tableId, uint8 cardIdx, address submitter)
        private
        view
        returns (uint8 threshold)
    {
        uint8[] memory roster = dealSystem.handRoster(tableId);
        uint8 N = uint8(roster.length);
        if (N == 0) revert TableHasNoPlayers();

        // C-02A (audit codextest2 2026-05-08) — roster membership zorunlu.
        // Eski kod sadece "owner submit edemez" kontrolü yapıyordu; eliminated
        // veya hiç oturmamış cüzdan publishSessionPk yapıp threshold'u
        // şişirebiliyordu (PoC: AuditPoCDecryptRosterMembershipTest).
        bool inRoster = false;
        for (uint256 i = 0; i < roster.length; i++) {
            if (tableSystem.getSeat(tableId, roster[i]).player == submitter) {
                inRoster = true;
                break;
            }
        }
        if (!inRoster) revert NotInHandRoster();

        (CardRole role, uint8 slot) = _dealRoleOf(cardIdx, N);

        // C-02B (audit codextest2 2026-05-08) — phase gate **community kartlar
        // için**. Hole standart share'i için phase gate yok: owner share +
        // Showdown gate (`submitOwnerShareForShowdown`) zaten kart açılışını
        // koruyor; N-1 standart share board info'su açığa çıkarmıyor.
        // Community share'leri ilgili street phase'ine kilitli — eski kod
        // WaitingForPlayers'da bile flop/turn/river reveal'ına izin veriyordu
        // (PoC: AuditPoCDecryptRosterMembershipTest.test_communityCardCanBeRevealedBeforeAnyTablePhaseGate).
        if (role == CardRole.Hole) {
            // Privacy invariant: hole-card owner cannot publish their own share.
            if (submitter == tableSystem.getSeat(tableId, roster[slot]).player) {
                revert HoleOwnerCannotSubmit();
            }
            return N - 1;
        }
        if (role == CardRole.Community) {
            TableSystem.Phase phase = tableSystem.getTable(tableId).phase;
            uint16 ci = uint16(cardIdx);
            uint16 holeEnd = uint16(N) * 2;
            // Layout: holeEnd+1..holeEnd+3 flop, holeEnd+5 turn, holeEnd+7 river.
            // Explicit lower bound excludes the burn slot at holeEnd.
            if (ci >= holeEnd + 1 && ci <= holeEnd + 3) {
                if (uint8(phase) < uint8(TableSystem.Phase.Flop)) revert PhaseTooEarly();
            } else if (ci == holeEnd + 5) {
                if (uint8(phase) < uint8(TableSystem.Phase.Turn)) revert PhaseTooEarly();
            } else if (ci == holeEnd + 7) {
                if (uint8(phase) < uint8(TableSystem.Phase.River)) revert PhaseTooEarly();
            }
            return N;
        }
        // Burn or Unused — no decryption path defined for these slots.
        revert CardNotDecryptable();
    }

    function _verifyAndStore(
        bytes32 tableId,
        uint8 cardIdx,
        uint256[2] calldata contributorPk,
        uint256[2] calldata d,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint8 threshold,
        uint32 ep
    ) private {
        // Verify in its own helper so the calldata ref stack slots are released
        // before we touch storage. Returns c2 for the eventual RevealReady event.
        (uint256 c2x, uint256 c2y) = _verifyShare(
            tableId, cardIdx, contributorPk, d, pA, pB, pC
        );

        _shares[tableId][cardIdx][ep][msg.sender][0] = d[0];
        _shares[tableId][cardIdx][ep][msg.sender][1] = d[1];
        uint8 count = _shareCount[tableId][cardIdx][ep] + 1;
        _shareCount[tableId][cardIdx][ep] = count;

        emit PartialShareSubmitted(tableId, cardIdx, msg.sender, d[0], d[1], count);

        if (count >= threshold) {
            _revealed[tableId][cardIdx][ep] = true;
            emit RevealReady(tableId, cardIdx, c2x, c2y);
        }
    }

    function _verifyShare(
        bytes32 tableId,
        uint8 cardIdx,
        uint256[2] calldata contributorPk,
        uint256[2] calldata d,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) private view returns (uint256 c2x, uint256 c2y) {
        uint256[6] memory sig;
        {
            (uint256 c1x, uint256 c1y, uint256 _c2x, uint256 _c2y) =
                dealSystem.cardCiphertext(tableId, cardIdx);
            sig[0] = contributorPk[0];
            sig[1] = contributorPk[1];
            sig[2] = c1x;
            sig[3] = c1y;
            c2x = _c2x;
            c2y = _c2y;
        }
        sig[4] = d[0];
        sig[5] = d[1];
        if (!verifier.verifyProof(pA, pB, pC, sig)) revert InvalidProof();
    }

    // ------------------------------------------------------------------ views

    /// @notice Threshold required for `cardIdx` on `tableId` under the current
    ///         occupied-seats roster. Returns 0 for burn / unused slots — those
    ///         reject submission outright.
    function requiredSharesFor(bytes32 tableId, uint8 cardIdx) external view returns (uint8) {
        uint8 N = uint8(dealSystem.handRoster(tableId).length);
        if (N == 0) return 0;
        (CardRole role, ) = _dealRoleOf(cardIdx, N);
        if (role == CardRole.Hole) return N - 1;
        if (role == CardRole.Community) return N;
        return 0;
    }

    /// @notice Address of the seat-player who owns `cardIdx` as a hole card.
    ///         Returns address(0) for non-hole slots or empty tables.
    function holeOwnerOf(bytes32 tableId, uint8 cardIdx) external view returns (address) {
        uint8[] memory roster = dealSystem.handRoster(tableId);
        uint8 N = uint8(roster.length);
        if (N == 0) return address(0);
        (CardRole role, uint8 slot) = _dealRoleOf(cardIdx, N);
        if (role != CardRole.Hole) return address(0);
        return tableSystem.getSeat(tableId, roster[slot]).player;
    }

    function cardRoleOf(bytes32 tableId, uint8 cardIdx) external view returns (CardRole) {
        uint8 N = uint8(dealSystem.handRoster(tableId).length);
        if (N == 0) return CardRole.Unused;
        (CardRole role, ) = _dealRoleOf(cardIdx, N);
        return role;
    }

    /// @notice Number of distinct contributors that have submitted a share for
    ///         `cardIdx` in the current hand epoch. Manual getter (the storage
    ///         is now epoch-scoped, B3.7.F-1) — ABI compatible with the prior
    ///         `mapping(... => uint8) public shareCount`.
    function shareCount(bytes32 tableId, uint8 cardIdx) external view returns (uint8) {
        return _shareCount[tableId][cardIdx][handEpoch[tableId]];
    }

    /// @notice Whether `cardIdx` has reached its threshold in the current hand.
    function revealed(bytes32 tableId, uint8 cardIdx) external view returns (bool) {
        return _revealed[tableId][cardIdx][handEpoch[tableId]];
    }

    /// @notice Whether the hole owner has published their share for `cardIdx`
    ///         in the current hand (only relevant during Showdown).
    function ownerShareSubmitted(bytes32 tableId, uint8 cardIdx) external view returns (bool) {
        return _ownerShareSubmitted[tableId][cardIdx][handEpoch[tableId]];
    }

    /// @notice The owner-submitted hole share for `cardIdx`. Returns (0, 0)
    ///         until the owner calls `submitOwnerShareForShowdown` during
    ///         Showdown. Used by ShowdownInvoker to assemble Σshares on-chain.
    function getOwnerShare(bytes32 tableId, uint8 cardIdx)
        external
        view
        returns (uint256 x, uint256 y)
    {
        uint256[2] storage s = _ownerShares[tableId][cardIdx][handEpoch[tableId]];
        return (s[0], s[1]);
    }

    function getShare(bytes32 tableId, uint8 cardIdx, address contributor)
        external
        view
        returns (uint256 x, uint256 y)
    {
        uint256[2] storage s = _shares[tableId][cardIdx][handEpoch[tableId]][contributor];
        return (s[0], s[1]);
    }

    // ------------------------------------------------------------------ internal

    /// @dev Texas Hold'em deal layout. `slot` is meaningful only for `Hole`:
    ///      it indexes into the occupied-seat roster (cardIdx % N).
    function _dealRoleOf(uint8 cardIdx, uint8 N)
        internal
        pure
        returns (CardRole role, uint8 slot)
    {
        uint16 ci = uint16(cardIdx);
        uint16 holeEnd = uint16(N) * 2;        // exclusive
        if (ci < holeEnd) return (CardRole.Hole, uint8(ci % N));
        if (ci == holeEnd)        return (CardRole.Burn, 0);      // burn pre-flop
        if (ci <= holeEnd + 3)    return (CardRole.Community, 0); // flop x3
        if (ci == holeEnd + 4)    return (CardRole.Burn, 0);      // burn pre-turn
        if (ci == holeEnd + 5)    return (CardRole.Community, 0); // turn
        if (ci == holeEnd + 6)    return (CardRole.Burn, 0);      // burn pre-river
        if (ci == holeEnd + 7)    return (CardRole.Community, 0); // river
        return (CardRole.Unused, 0);
    }
}
