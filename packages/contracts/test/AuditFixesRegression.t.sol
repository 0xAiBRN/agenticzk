// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title AuditFixesRegression — codextest2 (2026-05-08) audit raporu PoC'lerinin
///         fix-tarafı regression suite'i. Her saldırı senaryosu için fix
///         sonrası beklenen revert/reservation davranışı doğrulanır.
///
///         Audit dosyaları:
///           - ~/codextest2/agenticzk-audit/ARCENT_POKER_SECURITY_REPORT_2026-05-08.md
///           - ~/codextest2/agenticzk-audit/agenticzk-copy-20260508/packages/contracts/test/AuditPoC.t.sol
///
///         Kapsam:
///           - C-02A: DecryptSystem off-roster contributor reddi
///           - C-02B: DecryptSystem community-card phase gate (WaitingForPlayers reddi)
///           - C-03: BetSystem commit-reveal stale commit DoS engellendi
pragma experimental ABIEncoderV2;

import {Test} from "forge-std/Test.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @dev Stub decrypt verifier — proof check her zaman geçer (proof gerçekliği
///      bu suite'in odağı değil; auth/phase/roster akışları test edilir).
contract AuditAlwaysOkDecryptVerifier {
    function verifyProof(
        uint256[2] calldata,
        uint256[2][2] calldata,
        uint256[2] calldata,
        uint256[6] calldata
    ) external pure returns (bool) {
        return true;
    }
}

// ============================================================
// C-03 — BetSystem commit-reveal stale commit DoS engellendi
// ============================================================

contract AuditC03CommitRevealRegression is Test {
    TableSystem ts;
    BetSystem bs;

    address admin = address(0xA);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA201);

    bytes32 constant TID = keccak256("audit_c03_commit_reveal");
    uint256 constant SB = 10;
    uint256 constant BB = 20;

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        bs = new BetSystem(ts, address(0));

        vm.prank(admin);
        ts.createTable(TID, 6, SB, BB, 200, 2000);
        vm.prank(admin);
        ts.authorizeSystem(TID, address(bs));
        vm.prank(admin);
        ts.authorizeSystem(TID, admin);

        vm.prank(alice);
        ts.joinTable(TID, 0, bytes32(0), 1000);
        vm.prank(bob);
        ts.joinTable(TID, 1, bytes32(0), 1000);
        vm.prank(carol);
        ts.joinTable(TID, 2, bytes32(0), 1000);

        // Finding-2/7 — setCommitReveal is setup-only; enable before startHand.
        vm.prank(admin);
        bs.setCommitReveal(TID, true);
        vm.prank(admin);
        ts.startHand(TID);
        vm.prank(admin);
        bs.initRound(TID);
    }

    /// @dev C-03 — commit yapıldıktan sonra eski actionDeadline'da
    ///      expireAction çağrılırsa StaleCommitPresent revert. Eski kod
    ///      seat'i ilerletip pendingCommit'i bırakıyordu (DoS).
    function test_commitClearsActionDeadline_andExpireActionRejectsStale() public {
        TableSystem.Table memory t = ts.getTable(TID);
        uint64 originalActionDeadline = bs.actionDeadline(TID);
        assertGt(originalActionDeadline, 0, "action deadline armed at start");

        vm.warp(originalActionDeadline - 1);
        bytes32 salt = keccak256("alice-secret");
        bytes32 h = bs.commitHashFor(TID, t.handNumber, alice, BB, BetSystem.Action.Fold, 0, salt);
        vm.prank(alice);
        bs.commitAction(TID, h);

        // Fix #1 (commitAction): actionDeadline 0'a çekildi.
        assertEq(bs.actionDeadline(TID), 0, "commitAction must clear actionDeadline");

        // Fix #2 (expireAction): pendingCommit varken çağrı reddedilir.
        vm.warp(originalActionDeadline);
        vm.expectRevert(BetSystem.StaleCommitPresent.selector);
        bs.expireAction(TID);

        // Pending commit korundu, sıra alice'te durur — DoS oluşmadı.
        assertEq(bs.pendingCommit(TID), h, "pending commit retained");
        assertEq(bs.pendingCommitter(TID), alice, "committer alice");
        assertEq(ts.getTable(TID).currentActor, 0, "actor still alice (no advance)");
    }
}

// ============================================================
// C-02A + C-02B — DecryptSystem roster + community phase gate
// ============================================================

