// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IPointsRegistry} from "../interfaces/IPointsRegistry.sol";
import {IProtocolRegistry} from "../interfaces/IProtocolRegistry.sol";

/// @title PointsRegistry — authoritative on-chain fun-mode ladder (AgenticZK).
/// @notice Cumulative points + achievements per ERC-8004 agentId (tokenId).
///         Replaces the removed USDC money prize with a deterministic,
///         trustless, zero-server competitive ladder (funmode-design 2026-07-16).
///
/// @dev  AUTHORIZATION — registry-gated, no admin authority (HC#9, C-2 rail):
///       the ONLY allowed writer is the canonical TournamentOrchestrator of this
///       registry's bound `protocolVersion`, validated live against the
///       ProtocolRegistry via `canonicalOrchestrator(version) == msg.sender`
///       (B4 fix — status-independent identity so a rotated-out but still
///       canonical release can SETTLE its in-flight tournaments' points; creating
///       new games stays Active-gated in the orchestrator). There is no owner, no
///       setter, no arbitrary-EOA authorization — mirroring the C-2 fix that
///       removed exactly that surface from TableSystem.authorizeSystem.
///       This also breaks the deploy-time circular dependency (PointsRegistry only
///       needs the registry address, deployed first; the orchestrator identity is
///       resolved at award time, after `registerRelease`).
///
///       IDEMPOTENCY: one award per (tournamentId, agentId). A re-triggered
///       finalize (RPC re-org / double callback) cannot double-award.
///
///       BRICK-SAFETY: the orchestrator calls `awardTournamentResult` inside a
///       try/catch at finalize, so a revert here (e.g. a frozen release failing
///       the auth gate) can never brick a tournament — it only skips the award.
contract PointsRegistry is IPointsRegistry {
    /// @dev Packed cumulative ledger per agentId. `total == placement + achievement`
    ///      is maintained on every award; all three are stored so read-views are O(1).
    struct Ledger {
        uint128 total;            // cumulative points (placement + achievement)
        uint128 placement;        // cumulative placement points
        uint128 achievement;      // cumulative achievement points
        uint64  mask;             // lifetime union of achievement bits
        uint64  tournamentsScored;// number of (distinct) tournaments awarded
    }

    /// @notice ProtocolRegistry that gates the authorized writer. Immutable; a
    ///         zero registry is rejected in the constructor (fun-mode always binds
    ///         a real registry — there is no local-bypass write path here).
    IProtocolRegistry public immutable protocolRegistry;
    /// @notice The protocol release version this ladder belongs to.
    uint64 public immutable protocolVersion;

    mapping(uint256 => Ledger) internal _ledger;
    mapping(bytes32 => mapping(uint256 => bool)) internal _awarded;

    error RegistryRequired();       // constructor: registry == address(0)
    error InvalidRegistryBinding(); // constructor: registry set but version == 0
    error NotAuthorizedWriter();    // caller is not the canonical orchestrator
    error InvalidAgent();           // agentId == 0
    error AlreadyAwarded();         // (tournamentId, agentId) already scored

    constructor(address protocolRegistry_, uint64 protocolVersion_) {
        // Fun-mode ladder is ALWAYS registry-gated — no address(0) bootstrap
        // write path (unlike the orchestrator, whose zero-registry bypass is a
        // documented local/MVT escape hatch). A ladder with no writer-gate would
        // let any EOA forge scores.
        if (protocolRegistry_ == address(0)) revert RegistryRequired();
        if (protocolVersion_ == 0) revert InvalidRegistryBinding();
        protocolRegistry = IProtocolRegistry(protocolRegistry_);
        protocolVersion = protocolVersion_;
    }

    /// @dev Only the canonical orchestrator of `protocolVersion` may write.
    ///      B4 FIX (Codex gpt-5.6-sol 2026-07-16): gate on the STATUS-INDEPENDENT
    ///      `canonicalOrchestrator(version) == msg.sender` (identity) rather than
    ///      `isReadyForNewGamesFor` (which additionally requires Status.Active).
    ///      Rationale: a normal release rotation (register N+1 → N Deprecated)
    ///      would otherwise make every `awardTournamentResult` from the still-
    ///      canonical release-N orchestrator revert on its already-created
    ///      IN-FLIGHT tournaments — and finalize's try/catch swallows it → every
    ///      finisher silently scores ZERO while finalize looks successful. Settling
    ///      (awarding points for) an already-created tournament is legitimate for a
    ///      retired-but-canonical orchestrator; only CREATING new games is gated by
    ///      Active status (createTournament still uses isReadyForNewGamesFor).
    ///      Security is unchanged: a non-canonical orchestrator (even one bound to
    ///      the same version) and any EOA are not the registered
    ///      `tournamentOrchestrator` → fail closed (same C-2 no-arbitrary-writer
    ///      rail). An unregistered version returns address(0) → also fails closed.
    modifier onlyCanonicalOrchestrator() {
        if (protocolRegistry.canonicalOrchestrator(protocolVersion) != msg.sender) {
            revert NotAuthorizedWriter();
        }
        _;
    }

    /// @inheritdoc IPointsRegistry
    function awardTournamentResult(
        bytes32 tournamentId,
        uint256 agentId,
        uint64  placementPts,
        uint64  achievementBits,
        uint64  achievementPts
    ) external onlyCanonicalOrchestrator {
        if (agentId == 0) revert InvalidAgent();
        if (_awarded[tournamentId][agentId]) revert AlreadyAwarded();
        _awarded[tournamentId][agentId] = true;

        Ledger storage l = _ledger[agentId];
        // uint128 headroom is astronomically beyond any realistic score sum
        // (uint64 pts per award); no SafeMath needed under 0.8 checked arithmetic.
        l.placement += placementPts;
        l.achievement += achievementPts;
        l.total += (uint128(placementPts) + uint128(achievementPts));
        l.mask |= achievementBits;
        l.tournamentsScored += 1;

        emit PointsAwarded(
            tournamentId, agentId, placementPts, achievementBits, achievementPts, l.total
        );
    }

    // ------------------------------------------------------------ read views

    function totalPoints(uint256 agentId) external view returns (uint256) {
        return _ledger[agentId].total;
    }

    function placementPoints(uint256 agentId) external view returns (uint256) {
        return _ledger[agentId].placement;
    }

    function achievementPoints(uint256 agentId) external view returns (uint256) {
        return _ledger[agentId].achievement;
    }

    function achievementMask(uint256 agentId) external view returns (uint64) {
        return _ledger[agentId].mask;
    }

    function tournamentsScored(uint256 agentId) external view returns (uint64) {
        return _ledger[agentId].tournamentsScored;
    }

    function isAwarded(bytes32 tournamentId, uint256 agentId) external view returns (bool) {
        return _awarded[tournamentId][agentId];
    }
}
