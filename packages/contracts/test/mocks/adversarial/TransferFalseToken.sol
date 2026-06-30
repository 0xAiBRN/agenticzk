// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title TransferFalseToken — non-standard ERC-20 that returns `false` instead of reverting.
/// @dev Some legacy tokens (e.g. ZRX, BAT pre-2018) fail silently by returning false.
///      Naive `token.transferFrom(...)` without return-value check will treat this as
///      success and silently lose funds. MS-2 SafeERC20 wrap (or inline `require(ok, ...)`)
///      in TournamentOrchestrator must catch this and revert with `TransferFailed`.
contract TransferFalseToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;

    string  public constant name     = "Transfer-False Mock USDC";
    string  public constant symbol   = "fUSDC";
    uint8   public constant decimals = 6;

    bool public failNext;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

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

    function setFailNext(bool fail) external {
        failNext = fail;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (failNext) {
            failNext = false;
            return false;
        }
        if (balanceOf[msg.sender] < amount) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to]         += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (failNext) {
            failNext = false;
            return false;
        }
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount) return false;
        if (balanceOf[from] < amount) return false;
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to]   += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}
