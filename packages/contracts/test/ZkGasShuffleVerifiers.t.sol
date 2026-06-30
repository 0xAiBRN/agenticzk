// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ShuffleFirst52Verifier} from "../src/verifiers/ShuffleFirst52Verifier.sol";
import {ShuffleMid52Verifier} from "../src/verifiers/ShuffleMid52Verifier.sol";
import {ShuffleLast52Verifier} from "../src/verifiers/ShuffleLast52Verifier.sol";
import {DeckCommitVerifier} from "../src/verifiers/DeckCommitVerifier.sol";

/// @title ZkGasShuffleVerifiersTest
/// @notice ZK Shuffle Gas milestone (2026-05-21) — verify-gas + soundness for
///         the three commitment-public shuffle verifiers (Faz 2).
///
///         Milestone claim under test: the legacy single 418-public-signal
///         `ShuffleEncrypt52Verifier` costs ~3.9M gas to verify. Splitting the
///         shuffle into commitment-chained rounds:
///           - `shuffle_mid`   (4 public signals)   should verify ~240k
///           - `shuffle_first` (211 public signals) ~2M  (deck_0 anchor)
///           - `shuffle_last`  (211 public signals) ~2M  (deck_N anchor)
///         For an 8-player hand that is 2.07M + 6*0.24M + 2.07M ≈ 5.6M vs the
///         legacy 8*3.9M ≈ 31M — the measured numbers below are the milestone's
///         acceptance evidence (local half; Arc live measurement is Faz 5).
///
///         Proof fixtures are produced by `scripts/compile-shuffle-encrypt.sh`
///         and converted to JSON by `scripts/calldata-txt-to-json.mjs`. All
///         three fixtures prove the SAME deterministic test shuffle, so the
///         deck commitments line up across circuits (see test_commitmentChain).
contract ZkGasShuffleVerifiersTest is Test {
    ShuffleFirst52Verifier internal first;
    ShuffleMid52Verifier internal mid;
    ShuffleLast52Verifier internal last;

    uint256[2] internal firstPA;
    uint256[2][2] internal firstPB;
    uint256[2] internal firstPC;
    uint256[211] internal firstPUB;

    uint256[2] internal midPA;
    uint256[2][2] internal midPB;
    uint256[2] internal midPC;
    uint256[4] internal midPUB;

    uint256[2] internal lastPA;
    uint256[2][2] internal lastPB;
    uint256[2] internal lastPC;
    uint256[211] internal lastPUB;

    // deck_commit — the DA-fault adjudication verifier (209 public signals:
    // [out, c1[52], c2[52]]). Its fixture commits shuffle_first's OUTPUT deck.
    DeckCommitVerifier internal dc;
    uint256[2] internal dcPA;
    uint256[2][2] internal dcPB;
    uint256[2] internal dcPC;
    uint256[209] internal dcPUB;

    function setUp() public {
        // first/last verifiers are SSTORE2-refactored (EIP-170): the 212 IC
        // points live in an external SSTORE2 blob passed to the constructor.
        // mid (4 signals) stays raw — its bytecode is tiny.
        first = new ShuffleFirst52Verifier(vm.readFileBinary("data/shuffle_first52_ic.bin"));
        mid = new ShuffleMid52Verifier();
        last = new ShuffleLast52Verifier(vm.readFileBinary("data/shuffle_last52_ic.bin"));

        (firstPA, firstPB, firstPC) = _loadProof("../circuits/build/shuffle_first_n52_calldata.json");
        uint256[] memory fp = _loadPub("../circuits/build/shuffle_first_n52_calldata.json");
        require(fp.length == 211, "first pub len");
        for (uint256 i = 0; i < 211; i++) firstPUB[i] = fp[i];

        (midPA, midPB, midPC) = _loadProof("../circuits/build/shuffle_mid_n52_calldata.json");
        uint256[] memory mp = _loadPub("../circuits/build/shuffle_mid_n52_calldata.json");
        require(mp.length == 4, "mid pub len");
        for (uint256 i = 0; i < 4; i++) midPUB[i] = mp[i];

        (lastPA, lastPB, lastPC) = _loadProof("../circuits/build/shuffle_last_n52_calldata.json");
        uint256[] memory lp = _loadPub("../circuits/build/shuffle_last_n52_calldata.json");
        require(lp.length == 211, "last pub len");
        for (uint256 i = 0; i < 211; i++) lastPUB[i] = lp[i];

        // deck_commit verifier — SSTORE2-refactored (210 IC points).
        dc = new DeckCommitVerifier(vm.readFileBinary("data/deck_commit_ic.bin"));
        (dcPA, dcPB, dcPC) = _loadProof("../circuits/build/deck_commit_n52_calldata.json");
        uint256[] memory dp = _loadPub("../circuits/build/deck_commit_n52_calldata.json");
        require(dp.length == 209, "deck_commit pub len");
        for (uint256 i = 0; i < 209; i++) dcPUB[i] = dp[i];
    }

    function _loadProof(string memory path)
        internal
        view
        returns (uint256[2] memory pA, uint256[2][2] memory pB, uint256[2] memory pC)
    {
        string memory data = vm.readFile(path);
        uint256[] memory pa = vm.parseJsonUintArray(data, ".pA");
        pA[0] = pa[0];
        pA[1] = pa[1];
        uint256[] memory pb0 = vm.parseJsonUintArray(data, ".pB[0]");
        uint256[] memory pb1 = vm.parseJsonUintArray(data, ".pB[1]");
        pB[0][0] = pb0[0];
        pB[0][1] = pb0[1];
        pB[1][0] = pb1[0];
        pB[1][1] = pb1[1];
        uint256[] memory pc = vm.parseJsonUintArray(data, ".pC");
        pC[0] = pc[0];
        pC[1] = pc[1];
    }

    function _loadPub(string memory path) internal view returns (uint256[] memory) {
        return vm.parseJsonUintArray(vm.readFile(path), ".pubSignals");
    }

    // ----------------------------------------------------------------- valid

    function test_first_validProof() public view {
        assertTrue(first.verifyProof(firstPA, firstPB, firstPC, firstPUB), "first proof must verify");
    }

    function test_mid_validProof() public view {
        assertTrue(mid.verifyProof(midPA, midPB, midPC, midPUB), "mid proof must verify");
    }

    function test_last_validProof() public view {
        assertTrue(last.verifyProof(lastPA, lastPB, lastPC, lastPUB), "last proof must verify");
    }

    // ------------------------------------------------------------- soundness

    function test_first_mutatedOutputCommit_rejected() public view {
        uint256[211] memory bad = firstPUB;
        bad[0] = bad[0] ^ 1; // signal 0 = outputCommit
        assertFalse(first.verifyProof(firstPA, firstPB, firstPC, bad), "mutated outputCommit must fail");
    }

    function test_mid_mutatedInputCommit_rejected() public view {
        uint256[4] memory bad = midPUB;
        bad[0] = bad[0] ^ 1; // signal 0 = inputCommit
        assertFalse(mid.verifyProof(midPA, midPB, midPC, bad), "mutated inputCommit must fail");
    }

    function test_mid_mutatedOutputCommit_rejected() public view {
        uint256[4] memory bad = midPUB;
        bad[1] = bad[1] ^ 1; // signal 1 = outputCommit
        assertFalse(mid.verifyProof(midPA, midPB, midPC, bad), "mutated outputCommit must fail");
    }

    function test_last_mutatedInputCommit_rejected() public view {
        uint256[211] memory bad = lastPUB;
        bad[0] = bad[0] ^ 1; // signal 0 = inputCommit
        assertFalse(last.verifyProof(lastPA, lastPB, lastPC, bad), "mutated inputCommit must fail");
    }

    function test_first_mutatedProof_rejected() public view {
        uint256[2] memory bad = [firstPA[0] ^ 1, firstPA[1]];
        assertFalse(first.verifyProof(bad, firstPB, firstPC, firstPUB), "mutated proof must fail");
    }

    // audit 2026-05-22 #19 — mutated-proof soundness'ı yalnız `first` için
    // vardı. `mid` ve özellikle SSTORE2-backed `last` verifier (extcodecopy IC
    // yükleme yolu) için de pA mutasyonu reddedilmeli — proof tampering'in
    // verifier-spesifik bir kaçış yüzeyi açmadığını kanıtlar.
    function test_mid_mutatedProof_rejected() public view {
        uint256[2] memory bad = [midPA[0] ^ 1, midPA[1]];
        assertFalse(mid.verifyProof(bad, midPB, midPC, midPUB), "mutated proof must fail");
    }

    function test_last_mutatedProof_rejected() public view {
        uint256[2] memory bad = [lastPA[0] ^ 1, lastPA[1]];
        assertFalse(last.verifyProof(bad, lastPB, lastPC, lastPUB), "mutated proof must fail");
    }

    /// @notice The three fixtures prove the SAME deterministic shuffle, so the
    ///         deck commitment of the shared input deck (mid.inputCommit,
    ///         last.inputCommit) and of the shared output deck (first.outputCommit,
    ///         mid.outputCommit) must be identical across circuits. This proves
    ///         `DeckCommit` is deterministic — the property the DealSystem
    ///         commitment chain (`outputCommit[r] == inputCommit[r+1]`) relies on.
    ///         Public-signal layout: outputs first, then public inputs.
    ///           first  = [outputCommit, pk(2), inputC1.., inputC2..]
    ///           mid    = [inputCommit, outputCommit, pk(2)]
    ///           last   = [inputCommit, pk(2), outputC1.., outputC2..]
    /// @dev    audit 2026-05-22 #20 — bu test verifier-seviyesinde DeckCommit
    ///         DETERMİNİZMİNİ kanıtlar; bu zincir köprüsünün matematiksel
    ///         ön-koşuludur. GERÇEK commitment-zinciri köprüsü enforcement'ı
    ///         (`inputCommit` running chain'e uymazsa `CommitmentChainBroken`
    ///         revert) kontrat-seviyesindedir ve `DealSystem.t.sol`'da tam test
    ///         edilir: `test_submitShuffleMid_commitmentChainBroken_reverts` +
    ///         `test_submitShuffleLast_commitmentChainBroken_reverts` + full
    ///         first→mid→last chain ilerleme testi. Audit bu testleri (farklı
    ///         dosyada) kaçırmıştı — köprü zaten kapsanıyor.
    function test_commitmentChain_deterministic() public view {
        assertEq(firstPUB[0], midPUB[1], "first.outputCommit == mid.outputCommit (same output deck)");
        assertEq(midPUB[0], lastPUB[0], "mid.inputCommit == last.inputCommit (same input deck)");
    }

    // ------------------------------------------------------------------- gas

    function test_gas_first_verify() public {
        uint256 g = gasleft();
        bool ok = first.verifyProof(firstPA, firstPB, firstPC, firstPUB);
        uint256 used = g - gasleft();
        assertTrue(ok, "valid");
        emit log_named_uint("shuffle_first (211 sig) verifyProof gas", used);
        assertLt(used, 3_000_000, "first verify gas regression");
    }

    function test_gas_mid_verify() public {
        uint256 g = gasleft();
        bool ok = mid.verifyProof(midPA, midPB, midPC, midPUB);
        uint256 used = g - gasleft();
        assertTrue(ok, "valid");
        emit log_named_uint("shuffle_mid (4 sig) verifyProof gas", used);
        assertLt(used, 400_000, "mid verify gas regression");
    }

    function test_gas_last_verify() public {
        uint256 g = gasleft();
        bool ok = last.verifyProof(lastPA, lastPB, lastPC, lastPUB);
        uint256 used = g - gasleft();
        assertTrue(ok, "valid");
        emit log_named_uint("shuffle_last (211 sig) verifyProof gas", used);
        assertLt(used, 3_000_000, "last verify gas regression");
    }

    // ------------------------------------------------ deck_commit (DA fault)

    function test_deckCommit_validProof() public view {
        assertTrue(dc.verifyProof(dcPA, dcPB, dcPC, dcPUB), "deck_commit proof must verify");
    }

    function test_deckCommit_mutatedCommitment_rejected() public view {
        uint256[209] memory bad = dcPUB;
        bad[0] = bad[0] ^ 1; // signal 0 = out (the Poseidon commitment)
        assertFalse(dc.verifyProof(dcPA, dcPB, dcPC, bad), "mutated commitment must fail");
    }

    function test_deckCommit_mutatedDeck_rejected() public view {
        uint256[209] memory bad = dcPUB;
        bad[1] = bad[1] ^ 1; // signal 1 = c1[0].x
        assertFalse(dc.verifyProof(dcPA, dcPB, dcPC, bad), "mutated deck must fail");
    }

    /// @notice The deck_commit fixture commits the SAME deck as shuffle_first's
    ///         output (deck_1), so deck_commit's `out` must equal
    ///         shuffle_first's `outputCommit`. This is exactly the cross-circuit
    ///         determinism `DealSystem.reportShuffleDAFault` depends on — the
    ///         deck_commit verifier must compute the bit-identical commitment
    ///         the shuffle circuit proved, or the DA-fault adjudication would
    ///         either frame an honest round or fail to catch a guilty one.
    function test_deckCommit_matchesShuffleFirstOutputCommit() public view {
        assertEq(dcPUB[0], firstPUB[0], "deck_commit(deck_1) == shuffle_first.outputCommit");
    }

    function test_gas_deckCommit_verify() public {
        uint256 g = gasleft();
        bool ok = dc.verifyProof(dcPA, dcPB, dcPC, dcPUB);
        uint256 used = g - gasleft();
        assertTrue(ok, "valid");
        emit log_named_uint("deck_commit (209 sig) verifyProof gas", used);
        assertLt(used, 3_000_000, "deck_commit verify gas regression");
    }
}
