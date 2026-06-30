// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title IReputationRegistry — minimal surface for on-chain reputation deltas.
/// @notice MS-5 K5 wires BetSystem + DecryptSystem `ReputationDelta` events
///         into a real on-chain registry. The expected production target is
///         Arc's ERC-8004 ReputationRegistry (`0x8004B663…`), but its on-chain
///         surface has not been independently verified by this codebase yet.
///
/// @dev    This interface defines a **generic** delta-recording surface (one
///         entry per offence, signed delta + reason tag). When deploying
///         against the production Arc registry, an adapter contract may be
///         required if the live ABI diverges (e.g. uses ratingId / score
///         range / ERC-721 tokenId rather than (address, int64, bytes32)).
///
///         Consumers (BetSystem, DecryptSystem) call via try/catch so a
///         misconfigured or reverting registry can never brick the game flow.
///         Setting the registry to address(0) disables on-chain writes
///         entirely — the legacy `ReputationDelta` event remains the source
///         of truth in that mode (Faz 1 behaviour preserved).
///
///         The reason tag is a short bytes32 keccak256-able label such as
///         "action-timeout" or "decrypt-timeout"; off-chain analyzers can
///         hash known labels for indexing without storing arbitrary strings
///         on-chain.
interface IReputationRegistry {
    /// @notice Record a reputation delta for `agent`.
    /// @param agent      The agent's wallet address (matches msg.sender of the
    ///                   poker-table action that triggered the delta).
    /// @param delta      Signed reputation change. Negative for slashing,
    ///                   positive reserved for future "good behaviour" rewards
    ///                   (currently unused — all on-chain writes are negative).
    /// @param reasonTag  Short label identifying the rule. Examples:
    ///                   keccak256("action-timeout"), keccak256("decrypt-timeout"),
    ///                   keccak256("slashed-3-timeout").
    function recordDelta(address agent, int64 delta, bytes32 reasonTag) external;
}
