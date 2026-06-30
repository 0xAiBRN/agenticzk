// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title IERC3009 — EIP-3009 Transfer With Authorization
/// @notice Subset of the FiatTokenV2 (Circle USDC v2) authorization
///         interface used by `TournamentOrchestrator.registerWithAuthorization`.
///         Verified live on Arc testnet 2026-05-06: USDC at
///         `0x3600000000000000000000000000000000000000` exposes
///         `name() = "USDC"`, `version() = "2"`, `DOMAIN_SEPARATOR()`
///         non-zero, and `receiveWithAuthorization` returns the
///         documented "authorization is expired" revert string when
///         called with a stale window (proving the function is wired).
///
///         Two flavors:
///         - `transferWithAuthorization`: any relayer can submit, `to`
///           is unconstrained. Exposed to mempool front-runners (a
///           replayer can copy the signature and submit before the
///           legitimate relayer; nonces protect against re-replay but
///           not against ordering races).
///         - `receiveWithAuthorization`: signer's `to` MUST equal
///           `msg.sender`. Only the addressed recipient can submit, so
///           the orchestrator (set as `to` in the signed payload)
///           cannot be impersonated by a front-runner.
///
///         agenticzk uses `receiveWithAuthorization` exclusively
///         (caller signs to=orchestrator, orchestrator submits) so
///         the prepay step is atomic with the ledger credit and
///         register step within a single transaction.
interface IERC3009 {
    /// @notice EIP-3009: authorize a one-shot transfer payable only to a
    ///         specific `to` address (recipient must call this function).
    /// @param  from         signer of the off-chain authorization payload
    /// @param  to           recipient address (must equal msg.sender)
    /// @param  value        amount transferred from `from` to `to`
    /// @param  validAfter   timestamp before which the authorization is invalid
    /// @param  validBefore  timestamp after which the authorization is invalid
    /// @param  nonce        unique 32-byte nonce (one-time use per signer)
    /// @param  v,r,s        EIP-712 ECDSA signature components
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;

    /// @notice True if `nonce` for `authorizer` has already been redeemed.
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);

    /// @notice EIP-712 domain separator — needed by callers when building
    ///         the typed-data payload off-chain.
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}
