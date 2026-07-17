// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title AuditPhaseFRegression — Phase F (Codex 2026-05-10 audit) regression
///        suite for Phase D settlement guards + Phase E roster / initRound /
///        commit-reveal sertleştirme.
/// @notice Eski (kapanmış) bug'lar:
///         - endHand pot dağıtılmadan tetiklenebiliyordu → handSettlement
///           bayrağı eklendi, endHand bayrak set olmadan revert.
///         - Fold-to-one akışında pot kazana award edilmiyordu (chip
///           conservation kırıktı) → BetSystem._postAct branch eklendi.
///         - Tournament-bound tabloda NFT sahibi ama orchestrator'a
///           kayıtsız agent oturabiliyordu → joinTable isRegistered check
///           eklendi.
///         - Aynı (handNumber, phase) için initRound tekrar çağrılınca state
///           overwrite oluyordu → RoundAlreadyInitialized guard eklendi.
///         - commitAction overwrite priorDeadline'ı uzatabiliyordu → aynı
///           committer için deadline korunur hale getirildi.
///         - setCommitReveal(false) pending commit varken seat'i strand
///           ediyordu → CommitRevealHasPending ile reddedilir.
///         Her bug için pozitif (revert/state) regression test'i aşağıda.

// =============================================================================
// (1) Settlement guards — Phase D
// =============================================================================
contract SettlementGuardsRegression is Test {
    TableSystem ts;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);

    bytes32 constant TABLE = keccak256("phasef_settlement");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 1000;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        ts.setBetSystem(address(new MockBetSystem()));
        vm.prank(admin); ts.createTable(TABLE, 6, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin); ts.authorizeSystem(TABLE, admin);
        vm.prank(alice); ts.joinTable(TABLE, 0, bytes32(0), MAX_BUY);
        vm.prank(bob);   ts.joinTable(TABLE, 1, bytes32(0), MAX_BUY);
    }

    /// @notice endHand çağrısı handSettlement bayrağı set edilmeden
    ///         HandNotSettled ile revert eder.
    function test_endHand_revertsWhenPotUnsettled() public {
        vm.prank(admin); ts.startHand(TABLE);
        // handSettlement[TABLE] == None (default after startHand reset).
        vm.prank(admin);
        vm.expectRevert(TableSystem.HandNotSettled.selector);
        ts.endHand(TABLE);
    }

    /// @notice markSettled çağrısından sonra endHand sorunsuz tamamlar.
    function test_endHand_passesAfterMarkSettled() public {
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); ts.markSettled(TABLE, TableSystem.HandSettlement.SettledByShowdown);
        vm.prank(admin); ts.endHand(TABLE);
        assertEq(uint8(ts.getTable(TABLE).phase), uint8(TableSystem.Phase.Complete));
    }
}

// =============================================================================
// (2) Fold-to-one award + chip conservation — Phase D
// =============================================================================
contract FoldToOneAwardRegression is Test {
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address carol = address(0xCA201);
    address dave  = address(0xDA7E);

    bytes32 constant TABLE = keccak256("phasef_foldone");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 1000;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));
        ts.setBetSystem(address(bs));

        vm.prank(admin); ts.createTable(TABLE, 6, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin); ts.authorizeSystem(TABLE, admin);
        vm.prank(admin); ts.authorizeSystem(TABLE, address(bs));

        vm.prank(alice); ts.joinTable(TABLE, 0, bytes32(0), MAX_BUY);
        vm.prank(bob);   ts.joinTable(TABLE, 1, bytes32(0), MAX_BUY);
        vm.prank(carol); ts.joinTable(TABLE, 2, bytes32(0), MAX_BUY);
        vm.prank(dave);  ts.joinTable(TABLE, 3, bytes32(0), MAX_BUY);
    }

    /// @notice Preflop'ta 3 oyuncu fold edince son kalan oyuncu pot'u alır,
    ///         markSettled(SettledByFold) set edilir, toplam chips korunur.
    ///         Seat layout: dealer=0 (alice), SB=1 (bob), BB=2 (carol),
    ///         firstActor=3 (dave).
    function test_foldToOne_awardsPotAndConservesChips() public {
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); bs.initRound(TABLE);

        // Action order: dave (UTG) → alice → bob → BB carol gets option but
        // never reaches it because everyone else folds.
        vm.prank(dave);  bs.act(TABLE, BetSystem.Action.Fold, 0);
        vm.prank(alice); bs.act(TABLE, BetSystem.Action.Fold, 0);
        vm.prank(bob);   bs.act(TABLE, BetSystem.Action.Fold, 0);
        // bob's fold leaves only carol non-folded → fold-to-one branch fires.

        // Settlement bayrağı + endHand cleanup gerçekleşti.
        assertEq(
            uint8(ts.handSettlement(TABLE)),
            uint8(TableSystem.HandSettlement.SettledByFold)
        );
        assertEq(uint8(ts.getTable(TABLE).phase), uint8(TableSystem.Phase.Complete));

        // Carol pot'u aldı: SB(10) + BB(20) = 30. Carol başlangıçta MAX_BUY,
        // BB ödemesinden sonra MAX_BUY-20, kazanç sonrası MAX_BUY+10.
        uint256 expectedCarol = MAX_BUY - BB + (SB + BB);
        assertEq(ts.getSeat(TABLE, 2).chips, expectedCarol);

        // Chip conservation: 4 × MAX_BUY toplamı korunur.
        uint256 total = ts.getSeat(TABLE, 0).chips + ts.getSeat(TABLE, 1).chips
                      + ts.getSeat(TABLE, 2).chips + ts.getSeat(TABLE, 3).chips;
        assertEq(total, 4 * MAX_BUY);
    }
}

