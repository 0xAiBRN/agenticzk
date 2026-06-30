// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";
import {MockShuffleVerifiers} from "./mocks/MockShuffleVerifiers.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @title DealSystemTest — ZK Shuffle Gas (2026-05-21) commitment-chain state
///        machine.
/// @notice This suite pins the DealSystem STATE MACHINE: the three round-
///         specific entrypoints (`submitShuffleFirst` / `submitShuffleMid` /
///         `submitShuffleLast`), the B-pattern commitment chain
///         (`inputCommit == _deckCommitment`), seat ordering, the
///         data-availability fault path (`reportShuffleDAFault`), MB-1 boycott
///         interplay, and the session-pk / initDeal / reset surface.
///
/// @dev Verifier strategy. DealSystem's job here is the state machine — round
///      dispatch, the field-element commitment chain, seat checks, DA-fault
///      adjudication. None of that needs a real Groth16 proof, so a single
///      configurable `MockShuffleVerifiers` serves all four verifier slots and
///      `setOk(false)` drives the `InvalidProof` branches. Real-proof
///      correctness for the three shuffle circuits + the deck-commit circuit
///      is covered by `ZkGasShuffleVerifiers.t.sol` with snarkjs fixtures; the
///      end-to-end on-chain gas number is Faz 5 (live Arc measurement).
///
///      Deck data (a valid joint pk + two 52-card encrypted decks) is still
///      read from the legacy `shuffle_encrypt_n52_calldata.json` fixture — it
///      is consumed purely as DATA (initDeal's Σ-pk check needs a real pk),
///      never as a proof.
contract DealSystemTest is Test {
    DealSystem internal deals;
    MockShuffleVerifiers internal verifiers;
    TableSystem internal tables;

    bytes32 constant TABLE_ID = keccak256("deal-test-table");

    // BabyJubJub Base8 generator (also used by BabyJub.t.sol).
    uint256 internal constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 internal constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;

    // Distinct non-zero commitment values for the chain tests. With a mock
    // verifier the actual Poseidon relation is not checked, so any field
    // elements work — only the chain equality (inputCommit == stored) matters.
    uint256 internal constant COMMIT_1 = uint256(keccak256("deck-commit-1"));
    uint256 internal constant COMMIT_2 = uint256(keccak256("deck-commit-2"));
    uint256 internal constant COMMIT_3 = uint256(keccak256("deck-commit-3"));

    address internal dealer1;
    address internal dealer2;

    uint256[2] internal PK;
    uint256[2][52] internal INPUT_C1;
    uint256[2][52] internal INPUT_C2;
    uint256[2][52] internal OUTPUT_C1;
    uint256[2][52] internal OUTPUT_C2;

    // (PK - G) — second 2-seat session pk so G + PK2 = PK.
    uint256 internal PK2X;
    uint256 internal PK2Y;
    // (PK - 2G) — third 3-seat session pk so G + G + PK3 = PK.
    uint256 internal PK3X;
    uint256 internal PK3Y;

    // Dummy proof — the mock verifier ignores pA/pB/pC entirely.
    uint256[2] internal DPA;
    uint256[2][2] internal DPB;
    uint256[2] internal DPC;

    function setUp() public {
        verifiers = new MockShuffleVerifiers();
        tables = new TableSystem(address(0), address(0), 0);
        // MockBetSystem keeps TableSystem.voidHand from reverting when the
        // DA-fault path interrogates BetSystem during hand cleanup.
        tables.setBetSystem(address(new MockBetSystem()));
        deals = new DealSystem(
            address(verifiers), address(verifiers), address(verifiers),
            address(verifiers), address(tables), address(0)
        );

        // Default TABLE_ID — 2-seat, pre-seated with two dealer agents.
        tables.createTable(TABLE_ID, 2, 10, 20, 200, 1000);
        // F-01/Finding-2 — initDeal / resetDealForNextHand reject the table
        // admin EOA; the test contract drives them as an authorized system.
        tables.authorizeSystem(TABLE_ID, address(this));
        // MB-1 — DealSystem must be authorized so reportShuffleDAFault's
        // voidHand call can execute.
        tables.authorizeSystem(TABLE_ID, address(deals));
        dealer1 = makeAddr("dealer1");
        dealer2 = makeAddr("dealer2");
        vm.prank(dealer1); tables.joinTable(TABLE_ID, 0, bytes32(0), 500);
        vm.prank(dealer2); tables.joinTable(TABLE_ID, 1, bytes32(0), 500);

        // Load a valid joint pk + two encrypted decks (data only).
        string memory data = vm.readFile("../circuits/build/shuffle_encrypt_n52_calldata.json");
        uint256[] memory pub = vm.parseJsonUintArray(data, ".pubSignals");
        require(pub.length == 418, "pub length");
        PK[0] = pub[0];
        PK[1] = pub[1];
        for (uint256 i = 0; i < 52; i++) {
            uint256 base = i * 2;
            INPUT_C1[i][0]  = pub[2   + base];
            INPUT_C1[i][1]  = pub[2   + base + 1];
            INPUT_C2[i][0]  = pub[106 + base];
            INPUT_C2[i][1]  = pub[106 + base + 1];
            OUTPUT_C1[i][0] = pub[210 + base];
            OUTPUT_C1[i][1] = pub[210 + base + 1];
            OUTPUT_C2[i][0] = pub[314 + base];
            OUTPUT_C2[i][1] = pub[314 + base + 1];
        }

        // (PK - G) and (PK - 2G) for 2-seat / 3-seat session-pk splits.
        BabyJub.Point memory g = BabyJub.Point(GX, GY);
        BabyJub.Point memory pk2 = BabyJub.sub(BabyJub.Point(PK[0], PK[1]), g);
        PK2X = pk2.x;
        PK2Y = pk2.y;
        BabyJub.Point memory pk3 = BabyJub.sub(pk2, g);
        PK3X = pk3.x;
        PK3Y = pk3.y;
    }

    // ---------------- helpers ----------------

    /// @dev Publish G and (PK - G) as two session pks at `t`, then initDeal.
    function _seedAt(bytes32 t, address a1, address a2) internal {
        SessionPkPoP.publish(vm, deals, t, a1, 1);
        SessionPkPoP.publish(vm, deals, t, a2, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
    }

    function _seed() internal {
        _seedAt(TABLE_ID, dealer1, dealer2);
    }

    // ============================================================
    // C-1 (deep audit 2026-06-29) — Schnorr proof-of-possession tests.
    // ============================================================

    uint256 internal constant L = BabyJub.SUBGROUP_ORDER;

    /// @dev MED-1 — track the on-chain gas of publishSessionPk (3 BabyJub
    ///      scalarMuls). IMPORTANT: this forge number is the STOCK-EVM gas
    ///      (~6.94M); it is NOT Arc gas. Live Arc costs ~13M (measured via
    ///      eth_estimateGas, range 12.9–13.4M) because Arc charges ~1.9x for
    ///      the mulmod/addmod-heavy field arithmetic. The MCP fixed-gas floor
    ///      (PUBLISH_SESSION_PK_GAS) is therefore pinned to 16M — Arc's HARD
    ///      per-tx gas cap (gas=16M accepted, 18M rejected) — which clears the
    ///      ~13M real cost with ~20% headroom. This tripwire asserts the forge
    ///      number stays < 8M: a future change that erodes it (→ higher Arc
    ///      gas) would push the real cost toward the 16M cap, where there is
    ///      NO room to raise the floor — so it must fail HERE, loudly, and be
    ///      gas-optimized (Strauss–Shamir mul) before it OOG-bricks production.
    function test_C1_gas_publishSessionPk_underFloor() public {
        (uint256 pkX, uint256 pkY, uint256 Rx, uint256 Ry, uint256 s) =
            SessionPkPoP.proof(deals, TABLE_ID, dealer1, 1);
        vm.prank(dealer1);
        uint256 g0 = gasleft();
        deals.publishSessionPk(TABLE_ID, pkX, pkY, Rx, Ry, s);
        uint256 used = g0 - gasleft();
        emit log_named_uint("publishSessionPk gasUsed (forge stock-EVM, NOT Arc)", used);
        // forge stock-EVM < 8M → real Arc (~1.9x) ~13M < 16M cap. If this trips,
        // Arc gas has risen toward the 16M ceiling → gas-optimize, do NOT just
        // raise the floor (16M is Arc's hard per-tx cap; there is no headroom above).
        assertLt(used, 8_000_000, "publishSessionPk forge-gas rose - real Arc gas now nears the 16M per-tx cap; gas-optimize (Strauss-Shamir), do not raise the floor");
    }

    /// @dev A forged proof (valid pk, but s does not satisfy s*Base8==R+e*pk) is
    ///      rejected — the core soundness property that closes the rogue-key attack.
    function test_C1_rejectsForgedProof() public {
        (uint256 pkX, uint256 pkY, uint256 Rx, uint256 Ry, uint256 s) =
            SessionPkPoP.proof(deals, TABLE_ID, dealer1, 1);
        uint256 badS = addmod(s, 1, L); // corrupt the response
        vm.prank(dealer1);
        vm.expectRevert(DealSystem.SessionPkProofInvalid.selector);
        deals.publishSessionPk(TABLE_ID, pkX, pkY, Rx, Ry, badS);
    }

    /// @dev A proof valid for dealer1 cannot be replayed by dealer2 — the
    ///      challenge binds msg.sender, so re-submitting the same (pk,R,s) under a
    ///      different seat recomputes a different e and fails. Without this, a
    ///      forged-pk attacker could borrow an honest transcript.
    function test_C1_rejectsCrossAgentReplay() public {
        (uint256 pkX, uint256 pkY, uint256 Rx, uint256 Ry, uint256 s) =
            SessionPkPoP.proof(deals, TABLE_ID, dealer1, 1);
        vm.prank(dealer2);
        vm.expectRevert(DealSystem.SessionPkProofInvalid.selector);
        deals.publishSessionPk(TABLE_ID, pkX, pkY, Rx, Ry, s);
    }

    /// @dev R==identity and out-of-range s are rejected at the dedicated guards.
    function test_C1_rejectsBadNonceAndScalar() public {
        (uint256 pkX, uint256 pkY, uint256 Rx, uint256 Ry, uint256 s) =
            SessionPkPoP.proof(deals, TABLE_ID, dealer1, 1);
        // R == identity (0,1)
        vm.prank(dealer1);
        vm.expectRevert(DealSystem.SessionPkRInvalid.selector);
        deals.publishSessionPk(TABLE_ID, pkX, pkY, 0, 1, s);
        // s == 0
        vm.prank(dealer1);
        vm.expectRevert(DealSystem.SessionPkScalarOutOfRange.selector);
        deals.publishSessionPk(TABLE_ID, pkX, pkY, Rx, Ry, 0);
        // s >= L
        vm.prank(dealer1);
        vm.expectRevert(DealSystem.SessionPkScalarOutOfRange.selector);
        deals.publishSessionPk(TABLE_ID, pkX, pkY, Rx, Ry, L);
    }

    /// @dev The grief variant: two seats publish pk(k) and pk(L-k) (each with a
    ///      VALID PoP — they own their own sk), summing to identity. PoP cannot
    ///      catch this; the initDeal identity-joint guard does. Closes the
    ///      r*J==identity => ciphertext==plaintext leak.
    function test_C1_identityJoint_reverts() public {
        SessionPkPoP.publish(vm, deals, TABLE_ID, dealer1, 2);
        SessionPkPoP.publish(vm, deals, TABLE_ID, dealer2, L - 2); // pk(L-2) = -pk(2)
        uint256[2] memory identityJoint = [uint256(0), uint256(1)];
        vm.expectRevert(DealSystem.IdentityJointPk.selector);
        deals.initDeal(TABLE_ID, identityJoint, INPUT_C1, INPUT_C2);
    }

    /// @dev Build a fresh 3-seat table seeded for the full first→mid→last
    ///      chain. Session pks G + G + (PK - 2G) = PK.
    function _seed3()
        internal
        returns (bytes32 t, address a0, address a1, address a2)
    {
        t = keccak256("deal-test-3seat");
        tables.createTable(t, 3, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        tables.authorizeSystem(t, address(deals));
        a0 = makeAddr("three-a0");
        a1 = makeAddr("three-a1");
        a2 = makeAddr("three-a2");
        vm.prank(a0); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(a1); tables.joinTable(t, 1, bytes32(0), 500);
        vm.prank(a2); tables.joinTable(t, 2, bytes32(0), 500);
        SessionPkPoP.publish(vm, deals, t, a0, 1);
        SessionPkPoP.publish(vm, deals, t, a1, 1);
        SessionPkPoP.publish(vm, deals, t, a2, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 2) % BabyJub.SUBGROUP_ORDER);
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
    }

    // ================================================================
    //                          initDeal
    // ================================================================

    function test_initDeal_writesPkAndDeck() public {
        _seed();
        assertTrue(deals.isInitialized(TABLE_ID), "table must be initialized");
        (uint256 x, uint256 y) = deals.deckPk(TABLE_ID);
        assertEq(x, PK[0], "pk.x");
        assertEq(y, PK[1], "pk.y");
        (uint256 c1x, uint256 c1y, uint256 c2x, uint256 c2y) = deals.cardCiphertext(TABLE_ID, 0);
        assertEq(c1x, INPUT_C1[0][0], "c1[0].x");
        assertEq(c1y, INPUT_C1[0][1], "c1[0].y");
        assertEq(c2x, INPUT_C2[0][0], "c2[0].x");
        assertEq(c2y, INPUT_C2[0][1], "c2[0].y");
        assertEq(deals.shuffleRound(TABLE_ID), 0, "round before shuffle = 0");
        assertEq(deals.deckCommitment(TABLE_ID), 0, "commitment chain empty before round 0");
    }

    function test_initDeal_twice_reverts() public {
        _seed();
        vm.expectRevert(DealSystem.DealAlreadyInitialized.selector);
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
    }

    function test_cardCiphertext_outOfRange_reverts() public {
        _seed();
        vm.expectRevert(DealSystem.InvalidCard.selector);
        deals.cardCiphertext(TABLE_ID, 52);
    }

    /// @dev Σ pk_i ≠ supplied pk → JointPkMismatch (publish G + G = 2G ≠ PK).
    function test_initDeal_jointPkMismatch_reverts() public {
        bytes32 t = keccak256("g12-mismatch");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        address a1 = makeAddr("g12-a1");
        address a2 = makeAddr("g12-a2");
        vm.prank(a1); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(a2); tables.joinTable(t, 1, bytes32(0), 500);
        SessionPkPoP.publish(vm, deals, t, a1, 1);
        SessionPkPoP.publish(vm, deals, t, a2, 1);
        vm.expectRevert(DealSystem.JointPkMismatch.selector);
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
    }

    /// @dev Fewer than 2 active roster seats → InsufficientSessionPks.
    function test_initDeal_singleSeat_reverts() public {
        bytes32 t = keccak256("g12-single");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        address a1 = makeAddr("g12-single-a1");
        vm.prank(a1); tables.joinTable(t, 0, bytes32(0), 500);
        SessionPkPoP.publish(vm, deals, t, a1, 1);
        vm.expectRevert(DealSystem.InsufficientSessionPks.selector);
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
    }

    /// @notice G14 — an eliminated occupied seat must NOT enter the per-hand
    ///         crypto roster snapshotted at initDeal.
    function test_initDeal_excludesEliminatedSeat_G14() public {
        bytes32 t = keccak256("g14-active-roster");
        tables.createTable(t, 3, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        tables.authorizeSystem(t, address(deals)); // Bug C — initDeal seals the table
        address a0 = makeAddr("g14-a0");
        address a1 = makeAddr("g14-a1");
        address elim = makeAddr("g14-eliminated");
        vm.prank(a0); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(a1); tables.joinTable(t, 1, bytes32(0), 500);
        vm.prank(elim); tables.joinTable(t, 2, bytes32(0), 500);
        tables.adjustChips(t, 2, -500); // eliminate seat 2

        SessionPkPoP.publish(vm, deals, t, a0, 1);
        SessionPkPoP.publish(vm, deals, t, a1, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);
        SessionPkPoP.publish(vm, deals, t, elim, 1);

        // jointPk = G + (PK - G) summed over the 2 ACTIVE seats only.
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        uint8[] memory roster = deals.handRoster(t);
        assertEq(roster.length, 2, "only funded seats in hand roster");
        assertEq(roster[0], 0);
        assertEq(roster[1], 1);
    }

    /// @dev Random EOA (not seated, not authorized) → NotAuthorized.
    function test_initDeal_unauthorizedCaller_reverts() public {
        SessionPkPoP.publish(vm, deals, TABLE_ID, dealer1, 1);
        SessionPkPoP.publish(vm, deals, TABLE_ID, dealer2, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);
        address stranger = makeAddr("init-stranger");
        vm.prank(stranger);
        vm.expectRevert(DealSystem.NotAuthorized.selector);
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
    }

    /// @notice F-03 — initDeal commits keccak256(abi.encode(c1, c2)).
    function test_initDeal_commitsToSeededDeck_F03() public {
        _seed();
        bytes32 expected = keccak256(abi.encode(INPUT_C1, INPUT_C2));
        assertEq(deals.deckCommitmentOf(TABLE_ID), expected, "initDeal commits keccak(c1,c2)");
    }

    // ================================================================
    //                       submitShuffleFirst
    // ================================================================

    function test_submitShuffleFirst_valid_advancesAndChains() public {
        _seed();
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);

        assertEq(deals.shuffleRound(TABLE_ID), 1, "round advances to 1");
        assertEq(deals.deckCommitment(TABLE_ID), COMMIT_1, "running commitment = outputCommit");
        // deck_1 is NOT stored — storage still holds deck_0 (initDeal seed).
        (uint256 c1x,,,) = deals.cardCiphertext(TABLE_ID, 0);
        assertEq(c1x, INPUT_C1[0][0], "intermediate deck is not written to storage");
        // DA payload hash recorded.
        assertEq(
            deals.lastEmittedDeckHash(TABLE_ID),
            keccak256(abi.encode(OUTPUT_C1, OUTPUT_C2)),
            "emitted deck hash recorded"
        );
    }

    function test_submitShuffleFirst_beforeInit_reverts() public {
        vm.expectRevert(DealSystem.DealNotInitialized.selector);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    /// @dev Calling First when the round is no longer 0 → NotShuffleRoundFirst.
    function test_submitShuffleFirst_wrongRound_reverts() public {
        _seed();
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        // round is now 1 — First must reject.
        vm.prank(dealer2);
        vm.expectRevert(DealSystem.NotShuffleRoundFirst.selector);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    /// @dev Round 0 belongs to roster[0] = dealer1; dealer2 jumping the turn
    ///      → NotYourShuffleTurn.
    function test_submitShuffleFirst_outOfTurn_reverts() public {
        _seed();
        vm.prank(dealer2);
        vm.expectRevert(DealSystem.NotYourShuffleTurn.selector);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    function test_submitShuffleFirst_invalidProof_reverts() public {
        _seed();
        verifiers.setOk(false);
        vm.prank(dealer1);
        vm.expectRevert(DealSystem.InvalidProof.selector);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    // ================================================================
    //                        submitShuffleMid
    // ================================================================

    function test_submitShuffleMid_valid_advancesAndChains() public {
        (bytes32 t, address a0, address a1,) = _seed3();
        vm.prank(a0);
        deals.submitShuffleFirst(t, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(a1);
        deals.submitShuffleMid(t, COMMIT_1, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertEq(deals.shuffleRound(t), 2, "round advances to 2");
        assertEq(deals.deckCommitment(t), COMMIT_2, "running commitment = mid outputCommit");
    }

    /// @dev Mid called at round 0 (a First round) → NotShuffleRoundMid.
    function test_submitShuffleMid_atRoundZero_reverts() public {
        (bytes32 t, address a0,,) = _seed3();
        vm.prank(a0);
        vm.expectRevert(DealSystem.NotShuffleRoundMid.selector);
        deals.submitShuffleMid(t, COMMIT_1, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    /// @dev Mid called at the last round (round N-1) → NotShuffleRoundMid.
    function test_submitShuffleMid_atLastRound_reverts() public {
        (bytes32 t, address a0, address a1, address a2) = _seed3();
        vm.prank(a0);
        deals.submitShuffleFirst(t, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(a1);
        deals.submitShuffleMid(t, COMMIT_1, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        // round is now 2 = roster.length-1 → Mid must reject, it is the Last slot.
        vm.prank(a2);
        vm.expectRevert(DealSystem.NotShuffleRoundMid.selector);
        deals.submitShuffleMid(t, COMMIT_2, COMMIT_3, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    /// @dev inputCommit not matching the running chain commitment → broken.
    function test_submitShuffleMid_commitmentChainBroken_reverts() public {
        (bytes32 t, address a0, address a1,) = _seed3();
        vm.prank(a0);
        deals.submitShuffleFirst(t, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        // running commitment is COMMIT_1; submit with a wrong inputCommit.
        vm.prank(a1);
        vm.expectRevert(DealSystem.CommitmentChainBroken.selector);
        deals.submitShuffleMid(t, COMMIT_3, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    function test_submitShuffleMid_invalidProof_reverts() public {
        (bytes32 t, address a0, address a1,) = _seed3();
        vm.prank(a0);
        deals.submitShuffleFirst(t, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        verifiers.setOk(false);
        vm.prank(a1);
        vm.expectRevert(DealSystem.InvalidProof.selector);
        deals.submitShuffleMid(t, COMMIT_1, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    // ================================================================
    //                       submitShuffleLast
    // ================================================================

    function test_submitShuffleLast_valid_writesDeckN_andCompletes() public {
        _seed(); // 2-seat: round 0 = First, round 1 = Last.
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);

        assertEq(deals.shuffleRound(TABLE_ID), 2, "chain complete - round == roster.length");
        // deck_N is verifier-bound and written to storage for DecryptSystem.
        (uint256 c1x, uint256 c1y, uint256 c2x, uint256 c2y) = deals.cardCiphertext(TABLE_ID, 0);
        assertEq(c1x, OUTPUT_C1[0][0], "deck_N c1.x in storage");
        assertEq(c1y, OUTPUT_C1[0][1], "deck_N c1.y in storage");
        assertEq(c2x, OUTPUT_C2[0][0], "deck_N c2.x in storage");
        assertEq(c2y, OUTPUT_C2[0][1], "deck_N c2.y in storage");
    }

    /// @dev Last called too early (round 0 of a 3-seat table) → NotShuffleRoundLast.
    function test_submitShuffleLast_wrongRound_reverts() public {
        (bytes32 t, address a0,,) = _seed3();
        vm.prank(a0);
        vm.expectRevert(DealSystem.NotShuffleRoundLast.selector);
        deals.submitShuffleLast(t, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    function test_submitShuffleLast_commitmentChainBroken_reverts() public {
        _seed();
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        vm.expectRevert(DealSystem.CommitmentChainBroken.selector);
        deals.submitShuffleLast(TABLE_ID, COMMIT_3, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    function test_submitShuffleLast_invalidProof_reverts() public {
        _seed();
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        verifiers.setOk(false);
        vm.prank(dealer2);
        vm.expectRevert(DealSystem.InvalidProof.selector);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
    }

    /// @notice Full first→mid→last chain on a 3-seat table: the round counter
    ///         and commitment chain advance in lockstep.
    function test_fullChain_first_mid_last() public {
        (bytes32 t, address a0, address a1, address a2) = _seed3();
        vm.prank(a0);
        deals.submitShuffleFirst(t, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertEq(deals.shuffleRound(t), 1);
        vm.prank(a1);
        deals.submitShuffleMid(t, COMMIT_1, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertEq(deals.shuffleRound(t), 2);
        vm.prank(a2);
        deals.submitShuffleLast(t, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertEq(deals.shuffleRound(t), 3, "3-seat chain complete");
    }

    // ================================================================
    //                     reportShuffleDAFault
    // ================================================================

    /// @notice A first/mid round that emits a deck inconsistent with the
    ///         commitment it proved freezes the next shuffler. The DA-fault
    ///         report proves the mismatch and slashes the EMITTER (the previous
    ///         round), not the stuck next shuffler, then voids the hand.
    function test_reportShuffleDAFault_slashesEmitter_andVoids() public {
        _seed();
        // DA fault is reported DURING the shuffle chain (pre-startHand): production order
        // is initDeal -> shuffle -> startHand, the latter gated on a COMPLETE shuffle
        // (isReadyToStartHand), so phase stays WaitingForPlayers and the void routes
        // through voidPreStartShuffle (pre-start terminal path).
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);

        // The emitted deck's genuine commitment (claimedCommit) disagrees with
        // the chain commitment COMMIT_1 → fault. roster[round-1] = seat 0 = dealer1.
        vm.recordLogs();
        deals.reportShuffleDAFault(
            TABLE_ID, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            uint8(tables.handSettlement(TABLE_ID)),
            uint8(TableSystem.HandSettlement.Voided),
            "hand voided on proven DA fault"
        );
        assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 0), 1, "emitter seat streak incremented");

        // ROUND-5 (owner policy 2026-06-02) — the reputation slash is the EXACT
        // counterpart of the passive-timeout policy: a PROVEN DA fault
        // (isProvenFault=true) DOES record a -10 ReputationDelta, whereas a
        // passive shuffle timeout does NOT (see ShuffleBoycott.t.sol). This asserts
        // the proven-fault half so the two halves can never silently drift together.
        bytes32 reputationTopic = keccak256("ReputationDelta(bytes32,uint8,int64,string)");
        bool sawReputation;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == reputationTopic) sawReputation = true;
        }
        assertTrue(sawReputation, "proven DA fault DOES emit ReputationDelta (vs passive timeout which does not)");
    }

    /// @dev If the emitted deck's genuine commitment MATCHES the chain
    ///      commitment, the previous round was honest → NoShuffleDAFault.
    function test_reportShuffleDAFault_honestRound_rejected() public {
        _seed();
        tables.startHand(TABLE_ID);
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        // claimedCommit == chain commitment → honest, no fault.
        vm.expectRevert(DealSystem.NoShuffleDAFault.selector);
        deals.reportShuffleDAFault(
            TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC
        );
    }

    /// @dev The disputed deck must be exactly the deck the previous round
    ///      emitted (keccak-pinned) — a different deck → DisputedDeckMismatch.
    function test_reportShuffleDAFault_wrongDeck_rejected() public {
        _seed();
        tables.startHand(TABLE_ID);
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        // Supply INPUT (not the emitted OUTPUT deck) → keccak pin fails.
        vm.expectRevert(DealSystem.DisputedDeckMismatch.selector);
        deals.reportShuffleDAFault(
            TABLE_ID, COMMIT_2, INPUT_C1, INPUT_C2, DPA, DPB, DPC
        );
    }

    /// @dev Round 0 has no predecessor — a DA fault cannot block it.
    function test_reportShuffleDAFault_beforeRound1_reverts() public {
        _seed();
        vm.expectRevert(DealSystem.NoShuffleDAFaultBeforeRound1.selector);
        deals.reportShuffleDAFault(
            TABLE_ID, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC
        );
    }

    /// @dev An already-complete shuffle chain has no stuck shuffler to rescue.
    function test_reportShuffleDAFault_afterComplete_reverts() public {
        _seed();
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.expectRevert(DealSystem.ShuffleAlreadyComplete.selector);
        deals.reportShuffleDAFault(
            TABLE_ID, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC
        );
    }

    function test_reportShuffleDAFault_invalidProof_reverts() public {
        _seed();
        tables.startHand(TABLE_ID);
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        verifiers.setOk(false);
        vm.expectRevert(DealSystem.InvalidProof.selector);
        deals.reportShuffleDAFault(
            TABLE_ID, COMMIT_2, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC
        );
    }

    // ================================================================
    //                  publishSessionPk (unchanged surface)
    // ================================================================

    function test_publishSessionPk_recordsEntry() public {
        bytes32 t = keccak256("session-pk-table");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        address a1 = makeAddr("agent1");
        vm.prank(a1); tables.joinTable(t, 0, bytes32(0), 500);
        SessionPkPoP.publish(vm, deals, t, a1, 1);

        DealSystem.SessionPkEntry[] memory list = deals.getSessionPks(t);
        assertEq(list.length, 1, "one entry");
        assertEq(list[0].agent, a1);
        assertEq(list[0].pkX, GX);
        assertEq(list[0].pkY, GY);
        assertEq(deals.sessionPkCount(t), 1);
        assertTrue(deals.hasPublishedSessionPk(t, a1));
    }

    function test_publishSessionPk_duplicateBySameAgent_reverts() public {
        bytes32 t = keccak256("session-pk-dup");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        address a1 = makeAddr("agent1");
        vm.prank(a1); tables.joinTable(t, 0, bytes32(0), 500);
        (uint256 pkX, uint256 pkY, uint256 Rx, uint256 Ry, uint256 s) = SessionPkPoP.proof(deals, t, a1, 1);
        vm.startPrank(a1);
        deals.publishSessionPk(t, pkX, pkY, Rx, Ry, s);
        vm.expectRevert(DealSystem.SessionPkAlreadyPublished.selector);
        deals.publishSessionPk(t, pkX, pkY, Rx, Ry, s);
        vm.stopPrank();
    }

    function test_publishSessionPk_offCurve_reverts() public {
        bytes32 t = keccak256("session-pk-off-curve");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        address a1 = makeAddr("off-curve-agent");
        vm.prank(a1); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(a1);
        vm.expectRevert(DealSystem.PkNotOnCurve.selector);
        deals.publishSessionPk(t, 111, 222, 0, 0, 0);
    }

    /// @notice Finding-5 — the identity point (0,1) is a zero-entropy session pk.
    function test_publishSessionPk_identityPoint_reverts() public {
        bytes32 t = keccak256("session-pk-identity");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        address a1 = makeAddr("identity-agent");
        vm.prank(a1); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(a1);
        vm.expectRevert(DealSystem.IdentitySessionPk.selector);
        deals.publishSessionPk(t, 0, 1, 0, 0, 0);
    }

    /// @notice MS-4 Tema 2 — a torsion (small-order) point must be rejected.
    function test_publishSessionPk_torsionPoint_reverts() public {
        bytes32 t = keccak256("session-pk-torsion");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        address a1 = makeAddr("torsion-agent");
        vm.prank(a1); tables.joinTable(t, 0, bytes32(0), 500);
        uint256 P = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
        vm.prank(a1);
        vm.expectRevert(DealSystem.PkNotInPrimeOrderSubgroup.selector);
        deals.publishSessionPk(t, 0, P - 1, 0, 0, 0); // (0, P-1) — order-2 torsion
    }

    function test_publishSessionPk_unseatedCaller_reverts() public {
        bytes32 t = keccak256("session-pk-unseated");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        address stranger = makeAddr("unseated-stranger");
        vm.prank(stranger);
        vm.expectRevert(DealSystem.CallerNotSeated.selector);
        deals.publishSessionPk(t, GX, GY, 0, 0, 0);
    }

    function test_publishSessionPk_afterInitDeal_reverts() public {
        _seed();
        vm.expectRevert(DealSystem.SessionPkAfterInit.selector);
        deals.publishSessionPk(TABLE_ID, 1, 2, 0, 0, 0);
    }

    // ================================================================
    //          resetDealForNextHand (multi-hand — B3.7.F-1)
    // ================================================================

    /// @dev Cycle a fresh tableId to TableSystem.Phase.Complete, following the
    ///      REAL hand lifecycle order so the Bug D deal-epoch invariant holds:
    ///      publishSessionPk → initDeal (dealHandNumber = 1) → startHand
    ///      (handNumber = 1) → settle → endHand (Complete). After this the deck
    ///      belongs to the just-finished hand 1: dealHandNumber == handNumber ==
    ///      1, so resetDealForNextHand is allowed (deck NOT advanced past the
    ///      current hand). Bug D 2026-05-28 — the old helper called startHand
    ///      WITHOUT a preceding initDeal, leaving dealHandNumber=0 vs
    ///      handNumber=1, an impossible on-chain state that masked the bug.
    function _bringToComplete(bytes32 t) internal {
        tables.createTable(t, 2, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        tables.authorizeSystem(t, address(deals)); // Bug C — initDeal seals the table
        address pa = makeAddr(string.concat("reset-pA-", vm.toString(t)));
        address pb = makeAddr(string.concat("reset-pB-", vm.toString(t)));
        vm.prank(pa); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(pb); tables.joinTable(t, 1, bytes32(0), 500);
        SessionPkPoP.publish(vm, deals, t, pa, 1);
        SessionPkPoP.publish(vm, deals, t, pb, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);
        // Bug D fix — initDeal BEFORE startHand so dealHandNumber == handNumber
        // after the hand completes (mirrors the real coordinator sequence).
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        tables.startHand(t);
        tables.markSettled(t, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(t);
    }

    function test_resetDealForNextHand_clearsDeckAndChain() public {
        bytes32 t = keccak256("reset-table-clear");
        _bringToComplete(t);
        // Advance the chain one round so _deckCommitment / lastEmittedDeckHash
        // are non-zero before the reset. (Deck already initialized by helper.)
        TableSystem.Seat memory s0 = tables.getSeat(t, 0);
        vm.prank(s0.player);
        deals.submitShuffleFirst(t, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertTrue(deals.deckCommitment(t) != 0, "commitment set pre-reset");

        deals.resetDealForNextHand(t);

        assertFalse(deals.isInitialized(t), "initialized cleared");
        assertEq(deals.shuffleRound(t), 0, "round reset");
        assertEq(deals.deckCommitment(t), 0, "commitment chain cleared");
        assertEq(deals.lastEmittedDeckHash(t), bytes32(0), "DA payload hash cleared");
        assertEq(deals.deckCommitmentOf(t), bytes32(0), "F-03 commitment cleared");
    }

    function test_resetDealForNextHand_allowsFreshInitDeal() public {
        bytes32 t = keccak256("reset-table-fresh");
        _bringToComplete(t);
        deals.resetDealForNextHand(t);
        // Fresh initDeal for hand 2 (dealHandNumber → handNumber + 1 = 2).
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        assertTrue(deals.isInitialized(t));
    }

    /// @notice Bug D 2026-05-28 regression — once the NEXT hand's deck has been
    ///         seeded (initDeal ran but startHand hasn't, so dealHandNumber >
    ///         table.handNumber), a stale runner that replays
    ///         resetDealForNextHand MUST be rejected. Without the guard the
    ///         fresh hand-2 deck was wiped, leaving a zombie hand — the live
    ///         smoke 2026-05-28 Hand 1→2 failure (agent4 reset the freshly
    ///         shuffled hand-2 deck after a stale snapshot).
    ///         REFINED by BLOCKER-2 (pre-mainnet hard audit 2026-05-30 D1-01):
    ///         the guard only fires for a START-READY deck (fully shuffled,
    ///         round == roster.length) — wiping THAT is the zombie. So this test
    ///         brings hand 2 all the way through the shuffle chain before the
    ///         stale reset. The partial-shuffle recovery case is the companion
    ///         test below.
    function test_resetDealForNextHand_completeNextHandDeck_stillRejected_BugD() public {
        _seed();                               // hand 1: publishSessionPk x2 + initDeal
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        tables.startHand(TABLE_ID);            // handNumber -> 1
        tables.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(TABLE_ID);              // phase -> Complete
        deals.resetDealForNextHand(TABLE_ID);  // hand 1 reset — allowed (1 !> 1)

        // Seed AND FULLY shuffle hand 2's deck. startHand NOT yet called, so
        // dealHandNumber = handNumber+1 = 2 while table.handNumber is still 1,
        // and the deck is start-ready (round == roster.length == 2).
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertEq(deals.shuffleRound(TABLE_ID), 2, "hand-2 deck fully shuffled (start-ready)");
        assertEq(deals.dealHandNumber(TABLE_ID), 2, "deck epoch advanced to hand 2");

        // Stale runner replays reset on a COMPLETE next-hand deck — the true
        // Bug D zombie surface — must still be rejected, fresh deck preserved.
        vm.expectRevert(DealSystem.DealAlreadyAdvanced.selector);
        deals.resetDealForNextHand(TABLE_ID);
        assertTrue(deals.isInitialized(TABLE_ID), "fully-shuffled hand-2 deck preserved");
        assertEq(deals.shuffleRound(TABLE_ID), 2, "shuffle chain intact");
    }

    /// @notice BLOCKER-2 (pre-mainnet hard audit 2026-05-30 D1-01) — the Bug D
    ///         epoch guard must NOT freeze a table whose pre-startHand shuffle
    ///         chain STALLED (a shuffler went offline mid-chain). Such a deck
    ///         (round < roster.length) is NOT start-ready, so no startHand is
    ///         possible against it and it can never become a zombie — it MUST
    ///         stay resettable, else a single offline shuffler permanently
    ///         freezes the table with escrowed fees. Before B2 the blanket
    ///         `dealHandNumber > handNumber` guard rejected this reset too,
    ///         removing the only on-chain recovery path (BLOCKER-2 deadlock).
    function test_resetDealForNextHand_partialStuckShuffle_recoverable_BLOCKER2() public {
        _seed();                               // hand 1
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        tables.startHand(TABLE_ID);            // handNumber -> 1
        tables.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(TABLE_ID);
        deals.resetDealForNextHand(TABLE_ID);  // hand 1 reset — allowed

        // Seed hand 2 but the chain STALLS at round 1 (roster[1]/dealer2 offline,
        // submitShuffleLast never arrives). dealHandNumber=2 > handNumber=1 but
        // the deck is NOT start-ready (round 1 != roster.length 2).
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertEq(deals.shuffleRound(TABLE_ID), 1, "shuffle stalled mid-chain (Last pending)");
        assertEq(deals.dealHandNumber(TABLE_ID), 2, "deck epoch advanced");
        assertFalse(deals.isReadyToStartHand(TABLE_ID), "stuck deck is NOT start-ready");

        // BLOCKER-2 recovery — reset MUST succeed and tear the stuck deck down so
        // the next initDeal can re-seed with the (possibly reduced) roster.
        deals.resetDealForNextHand(TABLE_ID);
        assertFalse(deals.isInitialized(TABLE_ID), "stuck partial deck cleared");
        assertEq(deals.shuffleRound(TABLE_ID), 0, "round reset to 0");
    }

    /// @notice Bug D 2026-05-28 — full two-hand advancement. Drives the real
    ///         lifecycle (initDeal → shuffle First+Last → startHand → settle →
    ///         endHand → reset → initDeal hand 2 → shuffle → startHand) and
    ///         asserts the deal epoch tracks each hand: isReadyToStartHand is
    ///         TRUE only when dealHandNumber == handNumber + 1, FALSE the moment
    ///         the hand starts, and advances correctly into hand 2. Codex Q8
    ///         coverage gap (multi-hand advancement) closed before redeploy.
    function test_dealEpoch_twoHandAdvancement_BugD() public {
        // ---- Hand 1 ----
        _seed(); // publishSessionPk x2 + initDeal (epoch = 1, handNumber = 0)
        assertEq(deals.dealHandNumber(TABLE_ID), 1, "hand 1 deck epoch");
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        assertTrue(deals.isReadyToStartHand(TABLE_ID), "hand 1 ready (epoch 1 == handNumber 0 + 1)");

        tables.startHand(TABLE_ID); // handNumber -> 1
        assertFalse(
            deals.isReadyToStartHand(TABLE_ID),
            "after startHand not ready (epoch 1 != handNumber 1 + 1)"
        );

        tables.markSettled(TABLE_ID, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(TABLE_ID); // phase -> Complete, handNumber stays 1

        // ---- Reset hand 1, then seed hand 2 ----
        deals.resetDealForNextHand(TABLE_ID); // epoch 1 !> handNumber 1 -> allowed
        assertFalse(deals.isReadyToStartHand(TABLE_ID), "after reset not ready (deck cleared)");

        // Session pks survive reset (tournament-scoped) — only initDeal re-runs.
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2); // epoch = handNumber 1 + 1 = 2
        assertEq(deals.dealHandNumber(TABLE_ID), 2, "hand 2 deck epoch advanced");
        vm.prank(dealer1);
        deals.submitShuffleFirst(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        vm.prank(dealer2);
        deals.submitShuffleLast(TABLE_ID, COMMIT_1, OUTPUT_C1, OUTPUT_C2, DPA, DPB, DPC);
        // KEY: epoch correctly tracks hand 2 — ready again.
        assertTrue(deals.isReadyToStartHand(TABLE_ID), "hand 2 ready (epoch 2 == handNumber 1 + 1)");

        tables.startHand(TABLE_ID); // handNumber -> 2
        assertEq(tables.getTable(TABLE_ID).handNumber, 2, "advanced into hand 2");
    }

    /// @notice Bug D 2026-05-28 — isReadyToStartHand stays false until the deck
    ///         is seeded for the NEXT hand AND the shuffle chain is complete.
    ///         The deal-epoch term (dealHandNumber == handNumber + 1) rejects a
    ///         reset/stale deck even if round/roster happen to line up.
    function test_isReadyToStartHand_requiresDealEpoch_BugD() public {
        bytes32 t = keccak256("ready-bug-d");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        tables.authorizeSystem(t, address(deals)); // Bug C — initDeal seals the table
        address pa = makeAddr(string.concat("ready-pA-", vm.toString(t)));
        address pb = makeAddr(string.concat("ready-pB-", vm.toString(t)));
        vm.prank(pa); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(pb); tables.joinTable(t, 1, bytes32(0), 500);
        SessionPkPoP.publish(vm, deals, t, pa, 1);
        SessionPkPoP.publish(vm, deals, t, pb, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);
        // Before initDeal — not ready (deck not initialized).
        assertFalse(deals.isReadyToStartHand(t), "no deck -> not ready");
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        // Deck seeded (dealHandNumber=1, handNumber=0) but shuffle chain not
        // complete (round 0 != rosterLen 2) -> still not ready.
        assertFalse(deals.isReadyToStartHand(t), "shuffle incomplete -> not ready");
    }

    function test_resetDealForNextHand_phaseNotComplete_reverts() public {
        bytes32 t = keccak256("reset-table-bad-phase");
        tables.createTable(t, 2, 10, 20, 200, 1000);
        vm.expectRevert(DealSystem.ResetNotAllowedYet.selector);
        deals.resetDealForNextHand(t);
    }

    function test_resetDealForNextHand_unauthorized_reverts() public {
        bytes32 t = keccak256("reset-table-unauth");
        _bringToComplete(t);
        address stranger = makeAddr("reset-stranger");
        vm.prank(stranger);
        vm.expectRevert(DealSystem.NotAuthorized.selector);
        deals.resetDealForNextHand(t);
    }

    function test_resetDealForNextHand_preservesSessionPks() public {
        bytes32 t = keccak256("reset-table-preserve");
        _bringToComplete(t);
        deals.resetDealForNextHand(t);
        assertEq(deals.sessionPkCount(t), 2, "sessionPks survive reset (tournament-scoped)");
    }

    // ================================================================
    //     Bug C (2026-06-29) — deck-sealed join/leave guard
    // ----------------------------------------------------------------
    // Root cause: between initDeal (freezes _handRoster + joint pk) and
    // startHand (phase becomes Preflop) the table phase is still
    // Complete/WaitingForPlayers, so joinTable/leaveTable were ALLOWED. A late
    // join there is marked `inHand` by startHand yet absent from the crypto
    // roster the deck was keyed for → permanent brick. initDeal now seals the
    // table; _clearDeck (reset / void) unseals it.
    // ================================================================

    /// @dev initDeal must seal the table the instant it freezes the roster.
    function test_bugC_initDeal_sealsTable() public {
        assertFalse(tables.handSealed(TABLE_ID), "unsealed before initDeal");
        _seed();
        assertTrue(tables.handSealed(TABLE_ID), "sealed after initDeal");
    }

    /// @dev A late join in the sealed (initDeal → startHand) window must revert
    ///      with HandRosterSealed — the airtight form of the play-hand guard.
    function test_bugC_joinRejectedWhileSealed() public {
        // 3-seat table, only seats 0+1 filled → roster {0,1}; seat 2 free.
        bytes32 t = keccak256("bugc-join-sealed");
        tables.createTable(t, 3, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        tables.authorizeSystem(t, address(deals));
        address a0 = makeAddr("bugc-a0");
        address a1 = makeAddr("bugc-a1");
        vm.prank(a0); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(a1); tables.joinTable(t, 1, bytes32(0), 500);
        _seedAt(t, a0, a1); // publishSessionPk ×2 + initDeal → seals
        assertTrue(tables.handSealed(t), "sealed after initDeal");

        address late = makeAddr("bugc-latecomer");
        vm.prank(late);
        vm.expectRevert(TableSystem.HandRosterSealed.selector);
        tables.joinTable(t, 2, bytes32(0), 500);
    }

    /// @dev A leave in the sealed window must also revert (non-tournament table;
    ///      tournament-bound tables already forbid leave entirely).
    function test_bugC_leaveRejectedWhileSealed() public {
        _seed(); // TABLE_ID sealed; dealer1/dealer2 seated; no tournament binding
        assertTrue(tables.handSealed(TABLE_ID), "sealed after initDeal");
        vm.prank(dealer1);
        vm.expectRevert(TableSystem.HandRosterSealed.selector);
        tables.leaveTable(TABLE_ID);
    }

    /// @dev resetDealForNextHand clears the deck via _clearDeck → unseals, so the
    ///      next seating window reopens. The void path (_slashShuffleOffender)
    ///      shares the SAME _clearDeck unseal line, so it is covered structurally.
    function test_bugC_resetUnsealsTable() public {
        bytes32 t = keccak256("bugc-reset-unseal");
        _bringToComplete(t);                 // initDeal sealed it; hand → Complete
        assertTrue(tables.handSealed(t), "still sealed at Complete (deck not yet cleared)");
        deals.resetDealForNextHand(t);       // _clearDeck → unseal
        assertFalse(tables.handSealed(t), "unsealed after reset");
    }

    /// @dev After unseal, a fresh join in the open seat succeeds again — proving
    ///      the guard is a transient window, not a permanent lock.
    function test_bugC_joinReopensAfterUnseal() public {
        bytes32 t = keccak256("bugc-join-reopen");
        tables.createTable(t, 3, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(this));
        tables.authorizeSystem(t, address(deals));
        address a0 = makeAddr("reopen-a0");
        address a1 = makeAddr("reopen-a1");
        vm.prank(a0); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(a1); tables.joinTable(t, 1, bytes32(0), 500);
        _seedAt(t, a0, a1);                  // seal
        // Take the sealed hand to Complete, then reset to unseal.
        tables.startHand(t);
        tables.markSettled(t, TableSystem.HandSettlement.SettledByShowdown);
        tables.endHand(t);
        deals.resetDealForNextHand(t);
        assertFalse(tables.handSealed(t), "unsealed after reset");
        address late = makeAddr("reopen-latecomer");
        vm.prank(late);
        tables.joinTable(t, 2, bytes32(0), 500); // now allowed
        assertEq(tables.getSeat(t, 2).player, late, "late joiner seated after unseal");
    }
}
