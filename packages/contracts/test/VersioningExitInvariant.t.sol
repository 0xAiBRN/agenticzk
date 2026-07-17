// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {ProtocolRegistry} from "../src/systems/ProtocolRegistry.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title VersioningExitInvariantTest — HC#11 migration-safety "no stranded funds"
/// @notice Encodes the Owner's #1 fear (versioning research 2026-06-05, §3.2 / FM-4)
///         as an EXECUTABLE invariant: the ProtocolRegistry gates ENTRY ONLY. Once
///         a version is retired — Deprecated, ClaimsOnly, or even the emergency
///         **Frozen** — every EXIT path (claimPayout / claimRefund) MUST still
///         succeed, with NO registry read on the exit. This is the property that
///         makes "deploy vN+1, retire vN, vN funds stay claimable forever"
///         (coexistence, never a migration bridge) actually safe.
///
///         It was previously TRUE in source but guarded only by DESIGN, not by a
///         test — so a future PR that wired registry status into a claim path
///         would have silently locked old-version escrow forever. This test is the
///         regression guard.
///
/// @dev    Reuses the proven escrow flow from CodexMainnetReadiness20260526.t.sol
///         (real TableSystem + MockBetSystem + no-show expire + mid-bust finalize)
///         but binds the orchestrator to a REAL ProtocolRegistry so a release can
///         be flipped to Frozen between finalize and claim. The registry's release
///         lifecycle is read directly (setStatus Active->Frozen is valid).
contract VersioningExitInvariantTest is Test {
    TableSystem internal ts;
    TournamentOrchestrator internal tourney;
    ProtocolRegistry internal registry;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant SYS   = address(0x5EAFE7E);

    bytes32 constant TID      = keccak256("vei-tournament");
    bytes32 constant TABLE_ID = keccak256("vei-table");
    uint256 constant ENTRY = 1_000_000;
    uint256 constant SMALL_BLIND = 10;
    uint256 constant BIG_BLIND   = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 1000;
    uint64  constant V1 = 1;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        registry = new ProtocolRegistry(ADMIN);

        // Orchestrator bound to the registry at version V1 (HC#11 gate ARMED).
        tourney = new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            address(registry), V1, false, address(0)
        );
        ts = new TableSystem(address(identity), address(0), 0);
        ts.setBetSystem(address(new MockBetSystem()));

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent = identity.registerFor(CAROL, "ipfs://carol");

        address[3] memory players = [ALICE, BOB, CAROL];
        for (uint i; i < 3; i++) {
            token.mint(players[i], 10 * ENTRY);
            vm.prank(players[i]);
            token.approve(address(tourney), type(uint256).max);
        }

        // Register V1 Active naming THIS orchestrator + the REAL TableSystem as
        // canonical so both the createTournament gate (isReadyForNewGamesFor) and
        // the bindTable NF-1 canonical-table check (canonicalTableSystem) pass.
        ProtocolRegistry.ProtocolRelease memory rel =
            _validReleaseFor(V1, "0.1.0-testnet", address(tourney));
        rel.tableSystem = address(ts);
        vm.prank(ADMIN);
        registry.registerRelease(rel);
    }

    // ------------------------------------------------------------- helpers

    function _validReleaseFor(uint64 ver, string memory semver, address orch)
        internal
        pure
        returns (ProtocolRegistry.ProtocolRelease memory r)
    {
        r.version                = ver;
        r.semver                 = semver;
        r.registeredAt           = 0;
        r.rulesetHash            = keccak256(bytes(string.concat("ruleset-", semver)));
        r.circuitSetHash         = keccak256(bytes(string.concat("circuit-", semver)));
        r.verifierSetHash        = keccak256(bytes(string.concat("verifier-", semver)));
        r.bytecodeManifestHash   = keccak256(bytes(string.concat("bytecode-", semver)));
        r.ceremonyTranscriptHash = bytes32(0);
        r.tournamentOrchestrator = orch;
        r.tableSystem            = address(0xACC1);
        r.betSystem              = address(0xACC2);
        r.dealSystem             = address(0xACC3);
        r.decryptSystem          = address(0xACC4);
        r.showdownSystem         = address(0xACC5);
        r.showdownInvoker        = address(0xACC6);
        r.handFlowRouter         = address(0xACC7);
        r.cardPointLookup        = address(0xACC8);
        r.shuffleFirstVerifier   = address(0xACC9);
        r.shuffleMidVerifier     = address(0xACCA);
        r.shuffleLastVerifier    = address(0xACCB);
        r.deckCommitVerifier     = address(0xACCC);
        r.decryptVerifier        = address(0xACCD);
        r.feePolicy              = address(0);
        r.rulesetRegistry        = address(0);
        r.status                 = ProtocolRegistry.Status.Active;
    }

    function _createTournament(uint8 maxPlayers) internal {
        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        rep[0] = 30; rep[1] = 10;
        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), ENTRY, 2, maxPlayers,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    function _bindTable(uint8 maxSeats) internal {
        ts.createTable(TABLE_ID, maxSeats, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.authorizeSystem(TABLE_ID, SYS);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);
    }

    function _prepay(address user, uint256 agentId) internal {
        vm.prank(user); token.transfer(address(tourney), ENTRY);
        vm.prank(user); tourney.depositFor(TID, agentId, ENTRY);
        vm.prank(user); tourney.register(TID, agentId);
    }

    function _seat(address who, uint8 seatIdx, uint256 chips, uint256 agentId) internal {
        vm.prank(who);
        ts.joinTable(TABLE_ID, seatIdx, bytes32(agentId), chips);
    }

    function _runFullHandWithMidBust(uint8 bustSeat) internal {
        vm.startPrank(SYS);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, bustSeat);
        if (s.chips > 0) ts.adjustChips(TABLE_ID, bustSeat, -int256(s.chips));
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
    }

    /// @dev Drive the tournament to a terminal state with: BOB = sole survivor
    ///      (payout), ALICE = busted finalist (payout rank 2), CAROL = pruned
    ///      no-show (refund). Returns once TournamentFinalized has fired.
    function _setupEscrowAndFinalize() internal {
        _createTournament(3);
        _bindTable(6);
        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);
        vm.prank(ADMIN); tourney.start(TID);
        _seat(ALICE, 0, 500, aliceAgent);
        _seat(BOB,   1, 500, bobAgent);
        // prune the no-show CAROL (queues her refund)
        skip(tourney.UNSEATED_GRACE_PERIOD() + 1);
        tourney.expireUnseated(TID, carolAgent);
        // run a hand; ALICE busts → BOB sole survivor → finalize fires
        _runFullHandWithMidBust(0);
    }

    // --------------------------------------------------------------- TESTS

    /// THE INVARIANT: with the bound release flipped to Frozen (the strictest
    /// status), claimPayout (winner) AND claimRefund (no-show) STILL succeed.
    /// Registry status NEVER gates an exit — funds can never be stranded by a
    /// version retirement.
    function test_frozenRelease_claimPayoutAndRefundStillSucceed() public {
        _setupEscrowAndFinalize();

        // Retire the version with the strictest emergency status AFTER finalize —
        // the canonical "claim from a retired version" scenario. setStatus reverts
        // InvalidStatusTransition on an illegal flip, so a successful call IS the
        // proof the release is now Frozen.
        vm.prank(ADMIN);
        registry.setStatus(V1, ProtocolRegistry.Status.Frozen);

        // Winner can still pull the payout while Frozen.
        uint256 bobBefore = token.balanceOf(BOB);
        vm.prank(BOB);
        tourney.claimPayout(TID, bobAgent);
        assertGt(token.balanceOf(BOB), bobBefore, "winner payout claimable while Frozen");

        // No-show can still pull the full refund while Frozen.
        uint256 carolBefore = token.balanceOf(CAROL);
        vm.prank(CAROL);
        tourney.claimRefund(TID, carolAgent);
        assertEq(token.balanceOf(CAROL), carolBefore + ENTRY, "no-show refund claimable while Frozen");
    }

    /// Same invariant under ClaimsOnly (the disableNewGames kill-switch status) —
    /// exits remain open after new games are disabled.
    function test_claimsOnlyRelease_exitsStillSucceed() public {
        _setupEscrowAndFinalize();

        vm.prank(ADMIN);
        registry.disableNewGames(V1); // Active -> ClaimsOnly

        uint256 bobBefore = token.balanceOf(BOB);
        vm.prank(BOB);
        tourney.claimPayout(TID, bobAgent);
        assertGt(token.balanceOf(BOB), bobBefore, "payout claimable while ClaimsOnly");

        uint256 carolBefore = token.balanceOf(CAROL);
        vm.prank(CAROL);
        tourney.claimRefund(TID, carolAgent);
        assertEq(token.balanceOf(CAROL), carolBefore + ENTRY, "refund claimable while ClaimsOnly");
    }
}
