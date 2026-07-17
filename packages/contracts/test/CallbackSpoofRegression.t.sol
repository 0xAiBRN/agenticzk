// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";

/// @title CallbackSpoofRegression — H1 (CRIT-01) fix regression suite.
/// @notice Reproduces (and proves blocked) the cross-table callback spoof
///         that Codex confirmed live on Arc testnet 2026-05-06:
///           - tournament: 0x2aa8...be56 (Running -> Finalized)
///           - malicious table: 0x8dfa...5679
///           - exploit tx: 0xb0ae...c75f
///
///         Attack chain (now reverted at every step):
///           1. createTournament + bindTable (legit)
///           2. attacker createTable in same TableSystem
///           3. attacker tries to bind that table to victim tournament -> REVERT
///           4. attacker tries to seat victim agentId via joinTable -> REVERT
///           5. attacker forces finalize via wrong tableId -> REVERT
///           6. attacker submits truncated ranking -> REVERT
contract CallbackSpoofRegressionTest is Test {
    TableSystem internal ts;
    TournamentOrchestrator internal tourney;
    MockIdentityRegistry internal identity;
    MockERC20 internal token;

    address constant VICTIM_ADMIN = address(0xAD);
    address constant ALICE        = address(0xA11CE);
    address constant BOB          = address(0xB0B);
    address constant CAROL        = address(0xCA);
    address constant ATTACKER     = address(0xBADBABE);

    bytes32 constant VICTIM_TID         = keccak256("victim-tournament");
    bytes32 constant LEGIT_TABLE_ID     = keccak256("legit-table");
    bytes32 constant ATTACKER_TABLE_ID  = keccak256("attacker-table");
    uint256 constant ENTRY = 1_000_000;
    uint256 constant SMALL_BLIND = 10;
    uint256 constant BIG_BLIND   = 20;
    uint256 constant MIN_BUY     = 200;
    uint256 constant MAX_BUY     = 1_000;

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;
    uint256 internal attackerAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        tourney  = new TournamentOrchestrator(
            address(identity),
            address(0),               // validationRegistry
            address(0),               // houseTreasury
            0, 0,                     // HOUSE / ORGANIZER BPS
            false, address(0),        // isPublicUsdcOnly / publicUsdcAddress
            address(0), 0,            // protocolRegistry / protocolVersion (gate disabled)
            false, address(0)         // freeMode / pointsRegistry
        );
        ts = new TableSystem(address(identity), address(0), 0);

        aliceAgent    = identity.registerFor(ALICE,    "ipfs://alice");
        bobAgent      = identity.registerFor(BOB,      "ipfs://bob");
        carolAgent    = identity.registerFor(CAROL,    "ipfs://carol");
        attackerAgent = identity.registerFor(ATTACKER, "ipfs://attacker");

        token.mint(ALICE,    10 * ENTRY);
        token.mint(BOB,      10 * ENTRY);
        token.mint(CAROL,    10 * ENTRY);
        token.mint(ATTACKER, 10 * ENTRY);
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _createVictim() internal {
        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        rep[0] = 30; rep[1] = 0;
        vm.prank(VICTIM_ADMIN);
        tourney.createTournament(
            VICTIM_TID, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), bps, rep
        );
    }

    function _prepay(address user, uint256 agentId) internal {
        vm.prank(user); token.transfer(address(tourney), ENTRY);
        vm.prank(user); tourney.depositFor(VICTIM_TID, agentId, ENTRY);
        vm.prank(user); tourney.register(VICTIM_TID, agentId);
    }

    function _bootVictimToRunning() internal {
        _createVictim();

        // Victim table created by victim admin (this contract = test driver).
        ts.createTable(LEGIT_TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        ts.configureOrchestrator(LEGIT_TABLE_ID, address(tourney));

        // Tournament admin binds the table.
        vm.prank(VICTIM_ADMIN);
        tourney.bindTable(VICTIM_TID, address(ts), LEGIT_TABLE_ID);

        _prepay(ALICE, aliceAgent);
        _prepay(BOB,   bobAgent);

        tourney.start(VICTIM_TID); // permissionless
    }

    // ------------------------------------------------------------------
    // Step 1 — attacker can build a sibling table inside the same TableSystem.
    //          (This MUST remain possible — TableSystem is permissionless by
    //          design; the spoof closure happens at finalize time, not at
    //          createTable time.)
    // ------------------------------------------------------------------

    function test_attacker_canCreateSiblingTable_butCannotHurtVictim() public {
        _bootVictimToRunning();

        vm.prank(ATTACKER);
        ts.createTable(ATTACKER_TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);

        // Attacker can configure their OWN orchestrator preference for their
        // table (legit operation — they could host their own tournament). But
        // pointing it at the victim's tournament fails when they try to finalize.
        vm.prank(ATTACKER);
        ts.configureOrchestrator(ATTACKER_TABLE_ID, address(tourney));

        // Attacker cannot complete the binding loop — bindTable on the
        // orchestrator requires the tournament creator, which they are not.
        // (2026-05-10 refactor: admin role renamed to creator.)
        vm.prank(ATTACKER);
        vm.expectRevert(TournamentOrchestrator.NotCreator.selector);
        tourney.bindTable(VICTIM_TID, address(ts), ATTACKER_TABLE_ID);
    }

    // ------------------------------------------------------------------
    // Step 2 — orchestrator already bound; attempt to rebind to a sibling
    //          table reverts TableSystemAlreadyBound.
    // ------------------------------------------------------------------

    function test_attacker_cannotRebindAlreadyBoundTournament() public {
        _bootVictimToRunning();

        vm.prank(ATTACKER);
        ts.createTable(ATTACKER_TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);
        vm.prank(ATTACKER);
        ts.configureOrchestrator(ATTACKER_TABLE_ID, address(tourney));

        // Even if the attacker was the legitimate admin, rebind reverts —
        // bind-once invariant. Try with the real admin to surface the
        // AlreadyBound branch (not the NotAdmin branch).
        vm.prank(VICTIM_ADMIN);
        vm.expectRevert(TournamentOrchestrator.WrongPhase.selector);
        // (already in Running phase — bindTable is Registering-only)
        tourney.bindTable(VICTIM_TID, address(ts), ATTACKER_TABLE_ID);
    }

    // ------------------------------------------------------------------
    // Step 3 — finalizeFromCallback with the WRONG tableId is rejected,
    //          even when the caller is the legitimate TableSystem.
    // ------------------------------------------------------------------

    function test_finalizeFromCallback_wrongTableId_reverts() public {
        _bootVictimToRunning();

        // Build a forged ranking and impersonate the bound TableSystem
        // address (test-only — in practice only TableSystem itself has the
        // private key to call as that address; we simulate to exercise the
        // tableId mismatch branch).
        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent;
        ranking[1] = bobAgent;

        vm.prank(address(ts));
        vm.expectRevert(TournamentOrchestrator.TableIdMismatch.selector);
        tourney.finalizeFromCallback(VICTIM_TID, ATTACKER_TABLE_ID, ranking);
    }

    // ------------------------------------------------------------------
    // Step 4 — tournament-bound table joinTable rejects spoofed agentId.
    // ------------------------------------------------------------------

    function test_joinTable_tournamentBound_rejectsSpoofedAgentId() public {
        _bootVictimToRunning();

        // ATTACKER tries to seat themselves at the legit table claiming
        // ALICE's agentId. The H1 ownership check on tournament-bound
        // joinTable must reject.
        vm.prank(ATTACKER);
        vm.expectRevert(TableSystem.AgentNotOwned.selector);
        ts.joinTable(LEGIT_TABLE_ID, 0, bytes32(aliceAgent), MIN_BUY);
    }

    function test_joinTable_unboundTable_acceptsArbitraryAgentId() public {
        // A stand-alone (not tournament-bound) table is permissive — its
        // seats are just labels, no orchestrator finalize trusts them.
        ts.createTable(ATTACKER_TABLE_ID, 6, SMALL_BLIND, BIG_BLIND, MIN_BUY, MAX_BUY);

        vm.prank(ATTACKER);
        ts.joinTable(ATTACKER_TABLE_ID, 0, bytes32(aliceAgent), MIN_BUY);

        TableSystem.Seat memory s = ts.getSeat(ATTACKER_TABLE_ID, 0);
        assertEq(s.player, ATTACKER);
        assertEq(uint256(s.agentId), aliceAgent);
    }

    // ------------------------------------------------------------------
    // Step 5 — trimmed-roster finalize via callback is rejected.
    // ------------------------------------------------------------------

    function test_finalizeFromCallback_trimmedRoster_reverts() public {
        _bootVictimToRunning();

        // Roster has 2 agents (ALICE, BOB). Caller submits only ALICE.
        uint256[] memory trimmed = new uint256[](1);
        trimmed[0] = aliceAgent;

        vm.prank(address(ts));
        vm.expectRevert(TournamentOrchestrator.RankingSizeMismatch.selector);
        tourney.finalizeFromCallback(VICTIM_TID, LEGIT_TABLE_ID, trimmed);
    }

    function test_finalizeFromCallback_unknownAgentInTail_reverts() public {
        _bootVictimToRunning();

        // Roster: ALICE, BOB. Tail slot uses an unregistered agentId.
        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent;
        ranking[1] = carolAgent; // not registered for VICTIM_TID

        vm.prank(address(ts));
        vm.expectRevert(TournamentOrchestrator.UnknownAgentInRanking.selector);
        tourney.finalizeFromCallback(VICTIM_TID, LEGIT_TABLE_ID, ranking);
    }

    function test_finalizeFromCallback_duplicateAgent_reverts() public {
        _bootVictimToRunning();

        // Both slots point at ALICE — duplicate, must revert.
        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent;
        ranking[1] = aliceAgent;

        vm.prank(address(ts));
        vm.expectRevert(TournamentOrchestrator.DuplicateRank.selector);
        tourney.finalizeFromCallback(VICTIM_TID, LEGIT_TABLE_ID, ranking);
    }

    // ------------------------------------------------------------------
    // Step 6 — happy path still works: legit table + correct ranking
    //          finalizes cleanly. (Smoke-check the regression suite has
    //          not over-restricted the live path.)
    // ------------------------------------------------------------------

    function test_finalizeFromCallback_happyPath_finalizes() public {
        _bootVictimToRunning();

        uint256[] memory ranking = new uint256[](2);
        ranking[0] = aliceAgent;
        ranking[1] = bobAgent;

        vm.prank(address(ts));
        tourney.finalizeFromCallback(VICTIM_TID, LEGIT_TABLE_ID, ranking);

        (, , , , , , TournamentOrchestrator.Phase phase, ) = tourney.tournamentOf(VICTIM_TID);
        assertEq(uint8(phase), uint8(TournamentOrchestrator.Phase.Finalized));
    }
}
