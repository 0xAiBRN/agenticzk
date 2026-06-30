// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

interface IClaimable {
    function claimPayout(uint256 agentId) external;
}

/// @title RevertingRecipient — contract recipient that reverts on incoming token transfer.
/// @dev MS-2 pull-over-push payout: agent calls `claimPayout(agentId)` and orchestrator
///      sends USDC. If the agent contract reverts on receipt, the claim must revert
///      cleanly (so other agents' claims are not blocked). This proves per-agent
///      isolation of the pull pattern.
contract RevertingRecipient {
    error AlwaysReverts();

    bool public alwaysRevert = true;

    function setRevertMode(bool on) external {
        alwaysRevert = on;
    }

    function claim(IClaimable orchestrator, uint256 agentId) external {
        orchestrator.claimPayout(agentId);
    }

    fallback() external payable {
        if (alwaysRevert) revert AlwaysReverts();
    }

    receive() external payable {
        if (alwaysRevert) revert AlwaysReverts();
    }
}
