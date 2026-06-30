// SPDX-License-Identifier: GPL-3.0
/*
    Copyright 2021 0KIMS association.

    This file is generated with [snarkJS](https://github.com/iden3/snarkjs).

    snarkJS is a free software: you can redistribute it and/or modify it
    under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    snarkJS is distributed in the hope that it will be useful, but WITHOUT
    ANY WARRANTY; without even the implied warranty of MERCHANTABILITY
    or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public
    License for more details.

    You should have received a copy of the GNU General Public License
    along with snarkJS. If not, see <https://www.gnu.org/licenses/>.
*/

pragma solidity ^0.8.4;

import {SSTORE2} from "solady/utils/SSTORE2.sol";

contract ShuffleFirst52Verifier {

    /// @notice IC[0..211] blobu (212 element x 64 byte = 13568 byte) icin SSTORE2 pointer.
    /// @dev    211 public-signal verifier: 212 IC noktasi tek SSTORE2 blob'una
    ///         sigar (13568 B < 24576 B), bu yuzden tek pointer (A/B split yok).
    address public immutable IC_POINTER;

    /// @param icBlob IC[0..211] buyuk-endian 64-byte (x|y) tuple dizisi (13568 byte).
    constructor(bytes memory icBlob) {
        require(icBlob.length == 13568, "IC_BLOB_SIZE");
        IC_POINTER = SSTORE2.write(icBlob);
    }

    // Scalar field size
    uint256 constant r    = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    // Base field size
    uint256 constant q   = 21888242871839275222246405745257275088696311157297823662689037894645226208583;

    // Verification Key data
    uint256 constant alphax  = 8629507608252644582199101024262150938840106714684116252811492343527750169225;
    uint256 constant alphay  = 21746942586330036077329541805098544239096772298570579092384321238847028974422;
    uint256 constant betax1  = 11649800593255964812339700836613150841748206153208506174534455805866505002269;
    uint256 constant betax2  = 10385333444821672208708195602367534793618625546163337276469943664048029625157;
    uint256 constant betay1  = 5836344992325407418462918024416237041549241245020020089234712250180649791855;
    uint256 constant betay2  = 14625785800828858159445696658669936577114265220012910744839617806412872620255;
    uint256 constant gammax1 = 11559732032986387107991004021392285783925812861821192530917403151452391805634;
    uint256 constant gammax2 = 10857046999023057135944570762232829481370756359578518086990519993285655852781;
    uint256 constant gammay1 = 4082367875863433681332203403145435568316851327593401208105741076214120093531;
    uint256 constant gammay2 = 8495653923123431417604973247489272438418190587263600148770280649306958101930;
    uint256 constant deltax1 = 1857574211188215279606730966894485870231989584895752661592597856257786262725;
    uint256 constant deltax2 = 11201676188975934292236474909848652948574011449788454814488019967274221883319;
    uint256 constant deltay1 = 21031424197124967193428779031856676523106890136674970927845204367225402253193;
    uint256 constant deltay2 = 12993899993566224410773342840143089106892147411021887528719408541316165140662;

    
    // Memory data
    uint16 constant pVk = 0;
    uint16 constant pPairing = 128;

    uint16 constant pLastMem = 896;

    function verifyProof(uint[2] calldata _pA, uint[2][2] calldata _pB, uint[2] calldata _pC, uint[211] calldata _pubSignals) public view returns (bool) {
        address ptr = IC_POINTER;
        assembly {
            function checkField(v) {
                if iszero(lt(v, r)) {
                    mstore(0, 0)
                    return(0, 0x20)
                }
            }
            
            // G1 function to multiply a G1 value(x,y) to value in an address
            function g1_mulAccC(pR, x, y, s) {
                let success
                let mIn := mload(0x40)
                mstore(mIn, x)
                mstore(add(mIn, 32), y)
                mstore(add(mIn, 64), s)

                success := staticcall(sub(gas(), 2000), 7, mIn, 96, mIn, 64)

                if iszero(success) {
                    mstore(0, 0)
                    return(0, 0x20)
                }

                mstore(add(mIn, 64), mload(pR))
                mstore(add(mIn, 96), mload(add(pR, 32)))

                success := staticcall(sub(gas(), 2000), 6, mIn, 128, pR, 64)

                if iszero(success) {
                    mstore(0, 0)
                    return(0, 0x20)
                }
            }

            function checkPairing(pA, pB, pC, pubSignals, pMem, icMem) -> isOk {
                let _pPairing := add(pMem, pPairing)
                let _pVk := add(pMem, pVk)

                mstore(_pVk, mload(icMem))
                mstore(add(_pVk, 32), mload(add(icMem, 0x20)))

                // Compute the linear combination vk_x
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0040)), mload(add(icMem, 0x0060)), calldataload(add(pubSignals, 0)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0080)), mload(add(icMem, 0x00a0)), calldataload(add(pubSignals, 32)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x00c0)), mload(add(icMem, 0x00e0)), calldataload(add(pubSignals, 64)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0100)), mload(add(icMem, 0x0120)), calldataload(add(pubSignals, 96)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0140)), mload(add(icMem, 0x0160)), calldataload(add(pubSignals, 128)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0180)), mload(add(icMem, 0x01a0)), calldataload(add(pubSignals, 160)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x01c0)), mload(add(icMem, 0x01e0)), calldataload(add(pubSignals, 192)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0200)), mload(add(icMem, 0x0220)), calldataload(add(pubSignals, 224)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0240)), mload(add(icMem, 0x0260)), calldataload(add(pubSignals, 256)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0280)), mload(add(icMem, 0x02a0)), calldataload(add(pubSignals, 288)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x02c0)), mload(add(icMem, 0x02e0)), calldataload(add(pubSignals, 320)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0300)), mload(add(icMem, 0x0320)), calldataload(add(pubSignals, 352)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0340)), mload(add(icMem, 0x0360)), calldataload(add(pubSignals, 384)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0380)), mload(add(icMem, 0x03a0)), calldataload(add(pubSignals, 416)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x03c0)), mload(add(icMem, 0x03e0)), calldataload(add(pubSignals, 448)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0400)), mload(add(icMem, 0x0420)), calldataload(add(pubSignals, 480)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0440)), mload(add(icMem, 0x0460)), calldataload(add(pubSignals, 512)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0480)), mload(add(icMem, 0x04a0)), calldataload(add(pubSignals, 544)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x04c0)), mload(add(icMem, 0x04e0)), calldataload(add(pubSignals, 576)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0500)), mload(add(icMem, 0x0520)), calldataload(add(pubSignals, 608)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0540)), mload(add(icMem, 0x0560)), calldataload(add(pubSignals, 640)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0580)), mload(add(icMem, 0x05a0)), calldataload(add(pubSignals, 672)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x05c0)), mload(add(icMem, 0x05e0)), calldataload(add(pubSignals, 704)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0600)), mload(add(icMem, 0x0620)), calldataload(add(pubSignals, 736)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0640)), mload(add(icMem, 0x0660)), calldataload(add(pubSignals, 768)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0680)), mload(add(icMem, 0x06a0)), calldataload(add(pubSignals, 800)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x06c0)), mload(add(icMem, 0x06e0)), calldataload(add(pubSignals, 832)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0700)), mload(add(icMem, 0x0720)), calldataload(add(pubSignals, 864)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0740)), mload(add(icMem, 0x0760)), calldataload(add(pubSignals, 896)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0780)), mload(add(icMem, 0x07a0)), calldataload(add(pubSignals, 928)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x07c0)), mload(add(icMem, 0x07e0)), calldataload(add(pubSignals, 960)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0800)), mload(add(icMem, 0x0820)), calldataload(add(pubSignals, 992)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0840)), mload(add(icMem, 0x0860)), calldataload(add(pubSignals, 1024)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0880)), mload(add(icMem, 0x08a0)), calldataload(add(pubSignals, 1056)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x08c0)), mload(add(icMem, 0x08e0)), calldataload(add(pubSignals, 1088)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0900)), mload(add(icMem, 0x0920)), calldataload(add(pubSignals, 1120)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0940)), mload(add(icMem, 0x0960)), calldataload(add(pubSignals, 1152)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0980)), mload(add(icMem, 0x09a0)), calldataload(add(pubSignals, 1184)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x09c0)), mload(add(icMem, 0x09e0)), calldataload(add(pubSignals, 1216)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0a00)), mload(add(icMem, 0x0a20)), calldataload(add(pubSignals, 1248)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0a40)), mload(add(icMem, 0x0a60)), calldataload(add(pubSignals, 1280)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0a80)), mload(add(icMem, 0x0aa0)), calldataload(add(pubSignals, 1312)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0ac0)), mload(add(icMem, 0x0ae0)), calldataload(add(pubSignals, 1344)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0b00)), mload(add(icMem, 0x0b20)), calldataload(add(pubSignals, 1376)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0b40)), mload(add(icMem, 0x0b60)), calldataload(add(pubSignals, 1408)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0b80)), mload(add(icMem, 0x0ba0)), calldataload(add(pubSignals, 1440)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0bc0)), mload(add(icMem, 0x0be0)), calldataload(add(pubSignals, 1472)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0c00)), mload(add(icMem, 0x0c20)), calldataload(add(pubSignals, 1504)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0c40)), mload(add(icMem, 0x0c60)), calldataload(add(pubSignals, 1536)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0c80)), mload(add(icMem, 0x0ca0)), calldataload(add(pubSignals, 1568)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0cc0)), mload(add(icMem, 0x0ce0)), calldataload(add(pubSignals, 1600)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0d00)), mload(add(icMem, 0x0d20)), calldataload(add(pubSignals, 1632)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0d40)), mload(add(icMem, 0x0d60)), calldataload(add(pubSignals, 1664)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0d80)), mload(add(icMem, 0x0da0)), calldataload(add(pubSignals, 1696)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0dc0)), mload(add(icMem, 0x0de0)), calldataload(add(pubSignals, 1728)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0e00)), mload(add(icMem, 0x0e20)), calldataload(add(pubSignals, 1760)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0e40)), mload(add(icMem, 0x0e60)), calldataload(add(pubSignals, 1792)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0e80)), mload(add(icMem, 0x0ea0)), calldataload(add(pubSignals, 1824)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0ec0)), mload(add(icMem, 0x0ee0)), calldataload(add(pubSignals, 1856)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0f00)), mload(add(icMem, 0x0f20)), calldataload(add(pubSignals, 1888)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0f40)), mload(add(icMem, 0x0f60)), calldataload(add(pubSignals, 1920)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0f80)), mload(add(icMem, 0x0fa0)), calldataload(add(pubSignals, 1952)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x0fc0)), mload(add(icMem, 0x0fe0)), calldataload(add(pubSignals, 1984)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1000)), mload(add(icMem, 0x1020)), calldataload(add(pubSignals, 2016)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1040)), mload(add(icMem, 0x1060)), calldataload(add(pubSignals, 2048)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1080)), mload(add(icMem, 0x10a0)), calldataload(add(pubSignals, 2080)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x10c0)), mload(add(icMem, 0x10e0)), calldataload(add(pubSignals, 2112)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1100)), mload(add(icMem, 0x1120)), calldataload(add(pubSignals, 2144)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1140)), mload(add(icMem, 0x1160)), calldataload(add(pubSignals, 2176)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1180)), mload(add(icMem, 0x11a0)), calldataload(add(pubSignals, 2208)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x11c0)), mload(add(icMem, 0x11e0)), calldataload(add(pubSignals, 2240)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1200)), mload(add(icMem, 0x1220)), calldataload(add(pubSignals, 2272)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1240)), mload(add(icMem, 0x1260)), calldataload(add(pubSignals, 2304)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1280)), mload(add(icMem, 0x12a0)), calldataload(add(pubSignals, 2336)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x12c0)), mload(add(icMem, 0x12e0)), calldataload(add(pubSignals, 2368)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1300)), mload(add(icMem, 0x1320)), calldataload(add(pubSignals, 2400)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1340)), mload(add(icMem, 0x1360)), calldataload(add(pubSignals, 2432)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1380)), mload(add(icMem, 0x13a0)), calldataload(add(pubSignals, 2464)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x13c0)), mload(add(icMem, 0x13e0)), calldataload(add(pubSignals, 2496)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1400)), mload(add(icMem, 0x1420)), calldataload(add(pubSignals, 2528)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1440)), mload(add(icMem, 0x1460)), calldataload(add(pubSignals, 2560)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1480)), mload(add(icMem, 0x14a0)), calldataload(add(pubSignals, 2592)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x14c0)), mload(add(icMem, 0x14e0)), calldataload(add(pubSignals, 2624)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1500)), mload(add(icMem, 0x1520)), calldataload(add(pubSignals, 2656)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1540)), mload(add(icMem, 0x1560)), calldataload(add(pubSignals, 2688)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1580)), mload(add(icMem, 0x15a0)), calldataload(add(pubSignals, 2720)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x15c0)), mload(add(icMem, 0x15e0)), calldataload(add(pubSignals, 2752)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1600)), mload(add(icMem, 0x1620)), calldataload(add(pubSignals, 2784)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1640)), mload(add(icMem, 0x1660)), calldataload(add(pubSignals, 2816)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1680)), mload(add(icMem, 0x16a0)), calldataload(add(pubSignals, 2848)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x16c0)), mload(add(icMem, 0x16e0)), calldataload(add(pubSignals, 2880)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1700)), mload(add(icMem, 0x1720)), calldataload(add(pubSignals, 2912)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1740)), mload(add(icMem, 0x1760)), calldataload(add(pubSignals, 2944)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1780)), mload(add(icMem, 0x17a0)), calldataload(add(pubSignals, 2976)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x17c0)), mload(add(icMem, 0x17e0)), calldataload(add(pubSignals, 3008)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1800)), mload(add(icMem, 0x1820)), calldataload(add(pubSignals, 3040)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1840)), mload(add(icMem, 0x1860)), calldataload(add(pubSignals, 3072)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1880)), mload(add(icMem, 0x18a0)), calldataload(add(pubSignals, 3104)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x18c0)), mload(add(icMem, 0x18e0)), calldataload(add(pubSignals, 3136)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1900)), mload(add(icMem, 0x1920)), calldataload(add(pubSignals, 3168)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1940)), mload(add(icMem, 0x1960)), calldataload(add(pubSignals, 3200)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1980)), mload(add(icMem, 0x19a0)), calldataload(add(pubSignals, 3232)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x19c0)), mload(add(icMem, 0x19e0)), calldataload(add(pubSignals, 3264)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1a00)), mload(add(icMem, 0x1a20)), calldataload(add(pubSignals, 3296)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1a40)), mload(add(icMem, 0x1a60)), calldataload(add(pubSignals, 3328)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1a80)), mload(add(icMem, 0x1aa0)), calldataload(add(pubSignals, 3360)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1ac0)), mload(add(icMem, 0x1ae0)), calldataload(add(pubSignals, 3392)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1b00)), mload(add(icMem, 0x1b20)), calldataload(add(pubSignals, 3424)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1b40)), mload(add(icMem, 0x1b60)), calldataload(add(pubSignals, 3456)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1b80)), mload(add(icMem, 0x1ba0)), calldataload(add(pubSignals, 3488)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1bc0)), mload(add(icMem, 0x1be0)), calldataload(add(pubSignals, 3520)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1c00)), mload(add(icMem, 0x1c20)), calldataload(add(pubSignals, 3552)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1c40)), mload(add(icMem, 0x1c60)), calldataload(add(pubSignals, 3584)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1c80)), mload(add(icMem, 0x1ca0)), calldataload(add(pubSignals, 3616)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1cc0)), mload(add(icMem, 0x1ce0)), calldataload(add(pubSignals, 3648)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1d00)), mload(add(icMem, 0x1d20)), calldataload(add(pubSignals, 3680)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1d40)), mload(add(icMem, 0x1d60)), calldataload(add(pubSignals, 3712)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1d80)), mload(add(icMem, 0x1da0)), calldataload(add(pubSignals, 3744)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1dc0)), mload(add(icMem, 0x1de0)), calldataload(add(pubSignals, 3776)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1e00)), mload(add(icMem, 0x1e20)), calldataload(add(pubSignals, 3808)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1e40)), mload(add(icMem, 0x1e60)), calldataload(add(pubSignals, 3840)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1e80)), mload(add(icMem, 0x1ea0)), calldataload(add(pubSignals, 3872)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1ec0)), mload(add(icMem, 0x1ee0)), calldataload(add(pubSignals, 3904)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1f00)), mload(add(icMem, 0x1f20)), calldataload(add(pubSignals, 3936)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1f40)), mload(add(icMem, 0x1f60)), calldataload(add(pubSignals, 3968)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1f80)), mload(add(icMem, 0x1fa0)), calldataload(add(pubSignals, 4000)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x1fc0)), mload(add(icMem, 0x1fe0)), calldataload(add(pubSignals, 4032)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2000)), mload(add(icMem, 0x2020)), calldataload(add(pubSignals, 4064)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2040)), mload(add(icMem, 0x2060)), calldataload(add(pubSignals, 4096)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2080)), mload(add(icMem, 0x20a0)), calldataload(add(pubSignals, 4128)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x20c0)), mload(add(icMem, 0x20e0)), calldataload(add(pubSignals, 4160)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2100)), mload(add(icMem, 0x2120)), calldataload(add(pubSignals, 4192)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2140)), mload(add(icMem, 0x2160)), calldataload(add(pubSignals, 4224)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2180)), mload(add(icMem, 0x21a0)), calldataload(add(pubSignals, 4256)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x21c0)), mload(add(icMem, 0x21e0)), calldataload(add(pubSignals, 4288)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2200)), mload(add(icMem, 0x2220)), calldataload(add(pubSignals, 4320)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2240)), mload(add(icMem, 0x2260)), calldataload(add(pubSignals, 4352)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2280)), mload(add(icMem, 0x22a0)), calldataload(add(pubSignals, 4384)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x22c0)), mload(add(icMem, 0x22e0)), calldataload(add(pubSignals, 4416)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2300)), mload(add(icMem, 0x2320)), calldataload(add(pubSignals, 4448)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2340)), mload(add(icMem, 0x2360)), calldataload(add(pubSignals, 4480)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2380)), mload(add(icMem, 0x23a0)), calldataload(add(pubSignals, 4512)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x23c0)), mload(add(icMem, 0x23e0)), calldataload(add(pubSignals, 4544)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2400)), mload(add(icMem, 0x2420)), calldataload(add(pubSignals, 4576)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2440)), mload(add(icMem, 0x2460)), calldataload(add(pubSignals, 4608)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2480)), mload(add(icMem, 0x24a0)), calldataload(add(pubSignals, 4640)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x24c0)), mload(add(icMem, 0x24e0)), calldataload(add(pubSignals, 4672)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2500)), mload(add(icMem, 0x2520)), calldataload(add(pubSignals, 4704)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2540)), mload(add(icMem, 0x2560)), calldataload(add(pubSignals, 4736)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2580)), mload(add(icMem, 0x25a0)), calldataload(add(pubSignals, 4768)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x25c0)), mload(add(icMem, 0x25e0)), calldataload(add(pubSignals, 4800)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2600)), mload(add(icMem, 0x2620)), calldataload(add(pubSignals, 4832)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2640)), mload(add(icMem, 0x2660)), calldataload(add(pubSignals, 4864)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2680)), mload(add(icMem, 0x26a0)), calldataload(add(pubSignals, 4896)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x26c0)), mload(add(icMem, 0x26e0)), calldataload(add(pubSignals, 4928)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2700)), mload(add(icMem, 0x2720)), calldataload(add(pubSignals, 4960)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2740)), mload(add(icMem, 0x2760)), calldataload(add(pubSignals, 4992)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2780)), mload(add(icMem, 0x27a0)), calldataload(add(pubSignals, 5024)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x27c0)), mload(add(icMem, 0x27e0)), calldataload(add(pubSignals, 5056)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2800)), mload(add(icMem, 0x2820)), calldataload(add(pubSignals, 5088)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2840)), mload(add(icMem, 0x2860)), calldataload(add(pubSignals, 5120)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2880)), mload(add(icMem, 0x28a0)), calldataload(add(pubSignals, 5152)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x28c0)), mload(add(icMem, 0x28e0)), calldataload(add(pubSignals, 5184)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2900)), mload(add(icMem, 0x2920)), calldataload(add(pubSignals, 5216)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2940)), mload(add(icMem, 0x2960)), calldataload(add(pubSignals, 5248)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2980)), mload(add(icMem, 0x29a0)), calldataload(add(pubSignals, 5280)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x29c0)), mload(add(icMem, 0x29e0)), calldataload(add(pubSignals, 5312)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2a00)), mload(add(icMem, 0x2a20)), calldataload(add(pubSignals, 5344)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2a40)), mload(add(icMem, 0x2a60)), calldataload(add(pubSignals, 5376)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2a80)), mload(add(icMem, 0x2aa0)), calldataload(add(pubSignals, 5408)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2ac0)), mload(add(icMem, 0x2ae0)), calldataload(add(pubSignals, 5440)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2b00)), mload(add(icMem, 0x2b20)), calldataload(add(pubSignals, 5472)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2b40)), mload(add(icMem, 0x2b60)), calldataload(add(pubSignals, 5504)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2b80)), mload(add(icMem, 0x2ba0)), calldataload(add(pubSignals, 5536)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2bc0)), mload(add(icMem, 0x2be0)), calldataload(add(pubSignals, 5568)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2c00)), mload(add(icMem, 0x2c20)), calldataload(add(pubSignals, 5600)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2c40)), mload(add(icMem, 0x2c60)), calldataload(add(pubSignals, 5632)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2c80)), mload(add(icMem, 0x2ca0)), calldataload(add(pubSignals, 5664)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2cc0)), mload(add(icMem, 0x2ce0)), calldataload(add(pubSignals, 5696)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2d00)), mload(add(icMem, 0x2d20)), calldataload(add(pubSignals, 5728)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2d40)), mload(add(icMem, 0x2d60)), calldataload(add(pubSignals, 5760)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2d80)), mload(add(icMem, 0x2da0)), calldataload(add(pubSignals, 5792)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2dc0)), mload(add(icMem, 0x2de0)), calldataload(add(pubSignals, 5824)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2e00)), mload(add(icMem, 0x2e20)), calldataload(add(pubSignals, 5856)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2e40)), mload(add(icMem, 0x2e60)), calldataload(add(pubSignals, 5888)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2e80)), mload(add(icMem, 0x2ea0)), calldataload(add(pubSignals, 5920)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2ec0)), mload(add(icMem, 0x2ee0)), calldataload(add(pubSignals, 5952)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2f00)), mload(add(icMem, 0x2f20)), calldataload(add(pubSignals, 5984)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2f40)), mload(add(icMem, 0x2f60)), calldataload(add(pubSignals, 6016)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2f80)), mload(add(icMem, 0x2fa0)), calldataload(add(pubSignals, 6048)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x2fc0)), mload(add(icMem, 0x2fe0)), calldataload(add(pubSignals, 6080)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3000)), mload(add(icMem, 0x3020)), calldataload(add(pubSignals, 6112)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3040)), mload(add(icMem, 0x3060)), calldataload(add(pubSignals, 6144)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3080)), mload(add(icMem, 0x30a0)), calldataload(add(pubSignals, 6176)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x30c0)), mload(add(icMem, 0x30e0)), calldataload(add(pubSignals, 6208)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3100)), mload(add(icMem, 0x3120)), calldataload(add(pubSignals, 6240)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3140)), mload(add(icMem, 0x3160)), calldataload(add(pubSignals, 6272)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3180)), mload(add(icMem, 0x31a0)), calldataload(add(pubSignals, 6304)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x31c0)), mload(add(icMem, 0x31e0)), calldataload(add(pubSignals, 6336)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3200)), mload(add(icMem, 0x3220)), calldataload(add(pubSignals, 6368)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3240)), mload(add(icMem, 0x3260)), calldataload(add(pubSignals, 6400)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3280)), mload(add(icMem, 0x32a0)), calldataload(add(pubSignals, 6432)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x32c0)), mload(add(icMem, 0x32e0)), calldataload(add(pubSignals, 6464)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3300)), mload(add(icMem, 0x3320)), calldataload(add(pubSignals, 6496)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3340)), mload(add(icMem, 0x3360)), calldataload(add(pubSignals, 6528)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3380)), mload(add(icMem, 0x33a0)), calldataload(add(pubSignals, 6560)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x33c0)), mload(add(icMem, 0x33e0)), calldataload(add(pubSignals, 6592)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3400)), mload(add(icMem, 0x3420)), calldataload(add(pubSignals, 6624)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3440)), mload(add(icMem, 0x3460)), calldataload(add(pubSignals, 6656)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x3480)), mload(add(icMem, 0x34a0)), calldataload(add(pubSignals, 6688)))
                
                g1_mulAccC(_pVk, mload(add(icMem, 0x34c0)), mload(add(icMem, 0x34e0)), calldataload(add(pubSignals, 6720)))
                

                // -A
                mstore(_pPairing, calldataload(pA))
                mstore(add(_pPairing, 32), mod(sub(q, calldataload(add(pA, 32))), q))

                // B
                mstore(add(_pPairing, 64), calldataload(pB))
                mstore(add(_pPairing, 96), calldataload(add(pB, 32)))
                mstore(add(_pPairing, 128), calldataload(add(pB, 64)))
                mstore(add(_pPairing, 160), calldataload(add(pB, 96)))

                // alpha1
                mstore(add(_pPairing, 192), alphax)
                mstore(add(_pPairing, 224), alphay)

                // beta2
                mstore(add(_pPairing, 256), betax1)
                mstore(add(_pPairing, 288), betax2)
                mstore(add(_pPairing, 320), betay1)
                mstore(add(_pPairing, 352), betay2)

                // vk_x
                mstore(add(_pPairing, 384), mload(add(pMem, pVk)))
                mstore(add(_pPairing, 416), mload(add(pMem, add(pVk, 32))))


                // gamma2
                mstore(add(_pPairing, 448), gammax1)
                mstore(add(_pPairing, 480), gammax2)
                mstore(add(_pPairing, 512), gammay1)
                mstore(add(_pPairing, 544), gammay2)

                // C
                mstore(add(_pPairing, 576), calldataload(pC))
                mstore(add(_pPairing, 608), calldataload(add(pC, 32)))

                // delta2
                mstore(add(_pPairing, 640), deltax1)
                mstore(add(_pPairing, 672), deltax2)
                mstore(add(_pPairing, 704), deltay1)
                mstore(add(_pPairing, 736), deltay2)


                let success := staticcall(sub(gas(), 2000), 8, _pPairing, 768, _pPairing, 0x20)

                isOk := and(success, mload(_pPairing))
            }

            let pMem := mload(0x40)
            let icMem := add(pMem, pLastMem)
            mstore(0x40, add(icMem, 13568))

            // GUVENLIK (audit 2026-05-22 K#1, regen-restored 2026-06-11): extcodecopy
            // EVM'de success flag DONDURMEZ. IC pointer bos/yanlis adrese set
            // edilirse icMem sessizce 0 dolar -> dejenere (0,0) IC noktalari ->
            // SAHTE bir ZK proof verifier'dan gecebilir. Fail-closed: SSTORE2 blob
            // KESIN 13569 byte (1 STOP prefix + 13568 IC data); degilse revert.
            // (Bu guard el-yamasi DEGIL, scriptin urettigidir -> regen'de kaybolmaz.)
            if iszero(eq(extcodesize(ptr), 13569)) { revert(0, 0) }
            // SSTORE2 pointer kontratindan IC blob'unu icMem'e yukle
            // (STOP prefix 1 byte skip -> start = 1)
            extcodecopy(ptr, icMem, 1, 13568)

            // Validate that all evaluations ∈ F
            
            checkField(calldataload(add(_pubSignals, 0)))
            
            checkField(calldataload(add(_pubSignals, 32)))
            
            checkField(calldataload(add(_pubSignals, 64)))
            
            checkField(calldataload(add(_pubSignals, 96)))
            
            checkField(calldataload(add(_pubSignals, 128)))
            
            checkField(calldataload(add(_pubSignals, 160)))
            
            checkField(calldataload(add(_pubSignals, 192)))
            
            checkField(calldataload(add(_pubSignals, 224)))
            
            checkField(calldataload(add(_pubSignals, 256)))
            
            checkField(calldataload(add(_pubSignals, 288)))
            
            checkField(calldataload(add(_pubSignals, 320)))
            
            checkField(calldataload(add(_pubSignals, 352)))
            
            checkField(calldataload(add(_pubSignals, 384)))
            
            checkField(calldataload(add(_pubSignals, 416)))
            
            checkField(calldataload(add(_pubSignals, 448)))
            
            checkField(calldataload(add(_pubSignals, 480)))
            
            checkField(calldataload(add(_pubSignals, 512)))
            
            checkField(calldataload(add(_pubSignals, 544)))
            
            checkField(calldataload(add(_pubSignals, 576)))
            
            checkField(calldataload(add(_pubSignals, 608)))
            
            checkField(calldataload(add(_pubSignals, 640)))
            
            checkField(calldataload(add(_pubSignals, 672)))
            
            checkField(calldataload(add(_pubSignals, 704)))
            
            checkField(calldataload(add(_pubSignals, 736)))
            
            checkField(calldataload(add(_pubSignals, 768)))
            
            checkField(calldataload(add(_pubSignals, 800)))
            
            checkField(calldataload(add(_pubSignals, 832)))
            
            checkField(calldataload(add(_pubSignals, 864)))
            
            checkField(calldataload(add(_pubSignals, 896)))
            
            checkField(calldataload(add(_pubSignals, 928)))
            
            checkField(calldataload(add(_pubSignals, 960)))
            
            checkField(calldataload(add(_pubSignals, 992)))
            
            checkField(calldataload(add(_pubSignals, 1024)))
            
            checkField(calldataload(add(_pubSignals, 1056)))
            
            checkField(calldataload(add(_pubSignals, 1088)))
            
            checkField(calldataload(add(_pubSignals, 1120)))
            
            checkField(calldataload(add(_pubSignals, 1152)))
            
            checkField(calldataload(add(_pubSignals, 1184)))
            
            checkField(calldataload(add(_pubSignals, 1216)))
            
            checkField(calldataload(add(_pubSignals, 1248)))
            
            checkField(calldataload(add(_pubSignals, 1280)))
            
            checkField(calldataload(add(_pubSignals, 1312)))
            
            checkField(calldataload(add(_pubSignals, 1344)))
            
            checkField(calldataload(add(_pubSignals, 1376)))
            
            checkField(calldataload(add(_pubSignals, 1408)))
            
            checkField(calldataload(add(_pubSignals, 1440)))
            
            checkField(calldataload(add(_pubSignals, 1472)))
            
            checkField(calldataload(add(_pubSignals, 1504)))
            
            checkField(calldataload(add(_pubSignals, 1536)))
            
            checkField(calldataload(add(_pubSignals, 1568)))
            
            checkField(calldataload(add(_pubSignals, 1600)))
            
            checkField(calldataload(add(_pubSignals, 1632)))
            
            checkField(calldataload(add(_pubSignals, 1664)))
            
            checkField(calldataload(add(_pubSignals, 1696)))
            
            checkField(calldataload(add(_pubSignals, 1728)))
            
            checkField(calldataload(add(_pubSignals, 1760)))
            
            checkField(calldataload(add(_pubSignals, 1792)))
            
            checkField(calldataload(add(_pubSignals, 1824)))
            
            checkField(calldataload(add(_pubSignals, 1856)))
            
            checkField(calldataload(add(_pubSignals, 1888)))
            
            checkField(calldataload(add(_pubSignals, 1920)))
            
            checkField(calldataload(add(_pubSignals, 1952)))
            
            checkField(calldataload(add(_pubSignals, 1984)))
            
            checkField(calldataload(add(_pubSignals, 2016)))
            
            checkField(calldataload(add(_pubSignals, 2048)))
            
            checkField(calldataload(add(_pubSignals, 2080)))
            
            checkField(calldataload(add(_pubSignals, 2112)))
            
            checkField(calldataload(add(_pubSignals, 2144)))
            
            checkField(calldataload(add(_pubSignals, 2176)))
            
            checkField(calldataload(add(_pubSignals, 2208)))
            
            checkField(calldataload(add(_pubSignals, 2240)))
            
            checkField(calldataload(add(_pubSignals, 2272)))
            
            checkField(calldataload(add(_pubSignals, 2304)))
            
            checkField(calldataload(add(_pubSignals, 2336)))
            
            checkField(calldataload(add(_pubSignals, 2368)))
            
            checkField(calldataload(add(_pubSignals, 2400)))
            
            checkField(calldataload(add(_pubSignals, 2432)))
            
            checkField(calldataload(add(_pubSignals, 2464)))
            
            checkField(calldataload(add(_pubSignals, 2496)))
            
            checkField(calldataload(add(_pubSignals, 2528)))
            
            checkField(calldataload(add(_pubSignals, 2560)))
            
            checkField(calldataload(add(_pubSignals, 2592)))
            
            checkField(calldataload(add(_pubSignals, 2624)))
            
            checkField(calldataload(add(_pubSignals, 2656)))
            
            checkField(calldataload(add(_pubSignals, 2688)))
            
            checkField(calldataload(add(_pubSignals, 2720)))
            
            checkField(calldataload(add(_pubSignals, 2752)))
            
            checkField(calldataload(add(_pubSignals, 2784)))
            
            checkField(calldataload(add(_pubSignals, 2816)))
            
            checkField(calldataload(add(_pubSignals, 2848)))
            
            checkField(calldataload(add(_pubSignals, 2880)))
            
            checkField(calldataload(add(_pubSignals, 2912)))
            
            checkField(calldataload(add(_pubSignals, 2944)))
            
            checkField(calldataload(add(_pubSignals, 2976)))
            
            checkField(calldataload(add(_pubSignals, 3008)))
            
            checkField(calldataload(add(_pubSignals, 3040)))
            
            checkField(calldataload(add(_pubSignals, 3072)))
            
            checkField(calldataload(add(_pubSignals, 3104)))
            
            checkField(calldataload(add(_pubSignals, 3136)))
            
            checkField(calldataload(add(_pubSignals, 3168)))
            
            checkField(calldataload(add(_pubSignals, 3200)))
            
            checkField(calldataload(add(_pubSignals, 3232)))
            
            checkField(calldataload(add(_pubSignals, 3264)))
            
            checkField(calldataload(add(_pubSignals, 3296)))
            
            checkField(calldataload(add(_pubSignals, 3328)))
            
            checkField(calldataload(add(_pubSignals, 3360)))
            
            checkField(calldataload(add(_pubSignals, 3392)))
            
            checkField(calldataload(add(_pubSignals, 3424)))
            
            checkField(calldataload(add(_pubSignals, 3456)))
            
            checkField(calldataload(add(_pubSignals, 3488)))
            
            checkField(calldataload(add(_pubSignals, 3520)))
            
            checkField(calldataload(add(_pubSignals, 3552)))
            
            checkField(calldataload(add(_pubSignals, 3584)))
            
            checkField(calldataload(add(_pubSignals, 3616)))
            
            checkField(calldataload(add(_pubSignals, 3648)))
            
            checkField(calldataload(add(_pubSignals, 3680)))
            
            checkField(calldataload(add(_pubSignals, 3712)))
            
            checkField(calldataload(add(_pubSignals, 3744)))
            
            checkField(calldataload(add(_pubSignals, 3776)))
            
            checkField(calldataload(add(_pubSignals, 3808)))
            
            checkField(calldataload(add(_pubSignals, 3840)))
            
            checkField(calldataload(add(_pubSignals, 3872)))
            
            checkField(calldataload(add(_pubSignals, 3904)))
            
            checkField(calldataload(add(_pubSignals, 3936)))
            
            checkField(calldataload(add(_pubSignals, 3968)))
            
            checkField(calldataload(add(_pubSignals, 4000)))
            
            checkField(calldataload(add(_pubSignals, 4032)))
            
            checkField(calldataload(add(_pubSignals, 4064)))
            
            checkField(calldataload(add(_pubSignals, 4096)))
            
            checkField(calldataload(add(_pubSignals, 4128)))
            
            checkField(calldataload(add(_pubSignals, 4160)))
            
            checkField(calldataload(add(_pubSignals, 4192)))
            
            checkField(calldataload(add(_pubSignals, 4224)))
            
            checkField(calldataload(add(_pubSignals, 4256)))
            
            checkField(calldataload(add(_pubSignals, 4288)))
            
            checkField(calldataload(add(_pubSignals, 4320)))
            
            checkField(calldataload(add(_pubSignals, 4352)))
            
            checkField(calldataload(add(_pubSignals, 4384)))
            
            checkField(calldataload(add(_pubSignals, 4416)))
            
            checkField(calldataload(add(_pubSignals, 4448)))
            
            checkField(calldataload(add(_pubSignals, 4480)))
            
            checkField(calldataload(add(_pubSignals, 4512)))
            
            checkField(calldataload(add(_pubSignals, 4544)))
            
            checkField(calldataload(add(_pubSignals, 4576)))
            
            checkField(calldataload(add(_pubSignals, 4608)))
            
            checkField(calldataload(add(_pubSignals, 4640)))
            
            checkField(calldataload(add(_pubSignals, 4672)))
            
            checkField(calldataload(add(_pubSignals, 4704)))
            
            checkField(calldataload(add(_pubSignals, 4736)))
            
            checkField(calldataload(add(_pubSignals, 4768)))
            
            checkField(calldataload(add(_pubSignals, 4800)))
            
            checkField(calldataload(add(_pubSignals, 4832)))
            
            checkField(calldataload(add(_pubSignals, 4864)))
            
            checkField(calldataload(add(_pubSignals, 4896)))
            
            checkField(calldataload(add(_pubSignals, 4928)))
            
            checkField(calldataload(add(_pubSignals, 4960)))
            
            checkField(calldataload(add(_pubSignals, 4992)))
            
            checkField(calldataload(add(_pubSignals, 5024)))
            
            checkField(calldataload(add(_pubSignals, 5056)))
            
            checkField(calldataload(add(_pubSignals, 5088)))
            
            checkField(calldataload(add(_pubSignals, 5120)))
            
            checkField(calldataload(add(_pubSignals, 5152)))
            
            checkField(calldataload(add(_pubSignals, 5184)))
            
            checkField(calldataload(add(_pubSignals, 5216)))
            
            checkField(calldataload(add(_pubSignals, 5248)))
            
            checkField(calldataload(add(_pubSignals, 5280)))
            
            checkField(calldataload(add(_pubSignals, 5312)))
            
            checkField(calldataload(add(_pubSignals, 5344)))
            
            checkField(calldataload(add(_pubSignals, 5376)))
            
            checkField(calldataload(add(_pubSignals, 5408)))
            
            checkField(calldataload(add(_pubSignals, 5440)))
            
            checkField(calldataload(add(_pubSignals, 5472)))
            
            checkField(calldataload(add(_pubSignals, 5504)))
            
            checkField(calldataload(add(_pubSignals, 5536)))
            
            checkField(calldataload(add(_pubSignals, 5568)))
            
            checkField(calldataload(add(_pubSignals, 5600)))
            
            checkField(calldataload(add(_pubSignals, 5632)))
            
            checkField(calldataload(add(_pubSignals, 5664)))
            
            checkField(calldataload(add(_pubSignals, 5696)))
            
            checkField(calldataload(add(_pubSignals, 5728)))
            
            checkField(calldataload(add(_pubSignals, 5760)))
            
            checkField(calldataload(add(_pubSignals, 5792)))
            
            checkField(calldataload(add(_pubSignals, 5824)))
            
            checkField(calldataload(add(_pubSignals, 5856)))
            
            checkField(calldataload(add(_pubSignals, 5888)))
            
            checkField(calldataload(add(_pubSignals, 5920)))
            
            checkField(calldataload(add(_pubSignals, 5952)))
            
            checkField(calldataload(add(_pubSignals, 5984)))
            
            checkField(calldataload(add(_pubSignals, 6016)))
            
            checkField(calldataload(add(_pubSignals, 6048)))
            
            checkField(calldataload(add(_pubSignals, 6080)))
            
            checkField(calldataload(add(_pubSignals, 6112)))
            
            checkField(calldataload(add(_pubSignals, 6144)))
            
            checkField(calldataload(add(_pubSignals, 6176)))
            
            checkField(calldataload(add(_pubSignals, 6208)))
            
            checkField(calldataload(add(_pubSignals, 6240)))
            
            checkField(calldataload(add(_pubSignals, 6272)))
            
            checkField(calldataload(add(_pubSignals, 6304)))
            
            checkField(calldataload(add(_pubSignals, 6336)))
            
            checkField(calldataload(add(_pubSignals, 6368)))
            
            checkField(calldataload(add(_pubSignals, 6400)))
            
            checkField(calldataload(add(_pubSignals, 6432)))
            
            checkField(calldataload(add(_pubSignals, 6464)))
            
            checkField(calldataload(add(_pubSignals, 6496)))
            
            checkField(calldataload(add(_pubSignals, 6528)))
            
            checkField(calldataload(add(_pubSignals, 6560)))
            
            checkField(calldataload(add(_pubSignals, 6592)))
            
            checkField(calldataload(add(_pubSignals, 6624)))
            
            checkField(calldataload(add(_pubSignals, 6656)))
            
            checkField(calldataload(add(_pubSignals, 6688)))
            
            checkField(calldataload(add(_pubSignals, 6720)))
            

            // Validate all evaluations
            let isValid := checkPairing(_pA, _pB, _pC, _pubSignals, pMem, icMem)

            mstore(0, isValid)
             return(0, 0x20)
         }
     }
 }
