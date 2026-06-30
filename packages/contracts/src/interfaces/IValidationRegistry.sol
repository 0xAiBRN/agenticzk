// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title IValidationRegistry — minimal Arc ERC-8004 ValidationRegistry surface.
/// @notice Mirrors the production registry at `0x8004Cb1BF31DAf7788923b405b754f57acEB4272`
///         on Arc testnet.
///
/// agenticzk only consumes `validationResponse` (post-tournament attestation
/// emitted by the orchestrator after a successful finalize). The full surface
/// is documented for reference but other functions are out-of-scope for the
/// MVT contract layer — they belong to the agent-runner layer where third
/// parties open requests and validators reply.
///
/// `response` is interpreted by the registry as a uint8 status code; this
/// codebase always uses `1` to mean "ACCEPT / success" for finalize.
interface IValidationRegistry {
    function validationResponse(
        bytes32 requestHash,
        uint8 response,
        string calldata responseURI,
        bytes32 responseHash,
        string calldata tag
    ) external;
}
