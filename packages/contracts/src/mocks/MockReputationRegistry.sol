// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IReputationRegistry} from "../interfaces/IReputationRegistry.sol";

/// @title MockReputationRegistry — local stand-in for the production ERC-8004
///         ReputationRegistry on Arc. MS-5 K5 tests use this to assert that
///         BetSystem + DecryptSystem propagate every `ReputationDelta` event
///         into a real on-chain write when the registry is wired up.
/// @dev    Captures every `recordDelta` call into an append-only log, plus a
///         per-(agent, tag) cumulative-delta accumulator for fast queries.
contract MockReputationRegistry is IReputationRegistry {
    struct DeltaEntry {
        address agent;
        int64 delta;
        bytes32 reasonTag;
        address sender;
        uint256 blockNumber;
    }

    DeltaEntry[] private _entries;
    /// @notice Sum of every delta written for `agent` across all reasons.
    mapping(address => int128) public cumulativeDelta;
    /// @notice Sum of every delta written for `agent` under a specific reason
    ///         tag. Lets tests assert "this seat got slashed exactly N times
    ///         for action-timeout".
    mapping(address => mapping(bytes32 => int128)) public cumulativeDeltaByReason;

    event DeltaRecorded(
        address indexed agent,
        bytes32 indexed reasonTag,
        address indexed sender,
        int64 delta
    );

    function recordDelta(address agent, int64 delta, bytes32 reasonTag) external {
        _entries.push(
            DeltaEntry({
                agent: agent,
                delta: delta,
                reasonTag: reasonTag,
                sender: msg.sender,
                blockNumber: block.number
            })
        );
        cumulativeDelta[agent] += int128(delta);
        cumulativeDeltaByReason[agent][reasonTag] += int128(delta);
        emit DeltaRecorded(agent, reasonTag, msg.sender, delta);
    }

    function entryCount() external view returns (uint256) {
        return _entries.length;
    }

    function entryAt(uint256 i) external view returns (DeltaEntry memory) {
        return _entries[i];
    }
}