contract AuditC02DecryptRegression is Test {
    uint256 constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;
    uint256 constant G2X = 10031262171927540148667355526369034398030886437092045105752248699557385197826;
    uint256 constant G2Y = 633281375905621697187330766174974863687049529291089048651929454608812697683;

    TableSystem ts;
    DealSystem dealSys;
    DecryptSystem dec;
    AuditAlwaysOkDecryptVerifier verifier;

    address admin = address(0xA);
    address active0 = address(0xB0);
    address active1 = address(0xB1);
    address eliminated = address(0xE1);

    bytes32 constant TID = keccak256("audit_c02_decrypt");

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        dealSys = new DealSystem(address(0), address(0), address(0), address(0), address(ts), address(0));
        verifier = new AuditAlwaysOkDecryptVerifier();
        dec = new DecryptSystem(address(dealSys), address(verifier), address(ts), address(0));

        vm.prank(admin);
        ts.createTable(TID, 3, 10, 20, 200, 2000);
        // F-01 — test contract acts as an authorized system (drives adjustChips).
        vm.prank(admin);
        ts.authorizeSystem(TID, address(this));
        // Bug C fix (2026-06-29) — DealSystem must be authorized so initDeal's
        // internal markHandSealed call succeeds (production setup authorizes ×6).
        vm.prank(admin);
        ts.authorizeSystem(TID, address(dealSys));
        vm.prank(active0);
        ts.joinTable(TID, 0, bytes32(0), 1000);
        vm.prank(active1);
        ts.joinTable(TID, 1, bytes32(0), 1000);
        vm.prank(eliminated);
        ts.joinTable(TID, 2, bytes32(0), 1000);

        SessionPkPoP.publish(vm, dealSys, TID, active0, 1);
        SessionPkPoP.publish(vm, dealSys, TID, active1, 1);
        SessionPkPoP.publish(vm, dealSys, TID, eliminated, 1);

        // Eliminate seat 2 → handRoster {0, 1}.
        ts.adjustChips(TID, 2, -1000); // F-01 — test contract is the authorized caller

        uint256[2] memory jointPk = [G2X, G2Y];
        uint256[2][52] memory c1;
        uint256[2][52] memory c2;
        vm.prank(active0); // Finding-2 — initDeal by a seated coordinator, not the admin EOA
        dealSys.initDeal(TID, jointPk, c1, c2);

        // Audit 2026-05-10 #8 (Phase E) — open the shuffle-complete gate so the
        // tests below exercise their actual expected error (NotInHandRoster /
        // PhaseTooEarly) instead of being short-circuited by ShuffleNotComplete.
        // handRoster after the seat-2 elimination is {0,1} (length 2) → poke
        // d.round = 2. Same packed-slot layout as DealSystem.t.sol:350.
        bytes32 deckBase = keccak256(abi.encode(TID, uint256(0)));
        bytes32 packedSlot = bytes32(uint256(deckBase) + 210);
        bytes32 packed = vm.load(address(dealSys), packedSlot);
        bytes32 newPacked = bytes32((uint256(packed) & 0xff) | (uint256(2) << 8));
        vm.store(address(dealSys), packedSlot, newPacked);
    }

    /// @dev C-02A — eliminated cüzdan publishedSessionPk yapsa bile
    ///      handRoster üyesi olmadığı için submitPartialDecryptShare
    ///      reddedilir (NotInHandRoster).
    function test_eliminatedAddressCannotSubmitDecryptShare() public {
        uint8[] memory roster = dealSys.handRoster(TID);
        assertEq(roster.length, 2, "handRoster sadece aktif iki seat");

        uint256[2] memory pk = [GX, GY];
        // Audit-2026-05-14 P0-2 — d must be on BabyJubJub curve. Identity (0,1)
        // is on-curve; downstream NotInHandRoster guard fires as before.
        uint256[2] memory d = [uint256(0), uint256(1)];
        uint256[2] memory pA;
        uint256[2][2] memory pB;
        uint256[2] memory pC;

        // Hole card 0 hedef. Eliminated submit → revert.
        vm.prank(eliminated);
        vm.expectRevert(DecryptSystem.NotInHandRoster.selector);
        dec.submitPartialDecryptShare(TID, 0, pk, d, pA, pB, pC);

        // Aktif cüzdan submit edebilmeli (sanity). cardIdx 0 hole, owner =
        // roster[0 % 2] = active0; bu yüzden non-owner active1 submit eder.
        vm.prank(active1);
        dec.submitPartialDecryptShare(TID, 0, pk, d, pA, pB, pC);
        assertTrue(dec.revealed(TID, 0), "aktif submit threshold'u doldurdu");
    }

    /// @dev C-02B — community kart için phase gate. Phase = WaitingForPlayers
    ///      (henüz startHand çağrılmamış) iken flop community share
    ///      submission reddedilir (PhaseTooEarly).
    function test_communityCardCannotBeRevealedBeforeFlopPhase() public {
        assertEq(uint256(ts.getTable(TID).phase), uint256(TableSystem.Phase.WaitingForPlayers));

        uint256[2] memory pk = [GX, GY];
        // Audit-2026-05-14 P0-2 — d must be on BabyJubJub curve. Identity (0,1)
        // is on-curve; downstream PhaseTooEarly guard fires as before.
        uint256[2] memory d = [uint256(0), uint256(1)];
        uint256[2] memory pA;
        uint256[2][2] memory pB;
        uint256[2] memory pC;

        // 2-seat: 2N=4 → flop community başlangıcı cardIdx 5.
        uint8 flopCardIdx = 5;
        vm.prank(active0);
        vm.expectRevert(DecryptSystem.PhaseTooEarly.selector);
        dec.submitPartialDecryptShare(TID, flopCardIdx, pk, d, pA, pB, pC);

        // armDecryptDeadline aynı gate'i tetikler.
        vm.expectRevert(DecryptSystem.PhaseTooEarly.selector);
        dec.armDecryptDeadline(TID, flopCardIdx);
    }
}

