// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test, stdStorage, StdStorage} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {ShowdownSystem} from "../src/systems/ShowdownSystem.sol";
import {ShowdownInvoker} from "../src/systems/ShowdownInvoker.sol";
import {CardPointLookup} from "../src/lib/CardPointLookup.sol";
import {MockShuffleVerifiers} from "./mocks/MockShuffleVerifiers.sol";
import {DecryptVerifier} from "../src/verifiers/DecryptVerifier.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @title OwnerShareForfeitTest — C-02 owner-share forfeit coverage (Kor Alan #2).
/// @notice Closes the test gap flagged in DecryptSystem.sol L587-590 ("covered by
///         transitive equivalence" — i.e. NOT directly tested): the owner-share
///         deadline lifecycle (`armOwnerShareDeadline` / `submitOwnerShareForShowdown`
///         / `expireOwnerShare`) and its money-conservation invariant.
///
/// @dev    Mirrors DecryptBoycottTest's calldata bootstrap (so isInitialized() is
///         true and one valid hole share exists for cardIdx 0), then drives the
///         table to Phase.Showdown — the only phase in which the owner-share
///         functions are live (`armOwnerShareDeadline`/`submitOwnerShareForShowdown`
///         both gate on Showdown). A real ShowdownInvoker is wired so the forfeit
///         flag has its production consumer present (C-02-10 reads
///         `ownerShareForfeited` exactly as ShowdownInvoker does).
contract OwnerShareForfeitTest is Test {
    using stdStorage for StdStorage;

    DealSystem internal deals;
    DecryptSystem internal decrypts;
    TableSystem internal tables;
    ShowdownSystem internal showdownSys;
    CardPointLookup internal cardLookup;
    ShowdownInvoker internal invoker;
    MockShuffleVerifiers internal shuffleVerifier;
    DecryptVerifier internal decryptVerifier;

    bytes32 internal constant TABLE_ID = keccak256("owner-share-forfeit-table");

    address internal player0; // seat 0 — hole-card 0 OWNER
    address internal player1; // seat 1 — hole-card 0 NON-owner

    uint256[2] internal SH_PA;
    uint256[2][2] internal SH_PB;
    uint256[2] internal SH_PC;
    uint256[418] internal SH_PUB;

    uint256[2] internal PK;
    uint256[2][52] internal INPUT_C1;
    uint256[2][52] internal INPUT_C2;
    uint256[2][52] internal OUTPUT_C1;
    uint256[2][52] internal OUTPUT_C2;

    uint256[2] internal AGENT0_PK;
    uint256[2] internal AGENT0_D;
    uint256[2] internal AGENT0_PA;
    uint256[2][2] internal AGENT0_PB;
    uint256[2] internal AGENT0_PC;
    uint256[2] internal AGENT1_PK;
    uint256[2] internal AGENT1_D;
    uint256[2] internal AGENT1_PA;
    uint256[2][2] internal AGENT1_PB;
    uint256[2] internal AGENT1_PC;

    function setUp() public {
        shuffleVerifier = new MockShuffleVerifiers();
        decryptVerifier = new DecryptVerifier();
        tables = new TableSystem(address(0), address(0), 0);
        tables.setBetSystem(address(new MockBetSystem()));
        deals = new DealSystem(
            address(shuffleVerifier), address(shuffleVerifier), address(shuffleVerifier),
            address(shuffleVerifier), address(tables), address(0)
        );
        decrypts = new DecryptSystem(address(deals), address(decryptVerifier), address(tables), address(0));
        showdownSys = new ShowdownSystem();

        // CardPointLookup needs the canonical 52 BabyJubJub points (same JSON the
        // production deploy + sibling fixtures consume).
        string memory raw = vm.readFile("data/card-points.json");
        uint256[] memory xs = new uint256[](52);
        uint256[] memory ys = new uint256[](52);
        for (uint256 i = 0; i < 52; i++) {
            string memory base = string.concat(".points[", vm.toString(i), "]");
            xs[i] = vm.parseJsonUint(raw, string.concat(base, ".x"));
            ys[i] = vm.parseJsonUint(raw, string.concat(base, ".y"));
        }
        cardLookup = new CardPointLookup();
        cardLookup.setCards(0, 52, xs, ys);
        cardLookup.lock();

        invoker = new ShowdownInvoker(
            address(deals), address(decrypts), address(tables),
            address(showdownSys), address(cardLookup)
        );

        tables.createTable(TABLE_ID, 2, 10, 20, 200, 1000);
        tables.authorizeSystem(TABLE_ID, address(decrypts));
        tables.authorizeSystem(TABLE_ID, address(this));
        // Bug C fix (2026-06-29) — DealSystem must be authorized so initDeal's
        // internal markHandSealed call succeeds (production setup authorizes ×6).
        tables.authorizeSystem(TABLE_ID, address(deals));
        // B2 (2026-06-04): the invoker drives voidHand/markSettled/endHand on
        // the all-forfeit rescue path — authorize it before the table locks.
        tables.authorizeSystem(TABLE_ID, address(invoker));

        player0 = makeAddr("player0");
        player1 = makeAddr("player1");
        vm.prank(player0); tables.joinTable(TABLE_ID, 0, bytes32(0), 500);
        vm.prank(player1); tables.joinTable(TABLE_ID, 1, bytes32(0), 500);

        // ---- shuffle calldata
        string memory shData = vm.readFile("../circuits/build/shuffle_encrypt_n52_calldata.json");
        uint256[] memory shPa = vm.parseJsonUintArray(shData, ".pA");
        SH_PA[0] = shPa[0]; SH_PA[1] = shPa[1];
        uint256[] memory shPb0 = vm.parseJsonUintArray(shData, ".pB[0]");
        uint256[] memory shPb1 = vm.parseJsonUintArray(shData, ".pB[1]");
        SH_PB[0][0] = shPb0[0]; SH_PB[0][1] = shPb0[1];
        SH_PB[1][0] = shPb1[0]; SH_PB[1][1] = shPb1[1];
        uint256[] memory shPc = vm.parseJsonUintArray(shData, ".pC");
        SH_PC[0] = shPc[0]; SH_PC[1] = shPc[1];
        uint256[] memory shPub = vm.parseJsonUintArray(shData, ".pubSignals");
        require(shPub.length == 418, "shuffle pub length");
        for (uint256 i = 0; i < 418; i++) SH_PUB[i] = shPub[i];

        PK[0] = SH_PUB[0];
        PK[1] = SH_PUB[1];
        for (uint256 i = 0; i < 52; i++) {
            uint256 base = i * 2;
            INPUT_C1[i][0]  = SH_PUB[2   + base];
            INPUT_C1[i][1]  = SH_PUB[2   + base + 1];
            INPUT_C2[i][0]  = SH_PUB[106 + base];
            INPUT_C2[i][1]  = SH_PUB[106 + base + 1];
            OUTPUT_C1[i][0] = SH_PUB[210 + base];
            OUTPUT_C1[i][1] = SH_PUB[210 + base + 1];
            OUTPUT_C2[i][0] = SH_PUB[314 + base];
            OUTPUT_C2[i][1] = SH_PUB[314 + base + 1];
        }

        _loadAgentCalldata(
            "../circuits/build/elgamal_decrypt_n52_agent0_calldata.json",
            AGENT0_PK, AGENT0_D, AGENT0_PA, AGENT0_PB, AGENT0_PC
        );
        _loadAgentCalldata(
            "../circuits/build/elgamal_decrypt_n52_agent1_calldata.json",
            AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );

        SessionPkPoP.publish(vm, deals, TABLE_ID, player0, 1);
        SessionPkPoP.publish(vm, deals, TABLE_ID, player1, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);

        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
        vm.prank(player0);
        deals.submitShuffleFirst(TABLE_ID, uint256(1), OUTPUT_C1, OUTPUT_C2, SH_PA, SH_PB, SH_PC);
        vm.prank(player1);
        deals.submitShuffleLast(TABLE_ID, uint256(1), OUTPUT_C1, OUTPUT_C2, SH_PA, SH_PB, SH_PC);

        tables.startHand(TABLE_ID); // Preflop
    }

    function _loadAgentCalldata(
        string memory pathJson,
        uint256[2] storage pk,
        uint256[2] storage shareD,
        uint256[2] storage pa,
        uint256[2][2] storage pb,
        uint256[2] storage pc
    ) internal {
        string memory data = vm.readFile(pathJson);
        uint256[] memory pubSig = vm.parseJsonUintArray(data, ".pubSignals");
        require(pubSig.length == 6, "decrypt pub length");
        pk[0] = pubSig[0]; pk[1] = pubSig[1];
        shareD[0] = pubSig[4]; shareD[1] = pubSig[5];
        uint256[] memory paArr = vm.parseJsonUintArray(data, ".pA");
        pa[0] = paArr[0]; pa[1] = paArr[1];
        uint256[] memory pb0 = vm.parseJsonUintArray(data, ".pB[0]");
        uint256[] memory pb1 = vm.parseJsonUintArray(data, ".pB[1]");
        pb[0][0] = pb0[0]; pb[0][1] = pb0[1];
        pb[1][0] = pb1[0]; pb[1][1] = pb1[1];
        uint256[] memory pcArr = vm.parseJsonUintArray(data, ".pC");
        pc[0] = pcArr[0]; pc[1] = pcArr[1];
    }

    /// @dev Card encoding mirror of HandEval / Integration.t.sol: id = suit*13 + rank,
    ///      rank 0=2 .. 12=A; suit 0=C,1=D,2=H,3=S. Used to build DISTINCT synthetic
    ///      cards for the pure resolveSidePots redistribution test (C-02-11a).
    function _card(uint8 rank, uint8 suit) internal pure returns (uint8) {
        return suit * 13 + rank;
    }

    /// @dev Drive Preflop → Showdown. MockBetSystem reports every round complete,
    ///      so advancePhase walks Flop/Turn/River/Showdown. Entering Showdown is
    ///      permitted; advancing OUT of Showdown is the guarded direction.
    function _driveToShowdown() internal {
        tables.advancePhase(TABLE_ID); // Flop
        tables.advancePhase(TABLE_ID); // Turn
        tables.advancePhase(TABLE_ID); // River
        tables.advancePhase(TABLE_ID); // Showdown
        assertEq(
            uint256(tables.getTable(TABLE_ID).phase),
            uint256(TableSystem.Phase.Showdown),
            "table reached Showdown"
        );
    }

    // ===================================================================
    // C-02-1 — armOwnerShareDeadline happy path + double-arm guard.
    // ===================================================================
    function test_armOwnerShareDeadline_doubleArm_reverts() public {
        _driveToShowdown();

        vm.recordLogs();
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            decrypts.ownerShareDeadline(TABLE_ID, 0),
            uint64(block.timestamp) + decrypts.OWNER_SHARE_TIMEOUT_BASE(),
            "deadline armed at base timeout"
        );

        bytes32 armedTopic = keccak256("OwnerShareDeadlineArmed(bytes32,uint8,address,uint64)");
        bool sawArmed;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == armedTopic) sawArmed = true;
        }
        assertTrue(sawArmed, "OwnerShareDeadlineArmed emitted");

        vm.expectRevert(DecryptSystem.DeadlineAlreadyArmed.selector);
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
    }

    // ===================================================================
    // C-02-2 — arm rejected outside Showdown (Preflop).
    // ===================================================================
    function test_armOwnerShareDeadline_notInShowdown_reverts() public {
        // setUp leaves the table in Preflop.
        vm.expectRevert(DecryptSystem.NotInShowdown.selector);
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
    }

    // ===================================================================
    // C-02-3 — arm rejected for a non-hole (community) card.
    // ===================================================================
    function test_armOwnerShareDeadline_nonHoleCard_reverts() public {
        _driveToShowdown();
        // 2-seat: cardIdx 5 is a flop community card (holeEnd=4, 4<5<=7).
        vm.expectRevert(DecryptSystem.CardNotDecryptable.selector);
        decrypts.armOwnerShareDeadline(TABLE_ID, 5);
    }

    // ===================================================================
    // C-02-4 — expire rejected before the deadline elapses.
    // ===================================================================
    function test_expireOwnerShare_beforeDeadline_reverts() public {
        _driveToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.OWNER_SHARE_TIMEOUT_BASE() - 1);
        vm.expectRevert(DecryptSystem.DeadlineNotExpired.selector);
        decrypts.expireOwnerShare(TABLE_ID, 0);
    }

    // ===================================================================
    // C-02-5 — expire rejected when no deadline was armed.
    // ===================================================================
    function test_expireOwnerShare_notArmed_reverts() public {
        _driveToShowdown();
        vm.expectRevert(DecryptSystem.DeadlineNotArmed.selector);
        decrypts.expireOwnerShare(TABLE_ID, 0);
    }

    // ===================================================================
    // C-02-6 — CORE: expire sets the forfeit flag, emits, and is idempotent.
    // ===================================================================
    function test_expireOwnerShare_setsForfeitFlag_andEmits() public {
        _driveToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);

        vm.recordLogs();
        decrypts.expireOwnerShare(TABLE_ID, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(decrypts.ownerShareForfeited(TABLE_ID, 0), "forfeit flag set");

        // OwnerShareForfeited(tableId indexed, cardIdx indexed, holeSlot indexed, owner)
        bytes32 forfeitedTopic = keccak256("OwnerShareForfeited(bytes32,uint8,uint8,address)");
        bool sawForfeited;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == forfeitedTopic) {
                // holeSlot is topic[3]; owner is the only non-indexed payload arg.
                assertEq(uint256(logs[i].topics[3]), 0, "holeSlot == 0 (cardIdx 0)");
                address owner_ = abi.decode(logs[i].data, (address));
                assertEq(owner_, player0, "owner == player0 (seat 0)");
                sawForfeited = true;
            }
        }
        assertTrue(sawForfeited, "OwnerShareForfeited emitted");

        // idempotent: a second expire reverts AlreadyForfeited.
        vm.expectRevert(DecryptSystem.AlreadyForfeited.selector);
        decrypts.expireOwnerShare(TABLE_ID, 0);
    }

    // ===================================================================
    // C-02-7 — expire rejected after the owner already submitted.
    // ===================================================================
    function test_expireOwnerShare_afterSubmit_reverts() public {
        _driveToShowdown();
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);

        // player0 owns hole-card 0 and submits its share (DLEQ bound to cardIdx 0).
        vm.prank(player0);
        decrypts.submitOwnerShareForShowdown(
            TABLE_ID, 0, AGENT0_PK, AGENT0_D, AGENT0_PA, AGENT0_PB, AGENT0_PC
        );

        vm.warp(block.timestamp + decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);
        vm.expectRevert(DecryptSystem.OwnerShareAlreadySubmitted.selector);
        decrypts.expireOwnerShare(TABLE_ID, 0);
    }

    // ===================================================================
    // C-02-8 — submit rejected outside Showdown (Preflop).
    // ===================================================================
    function test_submitOwnerShare_notInShowdown_reverts() public {
        // setUp leaves the table in Preflop; AGENT0_D is on-curve + first submit,
        // so the earlier guards pass and NotInShowdown is the firing revert.
        vm.prank(player0);
        vm.expectRevert(DecryptSystem.NotInShowdown.selector);
        decrypts.submitOwnerShareForShowdown(
            TABLE_ID, 0, AGENT0_PK, AGENT0_D, AGENT0_PA, AGENT0_PB, AGENT0_PC
        );
    }

    // ===================================================================
    // C-02-9 — submit rejected when the caller is NOT the hole-card owner.
    // ===================================================================
    function test_submitOwnerShare_byNonOwner_reverts() public {
        _driveToShowdown();
        // player1 is NOT the owner of hole-card 0 (owner = roster[0] = seat 0).
        vm.prank(player1);
        vm.expectRevert(DecryptSystem.NotHoleOwner.selector);
        decrypts.submitOwnerShareForShowdown(
            TABLE_ID, 0, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    // ===================================================================
    // C-02-10 — expireOwnerShare itself touches NO chips/pot. This is the
    //           "no slash" half of the default-loss invariant (the pot
    //           el-değiştirme half is proven end-to-end by C-02-11 below,
    //           which actually drives invokeShowdown).
    // ===================================================================
    function test_expireOwnerShare_touchesNoChips() public {
        _driveToShowdown();

        TableSystem.Seat memory s0Before = tables.getSeat(TABLE_ID, 0);
        TableSystem.Seat memory s1Before = tables.getSeat(TABLE_ID, 1);

        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);
        decrypts.expireOwnerShare(TABLE_ID, 0);

        // The flag ShowdownInvoker reads (L160) to force-fold the holding seat.
        assertTrue(decrypts.ownerShareForfeited(TABLE_ID, 0), "ShowdownInvoker consumes this flag");

        // Default-loss invariant (no-slash half): expireOwnerShare touches NO
        // chips/pot. The per-seat stacks and their sum are unchanged.
        TableSystem.Seat memory s0After = tables.getSeat(TABLE_ID, 0);
        TableSystem.Seat memory s1After = tables.getSeat(TABLE_ID, 1);
        assertEq(s0After.chips, s0Before.chips, "seat0 chips unchanged (no slash)");
        assertEq(s1After.chips, s1Before.chips, "seat1 chips unchanged (no slash)");
        assertEq(
            s0After.chips + s1After.chips,
            s0Before.chips + s1Before.chips,
            "Sigma chips conserved across forfeit (no transfer)"
        );
    }

    // ===================================================================
    // C-02-11a — POT-REDISTRIBUTION (money-conservation): prove the
    //            ECONOMIC half C-02-10 was blind to — when a seat is folded
    //            (the state ShowdownInvoker.L163 produces from a forfeited
    //            owner share), the contested pot EL-DEĞİŞTİRİR to the sole
    //            revealer, and the forfeiter receives NONE of it.
    //
    // Why this drives ShowdownSystem.resolveSidePots directly (not the full
    // ShowdownInvoker.invokeShowdown ZK path): invokeShowdown recovers 7+
    // DISTINCT plaintext cards (5 community + 2 winner holes) from real
    // ElGamal decrypts. The co-generated test fixture binds exactly ONE
    // card's ciphertext, so a unit harness cannot synthesize 7 distinct
    // valid decrypts — collapsing the deck onto one card makes every
    // recovered card identical and HandEval rightly reverts DuplicateCard.
    // The full ZK invokeShowdown success path is therefore covered by live
    // smoke (HC#10), while THIS test pins the pure redistribution engine
    // resolveSidePots consumes: forfeit→fold semantics, with distinct cards.
    // The forfeit→folded MAPPING itself (ShowdownInvoker L159-168) is pinned
    // separately by C-02-11b below.
    // ===================================================================
    function test_resolveSidePots_forfeitedSeatFolded_potRedistributes() public view {
        // seat0 = the forfeiter (folded by ShowdownInvoker because its owner
        // share expired); seat1 = the sole revealer. Each contributed 100.
        uint256 contrib = 100;

        uint8[2][] memory holeCards = new uint8[2][](2);
        // seat0 holes never enter scoring (folded) — kept distinct anyway so
        // the 7-card assembly is well-formed if ever reached.
        holeCards[0] = [_card(2, 0), _card(3, 0)];   // (deuce C, three C) — folded, ignored
        holeCards[1] = [_card(12, 3), _card(11, 3)]; // (ace S, king S) — the revealer

        uint8[5] memory community = [
            _card(0, 0),   // 2C
            _card(5, 1),   // 7D
            _card(8, 2),   // TH
            _card(9, 3),   // JS
            _card(1, 2)    // 3H
        ];

        uint256[] memory contributions = new uint256[](2);
        contributions[0] = contrib;
        contributions[1] = contrib;

        // folded[0]=true is EXACTLY what ShowdownInvoker._buildShowdownInputs
        // sets from `decryptSystem.ownerShareForfeited(...)` (L159-168).
        bool[] memory folded = new bool[](2);
        folded[0] = true;  // forfeiter
        folded[1] = false; // revealer

        (uint256[] memory payouts, ) = showdownSys.resolveSidePots(
            holeCards, community, contributions, folded
        );

        uint256 pot = contributions[0] + contributions[1]; // 200

        // Forfeiter (seat0) receives NONE of the contested pot (default loss).
        assertEq(payouts[0], 0, "seat0 (forfeit) gets no pot");
        // Revealer (seat1) wins the ENTIRE contested pot (sole non-folded).
        assertEq(payouts[1], pot, "seat1 wins full contested pot");
        // Σpayouts == Σcontributions: no chips minted or burned (conservation).
        assertEq(payouts[0] + payouts[1], pot, "Sigma conserved (pot el-degistirdi)");
    }

    // ===================================================================
    // C-02-11b — CONSUMER MAPPING: prove ShowdownInvoker._buildShowdownInputs
    //            translates a FORFEITED owner-share flag into folded[i]=true
    //            (the strategic-veto fix, ShowdownInvoker L157-168), using a
    //            harness that exposes the internal builder.
    //
    // Crucially this is a real owner-share-forfeit lifecycle (arm → warp →
    // expireOwnerShare on the live DecryptSystem), and the forfeited seat
    // returns BEFORE _recoverHole (L167 continue), so NO valid ZK decrypt is
    // needed — the mapping branch is exercised in isolation. seat1 is folded
    // at TABLE level (not forfeit) to confirm the two fold sources are
    // independent: seat0's folded MUST come from the forfeit flag.
    // ===================================================================
    function test_buildShowdownInputs_forfeitFlagForcesFold() public {
        ShowdownInvokerHarness harness = new ShowdownInvokerHarness(
            address(deals), address(decrypts), address(tables),
            address(showdownSys), address(cardLookup)
        );

        _driveToShowdown();

        // Fold seat1 at the table level (an independent fold source). The test
        // contract is an authorized system (setUp), so it may set seat flags.
        tables.setSeatFlag(TABLE_ID, 1, TableSystem.SeatFlag.Folded, true);

        // Forfeit seat0's owner share (hole cardIdx 0) via the real lifecycle.
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);
        decrypts.expireOwnerShare(TABLE_ID, 0);
        assertTrue(decrypts.ownerShareForfeited(TABLE_ID, 0), "seat0 owner share forfeited");
        // seat0 is NOT folded at the table level — its fold can ONLY come from
        // the forfeit flag, isolating the L159-168 branch under test.
        assertFalse(tables.getSeat(TABLE_ID, 0).folded, "seat0 not table-folded");

        (, , bool[] memory folded) = harness.buildShowdownInputs(TABLE_ID);

        // seat0 folded SOLELY because its owner share was forfeited
        // (ShowdownInvoker L163 `folded[i]=true`).
        assertTrue(folded[0], "seat0 force-folded by forfeit flag");
        // seat1 folded via the independent table-level fold (L146).
        assertTrue(folded[1], "seat1 folded at table level");
    }

    // ===================================================================
    // B2 (derin audit 2026-06-04, Codex-confirmed BLOCKER) — ALL-owner-share-
    //     forfeit showdown rescue. Heads-up final, BOTH seats withhold their
    //     hole-card owner share (double crash / mutual peer-grief: A arms B,
    //     B arms A, both expire). Every showdown seat is force-folded →
    //     ShowdownSystem.resolveSidePots would revert AllPlayersFolded →
    //     invokeShowdown could NEVER succeed and the table bricks in Showdown
    //     forever (prize pool locks, TournamentFinalized never fires). The fix
    //     routes invokeShowdown to a NO-FAULT void (refund every seat its own
    //     contribution, chip-conserving — no pool burn, no zero-survivor
    //     terminal) so the hand reaches Complete and the tournament can still
    //     finalize. The single-forfeit deterrent (C-02) is untouched: one
    //     honest revealer keeps a seat active and the normal pot resolution
    //     runs (covered by C-02-11a/b above).
    // ===================================================================
    function test_B2_allOwnerShareForfeit_invokeShowdownVoidsNoFault() public {
        _driveToShowdown();
        // invoker authorized in setUp (it drives voidHand/markSettled/endHand —
        // the same modifier it already uses in production).

        TableSystem.Seat memory s0 = tables.getSeat(TABLE_ID, 0);
        TableSystem.Seat memory s1 = tables.getSeat(TABLE_ID, 1);
        uint256 c0 = s0.handContribution;
        uint256 c1 = s1.handContribution;
        uint256 chips0Before = s0.chips;
        uint256 chips1Before = s1.chips;
        assertGt(c0 + c1, 0, "there is a pot to conserve");

        // BOTH seats forfeit their owner share. Deal layout (N=2): card i is the
        // FIRST hole of slot i — cardIdx 0 = seat0, cardIdx 1 = seat1.
        decrypts.armOwnerShareDeadline(TABLE_ID, 0);
        decrypts.armOwnerShareDeadline(TABLE_ID, 1);
        vm.warp(block.timestamp + decrypts.OWNER_SHARE_TIMEOUT_BASE() + 1);
        decrypts.expireOwnerShare(TABLE_ID, 0);
        decrypts.expireOwnerShare(TABLE_ID, 1);
        assertTrue(decrypts.ownerShareForfeited(TABLE_ID, 0), "seat0 owner share forfeited");
        assertTrue(decrypts.ownerShareForfeited(TABLE_ID, 1), "seat1 owner share forfeited");

        // Pre-fix: invokeShowdown → resolveSidePots(all folded) → AllPlayersFolded
        // (brick). Post-fix: no-fault void rescue — must NOT revert.
        vm.recordLogs();
        invoker.invokeShowdown(TABLE_ID);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Table reached Complete (not bricked in Showdown), settled Voided.
        TableSystem.Table memory t = tables.getTable(TABLE_ID);
        assertEq(uint256(t.phase), uint256(TableSystem.Phase.Complete), "Complete, not bricked");
        assertEq(t.currentActor, type(uint8).max, "currentActor cleared");
        assertEq(
            uint256(tables.handSettlement(TABLE_ID)),
            uint256(TableSystem.HandSettlement.Voided),
            "hand settled Voided (no-fault rescue)"
        );

        // Each seat refunded its OWN contribution (chip-conserving, no burn).
        assertEq(tables.getSeat(TABLE_ID, 0).chips, chips0Before + c0, "seat0 refunded own contribution");
        assertEq(tables.getSeat(TABLE_ID, 1).chips, chips1Before + c1, "seat1 refunded own contribution");
        assertEq(
            tables.getSeat(TABLE_ID, 0).chips + tables.getSeat(TABLE_ID, 1).chips,
            (chips0Before + c0) + (chips1Before + c1),
            "Sigma chips conserved across the rescue"
        );

        // A HandVoided event fired (the rescue path), proving no pot resolution.
        bool sawVoided;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == keccak256("HandVoided(bytes32,uint64,address,string,uint256)")) {
                sawVoided = true;
            }
        }
        assertTrue(sawVoided, "HandVoided emitted (rescue path taken)");
    }
}

/// @dev Test-only harness exposing ShowdownInvoker's internal
///      `_buildShowdownInputs` so the forfeit-flag → folded mapping
///      (L157-168) can be asserted directly without driving the full ZK
///      `invokeShowdown` recovery (which needs distinct valid decrypts).
contract ShowdownInvokerHarness is ShowdownInvoker {
    constructor(
        address dealSystem_,
        address decryptSystem_,
        address tableSystem_,
        address showdownSystem_,
        address cardLookup_
    )
        ShowdownInvoker(dealSystem_, decryptSystem_, tableSystem_, showdownSystem_, cardLookup_)
    {}

    function buildShowdownInputs(bytes32 tableId)
        external
        view
        returns (uint8[2][] memory holeCards, uint256[] memory contributions, bool[] memory folded)
    {
        uint8[] memory roster = dealSystem.handRoster(tableId);
        return _buildShowdownInputs(tableId, roster, uint8(roster.length));
    }
}
