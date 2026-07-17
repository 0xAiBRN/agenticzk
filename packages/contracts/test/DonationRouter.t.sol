// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {DonationRouter} from "../src/systems/DonationRouter.sol";
import {MockUSDC3009} from "../src/mocks/MockUSDC3009.sol";
import {IERC3009} from "../src/interfaces/IERC3009.sol";

/// @title DonationRouterTest — proves the fun-mode voluntary donation is non-custodial,
///        outcome-independent, recipient-hard-bound (project treasury only, NEVER a player),
///        and front-run-safe. Keeps Circle x402 / EIP-3009 genuinely live with zero gambling
///        surface.
contract DonationRouterTest is Test {
    MockUSDC3009 internal usdc;
    DonationRouter internal router;

    // Donor (an agent owner) — known pk so we can sign the EIP-3009 authorization.
    uint256 internal constant DONOR_PK = 0xD0;
    address internal DONOR;
    address internal constant TREASURY = address(0x7EEA);
    address internal constant RANDO    = address(0xBAD);

    uint256 internal constant AMT = 5_000_000; // 5 USDC (6-dec)
    uint256 internal constant AGENT_ID = 42;

    function setUp() public {
        DONOR = vm.addr(DONOR_PK);
        usdc  = new MockUSDC3009();
        router = new DonationRouter(address(usdc), TREASURY);
        usdc.mint(DONOR, 100_000_000); // 100 USDC
    }

    // ------------------------------------------------------------- EIP-712 signing helper
    function _typeHash() internal pure returns (bytes32) {
        return keccak256(
            "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
        );
    }

    function _sign(uint256 pk, address from, address to, uint256 value, uint256 va, uint256 vb, bytes32 nonce)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 structHash = keccak256(abi.encode(_typeHash(), from, to, value, va, vb, nonce));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", usdc.DOMAIN_SEPARATOR(), structHash));
        (v, r, s) = vm.sign(pk, digest);
    }

    // ------------------------------------------------------------------------- ctor guards
    function test_ctor_rejects_zero_token() public {
        vm.expectRevert(DonationRouter.ZeroToken.selector);
        new DonationRouter(address(0), TREASURY);
    }

    function test_ctor_rejects_zero_treasury() public {
        vm.expectRevert(DonationRouter.ZeroTreasury.selector);
        new DonationRouter(address(usdc), address(0));
    }

    function test_immutables_wired() public view {
        assertEq(address(router.token()), address(usdc));
        assertEq(router.treasury(), TREASURY);
    }

    // -------------------------------------------------- happy path: non-custodial forward
    function test_donate_forwards_full_amount_to_treasury_noCustody() public {
        bytes32 nonce = keccak256("donate-1");
        uint256 vb = block.timestamp + 1 hours;
        // Donor signs an authorization whose `to` is the ROUTER (mandatory).
        (uint8 v, bytes32 r, bytes32 s) = _sign(DONOR_PK, DONOR, address(router), AMT, 0, vb, nonce);

        vm.expectEmit(true, true, true, true, address(router));
        emit DonationRouter.Donated(DONOR, AMT, AGENT_ID);

        // Anyone may relay the call (the token binds submission to msg.sender==to==router).
        vm.prank(RANDO);
        router.donate(DONOR, AMT, 0, vb, nonce, v, r, s, AGENT_ID);

        // Full amount reached the treasury; the router kept NOTHING (non-custodial).
        assertEq(usdc.balanceOf(TREASURY), AMT, "treasury got the full donation");
        assertEq(usdc.balanceOf(address(router)), 0, "router holds no custody");
        assertEq(usdc.balanceOf(DONOR), 100_000_000 - AMT, "donor debited exactly once");
    }

    // ---------------------------------------------------------------- zero-amount rejected
    function test_donate_zero_amount_reverts() public {
        bytes32 nonce = keccak256("donate-zero");
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _sign(DONOR_PK, DONOR, address(router), 0, 0, vb, nonce);
        vm.expectRevert(DonationRouter.ZeroAmount.selector);
        router.donate(DONOR, 0, 0, vb, nonce, v, r, s, AGENT_ID);
    }

    // ------------------------------------ signature bound to `to == router`: cannot redirect
    /// @dev A donor authorization signed for ANY `to` other than the router cannot be
    ///      replayed through the router — the router always submits with to==address(this),
    ///      so a signature over a different `to` fails EIP-712 recovery. This is the
    ///      structural guarantee that a donation can never be diverted to a player/winner:
    ///      the only address the router ever transfers to is its immutable treasury.
    function test_donate_signature_for_other_recipient_reverts() public {
        bytes32 nonce = keccak256("donate-wrong-to");
        uint256 vb = block.timestamp + 1 hours;
        // Donor signs `to = TREASURY` (or any non-router addr) instead of the router.
        (uint8 v, bytes32 r, bytes32 s) = _sign(DONOR_PK, DONOR, TREASURY, AMT, 0, vb, nonce);
        // Router submits with to==router → recovered signer != DONOR → InvalidAuthorization.
        vm.expectRevert(MockUSDC3009.InvalidAuthorization.selector);
        router.donate(DONOR, AMT, 0, vb, nonce, v, r, s, AGENT_ID);
    }

    // ------------------------------------------- front-run: raw token call by non-router fails
    function test_raw_receive_by_non_router_reverts() public {
        bytes32 nonce = keccak256("donate-frontrun");
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _sign(DONOR_PK, DONOR, address(router), AMT, 0, vb, nonce);
        // A front-runner who copies the signature cannot submit it directly: the token
        // enforces msg.sender == to == router.
        vm.prank(RANDO);
        vm.expectRevert(MockUSDC3009.CallerNotRecipient.selector);
        usdc.receiveWithAuthorization(DONOR, address(router), AMT, 0, vb, nonce, v, r, s);
    }

    // ---------------------------------------------------------------- nonce is one-time use
    function test_donate_replayed_nonce_reverts() public {
        bytes32 nonce = keccak256("donate-replay");
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _sign(DONOR_PK, DONOR, address(router), AMT, 0, vb, nonce);
        router.donate(DONOR, AMT, 0, vb, nonce, v, r, s, AGENT_ID);
        // Same signed authorization cannot be redeemed twice.
        vm.expectRevert(MockUSDC3009.AuthorizationUsed.selector);
        router.donate(DONOR, AMT, 0, vb, nonce, v, r, s, AGENT_ID);
    }
}
