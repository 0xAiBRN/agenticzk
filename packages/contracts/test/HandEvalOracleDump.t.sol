// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {HandEval} from "../src/lib/HandEval.sol";

/// @title HandEvalDumpRunner — chunked dump worker.
/// @notice Each `dumpBatch` external call gets its own EVM frame, so memory
///         allocations from prior batches don't accumulate. Without this,
///         a single 10K-iteration loop OOMs the test executor.
contract HandEvalDumpRunner {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Same Fisher–Yates partial draw as HandEval.t.sol::_drawSeven.
    function _drawSeven(uint256 seed) internal pure returns (uint8[] memory hand) {
        uint8[] memory deck = new uint8[](52);
        for (uint8 i = 0; i < 52; i++) deck[i] = i;
        for (uint8 i = 0; i < 7; i++) {
            uint256 j = (uint256(keccak256(abi.encode(seed, i))) % (52 - i)) + i;
            (deck[i], deck[j]) = (deck[j], deck[i]);
        }
        hand = new uint8[](7);
        for (uint8 i = 0; i < 7; i++) hand[i] = deck[i];
    }

    function dumpBatch(string memory path, uint256 from, uint256 count) external {
        for (uint256 i = 0; i < count; i++) {
            uint256 seed = from + i;
            uint8[] memory hand = _drawSeven(seed);
            uint32 score = HandEval.evaluate(hand);
            string memory line = string.concat(
                vm.toString(seed), ",",
                vm.toString(uint256(hand[0])), ",",
                vm.toString(uint256(hand[1])), ",",
                vm.toString(uint256(hand[2])), ",",
                vm.toString(uint256(hand[3])), ",",
                vm.toString(uint256(hand[4])), ",",
                vm.toString(uint256(hand[5])), ",",
                vm.toString(uint256(hand[6])), ",",
                vm.toString(uint256(score))
            );
            vm.writeLine(path, line);
        }
    }
}

/// @title HandEvalOracleDumpTest — MS-6 cactus-kev oracle pipeline (forge half).
/// @notice Generates a deterministic 10K random 7-card sample set, evaluates
///         each via HandEval, and writes a CSV fixture for the off-chain
///         pokersolver cross-check (`scripts/handeval-oracle/check.mjs`).
///
///         CSV layout per line: `seed,c0,c1,c2,c3,c4,c5,c6,score`
///         - seed   : 0..N-1, used as deterministic draw seed.
///         - c0..c6 : card IDs (suit*13 + rank). Distinct (Fisher-Yates).
///         - score  : packed uint32 from HandEval.evaluate.
///
///         Isolated in its own contract so default `forge test` doesn't pay
///         the ~10K-write cost — only the oracle pipeline runs it via
///         `forge test --match-contract HandEvalOracleDump`.
contract HandEvalOracleDumpTest is Test {
    string constant FIXTURE_PATH = "scripts/handeval-oracle/fixtures/handeval-dump.csv";
    uint256 constant SAMPLE_COUNT = 10_000;
    uint256 constant BATCH_SIZE   = 200;   // fresh memory frame per call

    function test_handEvalOracleDump() public {
        // Gate: opt-in. Default `forge test` should skip this — only the
        // oracle pipeline (`scripts/handeval-oracle/run.sh`) sets the env var.
        // Without the gate, every dev test run pays ~600ms of disk I/O.
        if (!vm.envOr("HANDEVAL_ORACLE_DUMP", false)) {
            vm.skip(true);
        }

        // Truncate the CSV so re-runs don't accumulate stale lines.
        vm.writeFile(FIXTURE_PATH, "");

        HandEvalDumpRunner runner = new HandEvalDumpRunner();
        uint256 batches = SAMPLE_COUNT / BATCH_SIZE;
        for (uint256 b = 0; b < batches; b++) {
            runner.dumpBatch(FIXTURE_PATH, b * BATCH_SIZE, BATCH_SIZE);
        }
    }
}
