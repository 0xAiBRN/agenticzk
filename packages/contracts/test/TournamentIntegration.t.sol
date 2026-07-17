// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {ShowdownSystem} from "../src/systems/ShowdownSystem.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";

/// @title TournamentIntegrationTest — Tournament-level end-to-end smoke
///        through the 2026-05-10 deep-audit callback path.
///
/// @notice Exercises the trust-minimized happy-path:
///           AgentRegistry → TournamentOrchestrator.createTournament
///           → register (3-step) → configureOrchestrator + bindTable
///           → start → seat + hand (real BetSystem + ShowdownSystem)
///           → adjustChips drain losers → markSettled + endHand
///           → TableSystem._triggerFinalize → orchestrator.finalizeFromCallback
///           → claimPayout (pull-over-push).
///
///         Replaces the pre-refactor admin-only `finalize(ranking)` entry
///         (removed by the 2026-05-10 deep-audit) with the on-chain
///         survivor=1 callback. Backup of original pre-refactor file kept
///         at TournamentIntegration.t.sol.pending-rewrite-2026-05-10.
contract TournamentIntegrationTest is Test {
    MockIdentityRegistry   identity;
    TournamentOrchestrator orchestrator;
    TableSystem            table;
    BetSystem              bet;
    ShowdownSystem         showdown;
    MockERC20              usdc;

    address tableAdmin = address(0xAD);
    address alice      = address(0xA11CE);
    address bob        = address(0xB0B);
    address carol      = address(0xCA201);
    address dave       = address(0xDA7E);

    uint256 aliceAgent;
    uint256 bobAgent;
    uint256 carolAgent;
    uint256 daveAgent;

    bytes32 constant TOURNEY  = keccak256("tournament_1");
    bytes32 constant TABLE_ID = keccak256("tournament_1_table_0");

    uint256 constant ENTRY_FEE    = 1_000_000;  // 1 USDC (6 decimal)
    uint256 constant INITIAL_USDC = 10_000_000; // 10 USDC minted per controller
    uint256 constant BUY_IN_CHIPS = 1_000;      // poker chips per seat

    // Card encoding mirrors HandEval: id = suit*13 + rank (rank 0=2 .. 12=A).
    uint8 constant C = 0; uint8 constant D = 1; uint8 constant H = 2; uint8 constant S = 3;
    uint8 constant DEUCE = 0; uint8 constant FIVE = 3; uint8 constant SIX = 4;
    uint8 constant EIGHT = 6; uint8 constant TEN = 8; uint8 constant QUEEN = 10;
    uint8 constant KING = 11; uint8 constant ACE = 12;
    function _card(uint8 rank, uint8 suit) internal pure returns (uint8) { return suit * 13 + rank; }

    function setUp() public {
        identity     = new MockIdentityRegistry();
        usdc         = new MockERC20();
        orchestrator = new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            address(0), 0,
            false, address(0)
        );
        // 2026-05-10 — TableSystem now wired with real identity so the
        // H1/E9 tournament-bound joinTable gate (agentId ownership) is
        // exercised by the integration smoke.
        table        = new TableSystem(address(identity), address(0), 0);
        showdown     = new ShowdownSystem();
        bet          = new BetSystem(table, address(0));
        table.setBetSystem(address(bet));

        // Mint USDC + register agents.
        address[4] memory controllers = [alice, bob, carol, dave];
        string[4]  memory uris = ["ipfs://alice", "ipfs://bob", "ipfs://carol", "ipfs://dave"];
        uint256[4] memory ids;
        for (uint256 i = 0; i < 4; i++) {
            usdc.mint(controllers[i], INITIAL_USDC);
            ids[i] = identity.registerFor(controllers[i], uris[i]);
        }
        aliceAgent = ids[0];
        bobAgent   = ids[1];
        carolAgent = ids[2];
        daveAgent  = ids[3];
    }

    /// @notice 2026-06-08 (Codex bundle review BLOCKER) — once a table is bound to
    ///         a tournament, the admin must NOT be able to DISABLE commit-reveal.
    ///         bindTable's anti-collusion guard checks commit-reveal is ON only
    ///         ONCE, at bind time (handNumber == 0). Without setCommitReveal's
    ///         bound-table guard a malicious admin could re-flip it OFF AFTER
    ///         binding and re-open the live bound table to mempool MEV/collusion.
    ///         (This fixture has no ProtocolRegistry, so bind does not require
    ///         commit-reveal ON — the bound-table disable guard is registry-agnostic
    ///         and must still hold.)
    function test_commitReveal_cannotDisable_onBoundTable() public {
        uint16[] memory payoutBps       = new uint16[](3);
        payoutBps[0] = 5_000; payoutBps[1] = 3_000; payoutBps[2] = 2_000;
        int64[]  memory reputationDelta = new int64[](3);
        reputationDelta[0] = 30; reputationDelta[1] = 10; reputationDelta[2] = 0;
        vm.prank(tableAdmin);
        orchestrator.createTournament(
            TOURNEY, address(usdc), ENTRY_FEE, 2, 4,
            uint64(block.timestamp + 1 days), payoutBps, reputationDelta
        );

        vm.startPrank(tableAdmin);
        table.createTable(TABLE_ID, 4, 10, 20, 200, BUY_IN_CHIPS);
        table.configureOrchestrator(TABLE_ID, address(orchestrator));
        orchestrator.bindTable(TOURNEY, address(table), TABLE_ID);
        vm.stopPrank();

        // Bound: tournamentOf is set.
        assertTrue(table.tournamentOf(TABLE_ID) != bytes32(0));

        // ENABLING on a bound table stays allowed (anti-collusion ON = safe state).
        vm.prank(tableAdmin);
        bet.setCommitReveal(TABLE_ID, true);
        assertTrue(bet.commitRevealEnabled(TABLE_ID));

        // DISABLING on a bound table is forbidden — the Codex BLOCKER fix.
        vm.prank(tableAdmin);
        vm.expectRevert(BetSystem.CommitRevealBoundLocked.selector);
        bet.setCommitReveal(TABLE_ID, false);

        // Protection is still latched ON after the rejected disable.
        assertTrue(bet.commitRevealEnabled(TABLE_ID));
    }

    /// @notice Control — on an UNBOUND table, disabling commit-reveal stays
    ///         allowed (dev/MVT setup flexibility). The bound-table guard is
    ///         scoped to tournament-bound tables only.
    function test_commitReveal_canDisable_onUnboundTable() public {
        vm.startPrank(tableAdmin);
        table.createTable(TABLE_ID, 4, 10, 20, 200, BUY_IN_CHIPS);
        bet.setCommitReveal(TABLE_ID, true);
        assertTrue(bet.commitRevealEnabled(TABLE_ID));
        bet.setCommitReveal(TABLE_ID, false); // unbound → allowed
        vm.stopPrank();
        assertTrue(!bet.commitRevealEnabled(TABLE_ID));
    }

    function test_fullTournamentE2E_callbackFinalize_daveScoops() public {
        // ---------- (A) Tournament: create + register + start ----------
        uint16[] memory payoutBps       = new uint16[](3);
        int64[]  memory reputationDelta = new int64[](3);
        payoutBps[0] = 5_000; // 1st
        payoutBps[1] = 3_000; // 2nd
        payoutBps[2] = 2_000; // 3rd
        reputationDelta[0] = 30;
        reputationDelta[1] = 10;
        reputationDelta[2] = 0;

        vm.prank(tableAdmin);
        orchestrator.createTournament(
            TOURNEY,
            address(usdc),
            ENTRY_FEE,
            2,          // minPlayers
            4,          // maxPlayers
            uint64(block.timestamp + 1 days),
            payoutBps,
            reputationDelta
        );

        // ---------- (B) Table create + two-sided binding ----------
        // 2026-05-10 deep-audit refactor: the admin-only `finalize(ranking)`
        // entry was removed. To make `endHand` reach the orchestrator the
        // table must be configured (table-admin side) AND bound (creator
        // side) BEFORE `start()`. The bind must also precede the first
        // register (TableBindAfterRegistration guard), so table setup +
        // bindTable happen here, before `_register`.
        vm.startPrank(tableAdmin);
        table.createTable(TABLE_ID, 4, 10, 20, 200, BUY_IN_CHIPS);
        table.authorizeSystem(TABLE_ID, address(bet));
        // F-01 — test contract acts as an authorized system to drive the hand.
        table.authorizeSystem(TABLE_ID, address(this));
        table.configureOrchestrator(TABLE_ID, address(orchestrator));
        orchestrator.bindTable(TOURNEY, address(table), TABLE_ID);
        vm.stopPrank();

        // Each controller approves + registers their agent.
        _register(alice, aliceAgent);
        _register(bob,   bobAgent);
        _register(carol, carolAgent);
        _register(dave,  daveAgent);

        // Escrowed entry fees live on the orchestrator.
        assertEq(usdc.balanceOf(address(orchestrator)), ENTRY_FEE * 4);

        vm.prank(tableAdmin);
        orchestrator.start(TOURNEY);

        // ---------- (C) Seat all four ----------
        // Tournament-bound table enforces ERC-8004 ownership of `agentId`
        // for each joiner (H1 + E9). Each player owns their declared agent.
        vm.prank(alice); table.joinTable(TABLE_ID, 0, bytes32(aliceAgent), BUY_IN_CHIPS);
        vm.prank(bob);   table.joinTable(TABLE_ID, 1, bytes32(bobAgent),   BUY_IN_CHIPS);
        vm.prank(carol); table.joinTable(TABLE_ID, 2, bytes32(carolAgent), BUY_IN_CHIPS);
        vm.prank(dave);  table.joinTable(TABLE_ID, 3, bytes32(daveAgent),  BUY_IN_CHIPS);

        // ---------- (D) Hand 1: real BetSystem rounds ----------
        table.startHand(TABLE_ID); // F-01 — test contract is authorized
        bet.initRound(TABLE_ID); // Finding-2 — initRound via authorized system (test contract)

        // Seat layout (4 players, first hand, non-headsup branch):
        //   dealer=0 (alice), SB=1 (bob), BB=2 (carol), firstActor=3 (dave).
        // Preflop: everyone limps to BB=20, BB checks option.
        vm.prank(dave);  bet.act(TABLE_ID, BetSystem.Action.Call, 0);
        vm.prank(alice); bet.act(TABLE_ID, BetSystem.Action.Call, 0);
        vm.prank(bob);   bet.act(TABLE_ID, BetSystem.Action.Call, 0);
        vm.prank(carol); bet.act(TABLE_ID, BetSystem.Action.Check, 0);
        assertTrue(bet.getRound(TABLE_ID).roundComplete);

        // Flop / Turn / River — everyone checks (first eligible left of dealer=0 → bob).
        for (uint256 round = 0; round < 3; round++) {
            table.advancePhase(TABLE_ID); // F-01 — test contract is authorized
            bet.initRound(TABLE_ID); // Finding-2 — initRound via authorized system (test contract)
            vm.prank(bob);   bet.act(TABLE_ID, BetSystem.Action.Check, 0);
            vm.prank(carol); bet.act(TABLE_ID, BetSystem.Action.Check, 0);
            vm.prank(dave);  bet.act(TABLE_ID, BetSystem.Action.Check, 0);
            vm.prank(alice); bet.act(TABLE_ID, BetSystem.Action.Check, 0);
        }
        table.advancePhase(TABLE_ID); // → Showdown (F-01 — test contract authorized)

        // Showdown: dave flops trips (pocket 2s + 2 on board) over AA/KK/QQ.
        uint8[2][] memory holes = new uint8[2][](4);
        holes[0] = [_card(ACE,   C), _card(ACE,   D)]; // alice
        holes[1] = [_card(KING,  C), _card(KING,  D)]; // bob
        holes[2] = [_card(QUEEN, C), _card(QUEEN, D)]; // carol
        holes[3] = [_card(DEUCE, C), _card(DEUCE, D)]; // dave

        uint8[5] memory community;
        community[0] = _card(FIVE,  H);
        community[1] = _card(EIGHT, D);
        community[2] = _card(SIX,   S);
        community[3] = _card(TEN,   C);
        community[4] = _card(DEUCE, H);

        (uint256[] memory contributions, bool[] memory folded) = _snapshotState();
        (uint256[] memory handPayouts, ) = showdown.resolveSinglePot(holes, community, contributions, folded);
        assertEq(handPayouts[3], 80, "dave scoops the table pot");

        // ---------- (E) Apply payouts, then drain the three losers so that
        //               endHand sees `survivors == 1` and fires the callback.
        // F-01 — test contract is the authorized caller for the settle path.
        for (uint8 s = 0; s < 4; s++) {
            if (handPayouts[s] > 0) table.adjustChips(TABLE_ID, s, int256(handPayouts[s]));
        }

        // Bust alice / bob / carol — drain whatever remains so the seat hits
        // chips == 0 by the time `endHand` walks the seat list. This is the
        // moral equivalent of three back-to-back all-in shoves losing to
        // dave, compressed into a single hand for the integration smoke.
        for (uint8 s = 0; s < 3; s++) {
            TableSystem.Seat memory st = table.getSeat(TABLE_ID, s);
            if (st.chips > 0) table.adjustChips(TABLE_ID, s, -int256(st.chips));
        }

        table.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);

        // Record logs so we can prove the callback fired through
        // `FinalizedByCallback(tournamentId, tableId, source)`.
        vm.recordLogs();
        table.endHand(TABLE_ID);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 cbTopic   = keccak256("FinalizedByCallback(bytes32,bytes32,address)");
        bytes32 trigTopic = keccak256("TournamentFinalizeTriggered(bytes32,bytes32,uint256)");
        bool sawCb;
        bool sawTrig;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == cbTopic)   sawCb = true;
            if (logs[i].topics[0] == trigTopic) sawTrig = true;
        }
        assertTrue(sawTrig, "TableSystem must emit TournamentFinalizeTriggered");
        assertTrue(sawCb,   "Orchestrator must emit FinalizedByCallback");

        // ---------- (F) Phase + payout claims ----------
        (, , , , , , TournamentOrchestrator.Phase phase, ) = orchestrator.tournamentOf(TOURNEY);
        assertEq(uint256(phase), uint256(TournamentOrchestrator.Phase.Finalized));

        // Ranking built by TableSystem:
        //   ranking[0] = dave  (sole survivor)
        //   ranking[1] = carol (last to bust — seat 2)
        //   ranking[2] = bob   (seat 1)
        //   ranking[3] = alice (first to bust — seat 0)
        // payoutBps truncates to first three slots, so:
        //   dave  → 1st = 50%
        //   carol → 2nd = 30%
        //   bob   → 3rd = 20%
        //   alice → 0 (4th, no slot)
        vm.prank(dave);  orchestrator.claimPayout(TOURNEY, daveAgent);
        vm.prank(carol); orchestrator.claimPayout(TOURNEY, carolAgent);
        vm.prank(bob);   orchestrator.claimPayout(TOURNEY, bobAgent);

        uint256 prizePool = ENTRY_FEE * 4;                // 4 USDC, rake = 0 in this deploy
        uint256 firstPay  = (prizePool * 5_000) / 10_000; // 2 USDC
        uint256 secondPay = (prizePool * 3_000) / 10_000; // 1.2 USDC
        uint256 thirdPay  = (prizePool * 2_000) / 10_000; // 0.8 USDC

        assertEq(usdc.balanceOf(dave),  INITIAL_USDC - ENTRY_FEE + firstPay,  "dave net +1 USDC");
        assertEq(usdc.balanceOf(carol), INITIAL_USDC - ENTRY_FEE + secondPay, "carol net +0.2 USDC");
        assertEq(usdc.balanceOf(bob),   INITIAL_USDC - ENTRY_FEE + thirdPay,  "bob net -0.2 USDC");
        assertEq(usdc.balanceOf(alice), INITIAL_USDC - ENTRY_FEE,             "alice forfeits entry");
        assertEq(usdc.balanceOf(address(orchestrator)), 0, "escrow fully paid out");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _register(address controller, uint256 agentId) internal {
        // H2 (HIGH-01 fix, 2026-05-06) — three-step pattern.
        vm.prank(controller); usdc.transfer(address(orchestrator), ENTRY_FEE);
        vm.prank(controller); orchestrator.depositFor(TOURNEY, agentId, ENTRY_FEE);
        vm.prank(controller); orchestrator.register(TOURNEY, agentId);
    }

    function _snapshotState()
        internal
        view
        returns (uint256[] memory contributions, bool[] memory folded)
    {
        contributions = new uint256[](4);
        folded = new bool[](4);
        for (uint8 s = 0; s < 4; s++) {
            contributions[s] = table.getSeat(TABLE_ID, s).handContribution;
            folded[s] = table.getSeat(TABLE_ID, s).folded;
        }
    }
}
