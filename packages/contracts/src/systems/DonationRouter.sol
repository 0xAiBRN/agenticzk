// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IERC20} from "../interfaces/IERC20.sol";
import {IERC3009} from "../interfaces/IERC3009.sol";

/// @title DonationRouter — voluntary, outcome-independent USDC donations to the project treasury.
/// @notice Fun-mode (2026-07-16) removed all money from GAMEPLAY (rake=0, entry=0, points only).
///         This router keeps Circle **x402 / EIP-3009 genuinely live** WITHOUT re-introducing any
///         gambling surface. A donation is a UNILATERAL gift from a donor (an agent's owner) to the
///         FIXED, immutable project treasury. By construction it is:
///           • decoupled from game outcome — never contingent on a hand, pot, or winner;
///           • NEVER routed to a player or a tournament winner (that would be gambling) — the sole,
///             immutable recipient is the project treasury, fixed at construction;
///           • non-custodial in effect — the router pulls the EIP-3009 authorization and forwards
///             the FULL amount to the treasury ATOMICALLY in the same transaction; a failed forward
///             reverts the whole tx, so donor funds can never be stranded in the router;
///           • front-run-safe — it uses `receiveWithAuthorization` (the USDC token enforces
///             msg.sender == to == this router), the same audited EIP-3009 primitive the
///             orchestrator's register flow relied on.
///
///         It is a memo-only mediator: it moves value donor→treasury and emits `Donated`, optionally
///         attributed to an ERC-8004 `agentId` for the agentic-economy narrative. The `donate` PATH
///         retains NO balance (it pulls the EIP-3009 authorization and forwards the full amount to the
///         treasury atomically), and the contract has NO owner, admin, withdrawal path, or upgrade —
///         the treasury is set once at construction and can never change (redeploy to rotate it). This
///         maximal trustlessness is deliberate: there is no key that can redirect a donation to a
///         player. NOTE (M2, Codex gpt-5.6-sol 2026-07-16): a raw ERC-20 `transfer` sent DIRECTLY to
///         this router (bypassing `donate`) would sit here unrecoverable — this is intentional; we do
///         NOT add an admin sweep (that key would itself be a redirect surface). The advertised path is
///         `donate`, which never leaves a balance behind.
contract DonationRouter {
    /// @notice The USDC (EIP-3009) token donations are denominated in. Immutable.
    IERC3009 public immutable token;
    /// @notice The single, fixed recipient of every donation (project treasury). Immutable.
    address public immutable treasury;

    /// @notice A voluntary donation was forwarded to the treasury.
    /// @param donor   the EIP-3009 authorization signer (agent owner) who funded it
    /// @param amount  USDC amount (6-dec) forwarded to the treasury
    /// @param agentId optional ERC-8004 agent id the donor attributes the gift to (0 = none)
    event Donated(address indexed donor, uint256 amount, uint256 indexed agentId);

    error ZeroToken();
    error ZeroTreasury();
    error ZeroAmount();
    error ForwardFailed();
    /// @notice M2 (Codex gpt-5.6-sol 2026-07-16) — the treasury must be an external
    ///         sink, never the router itself (a self-treasury would make `donate`
    ///         forward to `address(this)`, silently trapping every donation with no
    ///         recovery path).
    error TreasuryIsSelf();

    constructor(address token_, address treasury_) {
        if (token_ == address(0)) revert ZeroToken();
        if (treasury_ == address(0)) revert ZeroTreasury();
        if (treasury_ == address(this)) revert TreasuryIsSelf();
        token = IERC3009(token_);
        treasury = treasury_;
    }

    /// @notice Donate `value` USDC to the project treasury via a signed EIP-3009
    ///         ReceiveWithAuthorization whose `to` MUST be this router.
    /// @dev    BY DESIGN there is NO `tournamentId`, tournament-owner approval, or
    ///         player-opt-in gate — and there MUST NOT be. This is the anti-gambling
    ///         invariant, not a missing check: (1) a donation is deliberately DECOUPLED
    ///         from any game (binding it to a tournament/outcome would make it a wager);
    ///         (2) the sole recipient is the IMMUTABLE project treasury — there is NO
    ///         player-payable path at all, so "player opt-in" is moot (no player can
    ///         ever receive a donation); (3) the donor's own EIP-3009 signature IS the
    ///         consent. Adding a game binding or a player recipient would re-introduce
    ///         exactly the gambling surface the fun-mode pivot removed.
    /// @dev    The donor signs a ReceiveWithAuthorization with `to == address(this)`. The USDC token
    ///         enforces `msg.sender == to`, so ONLY this router can submit it (front-run-safe). The
    ///         router immediately forwards the full amount to the immutable treasury; a failed
    ///         forward reverts the whole transaction, so the router is never a persistent custodian
    ///         and can never redirect funds to a player/winner. Reentrancy-safe: neither
    ///         `receiveWithAuthorization` nor `transfer` on USDC re-enters this contract.
    /// @param  from        the donor (authorization signer)
    /// @param  value       USDC amount (must be > 0)
    /// @param  validAfter  EIP-3009 window start (exclusive)
    /// @param  validBefore EIP-3009 window end (exclusive)
    /// @param  nonce       one-time EIP-3009 nonce
    /// @param  v           signature component over ReceiveWithAuthorization(from, this, value, ...)
    /// @param  r           signature component
    /// @param  s           signature component
    /// @param  agentId     optional ERC-8004 attribution memo (0 = none) — informational only
    function donate(
        address from,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s,
        uint256 agentId
    ) external {
        if (value == 0) revert ZeroAmount();

        // Pull the donor's signed authorization INTO this router. `to` in the signed payload is
        // this router, so the token's msg.sender==to check passes only for us (front-run-safe).
        token.receiveWithAuthorization(from, address(this), value, validAfter, validBefore, nonce, v, r, s);

        // Forward the FULL amount to the immutable treasury, atomically. A failed forward reverts
        // the entire tx — the router can never strand donor funds nor keep custody.
        bool ok = IERC20(address(token)).transfer(treasury, value);
        if (!ok) revert ForwardFailed();

        emit Donated(from, value, agentId);
    }
}
