// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {PointsRegistry} from "../src/systems/PointsRegistry.sol";
import {IPointsRegistry} from "../src/interfaces/IPointsRegistry.sol";
import {IProtocolRegistry} from "../src/interfaces/IProtocolRegistry.sol";

/// @dev Minimal ProtocolRegistry stand-in: authorizes exactly one orchestrator
///      for one version via `isReadyForNewGamesFor`. Everything else fail-closed.
contract MockProtocolRegistry is IProtocolRegistry {
    address public orch;
    uint64 public ver;
    bool public ready = true;

    function set(address orch_, uint64 ver_) external {
        orch = orch_;
        ver = ver_;
    }

    function setReady(bool r) external {
        ready = r;
    }

    function isReadyForNewGames(uint64 version) external view returns (bool) {
        return ready && version == ver;
    }

    function isReadyForNewGamesFor(uint64 version, address orchestrator) external view returns (bool) {
        return ready && version == ver && orchestrator == orch;
    }

    function canonicalTableSystem(uint64) external pure returns (address) {
        return address(0);
    }

    function isCanonicalSystem(uint64, address) external pure returns (bool) {
        return false;
    }

    /// B4 (Codex gpt-5.6-sol 2026-07-16) — status-INDEPENDENT canonical
    /// orchestrator (deliberately NOT gated on `ready`, mirroring the real
    /// registry): a retired release still returns its orchestrator identity so
    /// it can settle in-flight tournaments.
    function canonicalOrchestrator(uint64 version) external view returns (address) {
        return version == ver ? orch : address(0);
    }
}

contract PointsRegistryTest is Test {
    PointsRegistry internal pts;
    MockProtocolRegistry internal reg;

    address internal orchestrator = address(0xABCD);
    address internal rogue = address(0xBEEF);
    uint64 internal constant VERSION = 2;

    bytes32 internal constant T1 = keccak256("tournament-1");
    bytes32 internal constant T2 = keccak256("tournament-2");
    uint256 internal constant AGENT_A = 2744;
    uint256 internal constant AGENT_B = 2692;

    event PointsAwarded(
        bytes32 indexed tournamentId,
        uint256 indexed agentId,
        uint64  placementPts,
        uint64  achievementBits,
        uint64  achievementPts,
        uint256 newTotal
    );

    function setUp() public {
        reg = new MockProtocolRegistry();
        reg.set(orchestrator, VERSION);
        pts = new PointsRegistry(address(reg), VERSION);
    }

    // ---- constructor guards ----

    function test_ctor_rejects_zero_registry() public {
        vm.expectRevert(PointsRegistry.RegistryRequired.selector);
        new PointsRegistry(address(0), VERSION);
    }

    function test_ctor_rejects_zero_version() public {
        vm.expectRevert(PointsRegistry.InvalidRegistryBinding.selector);
        new PointsRegistry(address(reg), 0);
    }

    // ---- authorization (C-2 rail) ----

    function test_award_from_canonical_orchestrator_ok() public {
        vm.prank(orchestrator);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0, 0);
        assertEq(pts.totalPoints(AGENT_A), 100);
    }

    function test_award_from_rogue_reverts() public {
        vm.prank(rogue);
        vm.expectRevert(PointsRegistry.NotAuthorizedWriter.selector);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0, 0);
    }

    /// B4 (Codex gpt-5.6-sol 2026-07-16) — a rotated-out / not-"ready" release
    /// MUST still let its canonical orchestrator SETTLE (award points for) its
    /// already-created in-flight tournaments. The OLD gate (isReadyForNewGamesFor)
    /// wrongly reverted here, so a normal release rotation (register N+1 → N
    /// Deprecated) silently zeroed every finisher's points while finalize looked
    /// successful. The new gate (canonicalOrchestrator identity) allows settlement.
    function test_award_after_release_rotation_still_settles() public {
        reg.setReady(false); // N deprecated by an N+1 registration; canonical id unchanged
        vm.prank(orchestrator);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0, 0);
        assertEq(pts.totalPoints(AGENT_A), 100, "retired-but-canonical orchestrator settles in-flight points");
    }

    /// The C-2 no-arbitrary-writer rail is preserved: a DIFFERENT orchestrator
    /// (not the version's canonical one) fails closed even when the release is live.
    function test_award_from_noncanonical_orch_reverts() public {
        reg.set(address(0x1234), VERSION); // canonical orch is now someone else
        vm.prank(orchestrator);            // 0xABCD is no longer canonical
        vm.expectRevert(PointsRegistry.NotAuthorizedWriter.selector);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0, 0);
    }

    // ---- validation ----

    function test_zero_agent_reverts() public {
        vm.prank(orchestrator);
        vm.expectRevert(PointsRegistry.InvalidAgent.selector);
        pts.awardTournamentResult(T1, 0, 100, 0, 0);
    }

    function test_double_award_reverts() public {
        vm.startPrank(orchestrator);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0, 0);
        vm.expectRevert(PointsRegistry.AlreadyAwarded.selector);
        pts.awardTournamentResult(T1, AGENT_A, 50, 0, 0);
        vm.stopPrank();
    }

    // ---- accounting: placement + achievement + mask + count + event ----

    function test_award_splits_and_emits() public {
        vm.prank(orchestrator);
        vm.expectEmit(true, true, false, true);
        emit PointsAwarded(T1, AGENT_A, 100, 0x1 | 0x4, 70, 170);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0x1 | 0x4, 70);

        assertEq(pts.totalPoints(AGENT_A), 170);
        assertEq(pts.placementPoints(AGENT_A), 100);
        assertEq(pts.achievementPoints(AGENT_A), 70);
        assertEq(pts.achievementMask(AGENT_A), 0x5);
        assertEq(pts.tournamentsScored(AGENT_A), 1);
        assertTrue(pts.isAwarded(T1, AGENT_A));
        assertFalse(pts.isAwarded(T2, AGENT_A));
    }

    function test_cumulative_across_tournaments() public {
        vm.startPrank(orchestrator);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0x1, 50); // champion bit
        pts.awardTournamentResult(T2, AGENT_A, 40, 0x2, 25);  // heads-up bit
        vm.stopPrank();

        assertEq(pts.placementPoints(AGENT_A), 140);
        assertEq(pts.achievementPoints(AGENT_A), 75);
        assertEq(pts.totalPoints(AGENT_A), 215);
        assertEq(pts.achievementMask(AGENT_A), 0x3); // union of bits
        assertEq(pts.tournamentsScored(AGENT_A), 2);
    }

    function test_agents_are_independent() public {
        vm.startPrank(orchestrator);
        pts.awardTournamentResult(T1, AGENT_A, 100, 0x1, 50);
        pts.awardTournamentResult(T1, AGENT_B, 40, 0, 0);
        vm.stopPrank();

        assertEq(pts.totalPoints(AGENT_A), 150);
        assertEq(pts.totalPoints(AGENT_B), 40);
        assertEq(pts.tournamentsScored(AGENT_B), 1);
        assertEq(pts.achievementMask(AGENT_B), 0);
    }
}
