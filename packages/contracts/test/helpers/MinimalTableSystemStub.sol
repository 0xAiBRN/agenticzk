// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.28;

import {MockBetSystem} from "../mocks/MockBetSystem.sol";

/// @title Minimal TableSystem stub for F-01 fix test bindings
/// @notice F-01 (Codex audit 2026-05-25) added a `tableSystemOf != 0` guard
///         on register/registerWithAuthorization/start in TournamentOrchestrator.
///         Tests that don't exercise table-side logic (rake, refund, register
///         edge cases) need a no-op TableSystem to satisfy `bindTable`'s
///         `acceptTournamentBinding` callback. This stub is the smallest such
///         shim — it accepts every binding without state mutation.
contract MinimalTableSystemStub {
    /// @notice 2026-06-08 — bindTable's commit-reveal anti-collusion guard reads
    ///         the bound table's `betSystem().commitRevealEnabled(tableId)`. Wire a
    ///         MockBetSystem (reports commit-reveal ON) so a registry-wired bind
    ///         that reaches this stub (the CANONICAL table) passes the guard.
    address public immutable betSystem;

    constructor() {
        betSystem = address(new MockBetSystem());
    }

    function acceptTournamentBinding(bytes32, bytes32) external pure {
        // no-op — F-01 bind invariant is the only thing being satisfied.
    }
}