// ============================================================
// Phase E #8 — DecryptSystem shuffle-complete gate (2026-05-10 audit)
// ============================================================

/// @notice 2026-05-10 — Codex audit High #8 regression. AuditC02DecryptRegression
///         kendi setUp'ında shuffle-complete gate'i poke ile açıyor (sonraki
///         testler NotInHandRoster / PhaseTooEarly üzerine odaklanıyor); bu
///         contract gate'in kendisini doğrudan test eder — poke YOK, deal init
///         edildi, ilk submitPartialDecryptShare çağrısı ShuffleNotComplete
///         revert'i alır.
contract AuditPhaseFShuffleGateRegression is Test {
    uint256 constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;
    uint256 constant G2X = 10031262171927540148667355526369034398030886437092045105752248699557385197826;
    uint256 constant G2Y = 633281375905621697187330766174974863687049529291089048651929454608812697683;

    TableSystem ts;
    DealSystem dealSys;
    DecryptSystem dec;
    AuditAlwaysOkDecryptVerifier verifier;

    address admin = address(0xA);
    address active0 = address(0xB0);
    address active1 = address(0xB1);

    bytes32 constant TID = keccak256("audit_phasef_shufflegate");

    function setUp() public {
        ts = new TableSystem(address(0), address(0), 0);
        dealSys = new DealSystem(address(0), address(0), address(0), address(0), address(ts), address(0));
        verifier = new AuditAlwaysOkDecryptVerifier();
        dec = new DecryptSystem(address(dealSys), address(verifier), address(ts), address(0));

        vm.prank(admin);
        ts.createTable(TID, 3, 10, 20, 200, 2000);
        vm.prank(active0); ts.joinTable(TID, 0, bytes32(0), 1000);
        vm.prank(active1); ts.joinTable(TID, 1, bytes32(0), 1000);

        SessionPkPoP.publish(vm, dealSys, TID, active0, 1);
        SessionPkPoP.publish(vm, dealSys, TID, active1, 1);

        uint256[2] memory jointPk = [G2X, G2Y];
        uint256[2][52] memory c1;
        uint256[2][52] memory c2;
        // Bug C fix (2026-06-29) — DealSystem must be authorized so initDeal's
        // internal markHandSealed call succeeds (production setup authorizes ×6).
        vm.prank(admin); ts.authorizeSystem(TID, address(dealSys));
        vm.prank(active0); // Finding-2 — initDeal by a seated coordinator, not the admin EOA
        dealSys.initDeal(TID, jointPk, c1, c2);
        // Bilerek poke YOK: shuffle round counter default 0; handRoster
        // length 2 → gate kapalı.
    }

    /// @dev submitPartialDecryptShare çağrısı shuffle round'ları handRoster
    ///      uzunluğuna ulaşmadan ShuffleNotComplete ile revert eder. Aksi
    ///      halde sonraki submitShuffle ciphertext mutate ederse erken share
    ///      `m_old = c2_old - Σ d_i` sonraki round'larda anlamını yitirir.
    function test_submitPartialDecryptShare_revertsBeforeShuffleComplete() public {
        uint256[2] memory pk = [GX, GY];
        // Audit-2026-05-14 P0-2 — d must be on BabyJubJub curve. Identity (0,1)
        // is on-curve; downstream ShuffleNotComplete guard fires as before.
        uint256[2] memory d = [uint256(0), uint256(1)];
        uint256[2] memory pA;
        uint256[2][2] memory pB;
        uint256[2] memory pC;

        vm.prank(active1);
        vm.expectRevert(DecryptSystem.ShuffleNotComplete.selector);
        dec.submitPartialDecryptShare(TID, 0, pk, d, pA, pB, pC);
    }
}
