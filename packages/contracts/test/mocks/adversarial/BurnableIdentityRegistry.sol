// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IIdentityRegistry} from "../../../src/interfaces/IIdentityRegistry.sol";

/// @title BurnableIdentityRegistry — MockIdentityRegistry plus a `burn` that
///        makes `ownerOf` revert, modeling a burned/unresolvable ERC-8004 agent
///        NFT.
/// @dev   Drives the NEW-CRIT-01 regression (2026-06-09): finalize must not
///        brick when a ranked agent's identity NFT can no longer be resolved.
///        Same surface as MockIdentityRegistry so it is a drop-in replacement.
contract BurnableIdentityRegistry is IIdentityRegistry {
    uint256 public nextTokenId = 1;

    mapping(uint256 => address) private _owner;
    mapping(uint256 => string)  private _tokenURI;

    error AgentNotFound();
    error EmptyMetadata();

    event AgentRegistered(uint256 indexed tokenId, address indexed owner, string metadataURI);
    event AgentBurned(uint256 indexed tokenId);

    function register(string calldata metadataURI) external {
        if (bytes(metadataURI).length == 0) revert EmptyMetadata();
        uint256 tokenId = nextTokenId++;
        _owner[tokenId] = msg.sender;
        _tokenURI[tokenId] = metadataURI;
        emit AgentRegistered(tokenId, msg.sender, metadataURI);
    }

    function registerFor(address owner, string calldata metadataURI)
        external
        returns (uint256 tokenId)
    {
        if (bytes(metadataURI).length == 0) revert EmptyMetadata();
        tokenId = nextTokenId++;
        _owner[tokenId] = owner;
        _tokenURI[tokenId] = metadataURI;
        emit AgentRegistered(tokenId, owner, metadataURI);
    }

    /// @notice Test-only: clear ownership so `ownerOf` reverts (burned NFT).
    function burn(uint256 tokenId) external {
        _owner[tokenId] = address(0);
        emit AgentBurned(tokenId);
    }

    function ownerOf(uint256 tokenId) external view returns (address) {
        address o = _owner[tokenId];
        if (o == address(0)) revert AgentNotFound();
        return o;
    }

    function tokenURI(uint256 tokenId) external view returns (string memory) {
        if (_owner[tokenId] == address(0)) revert AgentNotFound();
        return _tokenURI[tokenId];
    }
}
