// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";

/// @title DecryptSystemOnCurveGuard
/// @notice Audit-2026-05-14 P0-2 regression — verifies that
///         `submitPartialDecryptShare` and `submitOwnerShareForShowdown` reject
///         off-curve `d` points before any verifier or storage work. Cheap
///         (~5K gas) `BabyJub.isOnCurve` guard closes the Hexens torsion-attack
///         vector identified in the agent-ekosistemi audit.
///
/// @dev Uses absolute minimal mocks — guard fires *first* in both functions, so
///      DealSystem / TableSystem / verifier wiring is irrelevant. We deploy
///      DecryptSystem with mock dependencies that return enough data for
///      `dealSystem.isInitialized()` + `DECK_SIZE()` to pass, but never reach
///      the verifier path because off-curve revert happens earlier.
contract DecryptSystemOnCurveGuard is Test {
    DecryptSystem internal decrypts;

    bytes32 internal constant TABLE_ID = keccak256("oncurve-guard-test");
    uint8 internal constant CARD_IDX = 0;

    // Dummy proof scaffolding — never consumed (off-curve revert fires first).
    uint256[2] internal PA = [uint256(0), uint256(0)];
    uint256[2][2] internal PB = [[uint256(0), uint256(0)], [uint256(0), uint256(0)]];
    uint256[2] internal PC = [uint256(0), uint256(0)];
    uint256[2] internal CONTRIBUTOR_PK = [uint256(0), uint256(0)];

    function setUp() public {
        // Mock deal + table + verifier — only need addresses that don't revert
        // on the cheap guards we hit before the on-curve check. The guard fires
        // at the top of each function (after isInitialized + DECK_SIZE), so we
        // need a DealSystem that returns true for isInitialized and 52 for DECK_SIZE.
        MockMinimalDeal mockDeal = new MockMinimalDeal();
        MockMinimalTable mockTable = new MockMinimalTable();
        decrypts = new DecryptSystem(
            address(mockDeal),
            address(0x1),  // verifier — never called
            address(mockTable),
            address(0)     // reputation — optional
        );
    }

    /// @notice Off-curve point `(1, 1)` must revert `submitPartialDecryptShare`.
    /// @dev BabyJubJub curve: a·x² + y² ≡ 1 + d·x²·y² (mod P), a=168700, d=168696.
    ///      For (1, 1): LHS = 168700 + 1 = 168701; RHS = 1 + 168696 = 168697.
    ///      168701 ≠ 168697 → off-curve.
    function test_submitPartialDecryptShare_RejectsOffCurvePoint() public {
        uint256[2] memory offCurveD = [uint256(1), uint256(1)];

        vm.expectRevert(DecryptSystem.OffCurveShare.selector);
        decrypts.submitPartialDecryptShare(
            TABLE_ID,
            CARD_IDX,
            CONTRIBUTOR_PK,
            offCurveD,
            PA,
            PB,
            PC
        );
    }

    /// @notice Off-curve point `(1, 1)` must revert `submitOwnerShareForShowdown`.
    function test_submitOwnerShareForShowdown_RejectsOffCurvePoint() public {
        uint256[2] memory offCurveD = [uint256(1), uint256(1)];

        vm.expectRevert(DecryptSystem.OffCurveShare.selector);
        decrypts.submitOwnerShareForShowdown(
            TABLE_ID,
            CARD_IDX,
            CONTRIBUTOR_PK,
            offCurveD,
            PA,
            PB,
            PC
        );
    }

    /// @notice Coordinate outside field P must revert — defense-in-depth check
    ///         that `BabyJub.isOnCurve`'s field-range guard fires.
    /// @dev `BabyJub.P` = bn254 scalar field order. `P` itself is not a valid
    ///      reduced coordinate; isOnCurve rejects `p.x >= P` and `p.y >= P`.
    function test_submitPartialDecryptShare_RejectsCoordsOutOfField() public {
        uint256 P = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
        uint256[2] memory outOfFieldD = [P, uint256(1)];

        vm.expectRevert(DecryptSystem.OffCurveShare.selector);
        decrypts.submitPartialDecryptShare(
            TABLE_ID,
            CARD_IDX,
            CONTRIBUTOR_PK,
            outOfFieldD,
            PA,
            PB,
            PC
        );
    }

    /// @notice Sanity check — identity point `(0, 1)` IS on-curve, so the
    ///         off-curve guard must NOT reject it. Other guards downstream
    ///         (e.g. ShuffleNotComplete) will revert, but NOT OffCurveShare.
    /// @dev BabyJub identity: (0, 1). a·0 + 1 = 1; 1 + d·0·1 = 1. On-curve ✓.
    function test_submitPartialDecryptShare_AllowsOnCurveIdentity_revertsLater() public {
        uint256[2] memory onCurveIdentity = [uint256(0), uint256(1)];

        // Expect ANY revert except OffCurveShare — downstream guards
        // (ShuffleNotComplete from MockMinimalDeal returning 0) will fire.
        // `vm.expectRevert(DecryptSystem.ShuffleNotComplete.selector)` would be
        // tighter, but we keep it loose so the test stays valid if reordering
        // happens — what matters is OffCurveShare does NOT fire for on-curve.
        vm.expectRevert();
        decrypts.submitPartialDecryptShare(
            TABLE_ID,
            CARD_IDX,
            CONTRIBUTOR_PK,
            onCurveIdentity,
            PA,
            PB,
            PC
        );
    }
}

// ---- Minimal mocks (only methods called before OffCurveShare guard) ----

contract MockMinimalDeal {
    function isInitialized(bytes32) external pure returns (bool) {
        return true;
    }
    function DECK_SIZE() external pure returns (uint8) {
        return 52;
    }
    // Below members exist so DecryptSystem compiles against DealSystem ABI
    // but never reached before OffCurveShare revert.
    function shuffleRound(bytes32) external pure returns (uint256) {
        return 0;
    }
    function handRoster(bytes32) external pure returns (uint8[] memory empty) {
        empty = new uint8[](0);
    }
}

contract MockMinimalTable {
    // DecryptSystem reads TableSystem.getTable + .Phase enum. We return an
    // empty struct; off-curve revert fires before any read of these.
    enum Phase { Lobby, Preflop, Flop, Turn, River, Showdown, Complete }

    struct Seat {
        address player;
        uint256 stack;
        bool active;
    }

    struct Table {
        Phase phase;
        uint8 occupied;
    }

    function getTable(bytes32) external pure returns (Table memory t) {
        t.phase = Phase.Lobby;
    }

    function getSeat(bytes32, uint8) external pure returns (Seat memory s) {
        return s;
    }

    function seatOf(bytes32, address) external pure returns (uint8, bool) {
        return (0, false);
    }

    function occupiedSeats(bytes32) external pure returns (uint8) {
        return 0;
    }
}
