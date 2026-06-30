// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IIdentityRegistry} from "../interfaces/IIdentityRegistry.sol";

/// @title MockIdentityRegistry — local-only stand-in for Arc's production
///        ERC-8004 IdentityRegistry.
/// @notice Identical surface to the live `0x8004A818…` registry, plus a
///         `registerFor(owner, uri)` test convenience that mints to an
///         arbitrary address and returns the token id (production `register`
///         only mints to msg.sender and emits the id via event).
contract MockIdentityRegistry is IIdentityRegistry {
    uint256 public nextTokenId = 1;

    mapping(uint256 => address) private _owner;
    mapping(uint256 => string)  private _tokenURI;

    error AgentNotFound();
    error EmptyMetadata();

    event AgentRegistered(uint256 indexed tokenId, address indexed owner, string metadataURI);

    function register(string calldata metadataURI) external {
        if (bytes(metadataURI).length == 0) revert EmptyMetadata();
        uint256 tokenId = nextTokenId++;
        _owner[tokenId] = msg.sender;
        _tokenURI[tokenId] = metadataURI;
        emit AgentRegistered(tokenId, msg.sender, metadataURI);
    }

    /// @notice Test-only: mint to `owner` directly and return the new token id.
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