// =============================================================================
// (3) Tournament-bound joinTable roster check — Phase E #4
// =============================================================================
contract BoundTableRosterRegression is Test {
    TableSystem ts;
    TournamentOrchestrator tourney;
    MockIdentityRegistry identity;
    MockERC20 token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant SYS   = address(0x5EAFE7E);

    bytes32 constant TID = keccak256("phasef_roster_tournament");
    bytes32 constant TABLE = keccak256("phasef_roster_table");
    uint256 constant ENTRY = 1_000_000;
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 1000;

    uint256 aliceAgent;
    uint256 bobAgent;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        tourney  = new TournamentOrchestrator(
            address(identity), address(0),   // identity / validationRegistry
            address(0),                  // houseTreasury
            0, 0,                        // HOUSE / ORGANIZER BPS
            false, address(0),           // isPublicUsdcOnly / publicUsdcAddress
            address(0), 0,               // protocolRegistry / protocolVersion (gate disabled)
            false, address(0)            // freeMode / pointsRegistry (paid-mode fixture)
        );
        ts = new TableSystem(address(identity), address(0), 0);
        ts.setBetSystem(address(new MockBetSystem()));

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");

        token.mint(ALICE, 10 * ENTRY);
        token.mint(BOB,   10 * ENTRY);
        vm.prank(ALICE); token.approve(address(tourney), type(uint256).max);
        vm.prank(BOB);   token.approve(address(tourney), type(uint256).max);

        // Tournament + table + binding.
        uint16[] memory bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
        int64[] memory rep = new int64[](2);
        rep[0] = 30; rep[1] = 10;
        vm.prank(ADMIN);
        tourney.createTournament(
            TID, address(token), ENTRY, 2, 2,
            uint64(block.timestamp + 1 days), bps, rep
        );

        ts.createTable(TABLE, 6, SB, BB, MIN_BUY, MAX_BUY);
        ts.authorizeSystem(TABLE, SYS);
        ts.configureOrchestrator(TABLE, address(tourney));
        vm.prank(ADMIN);
        tourney.bindTable(TID, address(ts), TABLE);

        // Sadece Alice register oluyor (3-step prepay zinciri).
        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);
        vm.prank(ALICE); tourney.register(TID, aliceAgent);
    }

    /// @notice Bob NFT sahibi ama tournament'a register etmedi; bound
    ///         table'a oturma denemesi AgentNotRegisteredInTournament
    ///         revert'i alır.
    function test_boundTable_rejectsUnregisteredAgentId() public {
        vm.prank(BOB);
        vm.expectRevert(TableSystem.AgentNotRegisteredInTournament.selector);
        ts.joinTable(TABLE, 1, bytes32(bobAgent), MAX_BUY);
    }

    /// @notice Alice tournament'a register oldu; aynı tabloya oturabilir
    ///         (sanity check guard'ın sadece kayıtsızı reddettiğini doğrular).
    function test_boundTable_acceptsRegisteredAgentId() public {
        vm.prank(ALICE);
        ts.joinTable(TABLE, 0, bytes32(aliceAgent), MAX_BUY);
        assertEq(ts.getSeat(TABLE, 0).chips, MAX_BUY);
    }
}

