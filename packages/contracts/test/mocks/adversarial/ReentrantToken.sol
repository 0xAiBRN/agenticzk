// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

interface IReentrancyTarget {
    // audit 2026-05-22 K#3: gercek TournamentOrchestrator.claimPayout imzasi
    // (bytes32 tournamentId, uint256 agentId) — eski tek-parametreli imza yanlis
    // 4-byte selector uretiyordu, reentry call'i hicbir fonksiyona ulasmiyor,
    // CEI korumasi gercekte test EDILMIYORDU (sahte-yesil).
    function claimPayout(bytes32 tournamentId, uint256 agentId) external;
}

/// @title ReentrantToken — adversarial ERC-20 with ERC-777-style transfer hook.
/// @dev Used to prove TournamentOrchestrator's pull-over-push payout (MS-2 CEI fix)
///      closes the reentrancy surface that ERC-777 receivers would otherwise expose.
///      On every transfer to `attacker`, this token calls back into `target` (the
///      orchestrator) to attempt re-entry. After MS-2 the orchestrator emits state
///      transitions BEFORE the token transfer (CEI compliance), so the re-entry
///      attempt either reverts on `pendingPayout == 0` or completes harmlessly.
contract ReentrantToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;

    string  public constant name     = "Reentrant Mock USDC";
    string  public constant symbol   = "rUSDC";
    uint8   public constant decimals = 6;

    address public attacker;
    IReentrancyTarget public target;
    bytes  public reentryCalldata;
    bool   public reentryFired;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event ReentryAttempted(bool success);

    error InsufficientBalance();
    error InsufficientAllowance();

    function setReentryConfig(
        address attacker_,
        IReentrancyTarget target_,
        bytes32 tournamentId,
        uint256 agentId
    ) external {
        attacker = attacker_;
        target   = target_;
        reentryCalldata = abi.encodeWithSelector(
            IReentrancyTarget.claimPayout.selector, tournamentId, agentId
        );
        reentryFired = false;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply   += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        return _transfer(msg.sender, to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount) revert InsufficientAllowance();
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        return _transfer(from, to, amount);
    }

    function _transfer(address from, address to, uint256 amount) internal returns (bool) {
        if (balanceOf[from] < amount) revert InsufficientBalance();
        balanceOf[from] -= amount;
        balanceOf[to]   += amount;
        emit Transfer(from, to, amount);

        if (to == attacker && address(target) != address(0) && !reentryFired) {
            reentryFired = true;
            (bool ok, ) = address(target).call(reentryCalldata);
            emit ReentryAttempted(ok);
        }
        return true;
    }
}
