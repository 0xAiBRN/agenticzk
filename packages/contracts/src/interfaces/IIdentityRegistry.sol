// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title IIdentityRegistry — minimal Arc ERC-8004 IdentityRegistry interface.
/// @notice Mirrors the production registry at `0x8004A818BFB912233c491871b3d84c89A494BD9e`
///         on Arc testnet. Captures the surface agenticzk actually consumes:
///         - `register(metadataURI)` — caller mints a soul-light agent NFT.
///         - `ownerOf(tokenId)` — ERC-721 owner lookup; used for tournament
///           registration ownership checks.
///         - `tokenURI(tokenId)` — metadata URI lookup.
///
/// @dev Reputation lives in a separate ReputationRegistry; orchestrator state
///      tracks tournament outcomes via events only — no on-registry writes.
interface IIdentityRegistry {
    function register(string calldata metadataURI) external;

    function ownerOf(uint256 tokenId) external view returns (address);

    function tokenURI(uint256 tokenId) external view returns (string memory);
}
