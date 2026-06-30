// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title MockShuffleVerifiers — configurable Groth16 verifier stub for the
///        ZK Shuffle Gas commitment circuits.
/// @notice One contract satisfies all four verifier interfaces DealSystem
///         wires — `IShuffleFirstVerifier` / `IShuffleLastVerifier` (both
///         `uint256[211]`), `IShuffleMidVerifier` (`uint256[4]`) and
///         `IDeckCommitVerifier` (`uint256[209]`) — via three `verifyProof`
///         overloads that differ only in the public-signal array length.
///
/// @dev Why a mock here. DealSystem's job under test is the STATE MACHINE:
///      round dispatch (first/mid/last), the B-pattern commitment chain
///      (`inputCommit == _deckCommitment`), seat ordering, the DA-fault
///      adjudication and MB-1 boycott bookkeeping. None of that needs a real
///      Groth16 proof — it needs the verifier to return true or false on
///      demand. Real-proof correctness for the three shuffle circuits + the
///      deck-commit circuit is covered separately by
///      `ZkGasShuffleVerifiers.t.sol` with snarkjs-generated fixtures.
///      `setOk(false)` drives the `InvalidProof` branches.
contract MockShuffleVerifiers {
    bool public ok = true;

    function setOk(bool v) external {
        ok = v;
    }

    /// @dev Serves IShuffleFirstVerifier AND IShuffleLastVerifier (211 signals).
    function verifyProof(
        uint256[2] calldata,
        uint256[2][2] calldata,
        uint256[2] calldata,
        uint256[211] calldata
    ) external view returns (bool) {
        return ok;
    }

    /// @dev Serves IShuffleMidVerifier (4 signals).
    function verifyProof(
        uint256[2] calldata,
        uint256[2][2] calldata,
        uint256[2] calldata,
        uint256[4] calldata
    ) external view returns (bool) {
        return ok;
    }

    /// @dev Serves IDeckCommitVerifier (209 signals).
    function verifyProof(
        uint256[2] calldata,
        uint256[2][2] calldata,
        uint256[2] calldata,
        uint256[209] calldata
    ) external view returns (bool) {
        return ok;
    }
}
