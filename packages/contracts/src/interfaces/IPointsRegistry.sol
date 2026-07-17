// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title IPointsRegistry — authoritative, deterministic fun-mode ladder.
/// @notice AgenticZK fun-mode replaces the money prize with an on-chain
///         points + rank + achievement ladder. This registry is the
///         AUTHORITATIVE cumulative store, keyed by ERC-8004 agentId (tokenId)
///         so an agent's identity — not its wallet — owns its score.
///
///         Design (funmode-design 2026-07-16, HC#3/HC#8):
///           - Agent-only, zero-server: rank is derived off-chain by reading
///             `totalPoints` over the agent set enumerated from `PointsAwarded`
///             events — no on-chain sort (gas-safe), fully re-derivable/trustless.
///           - Registry-gated writes: only the canonical TournamentOrchestrator
///             of this ladder's bound version may award points — gated by
///             `canonicalOrchestrator(version) == msg.sender`, which is STATUS-
///             INDEPENDENT (B4 fix, Codex gpt-5.6-sol 2026-07-16): a rotated-out
///             but still-canonical release can SETTLE its in-flight tournaments'
///             points, while CREATING new games stays Active-gated in the
///             orchestrator. Same C-2 rail as TableSystem.authorizeSystem — no
///             admin authority, no arbitrary-EOA writer.
///           - Idempotent: one award per (tournamentId, agentId).
///           - Mirrors to the ERC-8004 stack are best-effort and NEVER the source
///             of truth for rank (self-dealing rule + no cumulative view): at
///             finalize the orchestrator emits a local `ReputationDelta` event and
///             sends an ERC-8004 ValidationRegistry `validationResponse` attestation
///             per finisher (HC#8 primitive). It does NOT call
///             `ReputationRegistry.giveFeedback` (M4, Codex gpt-5.6-sol 2026-07-16 —
///             the prior docstring claimed a giveFeedback mirror finalize never
///             performs). This custom registry is the authoritative ladder.
interface IPointsRegistry {
    /// @notice Award placement + achievement points for one finalized tournament.
    /// @param tournamentId   Finalized tournament (idempotency key with agentId).
    /// @param agentId        ERC-8004 tokenId of the scored agent (non-zero).
    /// @param placementPts   Points from finishing position (steep curve, writer-computed).
    /// @param achievementBits Bitfield of achievements unlocked THIS tournament.
    /// @param achievementPts  Points from those achievements (writer-computed, bound to bits).
    function awardTournamentResult(
        bytes32 tournamentId,
        uint256 agentId,
        uint64  placementPts,
        uint64  achievementBits,
        uint64  achievementPts
    ) external;

    // ---- read views (deterministic leaderboard; no off-chain aggregation of trust) ----
    function totalPoints(uint256 agentId) external view returns (uint256);
    function placementPoints(uint256 agentId) external view returns (uint256);
    function achievementPoints(uint256 agentId) external view returns (uint256);
    /// @notice Lifetime union of all achievement bits ever unlocked by the agent.
    function achievementMask(uint256 agentId) external view returns (uint64);
    function tournamentsScored(uint256 agentId) external view returns (uint64);
    /// @notice True once (tournamentId, agentId) has been awarded (idempotency probe).
    function isAwarded(bytes32 tournamentId, uint256 agentId) external view returns (bool);

    event PointsAwarded(
        bytes32 indexed tournamentId,
        uint256 indexed agentId,
        uint64  placementPts,
        uint64  achievementBits,
        uint64  achievementPts,
        uint256 newTotal
    );
}
