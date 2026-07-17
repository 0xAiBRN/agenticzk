// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title IProtocolRegistry
/// @notice Minimal gate dependency consumed by TournamentOrchestrator (HC#11
///         versioning). The full `ProtocolRegistry` contract lives at
///         `../systems/ProtocolRegistry.sol`; the orchestrator only needs the
///         `isReadyForNewGames(version)` view so a retired/ClaimsOnly/Frozen
///         release cannot accept NEW escrow. Importing this slim interface
///         (instead of the full contract) keeps the orchestrator's --via-ir
///         compilation surface small.
interface IProtocolRegistry {
    function isReadyForNewGames(uint64 version) external view returns (bool);

    /// @notice HIGH-1 — orchestrator-bound gate. createTournament passes
    ///         `address(this)` so a non-canonical orchestrator bound to the
    ///         same version cannot open escrow. See ProtocolRegistry.sol.
    function isReadyForNewGamesFor(uint64 version, address orchestrator)
        external
        view
        returns (bool);

    /// @notice NF-1 (hard audit 2026-06-03) — canonical tableSystem lookup.
    ///         `TournamentOrchestrator.bindTable` compares the bound table against
    ///         this so a malicious creator cannot bind a FAKE TableSystem (one that
    ///         merely accepts the reverse-bind) and later drain escrow via
    ///         `finalizeFromCallback`. Returns address(0) for an unregistered
    ///         version (the orchestrator guard then short-circuits; createTournament
    ///         already blocks unknown versions). A registered version returns its
    ///         canonical table regardless of lifecycle status — the table identity
    ///         does not change when a release is retired.
    function canonicalTableSystem(uint64 version) external view returns (address);

    /// @notice C-2 (deep audit 2026-06-29) — true iff `systemAddr` is one of the 6
    ///         canonical MUTATOR systems of a REGISTERED version. False for
    ///         version 0 / unregistered / address(0) (fail-closed). Consumed by
    ///         TableSystem.authorizeSystem to reject arbitrary-EOA authorization.
    function isCanonicalSystem(uint64 version, address systemAddr) external view returns (bool);

    /// @notice B4 (Codex gpt-5.6-sol 2026-07-16) — canonical orchestrator of a
    ///         version, status-INDEPENDENT (mirror of canonicalTableSystem).
    ///         Consumed by PointsRegistry so a RETIRED release's orchestrator can
    ///         still SETTLE (award points for) its already-created in-flight
    ///         tournaments — separating "settle existing games" authority (this,
    ///         identity-only) from "create new games" authority
    ///         (isReadyForNewGamesFor, Active-gated). Returns address(0) for an
    ///         unregistered version → the writer-gate fails closed.
    function canonicalOrchestrator(uint64 version) external view returns (address);
}
