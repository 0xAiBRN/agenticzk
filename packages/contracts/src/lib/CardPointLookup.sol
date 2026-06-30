// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {BabyJub} from "./BabyJub.sol";

/// @title CardPointLookup - Maps a BabyJubJub point M = k·G to its card identity k.
/// @notice ElGamal plaintexts in our deck are points m_k = k·G for k = 1..52.
///         After Showdown collects all decrypt shares, the showdown invoker
///         computes M = c2 - Σshares on-chain (BabyJub.sub) and asks this
///         contract: "which card is M?". A constant-time mapping[bytes32]
///         lookup answers in ~2.1K gas — orders of magnitude cheaper than
///         brute-forcing 52 scalar mults inside the EVM.
///
/// @dev The 52 points m_k are precomputed off-chain by
///      `packages/circuits/scripts/gen-card-points.mjs` and uploaded
///      via batched `setCards()` calls. We hash on-chain so there is
///      exactly one keccak implementation in the trust path (the EVM's).
///
///      Init flow:
///        1. `constructor()` records the deployer; the contract starts
///           empty + unlocked.
///        2. `setCards(start, end, xs, ys)` × N — deployer uploads card
///           points in strictly sequential batches. Each entry is checked
///           for on-curve + prime-order subgroup + deduplication before
///           being stored.
///        3. `lock()` — deployer finalizes once nextSlot == 52. After
///           lock, setCards always reverts; the mapping is effectively
///           immutable.
///
///      Why batched: BabyJub.isInPrimeOrderSubgroup costs ~575K gas per
///      point (bn254 scalar mult). 52 points in a single constructor =
///      ~30M gas, which exceeds Arc's per-tx block gas limit. Splitting
///      into ~13-point batches (one per suit) keeps each tx ~7-8M gas.
///
///      Card identity convention (matches the rest of the codebase, e.g.
///      HandEval and shuffle plaintext encoding):
///        k = 1..13   → 2..A of clubs
///        k = 14..26  → 2..A of diamonds
///        k = 27..39  → 2..A of hearts
///        k = 40..52  → 2..A of spades
contract CardPointLookup {
    /// @notice keccak256(abi.encodePacked(x, y))  →  card identity k (1..52).
    ///         Returns 0 for unknown points, which the caller treats as a
    ///         hard failure (mental-poker invariant violation).
    mapping(bytes32 => uint8) public cardIdOf;

    /// @notice Address that deployed the contract. Only this address may
    ///         call `setCards` or `lock`.
    address public immutable deployer;

    /// @notice True once `lock()` has been called. While false the mapping
    ///         is still under deployer control; once true it is permanent.
    bool public locked;

    /// @notice Next card index awaiting initialization (0..52). Strict
    ///         sequential — `setCards(start, ...)` reverts unless
    ///         `start == nextSlot`, so batches cannot skip or overlap.
    uint8 public nextSlot;

    /// @notice M-4 fix (derin audit 2026-06-10) — last verified point of the
    ///         canonical k·G chain, carried across batches so a split load
    ///         (CARD_BATCH_SIZE>1 batches) still enforces point[k]==point[k-1]+G.
    ///         Written once per batch (not per card) to keep deploy gas low.
    uint256 private _lastX;
    uint256 private _lastY;

    error LengthMismatch();
    error DuplicatePoint();
    error GeneratorMismatch();
    error PointOffCurve(uint8 cardIdx);
    error PointNotInSubgroup(uint8 cardIdx);
    error NotDeployer();
    error AlreadyLocked();
    error InvalidRange();
    error IncompleteInit();
    /// @notice M-4 fix (derin audit 2026-06-10) — slot `cardIdx` is a valid
    ///         deck point but NOT the canonical `cardIdx·G`. setCards used to
    ///         accept any on-curve / prime-order / distinct permutation of the
    ///         52 points, so a deployer could silently mislabel cards (wrong
    ///         showdown winner). The k·G generator-chain check now binds the
    ///         table content on-chain.
    error NonCanonicalPoint(uint8 cardIdx);

    constructor() {
        deployer = msg.sender;
    }

    /// @notice Batch-initialize cards in the half-open range [start, end).
    /// @dev Strict sequential: `start` must equal the current `nextSlot`.
    ///      Each entry is validated (isOnCurve + isInPrimeOrderSubgroup +
    ///      duplicate detection) before its mapping entry is written.
    ///      The first batch (start == 0) additionally enforces that
    ///      xs[0]/ys[0] equal the canonical BabyJubJub generator.
    /// @param start First card index (0-based). Must equal `nextSlot`.
    /// @param end   One past last card index. Must be > start and ≤ 52.
    /// @param xs    x-coords for slots [start, end). Length must equal end-start.
    /// @param ys    y-coords parallel to xs.
    function setCards(
        uint8 start,
        uint8 end,
        uint256[] memory xs,
        uint256[] memory ys
    ) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (locked) revert AlreadyLocked();
        if (start != nextSlot) revert InvalidRange();
        if (end <= start || end > 52) revert InvalidRange();

        uint256 batchLen = uint256(end) - uint256(start);
        if (xs.length != batchLen || ys.length != batchLen) revert LengthMismatch();

        // MS-4 K1 — first slot must equal canonical BabyJubJub generator.
        if (start == 0) {
            if (xs[0] != BabyJub.GX || ys[0] != BabyJub.GY) revert GeneratorMismatch();
        }

        // M-4 fix (derin audit 2026-06-10) — running k·G accumulator. Loaded
        // from the previous batch's last point (storage), chained in memory
        // within the batch, written back once at the end (cheap).
        uint256 runX = _lastX;
        uint256 runY = _lastY;

        for (uint256 i = 0; i < batchLen; i++) {
            uint8 cardIdx = uint8(uint256(start) + i + 1); // 1..52
            BabyJub.Point memory p = BabyJub.Point(xs[i], ys[i]);
            if (!BabyJub.isOnCurve(p)) {
                revert PointOffCurve(cardIdx);
            }
            // MB-2 (audit 2026-05-13): reject torsion points. BabyJubJub cofactor h=8
            // — a point can be on-curve yet outside the prime-order subgroup, enabling
            // small-subgroup attacks (3-bit DLP brute force → card secret leak).
            // gen-card-points.mjs already uses Base8, so this is defense-in-depth at
            // deploy time, not a runtime hot path.
            if (!BabyJub.isInPrimeOrderSubgroup(p)) {
                revert PointNotInSubgroup(cardIdx);
            }
            // M-4 fix — canonical k·G chain. cardIdx 1 is pinned to G by the
            // GeneratorMismatch check above; every later slot must equal the
            // previous point + G (i.e. cardIdx·G). This binds the 52-card table
            // content to the deterministic generator chain on-chain, so a
            // deployer cannot load a valid-but-permuted point set that would
            // silently mislabel cards at showdown (C3/HC#11 silent-substitution).
            if (cardIdx != 1) {
                BabyJub.Point memory expected =
                    BabyJub.add(BabyJub.Point(runX, runY), BabyJub.Point(BabyJub.GX, BabyJub.GY));
                if (p.x != expected.x || p.y != expected.y) {
                    revert NonCanonicalPoint(cardIdx);
                }
            }
            runX = p.x;
            runY = p.y;

            bytes32 k = keccak256(abi.encodePacked(xs[i], ys[i]));
            if (cardIdOf[k] != 0) revert DuplicatePoint();
            cardIdOf[k] = cardIdx;
        }

        _lastX = runX;
        _lastY = runY;
        nextSlot = end;
    }

    /// @notice Finalize initialization. Only the deployer can call, and
    ///         only after all 52 cards are loaded. After lock(),
    ///         `setCards` permanently reverts — the mapping is frozen.
    function lock() external {
        if (msg.sender != deployer) revert NotDeployer();
        if (locked) revert AlreadyLocked();
        if (nextSlot != 52) revert IncompleteInit();
        locked = true;
    }

    /// @notice Convenience accessor — same as `cardIdOf[k]` but explicit.
    function lookup(bytes32 pointKey) external view returns (uint8) {
        return cardIdOf[pointKey];
    }
}
