// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title GasGriefRegistry — ERC-8004 IdentityRegistry mock that wastes gas on every call.
/// @dev MS-1 + MS-4 use case: any external call to a registry from inside the orchestrator
///      should not be able to grief the entire transaction. If a malicious registry burns
///      1M gas on `ownerOf` / `tokenURI`, the orchestrator must (a) bound the gas via
///      `call{gas: X}` or (b) rely on view calls that the EVM already gas-caps via 63/64
///      rule. This mock is the test harness for proving the bound holds.
///
/// Skeleton — full plumbing fleshed out in MS-1 / MS-4 when DKG enforce + decrypt
/// boycott tests need it. Current version: configurable gas burn per call.
contract GasGriefRegistry {
    uint256 public gasBurnPerCall = 1_000_000;
    mapping(uint256 => address) private _owners;

    event GasBurned(uint256 estimated);

    function setGasBurn(uint256 amount) external {
        gasBurnPerCall = amount;
    }

    function setOwner(uint256 tokenId, address owner) external {
        _owners[tokenId] = owner;
    }

    function ownerOf(uint256 tokenId) external returns (address) {
        _burnGas(gasBurnPerCall);
        return _owners[tokenId];
    }

    function _burnGas(uint256 target) internal {
        uint256 startGas = gasleft();
        uint256 dummy;
        while (startGas - gasleft() < target) {
            unchecked { dummy = dummy + 1; }
        }
        emit GasBurned(startGas - gasleft());
    }
}
