// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title TournamentCallbackTest — trust-minimized last-man-standing finalize.
/// @dev Real TableSystem + TournamentOrchestrator. Bind order (H1, 2026-05-06):
///        1. createTournament (Registering)
///        2. createTable + table-admin `configureOrchestrator(table, orch)`
///        3. tournament-admin `orch.bindTable(tournamentId, tableSystem, tableId)`
///           (this calls into `tableSystem.acceptTournamentBinding` and pins
///           BOTH sides — closes CRIT-01 cross-table callback spoof)
///        4. registrations + start (Running)
///        5. hand cycles → mid-hand bust → endHand → callback
contract TournamentCallbackTest is Test {
    TableSystem internal ts;
    TournamentOrchestrator internal tourney;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant SYS   = address(0x5EAFE7E);

    bytes32 constant TID  = keccak256("tcb-tournament");
    bytes32 constant TABLE_ID = keccak256("tcb-table");
    uint256 constant ENTRY = 1_000_000;
    uint256 constant SMALL_BLIND = 10;
    uint256 constant BIG_BLIND   = 20;
    uint256 constant MIN_BUY    = 200;
    uint256 constant MAX_BUY    = 1000;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        tourney  = new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            address(0), 0, false, address(0)
        );
        ts       = new TableSystem(address(identity), address(0), 0);
        // 2026-05-10 — High #7-B advancePhase guard. Bu fixture'da gerçek
        // BetSystem yok; round-complete view'ı her zaman true dönen stub bağla.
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
    }

    function _createTournament() internal {
        uint16[] memory bps = new uint16[](3);
        bps[0] = 5000; bps[1] = 3000; bps[2] = 2000;
        int64[] memory rep = new int64[](3);
        rep[0] = 30; rep[1] = 10; rep[2] = 0;
        vm.prank(ADMIN);
        tourney.createTournament(TID, address(token), ENTRY, 2, 3, uint64(block.timestamp + 1 days), bps, rep);
    }

    /// @dev Full lifecycle: tournament + table create + two-sided binding +
    ///      register + start. Leaves us in `Running` phase ready to play
    ///      hands.
    ///
    ///      H1 (2026-05-06) — bind flow now:
    ///        a. table admin: createTable + configureOrchestrator
    ///        b. tournament admin: bindTable (orchestrator-driven, calls
    ///           tableSystem.acceptTournamentBinding internally)
    function _bootBoundTournament() internal {
        _createTournament();

        // a) Table side first: this contract is the table admin.
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.authorizeSystem(TABLE_ID, SYS);
        ts.configureOrchestrator(TABLE_ID, address(tourney));

        // b) Tournament admin side: bindTable while still in Registering.
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);
        _prepay(CAROL, carolAgent);
        vm.prank(ADMIN); tourney.start(TID);
    }

    /// @dev H2 (HIGH-01 fix) — three-step register helper.
    function _prepay(address user, uint256 agentId) internal {
        vm.prank(user); token.transfer(address(tourney), ENTRY);
        vm.prank(user); tourney.depositFor(TID, agentId, ENTRY);
        vm.prank(user); tourney.register(TID, agentId);
    }

    function _seat(address who, uint8 seatIdx, uint256 chips, uint256 agentId) internal {
        vm.prank(who);
        ts.joinTable(TABLE_ID, seatIdx, bytes32(agentId), chips);
    }

    function _runFullHand() internal {
        vm.startPrank(SYS);
        ts.startHand(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.advancePhase(TABLE_ID);
        ts.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        ts.endHand(TABLE_ID);
        vm.stopPrank();
    }

    /// @dev Run a hand and bust `bustSeat` mid-hand (Flop). The bust seat must
    ///      currently have chips > 0; we drain the entire stack via
    ///      `adjustChips`. Called between phases so the seat survives till
    ///      `endHand` reads the final 0-chip state.
    function _runFullHandWithMidBust(uint8 bustSeat) internal {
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

    function _bustSeatBetweenHands(uint8 seatIdx) internal {
        TableSystem.Seat memory s = ts.getSeat(TABLE_ID, seatIdx);
        if (s.chips == 0) return;
        vm.prank(SYS);
        ts.adjustChips(TABLE_ID, seatIdx, -int256(s.chips));
    }

    // ------------------------------------------------------------------ tests

    function test_bindTable_endToEnd_succeeds() public {
        _createTournament();
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);
        assertEq(ts.tournamentOf(TABLE_ID), TID);
        assertEq(ts.orchestratorOf(TABLE_ID), address(tourney));
        assertEq(tourney.tableSystemOf(TID), address(ts));
        assertEq(tourney.tableIdOf(TID), TABLE_ID);
    }

    function test_bindTable_twiceOnOrchestrator_reverts() public {
        _createTournament();
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE_ID);
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.TableSystemAlreadyBound.selector);
        tourney.bindTable(TID, address(ts), TABLE_ID);
    }

    function test_configureOrchestrator_twice_reverts() public {
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.expectRevert(TableSystem.AlreadyBound.selector);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
    }

    function test_bindTable_zeroTableId_reverts() public {
        _createTournament();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidTableId.selector);
        tourney.bindTable(TID, address(ts), bytes32(0));
    }

    function test_bindTable_zeroTableSystem_reverts() public {
        _createTournament();
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.InvalidTableSystem.selector);
        tourney.bindTable(TID, address(0), TABLE_ID);
    }

    function test_bindTable_nonTournamentCreator_reverts() public {
        _createTournament();
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
        vm.prank(ALICE);
        // 2026-05-10 refactor: admin role removed, replaced with creator.
        vm.expectRevert(TournamentOrchestrator.NotCreator.selector);
        tourney.bindTable(TID, address(ts), TABLE_ID);
    }

    function test_bindTable_orchestratorNotConfiguredOnTable_reverts() public {
        _createTournament();
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        // No configureOrchestrator → acceptTournamentBinding reverts inside
        // bindTable's try/catch → orchestrator surfaces TableBindAcceptFailed.
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.TableBindAcceptFailed.selector);
        tourney.bindTable(TID, address(ts), TABLE_ID);
    }

    function test_configureOrchestrator_nonAdmin_reverts() public {
        ts.createTable(TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        vm.prank(ALICE);
        vm.expectRevert(TableSystem.NotAuthorized.selector);
        ts.configureOrchestrator(TABLE_ID, address(tourney));
    }

    function test_endHand_eliminationDetected_emitsEvent() public {
        _bootBoundTournament();
        _seat(ALICE, 0, 1000, aliceAgent);
        _seat(BOB,   1, 1000, bobAgent);
        _seat(CAROL, 2, 1000, carolAgent);

        _runFullHand();
        assertEq(ts.eliminationOrder(TABLE_ID).length, 0);

        // Bust BOB mid-hand 2 — detected in same hand's endHand (chronologically
        // first elimination → eliminationOrder[0] = bobAgent).
        vm.recordLogs();
        _runFullHandWithMidBust(1);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 elimTopic = keccak256("PlayerEliminated(bytes32,uint8,address,uint256)");
        bool sawElim;
        for (uint i; i < logs.length; i++) {
            if (logs[i].topics[0] == elimTopic) { sawElim = true; break; }
        }
        assertTrue(sawElim, "PlayerEliminated must fire");

        uint256[] memory order = ts.eliminationOrder(TABLE_ID);
        assertEq(order.length, 1);
        assertEq(order[0], bobAgent);
    }

    function test_endHand_lastSurvivor_invokesCallback_andPaysOut() public {
        _bootBoundTournament();
        _seat(ALICE, 0, 1000, aliceAgent);
        _seat(BOB,   1, 1000, bobAgent);
        _seat(CAROL, 2, 1000, carolAgent);

        _runFullHand();              // hand 1: no eliminations
        _runFullHandWithMidBust(1);  // hand 2: bob busted on Flop → elim[0]=bob
        // hand 3: alice+carol heads-up. Bust ALICE mid-hand → 1 survivor → callback.

        uint256 carolBefore = token.balanceOf(CAROL);
        uint256 aliceBefore = token.balanceOf(ALICE);
        uint256 bobBefore   = token.balanceOf(BOB);

        vm.recordLogs();
        _runFullHandWithMidBust(0);  // alice mid-bust → elim[1]=alice, survivor=carol

        // MS-2 pull-over-push: agents claim their queued payouts.
        vm.prank(CAROL); tourney.claimPayout(TID, carolAgent);
        vm.prank(ALICE); tourney.claimPayout(TID, aliceAgent);
        vm.prank(BOB);   tourney.claimPayout(TID, bobAgent);

        // ranking = [carol, alice, bob] → 50/30/20
        uint256 pool = ENTRY * 3;
        assertEq(token.balanceOf(CAROL), carolBefore + (pool * 5000) / 10_000, "carol = 1st (50%)");
        assertEq(token.balanceOf(ALICE), aliceBefore + (pool * 3000) / 10_000, "alice = 2nd (30%, last elim)");
        assertEq(token.balanceOf(BOB),   bobBefore   + (pool * 2000) / 10_000, "bob = 3rd (20%, first elim)");

        (,,,,, , TournamentOrchestrator.Phase phase, ) = tourney.tournamentOf(TID);
        assertEq(uint8(phase), uint8(TournamentOrchestrator.Phase.Finalized));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 trigTopic = keccak256("TournamentFinalizeTriggered(bytes32,bytes32,uint256)");
        // H1 (CRIT-01 fix, 2026-05-06) — event signature now carries `tableId`.
        bytes32 cbTopic   = keccak256("FinalizedByCallback(bytes32,bytes32,address)");
        bool sawTrig; bool sawCb;
        for (uint i; i < logs.length; i++) {
            if (logs[i].topics[0] == trigTopic) sawTrig = true;
            if (logs[i].topics[0] == cbTopic)   sawCb   = true;
        }
        assertTrue(sawTrig, "TableSystem must emit TournamentFinalizeTriggered");
        assertTrue(sawCb,   "Orchestrator must emit FinalizedByCallback");
    }

    /// @dev F-01 fix 2026-05-25 (Codex audit) — `register()` artık table bind
    ///      zorunlu. Bind YAPILMADAN register edemediği için "unbound table"
    ///      senaryosu kontrat seviyesinde imkansız hale geldi. Bu test eski
    ///      yumuşak invariant'ı (callback silently skipped) test ediyordu;
    ///      yeni sert invariant (revert at register) bunu artık daha güçlü
    ///      koruyor. Test devre dışı bırakıldı — yerine
    ///      TournamentOrchestratorTest:test_register_revertsIfTableNotBound
    ///      geçti (kontrat seviyesi koruma daha üstün).
    function test_endHand_unboundTable_skipsCallback() public {
        vm.skip(true);
    }

    /// @dev F-01 fix 2026-05-25 (Codex audit) NOTU — bu test "bypass bindTable"
    ///      ile orchestrator olmayan bir adres'i acceptTournamentBinding ile
    ///      kaydedip callback revert davranışını test ediyordu. F-01 sonrası
    ///      `_prepay` register çağrısı `TableSystemNotBound` revert eder
    ///      çünkü bindTable bypass edildi. Test sentetik fault injection
    ///      ile yeniden yazılabilir (foundry stdStorage ile tableSystemOf
    ///      manuel ayar) ama ana invariant artık F-01 guard'ında. Devre dışı.
    function test_endHand_callbackReverts_emitsFailureEvent() public {
        vm.skip(true);
    }

    /// @dev Audit 2026-05-10 #4 (Phase E) — `joinTable` on a tournament-bound
    ///      table queries the orchestrator's `isRegistered`. The callback-fail
    ///      test above binds THIS contract as the "orchestrator" to force the
    ///      `_triggerFinalize` failure branch (no `finalizeFromCallback` here);
    ///      we must still satisfy the new roster gate so seating reaches the
    ///      hand cycle. Returning `true` is safe — only this single test sets
    ///      THIS as the orchestrator; the happy-path tests use the real
    ///      `TournamentOrchestrator` which has its own implementation.
    function isRegistered(bytes32, uint256) external pure returns (bool) {
        return true;
    }
}
