// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {BabyJub} from "../../src/lib/BabyJub.sol";
import {DealSystem} from "../../src/systems/DealSystem.sol";

/// @title SessionPkPoP — test helper for the C-1 Schnorr proof-of-possession.
/// @notice Produces a VALID Schnorr PoP (matching DealSystem.publishSessionPk's
///         on-chain verify byte-for-byte) for a known discrete-log `sk`, then
///         pranks `who` and publishes. Lets the existing fixtures keep using
///         their known keys (sk=1 for Base8, skJ-1 / skJ-2 for the 2/3-seat
///         splits) without regenerating any circuit/deck fixture.
///
/// @dev The Fiat-Shamir challenge encoding here MUST stay byte-identical to
///      DealSystem.publishSessionPk (POP_DOMAIN, chainid, dealSystem addr,
///      tableId, msg.sender, pk, R). The nonce is deterministic per (t,who,sk)
///      — fine for tests (the contract never sees the nonce; reuse only matters
///      across the real cross-table leak scenario, which tests don't hit).
library SessionPkPoP {
    bytes32 internal constant POP_DOMAIN =
        keccak256("AgenticZK.DealSystem.SessionPkPoP.v1");

    /// @dev The single-party fixture joint secret key — `gen-shuffle-encrypt-input.js`
    ///      uses sk = 1111...1111 (mod subOrder) to encrypt the committed deck.
    function fixtureJointSk() internal pure returns (uint256) {
        return
            1111111111111111111111111111111111111111111111111111111 %
            BabyJub.SUBGROUP_ORDER;
    }

    /// @notice Build a valid PoP for `sk` and publish it as `who`.
    function publish(Vm vm, DealSystem deals, bytes32 t, address who, uint256 sk) internal {
        (uint256 pkX, uint256 pkY, uint256 Rx, uint256 Ry, uint256 s) = proof(deals, t, who, sk);
        vm.prank(who);
        deals.publishSessionPk(t, pkX, pkY, Rx, Ry, s);
    }

    /// @notice Compute (pk, R, s) for a valid PoP without broadcasting — for the
    ///         negative tests that feed a deliberately-bad value.
    function proof(DealSystem deals, bytes32 t, address who, uint256 sk)
        internal
        view
        returns (uint256 pkX, uint256 pkY, uint256 Rx, uint256 Ry, uint256 s)
    {
        uint256 L = BabyJub.SUBGROUP_ORDER;
        BabyJub.Point memory base = BabyJub.Point(BabyJub.GX, BabyJub.GY);
        BabyJub.Point memory pk = BabyJub.scalarMul(base, sk);
        // Deterministic non-zero nonce; regen-on-degenerate (negligible).
        uint256 r = uint256(keccak256(abi.encodePacked(t, who, sk, "pop-nonce"))) % L;
        if (r == 0) r = 1;
        BabyJub.Point memory R = BabyJub.scalarMul(base, r);
        uint256 e = uint256(keccak256(abi.encode(
            POP_DOMAIN, block.chainid, address(deals),
            t, who, pk.x, pk.y, R.x, R.y
        ))) % L;
        if (e == 0) {
            r = (r + 1) % L;
            if (r == 0) r = 1;
            R = BabyJub.scalarMul(base, r);
            e = uint256(keccak256(abi.encode(
                POP_DOMAIN, block.chainid, address(deals),
                t, who, pk.x, pk.y, R.x, R.y
            ))) % L;
        }
        s = addmod(r, mulmod(e, sk, L), L);
        if (s == 0) s = 1; // never happens for the fixed fixture sks
        return (pk.x, pk.y, R.x, R.y, s);
    }
}
