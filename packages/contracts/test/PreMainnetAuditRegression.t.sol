// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @title PreMainnetAuditRegression — Codex pre-mainnet audit (2026-05-21).
/// @notice Regression coverage for the contract-side fixes of the 2026-05-21
///         pre-mainnet audit:
///           - Finding-2 — the table admin EOA has zero runtime power in
///             BetSystem / DealSystem (HC#9; F-01 closed it for TableSystem).
///           - Finding-3 — `depositFor` is disabled on a public USDC-only
///             orchestrator (front-run capture vector).
///           - Finding-5 — the BabyJub identity point is rejected as a
///             session pk (sk = 0, non-contributory key).
///         Finding-1 (ZK scalar range) is exercised by the circuit witness
///         fixtures in packages/circuits; Finding-7 (commit-reveal setup
///         lock) by AuditPhaseFTests.t.sol.

// ─────────────────────────────────────────────────────────────────────────
// Finding-2 — table admin EOA has no runtime power in Bet/Deal systems.
// ─────────────────────────────────────────────────────────────────────────
contract Finding02RuntimeAdminRegression is Test {
    TableSystem internal ts;
    BetSystem internal bs;
    DealSystem internal deals;

    address internal admin  = makeAddr("table-admin");
    address internal system = makeAddr("authorized-system");
    address internal alice  = makeAddr("alice");
    address internal bob    = makeAddr("bob");

    bytes32 internal constant TID = keccak256("finding02-table");

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));
        // initDeal rejects on authorization BEFORE touching the verifier, so a
        // zero verifier address is fine for this auth-only suite.
        deals = new DealSystem(address(0), address(0), address(0), address(0), address(ts), address(0));

        vm.prank(admin); ts.createTable(TID, 6, 10, 20, 200, 2000);
        // Only the SYSTEM set is authorized — the admin EOA is deliberately
        // NOT in the authorized set; that is the property under test.
        vm.prank(admin); ts.authorizeSystem(TID, system);
        vm.prank(admin); ts.authorizeSystem(TID, address(bs));

        vm.prank(alice); ts.joinTable(TID, 0, bytes32(0), 1000);
        vm.prank(bob);   ts.joinTable(TID, 1, bytes32(0), 1000);
    }

    function test_F2_tableAdmin_cannot_initRound() public {
        vm.prank(admin);
        vm.expectRevert(BetSystem.NotAuthorized.selector);
        bs.initRound(TID);
    }

    function test_F2_tableAdmin_cannot_initDeal() public {
        uint256[2] memory pk;
        uint256[2][52] memory c1;
        uint256[2][52] memory c2;
        vm.prank(admin);
        vm.expectRevert(DealSystem.NotAuthorized.selector);
        deals.initDeal(TID, pk, c1, c2);
    }

    function test_F2_tableAdmin_cannot_setCommitReveal_afterHandStart() public {
        vm.prank(system); ts.startHand(TID); // handNumber → 1
        vm.prank(admin);
        vm.expectRevert(BetSystem.CommitRevealLocked.selector);
        bs.setCommitReveal(TID, false);
    }

    function test_F2_tableAdmin_canSetCommitReveal_beforeHandStart() public {
        // Positive control: the admin CAN configure commit-reveal at setup.
        vm.prank(admin); bs.setCommitReveal(TID, true);
        assertTrue(bs.commitRevealEnabled(TID), "admin configures commit-reveal at setup");
    }

    function test_F2_authorizedSystem_canDriveInitRound() public {
        // Positive control: an authorized system still drives the round.
        vm.prank(system); ts.startHand(TID);
        vm.prank(address(bs)); bs.initRound(TID);
    }
}

// ─────────────────────────────────────────────────────────────────────────
// Finding-3 — depositFor disabled on a public USDC-only orchestrator.
// ─────────────────────────────────────────────────────────────────────────
contract Finding03DepositForPublicUsdc is Test {
    TournamentOrchestrator internal orch;
    MockIdentityRegistry internal identity;
    MockERC20 internal usdc;

    address internal constant ADMIN = address(0xAD);
    address internal constant ALICE = address(0xA11CE);
    bytes32 internal constant TID = keccak256("finding03-tournament");
    uint256 internal constant ENTRY = 1_000_000;
    uint256 internal aliceAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        usdc     = new MockERC20();
        // Public USDC-only orchestrator: publicUsdcAddress == the USDC token.
        orch = new TournamentOrchestrator(
            address(identity),
            address(0), // validationRegistry
            address(0), // houseTreasury
            0, 0,       // houseRakeBps / organizerRakeBps
            true, address(usdc), // isPublicUsdcOnly / publicUsdcAddress
            address(0), 0,      // protocolRegistry / protocolVersion (gate disabled)
            false, address(0)   // freeMode / pointsRegistry
        );
        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        usdc.mint(ALICE, 10 * ENTRY);

        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        vm.prank(ADMIN);
        orch.createTournament(
            TID, address(usdc), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep
        );
    }

    function test_F3_depositFor_revertsOnPublicUsdcOnly() public {
        // Legacy "raw transfer + depositFor" flow — must be refused so the
        // caller is steered to the front-run-safe registerWithAuthorization.
        vm.prank(ALICE);
        usdc.transfer(address(orch), ENTRY);
        vm.prank(ALICE);
        vm.expectRevert(TournamentOrchestrator.DepositForDisabledForPublicUsdc.selector);
        orch.depositFor(TID, aliceAgent, ENTRY);
    }
}

// ─────────────────────────────────────────────────────────────────────────
// Finding-5 — the BabyJub identity point (0,1) is rejected as a session pk.
// ─────────────────────────────────────────────────────────────────────────
contract Finding05IdentitySessionPk is Test {
    TableSystem internal ts;
    DealSystem internal deals;

    address internal alice = makeAddr("f5-alice");
    address internal bob   = makeAddr("f5-bob");
    bytes32 internal constant TID = keccak256("finding05-table");

    // BabyJub Base8 generator — a valid prime-order subgroup point.
    uint256 internal constant GX =
        5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 internal constant GY =
        16950150798460657717958625567821834550301663161624707787222815936182638968203;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        deals = new DealSystem(address(0), address(0), address(0), address(0), address(ts), address(0));
        ts.createTable(TID, 6, 10, 20, 200, 2000);
        vm.prank(alice); ts.joinTable(TID, 0, bytes32(0), 1000);
        vm.prank(bob);   ts.joinTable(TID, 1, bytes32(0), 1000);
    }

    function test_F5_identityPoint_rejected() public {
        // (0,1) is on-curve AND in the prime-order subgroup, so it passes the
        // existing checks — the explicit identity guard must catch it.
        vm.prank(alice);
        vm.expectRevert(DealSystem.IdentitySessionPk.selector);
        deals.publishSessionPk(TID, 0, 1, 0, 0, 0);
    }

    function test_F5_validSessionPk_accepted() public {
        // Positive control: the Base8 generator is a valid contributory key.
        SessionPkPoP.publish(vm, deals, TID, alice, 1);
    }
}
