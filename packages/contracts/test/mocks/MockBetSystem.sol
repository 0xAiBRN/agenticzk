// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IBetRoundView} from "../../src/systems/TableSystem.sol";

/// @notice 2026-05-10 — Codex audit High #7-B test stub. TableSystem.advancePhase
///         BetSystem.isRoundComplete view'ını çağırır; gerçek BetSystem deploy
///         etmeyen fixture'lar için her zaman `true` dönen minimal stub.
///         Production deploy'da bu yerine gerçek BetSystem bağlanır.
contract MockBetSystem is IBetRoundView {
    function isRoundComplete(bytes32) external pure override returns (bool) {
        return true;
    }

    /// @notice B3 fix (derin audit 2026-06-10) — the mock always reports the
    ///         round as initialized for the requested (handNumber, phase) so
    ///         advancePhase's new enforcement passes in fixtures that drive
    ///         phases without a real BetSystem. Production binds the real one.
    function roundInitializedFor(bytes32, uint64, uint8) external pure override returns (bool) {
        return true;
    }

    /// @notice Commit-reveal enforcement (2026-06-08) — bindTable's anti-collusion
    ///         guard reads the table's BetSystem.commitRevealEnabled(tableId). A
    ///         real production table has it ON; the mock reports ON so a
    ///         registry-wired fixture's bindTable passes.
    function commitRevealEnabled(bytes32) external pure returns (bool) {
        return true;
    }
}
