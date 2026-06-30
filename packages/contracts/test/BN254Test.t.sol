// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {BN254Test} from "../src/verifiers/BN254Test.sol";

/// @notice Lokal smoke test — anvil bn254 precompile destekler.
/// Arc testnet'te aynı test GO/NO-GO kararını verir (Milestone 1 Gün 1).
contract BN254TestTest is Test {
    BN254Test internal verifier;

    function setUp() public {
        verifier = new BN254Test();
    }

    function test_precompileReachable_local() public view {
        bool reachable = verifier.testPrecompileReachable();
        assertTrue(reachable, "bn254 pairing precompile at 0x08 must be reachable");
    }

    function test_pairingIdentity_local() public {
        (bool success, uint256 gasUsed) = verifier.testPairingIdentity();
        assertTrue(success, "e(g1,g2) * e(-g1,g2) must equal 1 (pairing identity)");
        emit log_named_uint("pairing gas cost", gasUsed);
        // MS-6 regression guard: 2026-05-04 baseline = 113_228 gas (Arc bn254
        // precompile, 2-pair check). Tightened from 500K to 125K so a silent
        // 4× cost regression doesn't slip through CI.
        assertLt(gasUsed, 125_000, "bn254 pairing gas regression");
    }
}
