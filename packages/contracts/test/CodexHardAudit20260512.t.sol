// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";

/// @notice Regression suite for the 2026-05-12 codextest4 hard-audit findings
///         (HARD-01..04). The audit harness shipped four PoC tests that
///         demonstrated the broken behavior; these tests assert the corrected
///         behavior after the source-side fixes were applied.
///
///         - HARD-01 — tournament-bound `leaveTable` now reverts with
///           `TournamentBoundExitForbidden`.
///         - HARD-02 — a small/heads-up lobby with a top-N payout table is
///           ALLOWED: start() gates on `registered >= minPlayers` only, and
///           `finalizeFromCallback` safely truncates the payout to the realized
///           ranking (no OOB, no escrow lock; 2026-06-24 fund-lock fix replacing
///           the over-restrictive `registered >= payoutBps.length` start guard).
///         - HARD-03 — `commitAction` now rejects `bytes32(0)` with
///           `InvalidCommitHash` so the empty-slot sentinel is never colonized.
///         - HARD-04 — `_runFinalize` now routes rounding dust to rank 0 and
///           leaves `_totalCommittedByToken` at zero after all claims.
contract AuditTableStub {
    function acceptTournamentBinding(bytes32, bytes32) external {}
    /// @dev BLOCKER-2 — mirror production ITableSystemForfeitView (default false).
    function preStartForfeited(bytes32, uint256) external pure returns (bool) { return false; }

    function fireFinalize(
        address orchestrator,
        bytes32 tournamentId,
        bytes32 tableId,
        uint256[] memory ranking
    ) external {
        (bool ok, bytes memory ret) = orchestrator.call(
            abi.encodeWithSignature(
                "finalizeFromCallback(bytes32,bytes32,uint256[])",
                tournamentId,
                tableId,
                ranking
            )
        );
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

contract CodexHardAudit20260512Test is Test {
    MockIdentityRegistry internal identity;
    MockERC20 internal token;
    TournamentOrchestrator internal orchestrator;
    AuditTableStub internal stubTable;

    address internal constant CREATOR = address(0xC0DEC);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    uint256 internal constant ENTRY = 1_000_000;
    bytes32 internal constant PAYOUT_TID  = keccak256("hard-audit-payout-invariant");
    bytes32 internal constant PAYOUT_OK_TID = keccak256("hard-audit-payout-ok");
    bytes32 internal constant DUST_TID    = keccak256("hard-audit-dust");
    bytes32 internal constant LEAVE_TID   = keccak256("hard-audit-bound-leave");
    bytes32 internal constant STUB_TABLE  = keccak256("hard-audit-stub-table");
    bytes32 internal constant LEAVE_TABLE = keccak256("hard-audit-leave-table");
    bytes32 internal constant BET_TABLE   = keccak256("hard-audit-bet-table");

    uint256 internal aliceAgent;
    uint256 internal bobAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token = new MockERC20();
        orchestrator = new TournamentOrchestrator(
            address(identity),
            address(0),
            address(0),
            0,
            0,
            false,
            address(0),
            address(0),
            0,
            false,
            address(0)
        );
        stubTable = new AuditTableStub();

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent = identity.registerFor(BOB, "ipfs://bob");

        token.mint(ALICE, ENTRY * 4);
        token.mint(BOB, ENTRY * 4);
    }

    // -----------------------------------------------------------------
    // HARD-02 (2026-06-24 fund-lock fix) — a heads-up/small lobby with a
    // top-N payout table is ALLOWED. start() gates on readiness only
    // (registered >= minPlayers); finalizeFromCallback safely truncates the
    // payout to the realized ranking (payoutSlots = min(ranking, payoutBps)),
    // so a ranking shorter than payoutBps.length neither out-of-bounds-panics
    // nor locks escrow — realized places are paid (renormalized, dust → rank0).
    // (The old guard `registered >= payoutBps.length` made this config BOTH
    // unstartable and uncancellable once exactly minPlayers registered.)
    // -----------------------------------------------------------------

    function test_HARD02_smallLobbyWithLargerPayoutTable_startsFinalizesNoLock() public {
        // minPlayers=2 + 3-slot payout — the previously-"locked" config: with the
        // old guard, exactly-2 registrations could neither start (registered <
        // payoutBps.length) nor cancel (registered >= minPlayers). Now it starts.
        uint16[] memory payoutBps = new uint16[](3);
        payoutBps[0] = 5000;
        payoutBps[1] = 3000;
        payoutBps[2] = 2000;
        int64[] memory reputationDelta = new int64[](3);

        vm.prank(CREATOR);
        orchestrator.createTournament(
            PAYOUT_TID,
            address(token),
            ENTRY,
            2, // minPlayers — below payoutBps.length (3): allowed
            4, // maxPlayers
            uint64(block.timestamp + 1 days),
            payoutBps,
            reputationDelta
        );
        vm.prank(CREATOR);
        orchestrator.bindTable(PAYOUT_TID, address(stubTable), STUB_TABLE);

        vm.prank(ALICE);
        token.transfer(address(orchestrator), ENTRY);
        vm.prank(ALICE);
        orchestrator.depositFor(PAYOUT_TID, aliceAgent, ENTRY);
        vm.prank(ALICE);
        orchestrator.register(PAYOUT_TID, aliceAgent);

        vm.prank(BOB);
        token.transfer(address(orchestrator), ENTRY);
        vm.prank(BOB);
        orchestrator.depositFor(PAYOUT_TID, bobAgent, ENTRY);
        vm.prank(BOB);
        orchestrator.register(PAYOUT_TID, bobAgent);

        // start() now SUCCEEDS at registered(2) >= minPlayers(2) — used to revert.
        orchestrator.start(PAYOUT_TID);
        (, , , , , , TournamentOrchestrator.Phase ph, ) = orchestrator.tournamentOf(PAYOUT_TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Running), "small lobby starts");

        // finalize with a ranking (2) SHORTER than payoutBps.length (3): must not
        // out-of-bounds panic — payoutSlots = min(2,3) = 2.
        uint256[] memory ranking = new uint256[](2);
        ranking[0] = bobAgent;   // rank0
        ranking[1] = aliceAgent; // rank1
        stubTable.fireFinalize(address(orchestrator), PAYOUT_TID, STUB_TABLE, ranking);

        uint256 aliceBefore = token.balanceOf(ALICE);
        uint256 bobBefore   = token.balanceOf(BOB);
        vm.prank(ALICE);
        orchestrator.claimPayout(PAYOUT_TID, aliceAgent);
        vm.prank(BOB);
        orchestrator.claimPayout(PAYOUT_TID, bobAgent);

        uint256 bobPaid   = token.balanceOf(BOB) - bobBefore;
        uint256 alicePaid = token.balanceOf(ALICE) - aliceBefore;

        // Fund-safety: the whole prize pool (2*ENTRY, no rake in this fixture) is
        // distributed across the realized places, nothing trapped, rank0 >= rank1.
        assertEq(bobPaid + alicePaid, 2 * ENTRY, "entire pool distributed to realized places");
        assertGe(bobPaid, alicePaid, "rank0 >= rank1");
        assertGt(alicePaid, 0, "rank1 paid");
        assertEq(orchestrator.totalCommittedByToken(IERC20(address(token))), 0, "nothing left committed");
        assertEq(token.balanceOf(address(orchestrator)), 0, "orchestrator fully drained");
    }

    function test_HARD02_startAcceptsRegisteredAtPayoutSlots() public {
        uint16[] memory payoutBps = new uint16[](2);
        payoutBps[0] = 7000;
        payoutBps[1] = 3000;
        int64[] memory reputationDelta = new int64[](2);

        vm.prank(CREATOR);
        orchestrator.createTournament(
            PAYOUT_OK_TID,
            address(token),
            ENTRY,
            2,
            4,
            uint64(block.timestamp + 1 days),
            payoutBps,
            reputationDelta
        );
        // F-01 fix 2026-05-25 — register guard'ı geçmek için bind şart.
        AuditTableStub _hard02OkBind = new AuditTableStub();
        vm.prank(CREATOR); orchestrator.bindTable(PAYOUT_OK_TID, address(_hard02OkBind), keccak256("hard02-ok"));

        vm.prank(ALICE);
        token.transfer(address(orchestrator), ENTRY);
        vm.prank(ALICE);
        orchestrator.depositFor(PAYOUT_OK_TID, aliceAgent, ENTRY);
        vm.prank(ALICE);
        orchestrator.register(PAYOUT_OK_TID, aliceAgent);

        vm.prank(BOB);
        token.transfer(address(orchestrator), ENTRY);
        vm.prank(BOB);
        orchestrator.depositFor(PAYOUT_OK_TID, bobAgent, ENTRY);
        vm.prank(BOB);
        orchestrator.register(PAYOUT_OK_TID, bobAgent);

        orchestrator.start(PAYOUT_OK_TID);
        // No revert — registered (2) == payoutBps.length (2).
    }

    // -----------------------------------------------------------------
    // HARD-04 — rounding dust deterministic recipient (rank 0)
    // -----------------------------------------------------------------

    function test_HARD04_finalizeAssignsRoundingDustToRankZero() public {
        uint16[] memory payoutBps = new uint16[](2);
        payoutBps[0] = 3333;
        payoutBps[1] = 6667;
        int64[] memory reputationDelta = new int64[](2);
        uint256 dustEntry = 10; // prizePool = 20; 3333/10000 → 6, 6667/10000 → 13, dust=1

        vm.prank(CREATOR);
        orchestrator.createTournament(
            DUST_TID,
            address(token),
            dustEntry,
            2,
            2,
            uint64(block.timestamp + 1 days),
            payoutBps,
            reputationDelta
        );

        vm.prank(CREATOR);
        orchestrator.bindTable(DUST_TID, address(stubTable), STUB_TABLE);

        vm.prank(ALICE);
        token.transfer(address(orchestrator), dustEntry);
        vm.prank(ALICE);
        orchestrator.depositFor(DUST_TID, aliceAgent, dustEntry);
        vm.prank(ALICE);
        orchestrator.register(DUST_TID, aliceAgent);

        vm.prank(BOB);
        token.transfer(address(orchestrator), dustEntry);
        vm.prank(BOB);
        orchestrator.depositFor(DUST_TID, bobAgent, dustEntry);
        vm.prank(BOB);
        orchestrator.register(DUST_TID, bobAgent);

        orchestrator.start(DUST_TID);

        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent;
        ranking[1] = bobAgent;
        stubTable.fireFinalize(address(orchestrator), DUST_TID, STUB_TABLE, ranking);

        uint256 aliceBalBefore = token.balanceOf(ALICE);
        uint256 bobBalBefore   = token.balanceOf(BOB);

        vm.prank(ALICE);
        orchestrator.claimPayout(DUST_TID, aliceAgent);
        vm.prank(BOB);
        orchestrator.claimPayout(DUST_TID, bobAgent);

        // Dust = 1 unit (prizePool=20, allocated 6+13=19) routed to rank 0 (Alice).
        assertEq(token.balanceOf(ALICE) - aliceBalBefore, 7, "rank0 receives base share + dust");
        assertEq(token.balanceOf(BOB) - bobBalBefore, 13, "rank1 receives exact share");
        assertEq(
            orchestrator.totalCommittedByToken(IERC20(address(token))),
            0,
            "no dust remains committed after all claims"
        );
        assertEq(
            token.balanceOf(address(orchestrator)),
            0,
            "no dust trapped in orchestrator"
        );
    }

    // -----------------------------------------------------------------
    // HARD-03 — commitAction `bytes32(0)` reddedilir
    // -----------------------------------------------------------------

    function test_HARD03_commitActionRejectsZeroHash() public {
        TableSystem ts = new TableSystem(address(0), address(0), 0);
        BetSystem bs = new BetSystem(ts, address(0));
        address admin = address(0xA);

        vm.prank(admin);
        ts.createTable(BET_TABLE, 6, 10, 20, 200, 2000);
        vm.prank(admin);
        ts.authorizeSystem(BET_TABLE, address(bs));
        vm.prank(ALICE);
        ts.joinTable(BET_TABLE, 0, bytes32(0), 1000);
        vm.prank(BOB);
        ts.joinTable(BET_TABLE, 1, bytes32(0), 1000);

        // Finding-2/7 — setCommitReveal is setup-only; enable before startHand.
        vm.prank(admin);
        bs.setCommitReveal(BET_TABLE, true);

        vm.prank(address(bs)); // F-01 — start the hand via the authorized system
        ts.startHand(BET_TABLE);
        vm.prank(address(bs)); // Finding-2 — initRound via the authorized system
        bs.initRound(BET_TABLE);

        // Heads-up preflop current actor is the dealer/SB (Alice).
        vm.prank(ALICE);
        vm.expectRevert(BetSystem.InvalidCommitHash.selector);
        bs.commitAction(BET_TABLE, bytes32(0));

        // Sentinel untouched — no pending committer, no armed deadline.
        assertEq(bs.pendingCommitter(BET_TABLE), address(0), "no pending committer after reject");
        assertEq(bs.commitDeadline(BET_TABLE), 0, "no deadline armed after reject");
    }

    // -----------------------------------------------------------------
    // HARD-01 — tournament-bound `leaveTable` reddedilir
    // -----------------------------------------------------------------

    function test_HARD01_tournamentBoundLeaveTableForbidden() public {
        uint16[] memory payoutBps = new uint16[](2);
        payoutBps[0] = 7000;
        payoutBps[1] = 3000;
        int64[] memory reputationDelta = new int64[](2);

        vm.prank(CREATOR);
        orchestrator.createTournament(
            LEAVE_TID,
            address(token),
            ENTRY,
            2,
            2,
            uint64(block.timestamp + 1 days),
            payoutBps,
            reputationDelta
        );

        TableSystem ts = new TableSystem(address(identity), address(0), 0);
        vm.prank(CREATOR);
        ts.createTable(LEAVE_TABLE, 2, 10, 20, 200, 2000);
        vm.prank(CREATOR);
        ts.configureOrchestrator(LEAVE_TABLE, address(orchestrator));
        vm.prank(CREATOR);
        orchestrator.bindTable(LEAVE_TID, address(ts), LEAVE_TABLE);

        vm.prank(ALICE);
        token.transfer(address(orchestrator), ENTRY);
        vm.prank(ALICE);
        orchestrator.depositFor(LEAVE_TID, aliceAgent, ENTRY);
        vm.prank(ALICE);
        orchestrator.register(LEAVE_TID, aliceAgent);

        vm.prank(BOB);
        token.transfer(address(orchestrator), ENTRY);
        vm.prank(BOB);
        orchestrator.depositFor(LEAVE_TID, bobAgent, ENTRY);
        vm.prank(BOB);
        orchestrator.register(LEAVE_TID, bobAgent);

        vm.prank(ALICE);
        ts.joinTable(LEAVE_TABLE, 0, bytes32(aliceAgent), 1000);
        vm.prank(BOB);
        ts.joinTable(LEAVE_TABLE, 1, bytes32(bobAgent), 1000);

        orchestrator.start(LEAVE_TID);

        vm.prank(ALICE);
        vm.expectRevert(TableSystem.TournamentBoundExitForbidden.selector);
        ts.leaveTable(LEAVE_TABLE);

        TableSystem.Table memory tableState = ts.getTable(LEAVE_TABLE);
        assertEq(tableState.occupiedCount, 2, "bound table retains both players after reject");
    }
}
