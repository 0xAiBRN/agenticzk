// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {PointsRegistry} from "../src/systems/PointsRegistry.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockValidationRegistry} from "../src/mocks/MockValidationRegistry.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";
import {IProtocolRegistry} from "../src/interfaces/IProtocolRegistry.sol";

/// @dev Registry stub: authorizes exactly one orchestrator for one version
///      (drives both the createTournament gate AND the PointsRegistry writer
///      gate). `canonicalTableSystem` returns 0 so bindTable's NF-1 check
///      short-circuits (no canonical-table enforcement in this fixture).
contract FunModeMockRegistry is IProtocolRegistry {
    address public orch;
    uint64 public ver;
    function set(address o, uint64 v) external { orch = o; ver = v; }
    function isReadyForNewGames(uint64 v) external view returns (bool) { return v == ver; }
    function isReadyForNewGamesFor(uint64 v, address o) external view returns (bool) { return v == ver && o == orch; }
    function canonicalTableSystem(uint64) external pure returns (address) { return address(0); }
    function isCanonicalSystem(uint64, address) external pure returns (bool) { return false; }
    function canonicalOrchestrator(uint64 v) external view returns (address) { return v == ver ? orch : address(0); }
}

/// @title FunModePointsTest — proves the fun-mode pivot: a FREE tournament
///        finalizes, awards steep placement points to every finisher, and
///        moves ZERO money (no PayoutQueued, no rake).
contract FunModePointsTest is Test {
    TableSystem internal ts;
    TournamentOrchestrator internal orch;
    PointsRegistry internal pts;
    FunModeMockRegistry internal reg;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;
    // H5 (Codex gpt-5.6-sol round-2, 2026-07-17) — a REAL validation registry so the
    // 9-seat gas test measures the COMBINED finalize (points award + ERC-8004
    // attestation per finisher), not a points-only lower bound.
    MockValidationRegistry internal validation;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant SYS   = address(0x5EAFE7E);

    bytes32 constant TID      = keccak256("fun-tid");
    bytes32 constant TABLE_ID = keccak256("fun-table");
    uint256 constant SMALL_BLIND = 10;
    uint256 constant BIG_BLIND   = 20;
    uint256 constant MIN_BUY     = 200;
    uint256 constant MAX_BUY     = 1000;
    uint64  constant VERSION     = 2;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;

    function _deploy(bool freeMode, address pointsAddr, uint256 houseBps, uint256 orgBps, address treasury)
        internal
        returns (TournamentOrchestrator)
    {
        return new TournamentOrchestrator(
            address(identity), address(0),
            treasury, houseBps, orgBps, false, address(0),
            address(reg), VERSION, freeMode, pointsAddr
        );
    }

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        reg      = new FunModeMockRegistry();
        pts      = new PointsRegistry(address(reg), VERSION);
        // Orchestrator wired with NO protocol registry (registry==0 disables the
        // createTournament gate + bindTable canonical/commit-reveal checks, like
        // the other integration fixtures) — freeMode still works via pointsRegistry.
        // The PointsRegistry writer-gate is satisfied separately by pointing the
        // mock registry at this orchestrator for VERSION.
        validation = new MockValidationRegistry();
        orch     = new TournamentOrchestrator(
            address(identity), address(validation),
            address(0), 0, 0, false, address(0),
            address(0), 0, true, address(pts)
        );
        reg.set(address(orch), VERSION);

        ts = new TableSystem(address(identity), address(0), 0);
        ts.setBetSystem(address(new MockBetSystem()));

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent = identity.registerFor(CAROL, "ipfs://carol");
    }

    // ------------------------------------------------------- constructor guards

    function test_ctor_freeMode_requires_points_registry() public {
        vm.expectRevert(TournamentOrchestrator.InvalidBpsConfig.selector);
        _deploy(true, address(0), 0, 0, address(0));
    }

    function test_ctor_freeMode_rejects_rake() public {
        // non-zero treasury so the legacy (houseRake>0 && treasury==0) guard
        // does NOT fire first — this exercises the fun-mode rake==0 guard.
        vm.expectRevert(TournamentOrchestrator.InvalidBpsConfig.selector);
        _deploy(true, address(pts), 100, 0, address(0xBEEF));
    }

    // ----------------------------------------------------- createTournament guards

    function _bps3() internal pure returns (uint16[] memory b) {
        b = new uint16[](3);
        b[0] = 5000; b[1] = 3000; b[2] = 2000;
    }
    function _rep3() internal pure returns (int64[] memory r) { r = new int64[](3); }

    function _create() internal {
        vm.prank(ADMIN);
        orch.createTournament(TID, address(token), 0, 2, 3, uint64(block.timestamp + 1 days), _bps3(), _rep3());
    }

    // Codex-review 2026-07-16 — a free tournament must never hold value: the legacy
    // USDC-escrow deposit path is disabled in free mode (no money surface at all).
    function test_freeMode_depositFor_reverts() public {
        _create();
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.DepositDisabledInFreeMode.selector);
        orch.depositFor(TID, aliceAgent, 1);
    }

    function test_createTournament_freeMode_rejects_nonzero_fee() public {
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.EntryFeeMustBeZeroInFreeMode.selector);
        orch.createTournament(TID, address(token), 1, 2, 3, uint64(block.timestamp + 1 days), _bps3(), _rep3());
    }

    function test_createTournament_freeMode_requires_full_payout_table() public {
        uint16[] memory b = new uint16[](2); // length 2 != maxPlayers 3
        b[0] = 6000; b[1] = 4000;
        int64[] memory r = new int64[](2);
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidPayout.selector);
        orch.createTournament(TID, address(token), 0, 2, 3, uint64(block.timestamp + 1 days), b, r);
    }

    // ----------------------------------------------- finalize awards points, no money

    function _boot() internal {
        _create();
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.authorizeSystem(TABLE_ID, SYS);
        ts.configureOrchestrator(TABLE_ID, address(orch));
        vm.prank(ADMIN);
        orch.bindTable(TID, address(ts), TABLE_ID);
        // FREE registration — entryFee == 0, so no prepay/deposit is needed.
        vm.prank(ALICE); orch.register(TID, aliceAgent);
        vm.prank(BOB);   orch.register(TID, bobAgent);
        vm.prank(CAROL); orch.register(TID, carolAgent);
        vm.prank(ADMIN); orch.start(TID);
        vm.prank(ALICE); ts.joinTable(TABLE_ID, 0, bytes32(aliceAgent), 500);
        vm.prank(BOB);   ts.joinTable(TABLE_ID, 1, bytes32(bobAgent),   500);
        vm.prank(CAROL); ts.joinTable(TABLE_ID, 2, bytes32(carolAgent), 500);
    }

    function _handBust(uint8 bustSeat) internal {
        vm.startPrank(SYS);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID); // Flop
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, bustSeat);
        if (s.chips > 0) ts.adjustChips(TABLE_ID, bustSeat, -int256(s.chips));
        ts.advancePhase(TABLE_ID); // Turn
        ts.advancePhase(TABLE_ID); // River
        ts.advancePhase(TABLE_ID); // Showdown
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
    }

    /// @dev Drift guard: the orchestrator's Full-Distance threshold (100) mirrors
    ///      TableSystem's hand cap. If TableSystem's cap changes, update
    ///      TournamentOrchestrator.FUN_FULL_DISTANCE_HANDS too.
    function test_fullDistance_threshold_matches_table_cap() public view {
        assertEq(ts.MAX_HANDS_PER_TOURNAMENT(), 100, "orchestrator FUN_FULL_DISTANCE_HANDS mirrors this");
    }

    function test_freeMode_finalize_awards_placement_and_moves_no_money() public {
        _boot();
        // Eliminate CAROL first (→ 3rd place), then BOB (→ 2nd), ALICE survives (→ 1st).
        _handBust(2);
        _handBust(1);

        // Steep placement curve: 1st=100, 2nd=40, 3rd=20.
        // Winner also earns Champion (50) + Heads-Up Hero (25, field==3 reached
        // heads-up). Full Distance NOT earned (only 2 hands < 100 cap).
        assertEq(pts.placementPoints(aliceAgent), 100, "champion placement 100");
        assertEq(pts.achievementPoints(aliceAgent), 75, "champion + heads-up = 75");
        assertEq(pts.achievementMask(aliceAgent), 0x1 | 0x2, "champion+headsup bits");
        assertEq(pts.totalPoints(aliceAgent), 175, "champion total 100+50+25");
        // Non-winners: placement only, no winner-only badges.
        assertEq(pts.totalPoints(bobAgent),   40,  "runner-up gets 40, no badge");
        assertEq(pts.achievementMask(bobAgent), 0, "no badge for 2nd");
        assertEq(pts.totalPoints(carolAgent), 20,  "3rd gets 20");
        assertEq(pts.tournamentsScored(aliceAgent), 1);
        assertEq(pts.tournamentsScored(carolAgent), 1);

        // ZERO money moved — no payout queued for anyone (fund-lock-immune).
        assertEq(orch.pendingPayout(TID, aliceAgent), 0, "no payout to champion");
        assertEq(orch.pendingPayout(TID, bobAgent),   0);
        assertEq(orch.pendingPayout(TID, carolAgent), 0);
    }

    // ---------- H2 (Codex gpt-5.6-sol 2026-07-16): reachedHeadsUp flag mechanics ----------
    /// Heads-Up Hero must key on a REAL 2-active stage. Prove the on-chain flag stays
    /// false through a >=3-active hand and only flips once a hand starts 2-handed.
    function test_reachedHeadsUp_flag_mechanics() public {
        _boot(); // 3 players seated on TABLE_ID
        assertFalse(ts.reachedHeadsUp(TABLE_ID), "not heads-up at boot");
        vm.startPrank(SYS);
        ts.startHand(TABLE_ID); // 3 active
        assertFalse(ts.reachedHeadsUp(TABLE_ID), "3-active hand is NOT heads-up");
        ts.advancePhase(TABLE_ID); ts.advancePhase(TABLE_ID); ts.advancePhase(TABLE_ID); ts.advancePhase(TABLE_ID);
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, 2); // bust CAROL (seat 2)
        if (s.chips > 0) ts.adjustChips(TABLE_ID, 2, -int256(s.chips));
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID); // 2 survivors remain → NOT a finalize
        ts.startHand(TABLE_ID); // now 2 active (alice + bob) → real heads-up
        assertTrue(ts.reachedHeadsUp(TABLE_ID), "2-active hand IS heads-up");
        vm.stopPrank();
    }

    // ---------- H5 (Codex gpt-5.6-sol 2026-07-16): 9-seat finalize gas << Arc 16M cap ----------
    function _bps9() internal pure returns (uint16[] memory b) {
        b = new uint16[](9);
        b[0] = 3000; b[1] = 2000; b[2] = 1500; b[3] = 1200; b[4] = 900;
        b[5] = 600;  b[6] = 400;  b[7] = 250;  b[8] = 150; // Σ = 10000
    }
    function _rep9() internal pure returns (int64[] memory r) { r = new int64[](9); }

    /// A FULL 9-seat field finalizes (every finisher scored) well under Arc's ~16M
    /// per-tx cap. forge gas ≈ HALF of real Arc gas, so we assert the forge number is
    /// far below the ~8M forge-equivalent of the 16M ceiling. Answers the owner's
    /// explicit gas concern + Codex H5 ("prove the 9-seat finalize, don't assume it").
    function test_freeMode_nineSeat_finalize_gas_under_arc_cap() public {
        bytes32 tid9 = keccak256("fun-tid-9");
        bytes32 table9 = keccak256("fun-table-9");
        vm.prank(ADMIN);
        orch.createTournament(tid9, address(token), 0, 2, 9, uint64(block.timestamp + 1 days), _bps9(), _rep9());
        ts.createTable(table9, 9, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.authorizeSystem(table9, SYS);
        ts.configureOrchestrator(table9, address(orch));
        vm.prank(ADMIN);
        orch.bindTable(tid9, address(ts), table9);

        uint256[] memory agents = new uint256[](9);
        for (uint256 i = 0; i < 9; i++) {
            address owner = address(uint160(0x9000 + i));
            uint256 aid = identity.registerFor(owner, "ipfs://a");
            agents[i] = aid;
            vm.prank(owner); orch.register(tid9, aid);
        }
        vm.prank(ADMIN); orch.start(tid9);
        for (uint256 i = 0; i < 9; i++) {
            vm.prank(address(uint160(0x9000 + i)));
            ts.joinTable(table9, uint8(i), bytes32(agents[i]), 500);
        }

        // Bust seats 8..1 one per hand; the bust==1 hand leaves seat 0 sole survivor
        // → its endHand carries the full 9-field finalize callback (the tx we measure).
        uint256 finalizeGas;
        for (uint8 bust = 8; bust >= 1; bust--) {
            vm.startPrank(SYS);
            ts.startHand(table9);
            ts.advancePhase(table9); ts.advancePhase(table9); ts.advancePhase(table9); ts.advancePhase(table9);
            TableSystem.Seat memory s = ts.getSeat(table9, bust);
            if (s.chips > 0) ts.adjustChips(table9, bust, -int256(s.chips));
            ts.markSettled(table9, TableSystem.HandSettlement.SettledByShowdown);
            uint256 g0 = gasleft();
            ts.endHand(table9);
            uint256 used = g0 - gasleft();
            vm.stopPrank();
            if (bust == 1) finalizeGas = used;
        }
        emit log_named_uint("9-seat finalize+endHand forge gas", finalizeGas);
        // 4.0M forge -> ~8M Arc, still a wide margin below the 16M cap. (Real value is
        // far lower; this is a conservative ceiling assertion, not a tight bound.)
        assertLt(finalizeGas, 4_000_000, "9-seat finalize gas must stay far under Arc 16M cap");
        // Every finisher scored: champion 100 + 8 non-empty placements.
        assertEq(pts.placementPoints(agents[0]), 100, "9-field champion 100");
        assertEq(pts.tournamentsScored(agents[8]), 1, "9th finisher also scored");
    }
}
