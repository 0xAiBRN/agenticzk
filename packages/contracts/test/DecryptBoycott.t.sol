// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test, stdStorage, StdStorage} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {MockShuffleVerifiers} from "./mocks/MockShuffleVerifiers.sol";
import {DecryptVerifier} from "../src/verifiers/DecryptVerifier.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @title DecryptBoycottTest — MS-1 G11 expireDecrypt + voidHand integration.
/// @notice Mirrors DecryptSystemTest's calldata bootstrap (so isInitialized()
///         is true and one valid share exists for cardIdx 0), then starts a
///         hand and authorizes DecryptSystem on the table so voidHand can run.
contract DecryptBoycottTest is Test {
    using stdStorage for StdStorage;
    DealSystem internal deals;
    DecryptSystem internal decrypts;
    TableSystem internal tables;
    MockShuffleVerifiers internal shuffleVerifier;
    DecryptVerifier internal decryptVerifier;

    bytes32 internal constant TABLE_ID = keccak256("decrypt-boycott-table");

    // BabyJubJub Base8 generator — used to construct two valid session pks
    // summing to PK (MS-4 G12 satisfaction).
    uint256 internal constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 internal constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;

    address internal player0;
    address internal player1;

    uint256[2] internal SH_PA;
    uint256[2][2] internal SH_PB;
    uint256[2] internal SH_PC;
    uint256[418] internal SH_PUB;

    uint256[2] internal PK;
    uint256[2][52] internal INPUT_C1;
    uint256[2][52] internal INPUT_C2;
    uint256[2][52] internal OUTPUT_C1;
    uint256[2][52] internal OUTPUT_C2;

    // ---- multi-agent decrypt fixture (MS-4 B) ----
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
        // ZK Shuffle Gas — DealSystem wires four commitment-circuit verifiers.
        // This boycott suite only needs the shuffle chain to reach completion;
        // one configurable mock serves all four slots.
        shuffleVerifier = new MockShuffleVerifiers();
        decryptVerifier = new DecryptVerifier();
        tables = new TableSystem(address(0), address(0), 0);
        // 2026-05-10 — High #7-B advancePhase guard. Bu fixture'da gerçek
        // BetSystem yok; round-complete view'ı her zaman true dönen stub bağla.
        tables.setBetSystem(address(new MockBetSystem()));
        deals = new DealSystem(
            address(shuffleVerifier), address(shuffleVerifier), address(shuffleVerifier),
            address(shuffleVerifier), address(tables), address(0)
        );
        decrypts = new DecryptSystem(address(deals), address(decryptVerifier), address(tables), address(0));

        tables.createTable(TABLE_ID, 2, 10, 20, 200, 1000);
        // Authorize DecryptSystem so it can call voidHand on this table.
        tables.authorizeSystem(TABLE_ID, address(decrypts));
        // F-01 — test contract acts as an authorized system (drives startHand
        // and advancePhase directly; replaces the removed admin-branch shortcut).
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

        // Load shuffle calldata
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

        // Load multi-agent decrypt calldata (MS-4 B).
        _loadAgentCalldata(
            "../circuits/build/elgamal_decrypt_n52_agent0_calldata.json",
            AGENT0_PK, AGENT0_D, AGENT0_PA, AGENT0_PB, AGENT0_PC
        );
        _loadAgentCalldata(
            "../circuits/build/elgamal_decrypt_n52_agent1_calldata.json",
            AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );

        // MS-4 G12 — publish two session pks summing to PK before initDeal.
        // Fixture splits sk_total = 1 + (sk_total - 1):
        //   player0 → pk_0 = G        (AGENT0_PK)
        //   player1 → pk_1 = PK - G   (AGENT1_PK)
        SessionPkPoP.publish(vm, deals, TABLE_ID, player0, 1);
        SessionPkPoP.publish(vm, deals, TABLE_ID, player1, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);

        // Seed deal, then run the full ZK Shuffle Gas commitment chain
        // (first→last for a 2-seat roster) so the deck reaches
        // `shuffleRound == handRoster.length` — DecryptSystem's shuffle-complete
        // gate. The mock verifier accepts any proof; `submitShuffleLast` writes
        // OUTPUT_C1/C2 into storage as the verifier-bound deck_N.
        // MS-4 K1 — round 0 = roster[0] = player0, round 1 = roster[1] = player1.
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
        vm.prank(player0);
        deals.submitShuffleFirst(TABLE_ID, uint256(1), OUTPUT_C1, OUTPUT_C2, SH_PA, SH_PB, SH_PC);
        vm.prank(player1);
        deals.submitShuffleLast(TABLE_ID, uint256(1), OUTPUT_C1, OUTPUT_C2, SH_PA, SH_PB, SH_PC);

        // Start a hand so voidHand has live state to abort.
        tables.startHand(TABLE_ID);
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

    // ---------------- armDecryptDeadline ----------------

    function test_armDecryptDeadline_setsView_andEmits() public {
        vm.recordLogs();
        decrypts.armDecryptDeadline(TABLE_ID, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint64 dl = decrypts.decryptDeadline(TABLE_ID, 0);
        assertEq(dl, uint64(block.timestamp) + decrypts.DECRYPT_TIMEOUT_BASE());

        bytes32 armedTopic = keccak256("DecryptDeadlineArmed(bytes32,uint8,address,uint64)");
        bool sawArmed;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == armedTopic) sawArmed = true;
        }
        assertTrue(sawArmed, "DecryptDeadlineArmed emitted");
    }

    function test_armDecryptDeadline_doubleArm_reverts() public {
        decrypts.armDecryptDeadline(TABLE_ID, 0);
        vm.expectRevert(DecryptSystem.DeadlineAlreadyArmed.selector);
        decrypts.armDecryptDeadline(TABLE_ID, 0);
    }

    function test_armDecryptDeadline_burnSlot_reverts() public {
        // 2-seat: 2N=4 → cardIdx 4 is the pre-flop burn.
        vm.expectRevert(DecryptSystem.CardNotDecryptable.selector);
        decrypts.armDecryptDeadline(TABLE_ID, 4);
    }

    function test_armDecryptDeadline_unusedSlot_reverts() public {
        // 2-seat: 2N+8 = 12 → first unused index.
        vm.expectRevert(DecryptSystem.CardNotDecryptable.selector);
        decrypts.armDecryptDeadline(TABLE_ID, 12);
    }

    function test_armDecryptDeadline_revealedCard_reverts() public {
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, 0, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
        vm.expectRevert(DecryptSystem.AlreadyRevealed.selector);
        decrypts.armDecryptDeadline(TABLE_ID, 0);
    }

    // ---------------- expireDecrypt ----------------

    function test_expireDecrypt_revertsIfNotArmed() public {
        vm.expectRevert(DecryptSystem.DeadlineNotArmed.selector);
        decrypts.expireDecrypt(TABLE_ID, 0);
    }

    function test_expireDecrypt_revertsBeforeDeadline() public {
        decrypts.armDecryptDeadline(TABLE_ID, 0);
        vm.expectRevert(DecryptSystem.DeadlineNotExpired.selector);
        decrypts.expireDecrypt(TABLE_ID, 0);
    }

    function test_expireDecrypt_revertsAfterReveal() public {
        decrypts.armDecryptDeadline(TABLE_ID, 0);
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, 0, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
        vm.warp(block.timestamp + decrypts.DECRYPT_TIMEOUT_BASE() + 1);
        vm.expectRevert(DecryptSystem.AlreadyRevealed.selector);
        decrypts.expireDecrypt(TABLE_ID, 0);
    }

    function test_expireDecrypt_voidsHandAndSlashesBoycotter() public {
        // Hole card 0 → owner = player0 (seat 0). Threshold = N-1 = 1.
        // No share submitted ⇒ player1 is the sole boycotter.
        decrypts.armDecryptDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.DECRYPT_TIMEOUT_BASE() + 1);

        TableSystem.Seat memory s0Before = tables.getSeat(TABLE_ID, 0);
        TableSystem.Seat memory s1Before = tables.getSeat(TABLE_ID, 1);

        vm.recordLogs();
        decrypts.expireDecrypt(TABLE_ID, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 boycottTopic    = keccak256("DecryptBoycott(bytes32,uint8,uint8,address)");
        bytes32 reputationTopic = keccak256("ReputationDelta(bytes32,uint8,int64,string)");
        bytes32 voidedTopic     = keccak256("HandVoided(bytes32,uint64,address,string,uint256)");
        uint256 boycottCount;
        uint256 reputationCount;
        bool sawVoided;
        for (uint256 i = 0; i < logs.length; i++) {
            bytes32 t0 = logs[i].topics[0];
            if (t0 == boycottTopic)    boycottCount++;
            if (t0 == reputationTopic) reputationCount++;
            if (t0 == voidedTopic)     sawVoided = true;
        }
        assertEq(boycottCount, 1, "exactly one boycotter (player1)");
        assertEq(reputationCount, 1, "one ReputationDelta");
        assertTrue(sawVoided, "HandVoided emitted");

        TableSystem.Seat memory s0After = tables.getSeat(TABLE_ID, 0);
        TableSystem.Seat memory s1After = tables.getSeat(TABLE_ID, 1);
        // F-02 — hole-card 0's boycotter is player1 (seat 1, the non-owner who
        // owed the decrypt share). player1 FORFEITS its BB contribution;
        // player0 (honest) gets its own SB back PLUS the forfeited BB as
        // compensation for the wrecked hand. player1 keeps its remaining stack
        // (first boycott = fold, not elimination).
        assertEq(
            s0After.chips,
            s0Before.chips + s0Before.handContribution + s1Before.handContribution,
            "p0 (honest) refunded + compensated by boycotter forfeit"
        );
        assertEq(s1After.chips, s1Before.chips, "p1 (boycotter) forfeited its contribution");
        assertEq(s0After.handContribution, 0);
        assertEq(s1After.handContribution, 0);

        TableSystem.Table memory tAfter = tables.getTable(TABLE_ID);
        assertEq(uint256(tAfter.phase), uint256(TableSystem.Phase.Complete));
        assertEq(decrypts.decryptDeadline(TABLE_ID, 0), 0, "deadline consumed");
    }

    function test_expireDecrypt_doubleCallReverts() public {
        decrypts.armDecryptDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.DECRYPT_TIMEOUT_BASE() + 1);
        decrypts.expireDecrypt(TABLE_ID, 0);
        vm.expectRevert(DecryptSystem.DeadlineNotArmed.selector);
        decrypts.expireDecrypt(TABLE_ID, 0);
    }

    function test_expireDecrypt_communityCard_bothSeatsBoycott() public {
        // 2-seat layout: cardIdx 5 = first flop community (2N+1 = 5).
        // Threshold = N = 2. No exempt owner.
        // C-02B (audit codextest2 2026-05-08) — community kart için
        // armDecryptDeadline en az Flop phase'ini bekler. Bu test setUp'ta
        // startHand çağırıyor (phase=Preflop); arm öncesi phase'i Flop'a
        // ilerletmek gerek (authorize-then-advance pattern).
        tables.advancePhase(TABLE_ID);
        decrypts.armDecryptDeadline(TABLE_ID, 5);
        vm.warp(block.timestamp + decrypts.DECRYPT_TIMEOUT_BASE() + 1);

        vm.recordLogs();
        decrypts.expireDecrypt(TABLE_ID, 5);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 boycottTopic = keccak256("DecryptBoycott(bytes32,uint8,uint8,address)");
        uint256 boycottCount;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == boycottTopic) boycottCount++;
        }
        assertEq(boycottCount, 2, "both seats slashed for community card");
    }

    // ---------------- MS-1 K5 slashing counter ----------------

    function test_consecutiveDecryptTimeouts_bumpsOnExpire_K5() public {
        // Hole card 0 owner = player0 (seat 0); player1 (seat 1) is the
        // boycotter candidate. Confirm the streak goes from 0 → 1.
        assertEq(decrypts.consecutiveDecryptTimeouts(TABLE_ID, 1), 0, "starts zero");

        decrypts.armDecryptDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.DECRYPT_TIMEOUT_BASE() + 1);
        decrypts.expireDecrypt(TABLE_ID, 0);

        assertEq(decrypts.consecutiveDecryptTimeouts(TABLE_ID, 1), 1, "bumped after one boycott");
    }

    function test_consecutiveDecryptTimeouts_resetsOnSubmit_K5() public {
        // Prime player1's streak to 2 directly (mid-tournament boycott).
        stdstore
            .target(address(decrypts))
            .sig("consecutiveDecryptTimeouts(bytes32,uint8)")
            .with_key(TABLE_ID)
            .with_key(uint8(1))
            .checked_write(uint256(2));
        assertEq(decrypts.consecutiveDecryptTimeouts(TABLE_ID, 1), 2, "primed");

        // player1 now submits a valid share for cardIdx 0 → streak resets.
        vm.prank(player1);
        decrypts.submitPartialDecryptShare(
            TABLE_ID, 0, AGENT1_PK, AGENT1_D, AGENT1_PA, AGENT1_PB, AGENT1_PC
        );
        assertEq(decrypts.consecutiveDecryptTimeouts(TABLE_ID, 1), 0, "reset after submit");
    }

    function test_slashedEvent_firesAtThreshold_decrypt_K5() public {
        // Prime to threshold-1 = 2.
        stdstore
            .target(address(decrypts))
            .sig("consecutiveDecryptTimeouts(bytes32,uint8)")
            .with_key(TABLE_ID)
            .with_key(uint8(1))
            .checked_write(uint256(2));

        decrypts.armDecryptDeadline(TABLE_ID, 0);
        vm.warp(block.timestamp + decrypts.DECRYPT_TIMEOUT_BASE() + 1);

        vm.recordLogs();
        decrypts.expireDecrypt(TABLE_ID, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 slashTopic = keccak256("Slashed(bytes32,uint8,uint8,string)");
        uint256 slashCount;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == slashTopic) slashCount++;
        }
        assertEq(slashCount, 1, "Slashed emitted at threshold");
        assertEq(decrypts.consecutiveDecryptTimeouts(TABLE_ID, 1), 3, "streak at 3");
    }
}
