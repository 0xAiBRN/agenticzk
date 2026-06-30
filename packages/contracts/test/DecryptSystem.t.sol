// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {MockShuffleVerifiers} from "./mocks/MockShuffleVerifiers.sol";
import {DecryptVerifier} from "../src/verifiers/DecryptVerifier.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @title DecryptSystemTest - partial-decryption integration on N=52 deck.
/// @dev Calldata loaded at setUp from
///      `../circuits/build/shuffle_encrypt_n52_calldata.json` (Stage 2c verifier
///      + 418-signal layout) for the N=52 deck state, and from
///      `../circuits/build/elgamal_decrypt_n52_calldata.json` (single-agent
///      decrypt share for slot 0 of the post-shuffle deck — same generator
///      seed as the shuffle vector so deck-state c1 matches the proof's
///      bound c1 exactly).
///
///      B3.7.A — DecryptSystem now derives threshold + hole-owner from
///      TableSystem.occupiedSeats (Texas Hold'em deal layout). To exercise
///      the legacy "single-agent reveals" happy path we set up a 2-seat
///      table — for a hole card (cardIdx 0), threshold = N-1 = 1, so a
///      single non-owner share triggers RevealReady, matching the original
///      M2-era contract's setRequiredShares(1) behavior.
contract DecryptSystemTest is Test {
    DealSystem internal deals;
    DecryptSystem internal decrypts;
    TableSystem internal tables;
    MockShuffleVerifiers internal shuffleVerifier;
    DecryptVerifier internal decryptVerifier;

    bytes32 constant TABLE_ID = keccak256("decrypt-test-table");
    uint8 constant TARGET_CARD = 0; // hole card for seat 0 in a 2-seat table.

    // BabyJubJub Base8 generator — used to construct two valid session pks
    // summing to PK (MS-4 G12 satisfaction).
    uint256 internal constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 internal constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;

    address internal player0;
    address internal player1;

    // ---- shuffle_encrypt N=52 ----
    uint256[2] internal SH_PA;
    uint256[2][2] internal SH_PB;
    uint256[2] internal SH_PC;
    uint256[418] internal SH_PUB;

    uint256[2] internal PK;
    uint256[2][52] internal INPUT_C1;
    uint256[2][52] internal INPUT_C2;
    uint256[2][52] internal OUTPUT_C1;
    uint256[2][52] internal OUTPUT_C2;

    // ---- elgamal_decrypt N=52 (multi-agent fixture, MS-4 B) ----
    // Public signal layout (6): pk[2] + c1[2] + d[2].
    // Two per-agent calldata files split the legacy single-agent fixture by
    // (sk_total = sk_0 + sk_1) with sk_0=1 / sk_1=sk_total-1; the resulting
    // pk_0 + pk_1 = PK and d_0 + d_1 = sk_total·c1 — see
    // packages/circuits/scripts/gen-multi-agent-decrypt-input.mjs.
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

    function setUp() public virtual {
        // ZK Shuffle Gas — DealSystem wires four commitment-circuit verifiers.
        // This decrypt suite only needs the shuffle chain to REACH completion
        // (so the decrypt gate opens) — real shuffle proofs are irrelevant, so
        // one configurable mock serves all four slots.
        shuffleVerifier = new MockShuffleVerifiers();
        decryptVerifier = new DecryptVerifier();
        tables = new TableSystem(address(0), address(0), 0);
        deals = new DealSystem(
            address(shuffleVerifier), address(shuffleVerifier), address(shuffleVerifier),
            address(shuffleVerifier), address(tables), address(0)
        );
        decrypts = new DecryptSystem(address(deals), address(decryptVerifier), address(tables), address(0));

        // 2-seat table → hole-card threshold N-1 = 1 (matches original happy path).
        tables.createTable(TABLE_ID, 2, 10, 20, 200, 1000);
        // F-01 — test contract acts as an authorized system (drives startHand /
        // markSettled / endHand via the _phaseToComplete helper).
        tables.authorizeSystem(TABLE_ID, address(this));
        // Bug C fix (2026-06-29) — DealSystem must be authorized so initDeal's
        // internal markHandSealed call succeeds (production setup authorizes ×6).
        tables.authorizeSystem(TABLE_ID, address(deals));
        player0 = makeAddr("player0");
        player1 = makeAddr("player1");
        vm.prank(player0);
        tables.joinTable(TABLE_ID, 0, bytes32(0), 500);
        vm.prank(player1);
        tables.joinTable(TABLE_ID, 1, bytes32(0), 500);

        // ---- load shuffle calldata ----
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

        // ---- load multi-agent decrypt calldata (MS-4 B) ----
        _loadAgentCalldata(
            "../circuits/build/elgamal_decrypt_n52_agent0_calldata.json",
            AGENT0_PK, AGENT0_D, AGENT0_PA, AGENT0_PB, AGENT0_PC
        );
        _loadAgentCalldata(
            "../circuits/build/elgamal_decrypt_n52_agent1_calldata.json",
            AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );

        // MS-4 G12 — publish two session pks summing to PK before initDeal.
        // The fixture splits sk_total = 1 + (sk_total - 1), so:
        //   player0 publishes pk_0 = G        = AGENT0_PK
        //   player1 publishes pk_1 = PK - G   = AGENT1_PK
        SessionPkPoP.publish(vm, deals, TABLE_ID, player0, 1);
        SessionPkPoP.publish(vm, deals, TABLE_ID, player1, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);

        // Seed deal, then run the full ZK Shuffle Gas commitment chain so the
        // deck reaches `shuffleRound == handRoster.length` — DecryptSystem's
        // shuffle-complete gate. A 2-seat roster runs first→last; the mock
        // verifier accepts any proof, so the commitment values are arbitrary
        // and `submitShuffleLast` writes OUTPUT_C1/C2 — the deck the decrypt
        // fixtures are bound to — into storage as the verifier-bound deck_N.
        // MS-4 K1 — round 0 = roster[0] = player0, round 1 = roster[1] = player1.
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
        vm.prank(player0);
        deals.submitShuffleFirst(TABLE_ID, uint256(1), OUTPUT_C1, OUTPUT_C2, SH_PA, SH_PB, SH_PC);
        vm.prank(player1);
        deals.submitShuffleLast(TABLE_ID, uint256(1), OUTPUT_C1, OUTPUT_C2, SH_PA, SH_PB, SH_PC);
    }

    /// @dev MS-4 B fixture loader — parse one per-agent calldata.json into the
    ///      caller-supplied storage arrays.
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

    /// @dev MS-4 B helper — non-hole-owner share submission for hole 0
    ///      (player1 is non-owner of cardIdx 0). Used by every "happy path"
    ///      test below; binding now requires sender == player1.
    function _submitAgent1Share(uint8 cardIdx) internal {
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, cardIdx, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    // ---------------- happy path ----------------

    function test_submitShare_validAccepted_andRevealFires() public {
        // 2-seat table → hole-card threshold = N-1 = 1 → single share reveals.
        // player1 is not the hole-card-0 owner → allowed.
        vm.recordLogs();
        _submitAgent1Share(TARGET_CARD);

        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 1, "count = 1 after submit");
        assertTrue(decrypts.revealed(TABLE_ID, TARGET_CARD), "reveal flag set");
        (uint256 x, uint256 y) = decrypts.getShare(TABLE_ID, TARGET_CARD, player1);
        assertEq(x, AGENT1_D[0], "stored share.x");
        assertEq(y, AGENT1_D[1], "stored share.y");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 revealTopic = keccak256("RevealReady(bytes32,uint8,uint256,uint256)");
        bool sawReveal;
        for (uint i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == revealTopic) { sawReveal = true; break; }
        }
        assertTrue(sawReveal, "RevealReady must emit when threshold hit");
    }

    function test_submitBatch_singleShareAccepted_andRevealFires() public {
        uint8[] memory cardIdxs = new uint8[](1);
        cardIdxs[0] = TARGET_CARD;
        uint256[2][] memory ds = new uint256[2][](1);
        ds[0][0] = AGENT1_D[0];
        ds[0][1] = AGENT1_D[1];
        uint256[2][] memory pas = new uint256[2][](1);
        pas[0][0] = AGENT1_PA[0];
        pas[0][1] = AGENT1_PA[1];
        uint256[2][2][] memory pbs = new uint256[2][2][](1);
        pbs[0][0][0] = AGENT1_PB[0][0];
        pbs[0][0][1] = AGENT1_PB[0][1];
        pbs[0][1][0] = AGENT1_PB[1][0];
        pbs[0][1][1] = AGENT1_PB[1][1];
        uint256[2][] memory pcs = new uint256[2][](1);
        pcs[0][0] = AGENT1_PC[0];
        pcs[0][1] = AGENT1_PC[1];

        vm.prank(player1);
        decrypts.submitPartialDecryptShares(TABLE_ID, cardIdxs, AGENT1_PK, ds, pas, pbs, pcs);

        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 1, "count = 1 after batch");
        assertTrue(decrypts.revealed(TABLE_ID, TARGET_CARD), "batch reveal flag set");
        (uint256 x, uint256 y) = decrypts.getShare(TABLE_ID, TARGET_CARD, player1);
        assertEq(x, AGENT1_D[0], "stored batch share.x");
        assertEq(y, AGENT1_D[1], "stored batch share.y");
    }

    function test_submitBatch_lengthMismatch_reverts() public {
        uint8[] memory cardIdxs = new uint8[](1);
        cardIdxs[0] = TARGET_CARD;
        uint256[2][] memory empty2;
        uint256[2][2][] memory empty22;

        vm.prank(player1);
        vm.expectRevert(DecryptSystem.DecryptBatchLengthMismatch.selector);
        decrypts.submitPartialDecryptShares(TABLE_ID, cardIdxs, AGENT1_PK, empty2, empty2, empty22, empty2);
    }

    function test_submitBatch_emptyCardIdxs_reverts() public {
        uint8[] memory cardIdxs;
        uint256[2][] memory empty2;
        uint256[2][2][] memory empty22;

        vm.prank(player1);
        vm.expectRevert(DecryptSystem.EmptyDecryptBatch.selector);
        decrypts.submitPartialDecryptShares(TABLE_ID, cardIdxs, AGENT1_PK, empty2, empty2, empty22, empty2);
    }

    function test_submitBatch_duplicateCardIdxInBatch_reverts() public {
        // Same cardIdx twice in one batch: first inner call records the share,
        // second hits DuplicateContributor (same msg.sender for same card/epoch).
        // Whole tx reverts → atomic, neither share is stored.
        uint8[] memory cardIdxs = new uint8[](2);
        cardIdxs[0] = TARGET_CARD;
        cardIdxs[1] = TARGET_CARD;

        uint256[2][] memory ds  = new uint256[2][](2);
        ds[0][0] = AGENT1_D[0]; ds[0][1] = AGENT1_D[1];
        ds[1][0] = AGENT1_D[0]; ds[1][1] = AGENT1_D[1];

        uint256[2][] memory pas = new uint256[2][](2);
        pas[0][0] = AGENT1_PA[0]; pas[0][1] = AGENT1_PA[1];
        pas[1][0] = AGENT1_PA[0]; pas[1][1] = AGENT1_PA[1];

        uint256[2][2][] memory pbs = new uint256[2][2][](2);
        pbs[0][0][0] = AGENT1_PB[0][0]; pbs[0][0][1] = AGENT1_PB[0][1];
        pbs[0][1][0] = AGENT1_PB[1][0]; pbs[0][1][1] = AGENT1_PB[1][1];
        pbs[1][0][0] = AGENT1_PB[0][0]; pbs[1][0][1] = AGENT1_PB[0][1];
        pbs[1][1][0] = AGENT1_PB[1][0]; pbs[1][1][1] = AGENT1_PB[1][1];

        uint256[2][] memory pcs = new uint256[2][](2);
        pcs[0][0] = AGENT1_PC[0]; pcs[0][1] = AGENT1_PC[1];
        pcs[1][0] = AGENT1_PC[0]; pcs[1][1] = AGENT1_PC[1];

        vm.prank(player1);
        vm.expectRevert(DecryptSystem.AlreadyRevealed.selector);
        decrypts.submitPartialDecryptShares(TABLE_ID, cardIdxs, AGENT1_PK, ds, pas, pbs, pcs);

        // Atomicity check: neither share landed.
        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 0, "no shares stored after revert");
        assertFalse(decrypts.revealed(TABLE_ID, TARGET_CARD), "not revealed after revert");
    }

    function test_submitBatch_outOfRangeCard_revertsAtomically() public {
        // First entry is valid (TARGET_CARD), second is out-of-range. The
        // inner _submitPartialDecryptShareAtEpoch loop must revert on the
        // second iteration and roll back the first entry's storage write.
        uint8[] memory cardIdxs = new uint8[](2);
        cardIdxs[0] = TARGET_CARD;
        cardIdxs[1] = 200; // out of range

        uint256[2][] memory ds  = new uint256[2][](2);
        ds[0][0] = AGENT1_D[0]; ds[0][1] = AGENT1_D[1];
        ds[1][0] = AGENT1_D[0]; ds[1][1] = AGENT1_D[1];

        uint256[2][] memory pas = new uint256[2][](2);
        pas[0][0] = AGENT1_PA[0]; pas[0][1] = AGENT1_PA[1];
        pas[1][0] = AGENT1_PA[0]; pas[1][1] = AGENT1_PA[1];

        uint256[2][2][] memory pbs = new uint256[2][2][](2);
        pbs[0][0][0] = AGENT1_PB[0][0]; pbs[0][0][1] = AGENT1_PB[0][1];
        pbs[0][1][0] = AGENT1_PB[1][0]; pbs[0][1][1] = AGENT1_PB[1][1];
        pbs[1][0][0] = AGENT1_PB[0][0]; pbs[1][0][1] = AGENT1_PB[0][1];
        pbs[1][1][0] = AGENT1_PB[1][0]; pbs[1][1][1] = AGENT1_PB[1][1];

        uint256[2][] memory pcs = new uint256[2][](2);
        pcs[0][0] = AGENT1_PC[0]; pcs[0][1] = AGENT1_PC[1];
        pcs[1][0] = AGENT1_PC[0]; pcs[1][1] = AGENT1_PC[1];

        vm.prank(player1);
        vm.expectRevert(DecryptSystem.InvalidCard.selector);
        decrypts.submitPartialDecryptShares(TABLE_ID, cardIdxs, AGENT1_PK, ds, pas, pbs, pcs);

        // Atomicity check: the valid first card was rolled back too.
        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 0, "first share rolled back");
        assertFalse(decrypts.revealed(TABLE_ID, TARGET_CARD), "first card not revealed");
    }

    // ---------------- negative ----------------

    function test_submit_beforeInit_reverts() public {
        bytes32 freshTable = keccak256("fresh");
        vm.expectRevert(DecryptSystem.DealNotInitialized.selector);
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            freshTable, TARGET_CARD, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    function test_submit_cardOutOfRange_reverts() public {
        vm.expectRevert(DecryptSystem.InvalidCard.selector);
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, 52, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    function test_submit_mutatedProof_reverts() public {
        uint256[2] memory badA = [AGENT1_PA[0] ^ 1, AGENT1_PA[1]];
        vm.expectRevert(DecryptSystem.InvalidProof.selector);
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, TARGET_CARD, AGENT1_PK, AGENT1_D, badA, AGENT1_PB, AGENT1_PC
        );
    }

    function test_submit_mutatedShare_reverts() public {
        // Audit-2026-05-14 P0-2 — XOR-mutated share lands off the BabyJubJub
        // curve with overwhelming probability, so the new OffCurveShare guard
        // fires before the verifier. Both rejections satisfy the original
        // intent ("mutated share must be rejected"); we assert the stronger
        // early reject (defense-in-depth — no SNARK work spent).
        uint256[2] memory badD = [AGENT1_D[0] ^ 1, AGENT1_D[1]];
        vm.expectRevert(DecryptSystem.OffCurveShare.selector);
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, TARGET_CARD, AGENT1_PK, badD, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    function test_submit_wrongCardIndex_reverts() public {
        // Proof is bound to card 0's c1; submitting under card 2 (also a hole
        // card; cardIdx % 2 = 0 → owner = player0, so player1 is non-owner)
        // would feed a different c1 from DealSystem → public signal mismatch
        // → InvalidProof.
        vm.expectRevert(DecryptSystem.InvalidProof.selector);
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, 2, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    function test_submit_twiceBySameContributor_reverts() public {
        // 2-seat hole threshold = 1 → first submit reveals → second reverts on
        // AlreadyRevealed. AlreadyRevealed checks first in the contract, which
        // is the expected guard.
        _submitAgent1Share(TARGET_CARD);
        vm.expectRevert(DecryptSystem.AlreadyRevealed.selector);
        _submitAgent1Share(TARGET_CARD);
    }

    function test_submit_afterReveal_reverts() public {
        _submitAgent1Share(TARGET_CARD);
        // A second contributor tries after the card is already revealed.
        // player0 is the hole owner — AlreadyRevealed fires before
        // HoleOwnerCannotSubmit because revealed-check sits earlier.
        vm.prank(player0);
        vm.expectRevert(DecryptSystem.AlreadyRevealed.selector);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, TARGET_CARD, AGENT0_PK, AGENT0_D, AGENT0_PA, AGENT0_PB, AGENT0_PC
        );
    }

    // ---------------- B3.7.A: hole-owner block + per-card threshold ----------------

    function test_submit_byHoleOwner_reverts() public {
        // cardIdx 0 → hole owner = roster[0] = seat 0 = player0. Privacy invariant:
        // owner cannot publish their own share on-chain. player0 submits with
        // their own session pk (AGENT0_*) so the binding check passes and the
        // hole-owner guard is the one that fires.
        vm.prank(player0);
        vm.expectRevert(DecryptSystem.HoleOwnerCannotSubmit.selector);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, TARGET_CARD, AGENT0_PK, AGENT0_D, AGENT0_PA, AGENT0_PB, AGENT0_PC
        );
    }

    function test_submit_burnCard_reverts() public {
        // 2-seat → 2N=4, cardIdx 4 is the pre-flop burn → no threshold defined.
        vm.expectRevert(DecryptSystem.CardNotDecryptable.selector);
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, 4, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    function test_requiredSharesFor_layoutMatchesTexasHoldem() public view {
        // 2-seat → 2N=4. Hole 0..3 → threshold 1, burn 4 → 0, flop 5..7 → 2,
        // burn 8 → 0, turn 9 → 2, burn 10 → 0, river 11 → 2, unused 12+ → 0.
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 0), 1, "hole 0");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 1), 1, "hole 1");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 2), 1, "hole 2");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 3), 1, "hole 3");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 4), 0, "burn pre-flop");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 5), 2, "flop 1");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 6), 2, "flop 2");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 7), 2, "flop 3");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 8), 0, "burn pre-turn");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 9), 2, "turn");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 10), 0, "burn pre-river");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 11), 2, "river");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 12), 0, "unused");
        assertEq(decrypts.requiredSharesFor(TABLE_ID, 51), 0, "unused tail");
    }

    function test_holeOwnerOf_mapsCardIdxToSeatPlayer() public view {
        // 2-seat roster = [seat 0, seat 1]. cardIdx % 2 picks the seat slot.
        assertEq(decrypts.holeOwnerOf(TABLE_ID, 0), player0, "hole 0 -> seat 0");
        assertEq(decrypts.holeOwnerOf(TABLE_ID, 1), player1, "hole 1 -> seat 1");
        assertEq(decrypts.holeOwnerOf(TABLE_ID, 2), player0, "hole 2 -> seat 0 (round 2)");
        assertEq(decrypts.holeOwnerOf(TABLE_ID, 3), player1, "hole 3 -> seat 1 (round 2)");
        assertEq(decrypts.holeOwnerOf(TABLE_ID, 4), address(0), "burn -> no owner");
        assertEq(decrypts.holeOwnerOf(TABLE_ID, 5), address(0), "community -> no owner");
    }

    function test_cardRoleOf_classifiesAllSlots() public view {
        assertEq(uint8(decrypts.cardRoleOf(TABLE_ID, 0)),  uint8(DecryptSystem.CardRole.Hole),      "hole");
        assertEq(uint8(decrypts.cardRoleOf(TABLE_ID, 4)),  uint8(DecryptSystem.CardRole.Burn),      "burn");
        assertEq(uint8(decrypts.cardRoleOf(TABLE_ID, 5)),  uint8(DecryptSystem.CardRole.Community), "flop");
        assertEq(uint8(decrypts.cardRoleOf(TABLE_ID, 9)),  uint8(DecryptSystem.CardRole.Community), "turn");
        assertEq(uint8(decrypts.cardRoleOf(TABLE_ID, 11)), uint8(DecryptSystem.CardRole.Community), "river");
        assertEq(uint8(decrypts.cardRoleOf(TABLE_ID, 12)), uint8(DecryptSystem.CardRole.Unused),    "unused");
    }

    // ---------------- gas profile ----------------

    function test_gasProfile_submitShare() public {
        uint256 g = gasleft();
        _submitAgent1Share(TARGET_CARD);
        emit log_named_uint("DecryptSystem.submitPartialDecryptShare gas", g - gasleft());
    }

    // ---------------- B3.7.F-1: multi-hand reset ----------------

    /// @dev Cycle the test table through startHand → endHand so its phase
    ///      becomes Complete (the natural state where reset is allowed).
    function _phaseToComplete() internal {
        tables.startHand(TABLE_ID);
        tables.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(TABLE_ID);
    }

    function test_resetForNextHand_clearsSharesAndRevealedFlag() public {
        // Submit one share + verify reveal triggers (threshold = 1 for N=2 hole).
        _submitAgent1Share(TARGET_CARD);
        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 1, "submitted");
        assertTrue(decrypts.revealed(TABLE_ID, TARGET_CARD), "revealed flag pre-reset");

        _phaseToComplete();
        decrypts.resetForNextHand(TABLE_ID);

        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 0, "shareCount cleared");
        assertFalse(decrypts.revealed(TABLE_ID, TARGET_CARD), "revealed flag cleared");
        (uint256 x, uint256 y) = decrypts.getShare(TABLE_ID, TARGET_CARD, player1);
        assertEq(x, 0, "share.x cleared");
        assertEq(y, 0, "share.y cleared");
    }

    function test_resetForNextHand_allowsReSubmitAfterReset() public {
        _submitAgent1Share(TARGET_CARD);
        _phaseToComplete();
        decrypts.resetForNextHand(TABLE_ID);

        // Same contributor + same card must be re-submittable (otherwise multi-hand
        // is broken — DuplicateContributor would block hand 2). The proof binds to
        // c1 which is unchanged here (we have not yet re-initDeal'd), so the same
        // calldata works for this assertion.
        _submitAgent1Share(TARGET_CARD);
        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 1, "fresh count after reset");
        assertTrue(decrypts.revealed(TABLE_ID, TARGET_CARD), "reveal triggered again");
    }

    function test_resetForNextHand_phaseNotComplete_reverts() public {
        // setUp leaves the table in WaitingForPlayers — guard must reject.
        vm.expectRevert(DecryptSystem.ResetNotAllowedYet.selector);
        decrypts.resetForNextHand(TABLE_ID);
    }

    function test_resetForNextHand_unauthorized_reverts() public {
        _phaseToComplete();
        address stranger = makeAddr("decrypt-reset-stranger");
        vm.prank(stranger);
        vm.expectRevert(DecryptSystem.NotAuthorized.selector);
        decrypts.resetForNextHand(TABLE_ID);
    }

    function test_resetForNextHand_idempotent() public {
        _phaseToComplete();
        decrypts.resetForNextHand(TABLE_ID);
        // Second call on already-clean table is a no-op (no revert).
        decrypts.resetForNextHand(TABLE_ID);
        assertEq(decrypts.shareCount(TABLE_ID, TARGET_CARD), 0, "still clean");
    }

    // ---------------- MS-4 B: replay protection ----------------

    /// @notice Cross-sender replay — player0 (hole-card-0 owner candidate, but
    ///         here we pretend they're a non-owner trying to forward player1's
    ///         valid (pk_1, d_1, proof_1) tuple). The binding check rejects
    ///         before the hole-owner guard or the ZK verifier even runs.
    function test_replayAcrossSender_reverts_MS4_B() public {
        // player0 forwards AGENT1_*'s tuple under their own sender. Without the
        // binding, the proof would verify (it's a valid DLEQ for pk_1) and the
        // share would be stored under player0 — corrupting Σd_i with a duplicate.
        vm.prank(player0);
        vm.expectRevert(DecryptSystem.ContributorPkMismatch.selector);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, TARGET_CARD, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    /// @notice Unseated address tries to submit any share — `sessionPkOf`
    ///         returns (0, 0) because they never published. Random EOA cannot
    ///         pollute share state.
    function test_unseatedSenderCannotSubmit_reverts_MS4_B() public {
        address stranger = makeAddr("decrypt-replay-stranger");
        vm.prank(stranger);
        vm.expectRevert(DecryptSystem.SessionPkNotPublished.selector);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, TARGET_CARD, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
    }

    /// @notice Sanity — sessionPkOf wiring: DealSystem returns the pk that
    ///         publishSessionPk wrote, and (0, 0) for non-publishers.
    function test_sessionPkOf_returnsPublishedPk_MS4_B() public view {
        (uint256 x0, uint256 y0) = deals.sessionPkOf(TABLE_ID, player0);
        assertEq(x0, AGENT0_PK[0], "p0 pkX");
        assertEq(y0, AGENT0_PK[1], "p0 pkY");
        (uint256 x1, uint256 y1) = deals.sessionPkOf(TABLE_ID, player1);
        assertEq(x1, AGENT1_PK[0], "p1 pkX");
        assertEq(y1, AGENT1_PK[1], "p1 pkY");
        (uint256 sx, uint256 sy) = deals.sessionPkOf(TABLE_ID, address(0xDEADBEEF));
        assertEq(sx, 0, "stranger pkX zero");
        assertEq(sy, 0, "stranger pkY zero");
    }

    // submitOwnerShareForShowdown also calls _enforceContributorPkBinding —
    // the same helper exercised above. A standalone test would need a full
    // Phase=Showdown bootstrap (out of scope for this fixture); the binding
    // logic is identical, so it's covered by transitive equivalence.
}
