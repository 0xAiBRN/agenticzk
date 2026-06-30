// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title FreezableUSDC — ERC-20 that reverts on transfer to/from a frozen
///        address, modeling Circle USDC's blacklist (centre.io blacklister).
/// @dev   Fund-lock regression (2026-06-09, risk-defteri N6 / audit F1+F2): a
///        rake recipient (houseTreasury / tournament creator) whose address
///        Circle freezes makes every `transfer(frozen, amt)` revert. Under the
///        OLD push-rake path that revert happened inside `_runFinalize` BEFORE
///        the per-agent `pendingPayout` writes, so one frozen recipient bricked
///        finalize for EVERY player — the entire prize pool locked forever. The
///        pull-rake fix accrues rake to `pendingRake` (cannot revert) and moves
///        the transfer into `claimRake`, isolating the failure to the frozen
///        recipient's own claim. This mock drives that regression test.
contract FreezableUSDC {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public frozen;
    uint256 public totalSupply;
    string  public constant name     = "Freezable Mock USDC";
    string  public constant symbol   = "fzUSDC";
    uint8   public constant decimals = 6;

    error AccountFrozen();
    error InsufficientBalance();
    error InsufficientAllowance();

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event FrozenSet(address indexed account, bool frozen);

    /// @notice Freeze/unfreeze an address (models Circle's blacklister role).
    function setFrozen(address account, bool isFrozen) external {
        frozen[account] = isFrozen;
        emit FrozenSet(account, isFrozen);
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
        if (frozen[msg.sender] || frozen[to]) revert AccountFrozen();
        if (balanceOf[msg.sender] < amount)   revert InsufficientBalance();
        balanceOf[msg.sender] -= amount;
        balanceOf[to]         += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (frozen[from] || frozen[to]) revert AccountFrozen();
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount)         revert InsufficientAllowance();
        if (balanceOf[from] < amount) revert InsufficientBalance();
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to]   += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}
