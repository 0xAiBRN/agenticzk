// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IValidationRegistry} from "../interfaces/IValidationRegistry.sol";

/// @title MockValidationRegistry — local stand-in for Arc's ERC-8004 registry.
/// @notice Captures every `validationResponse` call and exposes the most
///         recent attestation through public getters / events. Used in
///         TournamentOrchestrator unit tests to verify that finalize emits
///         attestations when wired with a non-zero registry address.
contract MockValidationRegistry is IValidationRegistry {
    struct Response {
        bytes32 requestHash;
        uint8   response;
        string  responseURI;
        bytes32 responseHash;
        string  tag;
        address sender;
    }

    Response[] private _responses;
    mapping(bytes32 => uint256) public responseIndex; // requestHash → 1-based slot

    event ValidationResponseRecorded(
        bytes32 indexed requestHash,
        uint8 indexed response,
        address indexed sender,
        string responseURI,
        bytes32 responseHash,
        string tag
    );

    function validationResponse(
        bytes32 requestHash,
        uint8 response,
        string calldata responseURI,
        bytes32 responseHash,
        string calldata tag
    ) external {
        _responses.push(
            Response({
                requestHash: requestHash,
                response: response,
                responseURI: responseURI,
                responseHash: responseHash,
                tag: tag,
                sender: msg.sender
            })
        );
        responseIndex[requestHash] = _responses.length;
        emit ValidationResponseRecorded(
            requestHash,
            response,
            msg.sender,
            responseURI,
            responseHash,
            tag
        );
    }

    function responseCount() external view returns (uint256) {
        return _responses.length;
    }

    function responseAt(uint256 i) external view returns (Response memory) {
        return _responses[i];
    }
}