// =============================================================================
// (4) initRound re-init guard — Phase E #7-A
// =============================================================================
contract InitRoundReinitRegression is Test {
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);

    bytes32 constant TABLE = keccak256("phasef_initround");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 1000;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));
        ts.setBetSystem(address(bs));

        vm.prank(admin); ts.createTable(TABLE, 6, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin); ts.authorizeSystem(TABLE, admin);
        vm.prank(admin); ts.authorizeSystem(TABLE, address(bs));

        vm.prank(alice); ts.joinTable(TABLE, 0, bytes32(0), MAX_BUY);
        vm.prank(bob);   ts.joinTable(TABLE, 1, bytes32(0), MAX_BUY);
    }

    /// @notice Aynı (handNumber, phase) ikilisi için initRound iki kere
    ///         çağrılınca RoundAlreadyInitialized revert eder; aksi halde
    ///         actedBitmap sıfırlanır ve preflop bahis history kaybolur.
    function test_initRound_revertsOnSamePhaseReinit() public {
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); bs.initRound(TABLE);

        vm.prank(admin);
        vm.expectRevert(BetSystem.RoundAlreadyInitialized.selector);
        bs.initRound(TABLE);
    }
}

// =============================================================================
// (5) Commit-reveal guards — Phase E #9
// =============================================================================
contract CommitRevealGuardsRegression is Test {
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);

    bytes32 constant TABLE = keccak256("phasef_commitreveal");
    uint256 constant SB = 10;
    uint256 constant BB = 20;
    uint256 constant MIN_BUY = 200;
    uint256 constant MAX_BUY = 1000;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));
        ts.setBetSystem(address(bs));

        vm.prank(admin); ts.createTable(TABLE, 6, SB, BB, MIN_BUY, MAX_BUY);
        vm.prank(admin); ts.authorizeSystem(TABLE, admin);
        vm.prank(admin); ts.authorizeSystem(TABLE, address(bs));

        vm.prank(alice); ts.joinTable(TABLE, 0, bytes32(0), MAX_BUY);
        vm.prank(bob);   ts.joinTable(TABLE, 1, bytes32(0), MAX_BUY);

        // Commit-reveal aktif + heads-up hand başlat.
        vm.prank(admin); bs.setCommitReveal(TABLE, true);
        vm.prank(admin); ts.startHand(TABLE);
        vm.prank(admin); bs.initRound(TABLE);
    }

    /// @notice Aynı committer overwrite ederken priorDeadline KORUNUR.
    ///         Aksi halde commit'i ratchet ederek expireReveal'i sonsuza
    ///         iteleyebilir.
    function test_commitOverwrite_doesNotExtendDeadline() public {
        // Heads-up: dealer (alice/seat 0) acts first preflop.
        bytes32 commit1 = keccak256("call-1");
        bytes32 commit2 = keccak256("call-2");

        vm.prank(alice); bs.commitAction(TABLE, commit1);
        uint64 deadline1 = bs.commitDeadline(TABLE);

        // Zamanı ilerlet — sade overwrite olsa deadline ileri taşınır.
        vm.warp(block.timestamp + 5);

        vm.prank(alice); bs.commitAction(TABLE, commit2);
        uint64 deadline2 = bs.commitDeadline(TABLE);

        assertEq(deadline2, deadline1, "overwrite reveal deadline'i uzatmamali");
        assertEq(bs.pendingCommit(TABLE), commit2);
        assertEq(bs.pendingCommitter(TABLE), alice);
    }

    /// @notice Finding-2/7 (pre-mainnet audit 2026-05-21) — commit-reveal is a
    ///         SETUP-ONLY config. Once a hand has started it is frozen, so an
    ///         admin cannot flip MEV protection off mid-hand (even with a
    ///         pending commit). The old runtime pending-guard is subsumed by
    ///         the `handNumber == 0` setup lock.
    function test_setCommitReveal_lockedAfterHandStarted_withPending() public {
        bytes32 commit1 = keccak256("call-1");
        vm.prank(alice); bs.commitAction(TABLE, commit1);

        vm.prank(admin);
        vm.expectRevert(BetSystem.CommitRevealLocked.selector);
        bs.setCommitReveal(TABLE, false);
    }

    /// @notice Finding-2/7 — the setup lock is unconditional: setCommitReveal
    ///         reverts once a hand has started even with no pending commit,
    ///         proving it is purely `handNumber == 0` gated, not pending-gated.
    function test_setCommitReveal_lockedAfterHandStarted_noPending() public {
        vm.prank(admin);
        vm.expectRevert(BetSystem.CommitRevealLocked.selector);
        bs.setCommitReveal(TABLE, false);
    }
}
