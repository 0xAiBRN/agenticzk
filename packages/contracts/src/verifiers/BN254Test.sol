// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title BN254 precompile LINCHPIN test
/// @notice Milestone 1 Gün 1: Arc testnet bn254 pairing precompile (address 0x08) çalışıyor mu?
/// @dev Çalışmazsa Circom+Groth16 rotası iptal, SP1 zkVM fallback rotası açılır. Tüm plan değişir.
///
/// bn254 precompile addresses:
///   0x06 = bn256Add (G1 addition)
///   0x07 = bn256ScalarMul
///   0x08 = bn256Pairing
contract BN254Test {
    /// @notice Tautolojik pairing: e(g1, g2) * e(-g1, g2) == 1 (identity)
    /// @return success Precompile true döndürdü mü
    /// @return gasUsed Pairing call gas maliyeti
    function testPairingIdentity() external view returns (bool success, uint256 gasUsed) {
        // G1 generator
        uint256 g1x = 1;
        uint256 g1y = 2;
        // -G1 (y negasyonu mod bn254 field prime)
        uint256 negG1x = 1;
        uint256 negG1y = 21888242871839275222246405745257275088696311157297823662689037894645226208581;
        // G2 generator (x = (g2x1, g2x0), y = (g2y1, g2y0) — encoded as Fp2)
        uint256 g2x1 = 11559732032986387107991004021392285783925812861821192530917403151452391805634;
        uint256 g2x0 = 10857046999023057135944570762232829481370756359578518086990519993285655852781;
        uint256 g2y1 = 4082367875863433681332203403145435568316851327593401208105741076214120093531;
        uint256 g2y0 = 8495653923123431417604973247489272438418190587263600148770280649306958101930;

        // Pairing input: 2 pairs × (G1 + G2) = 2 × (64+128) = 384 bytes
        uint256[12] memory input = [
            g1x, g1y, g2x1, g2x0, g2y1, g2y0,
            negG1x, negG1y, g2x1, g2x0, g2y1, g2y0
        ];

        uint256 gasBefore = gasleft();
        uint256[1] memory out;
        bool callOk;
        assembly {
            callOk := staticcall(gas(), 0x08, input, 0x180, out, 0x20)
        }
        gasUsed = gasBefore - gasleft();
        success = callOk && (out[0] == 1);
    }

    /// @notice Precompile reachability — sadece staticcall başarılı mı?
    function testPrecompileReachable() external view returns (bool) {
        uint256[12] memory input;
        uint256[1] memory out;
        bool callOk;
        assembly {
            callOk := staticcall(gas(), 0x08, input, 0x180, out, 0x20)
        }
        return callOk;
    }
}
