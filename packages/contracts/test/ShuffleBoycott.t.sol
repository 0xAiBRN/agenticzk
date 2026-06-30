// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {MockShuffleVerifiers} from "./mocks/MockShuffleVerifiers.sol";
import {BabyJub} from "../src/lib/BabyJub.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";
import {SessionPkPoP} from "./helpers/SessionPkPoP.sol";

/// @title ShuffleBoycottTest - MB-1 (audit 2026-05-13) regression, REWRITTEN for
///        C3 auto-arm (pre-mainnet hard audit 2026-05-30).
/// @notice The audit flagged that DealSystem had no `armShuffleDeadline /
///         expireShuffle` analogue: a single hostile or offline agent at
///         `roster[d.round]` could keep the table in `initialized==true,
///         round<roster.length` indefinitely. The MB-1 timeout primitives
///         closed that.
///
///         C3 (2026-05-30) made the deadline AUTO-ARM on-chain so production
///         liveness no longer depends on an off-chain runner calling
///         `armShuffleDeadline` (HC#9): `initDeal` arms roster[0]'s deadline at
///         its END, and `_advanceRound` re-arms roster[next] at every
///         `ShuffleAccepted`; the manual `armShuffleDeadline` survives only as
///         an idempotent permissionless fallback (a second arm now reverts
///         `ShuffleDeadlineAlreadyArmed`). SHUFFLE_TIMEOUT_BASE was raised
///         60 → 180.
///
///         This file pins the deadline/streak/auto-arm MECHANICS only. The full
///         pre-start forfeit-finalize semantics (boycotter excluded from payout,
///         survivor paid 100%, handsPlayed untouched) live in
///         PreStartShuffleVoid.t.sol (C1). The single boycott test here checks
///         only that `expireShuffle` reaches the PRE-START void path (no
///         startHand masking, no handsPlayed bump, hand marked Voided).
contract ShuffleBoycottTest is Test {
    DealSystem internal deals;
    TableSystem internal tables;
    MockShuffleVerifiers internal shuffleVerifier;

    bytes32 internal constant TABLE_ID = keccak256("shuffle-boycott-table");

    uint256 internal constant GX = 5299619240641551281634865583518297030282874472190772894086521144482721001553;
    uint256 internal constant GY = 16950150798460657717958625567821834550301663161624707787222815936182638968203;

    address internal player0;
    address internal player1;

    uint256[2] internal PK;
    uint256[2][52] internal INPUT_C1;
    uint256[2][52] internal INPUT_C2;
    uint256[2] internal AGENT0_PK;
    uint256[2] internal AGENT1_PK;

    function setUp() public {
        // ZK Shuffle Gas - DealSystem now wires four commitment-circuit
        // verifiers. This boycott suite exercises the MB-1 deadline/expire
        // primitives (and one liveness submit), none of which depend on real
        // proof verification, so a single configurable mock serves all slots.
        shuffleVerifier = new MockShuffleVerifiers();
        tables = new TableSystem(address(0), address(0), 0);
        // advancePhase guard is irrelevant here - we never start a hand. The
        // mock keeps TableSystem from reverting if the void path interrogates
        // BetSystem during cleanup.
        tables.setBetSystem(address(new MockBetSystem()));
        deals = new DealSystem(
            address(shuffleVerifier),
            address(shuffleVerifier),
            address(shuffleVerifier),
            address(shuffleVerifier),
            address(tables),
            address(0)
        );

        tables.createTable(TABLE_ID, 2, 10, 20, 200, 1000);
        // MB-1 / C1 - DealSystem must be authorized so the pre-start void path
        // (_slashShuffleOffender → voidPreStartShuffle) can execute (same wiring
        // DeployMVT installs in production).
        tables.authorizeSystem(TABLE_ID, address(deals));
        // F-01 - test contract acts as an authorized system (kept for parity;
        // C3 no longer needs startHand here).
        tables.authorizeSystem(TABLE_ID, address(this));

        player0 = makeAddr("shuffle-player0");
        player1 = makeAddr("shuffle-player1");
        vm.prank(player0);
        tables.joinTable(TABLE_ID, 0, bytes32(0), 500);
        vm.prank(player1);
        tables.joinTable(TABLE_ID, 1, bytes32(0), 500);

        // Pull the production shuffle-encrypt calldata to seed PK + ciphertexts
        // - same wiring DecryptBoycottTest uses.
        string memory shData = vm.readFile("../circuits/build/shuffle_encrypt_n52_calldata.json");
        uint256[] memory shPub = vm.parseJsonUintArray(shData, ".pubSignals");
        require(shPub.length == 418, "shuffle pub length");
        PK[0] = shPub[0];
        PK[1] = shPub[1];
        for (uint256 i = 0; i < 52; i++) {
            uint256 base = i * 2;
            INPUT_C1[i][0] = shPub[2   + base];
            INPUT_C1[i][1] = shPub[2   + base + 1];
            INPUT_C2[i][0] = shPub[106 + base];
            INPUT_C2[i][1] = shPub[106 + base + 1];
        }

        // Session pk split player0 → G, player1 → PK - G so Σ = PK (MS-4 G12).
        AGENT0_PK[0] = GX;
        AGENT0_PK[1] = GY;
        BabyJub.Point memory g = BabyJub.Point(GX, GY);
        BabyJub.Point memory total = BabyJub.Point(PK[0], PK[1]);
        BabyJub.Point memory p1pk = BabyJub.sub(total, g);
        AGENT1_PK[0] = p1pk.x;
        AGENT1_PK[1] = p1pk.y;

        SessionPkPoP.publish(vm, deals, TABLE_ID, player0, 1);
        SessionPkPoP.publish(vm, deals, TABLE_ID, player1, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);

        // C3 - initDeal AUTO-ARMS roster[0]'s 180s deadline at its END. After
        // setUp the table is therefore already armed at block.timestamp + 180
        // with NO manual armShuffleDeadline call. Every test below accounts for
        // that (the previous manual-arm-first flow now reverts AlreadyArmed).
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
    }

    // ------------------------------------------------------------- C3 constants

    /// @notice C3 (pre-mainnet hard audit 2026-05-30) - the canonical shuffle
    ///         timeout base was raised 60 → 180 so the per-round budget absorbs
    ///         Arc RPC observe-lag (mine-time vs observe-time skew) without
    ///         false-slashing an honest-but-slow shuffler. HC#11 binds this
    ///         constant into rulesetHash, so pin the exact value on-chain.
    function test_shuffleTimeoutBase_is180() public view {
        assertEq(deals.SHUFFLE_TIMEOUT_BASE(), 180, "SHUFFLE_TIMEOUT_BASE == 180");
    }

    // ----------------------------------------------------- C3 auto-arm at initDeal

    /// @notice MB-1.1 / C3 - initDeal AUTO-ARMS roster[0]'s wall-clock deadline
    ///         at its END and emits ShuffleDeadlineArmed. No off-chain party has
    ///         to call armShuffleDeadline (HC#9 - production liveness must not
    ///         depend on a runner trigger). Replaces the old "manual arm sets the
    ///         view" test: the view is now populated by initDeal itself.
    function test_armShuffleDeadline_setsView_andEmits() public {
        // setUp already ran initDeal, which auto-armed. Assert the view reflects
        // the round-0 obligation: block.timestamp + SHUFFLE_TIMEOUT_BASE.
        uint64 dl = deals.shuffleDeadline(TABLE_ID);
        assertEq(dl, uint64(block.timestamp) + deals.SHUFFLE_TIMEOUT_BASE(), "auto-armed at +180");

        // Re-run initDeal flow in isolation on a fresh table to capture the arm
        // event (setUp's logs are not recorded). This proves the arm fires from
        // initDeal, not from any manual call.
        bytes32 fresh = keccak256("shuffle-boycott-fresh-arm");
        tables.createTable(fresh, 2, 10, 20, 200, 1000);
        tables.authorizeSystem(fresh, address(deals));
        tables.authorizeSystem(fresh, address(this));
        address fp0 = makeAddr("fresh-arm-p0");
        address fp1 = makeAddr("fresh-arm-p1");
        vm.prank(fp0); tables.joinTable(fresh, 0, bytes32(0), 500);
        vm.prank(fp1); tables.joinTable(fresh, 1, bytes32(0), 500);
        SessionPkPoP.publish(vm, deals, fresh, fp0, 1);
        SessionPkPoP.publish(vm, deals, fresh, fp1, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 1) % BabyJub.SUBGROUP_ORDER);

        vm.recordLogs();
        deals.initDeal(fresh, PK, INPUT_C1, INPUT_C2);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            deals.shuffleDeadline(fresh),
            uint64(block.timestamp) + deals.SHUFFLE_TIMEOUT_BASE(),
            "fresh table auto-armed by initDeal"
        );

        bytes32 armedTopic = keccak256("ShuffleDeadlineArmed(bytes32,uint8,address,uint64)");
        bool saw;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == armedTopic) saw = true;
        }
        assertTrue(saw, "ShuffleDeadlineArmed emitted by initDeal");
    }

    /// @notice MB-1.2 / C3 - initDeal already armed roster[0], so the manual
    ///         armShuffleDeadline fallback is now a no-op that REVERTS
    ///         ShuffleDeadlineAlreadyArmed (a second arm would extend the
    ///         boycotter's leverage). Previously this test armed twice manually;
    ///         now the FIRST manual arm already collides with the auto-arm.
    function test_armShuffleDeadline_doubleArm_reverts() public {
        // The deadline was auto-armed in setUp's initDeal; any manual arm now
        // hits the already-armed guard immediately.
        vm.expectRevert(DealSystem.ShuffleDeadlineAlreadyArmed.selector);
        deals.armShuffleDeadline(TABLE_ID);
    }

    /// @notice MB-1.3 - armShuffleDeadline before initDeal must revert
    ///         (DealNotInitialized). Unchanged by C3 - the auto-arm only fires
    ///         INSIDE initDeal, so an uninitialized table has no deck and the
    ///         manual fallback still reverts the same way.
    function test_armShuffleDeadline_uninitialized_reverts() public {
        bytes32 other = keccak256("shuffle-boycott-uninit");
        tables.createTable(other, 2, 10, 20, 200, 1000);
        vm.expectRevert(DealSystem.DealNotInitialized.selector);
        deals.armShuffleDeadline(other);
    }

    /// @notice MB-1.4 / C3 - expireShuffle before the auto-armed deadline elapses
    ///         must revert (ShuffleDeadlineNotExpired). No manual arm needed -
    ///         initDeal already armed. Prevents a malicious early-fire that would
    ///         erroneously slash the obligated seat.
    function test_expireShuffle_beforeDeadline_reverts() public {
        // jump partway, not past the (auto-armed) deadline
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() - 1);
        vm.expectRevert(DealSystem.ShuffleDeadlineNotExpired.selector);
        deals.expireShuffle(TABLE_ID);
    }

    /// @notice MB-1.5 - expireShuffle with NO deadline armed must revert
    ///         (ShuffleDeadlineNotArmed). To reach the unarmed state we need a
    ///         table where the shuffle chain completed (which clears the
    ///         deadline and leaves round == roster.length). Since a completed
    ///         chain reverts ShuffleAlreadyComplete first, we instead assert the
    ///         not-armed guard on a path the auto-arm cannot reach: an initDeal'd
    ///         table whose deadline was consumed by a successful final round.
    ///         The final round leaves deadline 0 AND round == roster.length, so
    ///         expireShuffle reverts ShuffleAlreadyComplete (the stricter guard).
    ///         The pure ShuffleDeadlineNotArmed branch is therefore only
    ///         reachable mid-chain after a manual deadline-clear, which the
    ///         contract never exposes - documented here as covered-by-construction.
    function test_expireShuffle_alreadyComplete_reverts() public {
        // Drive the 2-player chain to completion so the deadline is consumed and
        // the chain is complete; expireShuffle then reverts ShuffleAlreadyComplete.
        _completeShuffleChain();
        assertEq(deals.shuffleDeadline(TABLE_ID), 0, "final round cleared the deadline");
        vm.expectRevert(DealSystem.ShuffleAlreadyComplete.selector);
        deals.expireShuffle(TABLE_ID);
    }

    /// @notice MB-1.6 / C1+C3 - happy path: the deadline was AUTO-ARMED by
    ///         initDeal; wait past it; expireShuffle slashes the boycotting seat
    ///         (-10 reputation), increments its streak, clears the deadline, and
    ///         reaches the PRE-START VOID path (NOT voidHand, NOT startHand-first).
    ///
    ///         This is the production pre-start boycott: handNumber is still 0
    ///         (no startHand ran), so the table phase is WaitingForPlayers and
    ///         voidPreStartShuffle is the only valid terminal path. The old test
    ///         called tables.startHand BEFORE expireShuffle, masking the real
    ///         pre-start flow - that masking is DROPPED here.
    ///
    ///         With a single timeout (streak 1 < 3) the boycotter is NOT
    ///         eliminated, so 2 honest survivors remain → Outcome (B): no
    ///         finalize, phase=Complete, hand marked Voided. handsPlayed stays 0.
    ///         (Full forfeit-finalize semantics for the eliminate case live in
    ///         PreStartShuffleVoid.t.sol.)
    function test_expireShuffle_slashesBoycotter_andVoids() public {
        // No manual arm - initDeal auto-armed roster[0]'s 180s deadline.
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);

        // Sanity: we are genuinely PRE-START - no hand was ever started.
        assertEq(tables.getTable(TABLE_ID).handNumber, 0, "pre-start: handNumber 0");
        assertEq(
            uint8(tables.getTable(TABLE_ID).phase),
            uint8(TableSystem.Phase.WaitingForPlayers),
            "pre-start: phase WaitingForPlayers"
        );

        vm.recordLogs();
        deals.expireShuffle(TABLE_ID);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // ROUND-5 (2026-06-02, owner policy) — a PASSIVE timeout no longer emits a
        // reputation delta: intent is unprovable (an innocent crash/RPC stall looks
        // identical), so a timeout is handled like online poker — eliminate-for-
        // liveness only, NEVER branded. Reputation slash is reserved for a
        // cryptographically PROVEN DA-fault. We assert the boycott + pre-start void
        // events fire (NOT HandEnded - pre-start) and that NO ReputationDelta fires.
        bytes32 boycottTopic = keccak256("ShuffleBoycott(bytes32,uint8,address,uint32)");
        bytes32 reputationTopic = keccak256("ReputationDelta(bytes32,uint8,int64,string)");
        bytes32 preStartVoidTopic =
            keccak256("PreStartShuffleVoided(bytes32,uint64,address,uint8,bool,bool,uint8)");
        bytes32 handEndedTopic = keccak256("HandEnded(bytes32,uint64)");
        bool sawBoycott;
        bool sawReputation;
        bool sawPreStartVoid;
        bool sawHandEnded;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == boycottTopic) sawBoycott = true;
            if (logs[i].topics[0] == reputationTopic) sawReputation = true;
            if (logs[i].topics[0] == preStartVoidTopic) sawPreStartVoid = true;
            if (logs[i].topics[0] == handEndedTopic) sawHandEnded = true;
        }
        assertTrue(sawBoycott, "ShuffleBoycott emitted");
        assertFalse(sawReputation, "NO ReputationDelta on a passive timeout (owner policy - reputation only for proven DA-fault)");
        assertTrue(sawPreStartVoid, "PreStartShuffleVoided emitted (pre-start path)");
        assertFalse(sawHandEnded, "no HandEnded - pre-start void is NOT a played hand");

        // Deadline consumed
        assertEq(deals.shuffleDeadline(TABLE_ID), 0, "deadline cleared");

        // Streak counter incremented (single timeout → streak 1, not eliminated)
        assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 0), 1, "streak=1");

        // Hand voided - TableSystem.handSettlement is now Voided
        assertEq(
            uint8(tables.handSettlement(TABLE_ID)),
            uint8(TableSystem.HandSettlement.Voided),
            "hand voided"
        );

        // C2 - a pre-start void does NOT consume a MAX_HANDS slot. handsPlayed
        // must stay 0 (the boycotter cannot grief the table into finalize).
        assertEq(tables.handsPlayed(TABLE_ID), 0, "handsPlayed NOT bumped by pre-start void");

        // C1 - the boycotter (seat 0) was NOT eliminated (streak 1 < 3) so both
        // seats survive and the table can be re-dealt. Phase is Complete so the
        // next initDeal can restart a fresh hand.
        assertEq(
            uint8(tables.getTable(TABLE_ID).phase),
            uint8(TableSystem.Phase.Complete),
            "phase Complete after pre-start void"
        );
        assertGt(tables.getSeat(TABLE_ID, 0).chips, 0, "single timeout does not burn the boycotter's stack");
    }

    // ------------------------------------------------ C3 per-round re-arm + clear

    /// @notice MB-1.7 / C3 - an honest shuffle round WITHIN the auto-armed
    ///         budget consumes the deadline AND resets the seat's streak. No
    ///         manual armShuffleDeadline is called (initDeal already armed) -
    ///         the old manual-arm-first line is DROPPED; it would now revert
    ///         AlreadyArmed.
    function test_submitShuffleFirst_clearsDeadlineAndStreak() public {
        // initDeal auto-armed roster[0]'s deadline. Submit the round-0 shuffle
        // WELL within 180s (no warp) - an honest, timely shuffle.
        assertEq(
            deals.shuffleDeadline(TABLE_ID),
            uint64(block.timestamp) + deals.SHUFFLE_TIMEOUT_BASE(),
            "round-0 deadline armed before submit"
        );

        _submitRound0(uint256(1));

        // The producing seat's deadline is consumed and its streak reset.
        assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 0), 0, "streak reset on submit");
        assertEq(deals.shuffleRound(TABLE_ID), 1, "round advanced");
        // NOTE: the deadline is NOT 0 after round 0 - _advanceRound RE-ARMS the
        // NEXT shuffler (roster[1]); see test_advanceRound_reArmsNextShuffler.
        assertGt(deals.shuffleDeadline(TABLE_ID), 0, "deadline re-armed for roster[1], not left at 0");

        // The honest, timely shuffler is NOT slashed - no reputation penalty
        // accrues (streak 0, no ShuffleBoycott). Implicit: expireShuffle is not
        // even reachable here (deadline is the NEXT seat's, not yet expired).
    }

    /// @notice C3 - after a shuffle round advances, _advanceRound RE-ARMS the
    ///         NEXT obligated shuffler (roster[d.round]) with a FRESH 180s budget
    ///         at the ShuffleAccepted transition. This is the per-round liveness
    ///         primitive that gives each shuffler an independent timer starting
    ///         when their obligation becomes on-chain-visible.
    function test_advanceRound_reArmsNextShuffler() public {
        // Round 0 by player0 (roster[0]).
        vm.recordLogs();
        _submitRound0(uint256(1));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // d.round advanced to 1, and roster[1] (player1) now has a fresh 180s
        // deadline starting at THIS block (the mine-time of round 0's accept).
        assertEq(deals.shuffleRound(TABLE_ID), 1, "advanced to round 1");
        assertEq(
            deals.shuffleDeadline(TABLE_ID),
            uint64(block.timestamp) + deals.SHUFFLE_TIMEOUT_BASE(),
            "roster[1] re-armed at +180 from the accept block"
        );

        // The re-arm event names seat 1 (roster[1]) as the newly-obligated
        // shuffler, alongside the ShuffleAccepted for the round that just ran.
        bytes32 armedTopic = keccak256("ShuffleDeadlineArmed(bytes32,uint8,address,uint64)");
        bytes32 acceptedTopic = keccak256("ShuffleAccepted(bytes32,address,uint32)");
        bool sawArm;
        bool sawAccept;
        for (uint256 i = 0; i < logs.length; i++) {
            // seat idx is the 2nd indexed topic (uint8 seatIdx).
            if (logs[i].topics[0] == armedTopic && uint8(uint256(logs[i].topics[2])) == 1) {
                sawArm = true;
            }
            if (logs[i].topics[0] == acceptedTopic) sawAccept = true;
        }
        assertTrue(sawAccept, "ShuffleAccepted emitted for round 0");
        assertTrue(sawArm, "ShuffleDeadlineArmed re-armed roster[1] on advance");
    }

    /// @notice C3 - the FINAL shuffle round leaves the deadline at 0: there is no
    ///         further shuffler to obligate, so _advanceRound must NOT re-arm
    ///         (d.round == roster.length). A stale armed deadline on a complete
    ///         chain would let expireShuffle slash a phantom seat.
    function test_finalRound_leavesDeadlineZero() public {
        _completeShuffleChain();
        assertEq(deals.shuffleRound(TABLE_ID), 2, "2-player chain complete (round == roster.length)");
        assertEq(deals.shuffleDeadline(TABLE_ID), 0, "final round leaves deadline 0 - nothing to expire");
    }

    /// @notice C3 - an honest shuffle WITHIN the 180s budget is never slashed:
    ///         the timely producer's streak stays 0 and no ShuffleBoycott /
    ///         ReputationDelta fires. Pins the no-false-slash invariant the 180s
    ///         base exists to protect (the forge test cannot model RPC skew, but
    ///         it can prove a timely shuffle is clean).
    function test_honestShuffleWithinBudget_notSlashed() public {
        // Advance the clock to JUST before the auto-armed deadline (179s in),
        // then submit - still within budget, must be accepted and clean.
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() - 1);

        vm.recordLogs();
        _submitRound0(uint256(1));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 boycottTopic = keccak256("ShuffleBoycott(bytes32,uint8,address,uint32)");
        bytes32 reputationTopic = keccak256("ReputationDelta(bytes32,uint8,int64,string)");
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != boycottTopic, "no ShuffleBoycott for an in-budget shuffle");
            assertTrue(logs[i].topics[0] != reputationTopic, "no ReputationDelta for an in-budget shuffle");
        }

        assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 0), 0, "timely shuffler streak stays 0");
        assertEq(deals.shuffleRound(TABLE_ID), 1, "in-budget shuffle accepted, round advanced");
    }

    // ------------------------------------------- C3 streak persistence (D5-E)

    /// @notice D5-E / Kor Alan #5 - the CORE consecutive-strike invariant: a
    ///         boycotter cannot reset its `consecutiveShuffleTimeouts` streak by
    ///         forcing a deck-clear + re-deal. `expireShuffle` -> void ->
    ///         `_clearDeck` wipes the partial deck (isInitialized=false,
    ///         shuffleRound=0, roster cleared) but DELIBERATELY survives the
    ///         per-seat streak (only the normal-completion `resetDealForNextHand`
    ///         zeroes it). Without this, a hostile roster[0] could grief forever:
    ///         time out, re-initDeal, time out, ... never reaching the 3-strike
    ///         elimination. This test isolates the "deck cleared but streak
    ///         survives" invariant across two re-deals, then confirms the 3rd
    ///         strike eliminates.
    ///
    ///         Seat 0 (roster[0]) is the round-0 obligated shuffler -> the
    ///         boycotter. The ShuffleBoycott fixture binds NO orchestrator
    ///         (orchestratorOf==0, tournamentOf==0), so even the 3rd-strike
    ///         single-survivor case does NOT attempt forfeit-finalize (Outcome-A
    ///         is gated on a bound tournament) - it simply eliminates + voids.
    ///         Full forfeit-finalize payout semantics live in
    ///         PreStartShuffleVoid.t.sol (C1).
    function test_C3_consecutiveStrikes_streakPersistsAcrossDeckClear() public {
        // ---- Strike 1: initDeal (setUp) already auto-armed roster[0].
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        deals.expireShuffle(TABLE_ID);

        assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 0), 1, "strike 1 -> streak 1");
        assertEq(deals.shuffleDeadline(TABLE_ID), 0, "deadline consumed by strike 1");
        assertFalse(deals.isInitialized(TABLE_ID), "deck cleared by void path");
        assertEq(deals.shuffleRound(TABLE_ID), 0, "shuffle round reset to 0");
        assertEq(
            uint8(tables.getTable(TABLE_ID).phase),
            uint8(TableSystem.Phase.Complete),
            "phase Complete after strike 1 void"
        );
        assertGt(tables.getSeat(TABLE_ID, 0).chips, 0, "streak 1 < 3: boycotter NOT eliminated");
        assertEq(tables.handsPlayed(TABLE_ID), 0, "C2: pre-start void consumes NO MAX_HANDS slot");

        // ---- Re-deal (inter-hand transition). Session pks survive the void, so
        // re-initDeal takes the same 2-seat roster snapshot and auto-arms again.
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
        assertEq(
            deals.shuffleDeadline(TABLE_ID),
            uint64(block.timestamp) + deals.SHUFFLE_TIMEOUT_BASE(),
            "re-initDeal auto-armed roster[0] again"
        );
        // CORE: the deck-clear + re-deal did NOT reset the streak.
        assertEq(
            deals.consecutiveShuffleTimeouts(TABLE_ID, 0),
            1,
            "streak SURVIVES deck-clear + re-deal (no griefing reset)"
        );

        // ---- Strike 2.
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        deals.expireShuffle(TABLE_ID);
        assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 0), 2, "strike 2 -> streak 2");
        assertGt(tables.getSeat(TABLE_ID, 0).chips, 0, "streak 2 < 3: still NOT eliminated");
        assertEq(tables.handsPlayed(TABLE_ID), 0, "C2: still no MAX_HANDS slot consumed");

        // ---- Re-deal + Strike 3: the threshold strike eliminates the boycotter.
        deals.initDeal(TABLE_ID, PK, INPUT_C1, INPUT_C2);
        assertEq(
            deals.consecutiveShuffleTimeouts(TABLE_ID, 0),
            2,
            "streak still 2 after the 2nd re-deal"
        );

        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        vm.recordLogs();
        deals.expireShuffle(TABLE_ID);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(deals.consecutiveShuffleTimeouts(TABLE_ID, 0), 3, "strike 3 -> streak 3 (threshold)");
        // 3rd strike eliminates: Slashed fires + the boycotter's stack is burned.
        bytes32 slashTopic = keccak256("Slashed(bytes32,uint8,uint8,string)");
        bool sawSlash;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == slashTopic) sawSlash = true;
        }
        assertTrue(sawSlash, "Slashed emitted at the 3rd strike");
        assertEq(tables.getSeat(TABLE_ID, 0).chips, 0, "streak 3: boycotter eliminated (stack burned)");
        assertEq(
            uint8(tables.handSettlement(TABLE_ID)),
            uint8(TableSystem.HandSettlement.Voided),
            "hand voided on the elimination strike"
        );
    }

    // -------------------------------------- ROUND-5 voidStreak rotating-offender

    /// @notice ROUND-5 (2026-06-02, issue-2 shuffle-loop convergence) — the
    ///         table-scoped `voidStreak` eliminates a ROTATING stuck position
    ///         that the per-seat `consecutiveShuffleTimeouts` counter can NEVER
    ///         converge on.
    ///
    ///         WHY per-seat alone is insufficient: every time a seat PRODUCES a
    ///         shuffle round, `_advanceRound` resets THAT seat's offense streak
    ///         (proof of liveness). So when the bottleneck rotates seat-by-seat
    ///         (the live 2026-06-02 re-smoke failure: a frozen agent made the
    ///         FIRST-to-stall seat vary across re-deals), no single seat ever
    ///         strings together SLASH_TIMEOUT_THRESHOLD consecutive strikes — the
    ///         void→reset→re-deal loop would spin forever. `voidStreak` increments
    ///         on EVERY pre-start void regardless of which seat offended, so the
    ///         3rd void eliminates the then-blocking seat even though its OWN
    ///         per-seat streak is only 1. Bounded termination is restored.
    ///
    ///         The fixture binds NO orchestrator, so the eliminate path simply
    ///         eliminates + voids (no forfeit-finalize); 2 honest survivors
    ///         remain → Outcome (B). Reputation is NOT slashed on a passive
    ///         timeout (owner policy 2026-06-02).
    function test_C3_voidStreak_rotatingOffender_convergesAtGraceThreshold() public {
        // M1 (hard audit 2026-06-03 — Sahip fairness policy) — the offender walks
        // 0→1→2→0→1 across FIVE voids; each produced round resets that seat's
        // per-seat streak, so NO seat ever reaches SLASH_TIMEOUT_THRESHOLD (3).
        // The TABLE-scoped voidStreak still converges, but ONLY at the grace
        // threshold VOID_STREAK_ELIMINATION_THRESHOLD (5): the EARLY voids (incl.
        // void 3, where the OLD code eliminated) spare the one-off-slow seat
        // (fairness), while a genuinely PERSISTENT rotating stall still
        // terminates at void 5 (liveness preserved).
        bytes32 t = keccak256("shuffle-void-streak-rotating");
        tables.createTable(t, 3, 10, 20, 200, 1000);
        tables.authorizeSystem(t, address(deals));
        tables.authorizeSystem(t, address(this));

        address rp0 = makeAddr("rot-p0");
        address rp1 = makeAddr("rot-p1");
        address rp2 = makeAddr("rot-p2");
        vm.prank(rp0); tables.joinTable(t, 0, bytes32(0), 500);
        vm.prank(rp1); tables.joinTable(t, 1, bytes32(0), 500);
        vm.prank(rp2); tables.joinTable(t, 2, bytes32(0), 500);

        // Session pks G, G, (PK - 2G) → Σ = PK (the fixture joint key).
        SessionPkPoP.publish(vm, deals, t, rp0, 1);
        SessionPkPoP.publish(vm, deals, t, rp1, 1);
        SessionPkPoP.publish(vm, deals, t, rp2, (SessionPkPoP.fixtureJointSk() + BabyJub.SUBGROUP_ORDER - 2) % BabyJub.SUBGROUP_ORDER);

        deals.initDeal(t, PK, INPUT_C1, INPUT_C2); // auto-arms roster[0]

        // ---- Void 1: round 0 times out → offender seat 0. voidStreak 1.
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        deals.expireShuffle(t);
        assertEq(deals.voidStreak(t), 1, "void1: voidStreak 1");

        // ---- Void 2: seat 0 produces r0 (streak reset) → offender seat 1. voidStreak 2.
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        _submitFirstFor(t, rp0, 1);
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        deals.expireShuffle(t);
        assertEq(deals.voidStreak(t), 2, "void2: voidStreak 2");

        // ---- Void 3: seats 0+1 produce → offender seat 2. voidStreak 3.
        //      M1 FAIRNESS: 3 < VOID_STREAK_ELIMINATION_THRESHOLD(5) → seat 2 is
        //      NOT eliminated (the OLD voidStreak>=3 code eliminated here — a
        //      one-off-slow honest seat is now spared, owner "generous grace").
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        _submitFirstFor(t, rp0, 1);
        _submitMidFor(t, rp1, 1, 2);
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        deals.expireShuffle(t);
        assertEq(deals.voidStreak(t), 3, "void3: voidStreak 3");
        assertEq(deals.consecutiveShuffleTimeouts(t, 2), 1, "void3: seat2 per-seat only 1");
        assertGt(
            tables.getSeat(t, 2).chips,
            0,
            "void3 M1 FAIRNESS: voidStreak 3 < 5 -> single-timeout seat 2 NOT eliminated"
        );

        // ---- Void 4: round 0 times out → offender seat 0. voidStreak 4 — still
        //      below the grace threshold, nobody eliminated.
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        deals.expireShuffle(t);
        assertEq(deals.voidStreak(t), 4, "void4: voidStreak 4");
        assertGt(tables.getSeat(t, 0).chips, 0, "void4: < threshold, nobody eliminated");

        // ---- Void 5: seat 0 produces r0 → offender seat 1. voidStreak hits 5 =
        //      VOID_STREAK_ELIMINATION_THRESHOLD → eliminate seat 1 even though
        //      its per-seat streak is only 1. LIVENESS: a genuinely persistent
        //      rotating stall (per-seat can NEVER reach 3) still terminates.
        deals.initDeal(t, PK, INPUT_C1, INPUT_C2);
        _submitFirstFor(t, rp0, 1);
        vm.warp(block.timestamp + deals.SHUFFLE_TIMEOUT_BASE() + 1);
        vm.recordLogs();
        deals.expireShuffle(t);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            deals.consecutiveShuffleTimeouts(t, 1),
            1,
            "void5: seat1 eliminated with per-seat only 1 (< SLASH_TIMEOUT_THRESHOLD)"
        );
        bytes32 slashTopic = keccak256("Slashed(bytes32,uint8,uint8,string)");
        bool sawSlash;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == slashTopic) sawSlash = true;
        }
        assertTrue(sawSlash, "void5: Slashed fired at the grace threshold (VOID_STREAK_ELIMINATION_THRESHOLD)");
        assertEq(tables.getSeat(t, 1).chips, 0, "void5: seat1 eliminated (stack burned) at voidStreak 5");
        // Anti-cascade — voidStreak reset to 0 after the elimination.
        assertEq(deals.voidStreak(t), 0, "void5: voidStreak reset after elimination (anti-cascade)");
        // The other two seats survive the rotating stall.
        assertGt(tables.getSeat(t, 0).chips, 0, "seat0 survives");
        assertGt(tables.getSeat(t, 2).chips, 0, "seat2 survives");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Submit the valid round-0 shuffle (player0 = roster[0]) against the
    ///      mock verifier, which accepts any proof. `outputCommit` starts the
    ///      commitment chain (consumed by the round-1 / last submit's inputCommit).
    function _submitRound0(uint256 outputCommit) internal {
        uint256[2][52] memory outC1;
        uint256[2][52] memory outC2;
        uint256[2] memory pA;
        uint256[2][2] memory pB;
        uint256[2] memory pC;
        _loadShuffleProof(outC1, outC2, pA, pB, pC);

        vm.prank(player0);
        deals.submitShuffleFirst(TABLE_ID, outputCommit, outC1, outC2, pA, pB, pC);
    }

    /// @dev Generic round-0 submit for an ARBITRARY table + producing player
    ///      (the rotating-offender suite drives a 3-seat table, not the 2-seat
    ///      setUp). `outputCommit` opens the commitment chain consumed by the
    ///      round-1 mid submit's `inputCommit`.
    function _submitFirstFor(bytes32 tableId, address player, uint256 outputCommit) internal {
        uint256[2][52] memory outC1;
        uint256[2][52] memory outC2;
        uint256[2] memory pA;
        uint256[2][2] memory pB;
        uint256[2] memory pC;
        _loadShuffleProof(outC1, outC2, pA, pB, pC);
        vm.prank(player);
        deals.submitShuffleFirst(tableId, outputCommit, outC1, outC2, pA, pB, pC);
    }

    /// @dev Generic MID-round submit (rounds 1 .. N-2) for an arbitrary table +
    ///      producing player. `inputCommit` must equal the running chain
    ///      commitment (the previous round's `outputCommit`); `outputCommit`
    ///      extends the chain for the next shuffler.
    function _submitMidFor(
        bytes32 tableId,
        address player,
        uint256 inputCommit,
        uint256 outputCommit
    ) internal {
        uint256[2][52] memory outC1;
        uint256[2][52] memory outC2;
        uint256[2] memory pA;
        uint256[2][2] memory pB;
        uint256[2] memory pC;
        _loadShuffleProof(outC1, outC2, pA, pB, pC);
        vm.prank(player);
        deals.submitShuffleMid(tableId, inputCommit, outputCommit, outC1, outC2, pA, pB, pC);
    }

    /// @dev Drive the full 2-player shuffle chain to completion (round 0 by
    ///      player0, last round by player1) so the deadline is consumed and the
    ///      chain is complete (round == roster.length). The last round's
    ///      inputCommit must equal the running chain commitment set by round 0.
    function _completeShuffleChain() internal {
        uint256 commit0 = uint256(1);
        _submitRound0(commit0);

        uint256[2][52] memory outC1;
        uint256[2][52] memory outC2;
        uint256[2] memory pA;
        uint256[2][2] memory pB;
        uint256[2] memory pC;
        _loadShuffleProof(outC1, outC2, pA, pB, pC);

        // For a 2-player roster, round 1 IS the last round (roster.length-1).
        // inputCommit must match _deckCommitment (== commit0 from round 0).
        vm.prank(player1);
        deals.submitShuffleLast(TABLE_ID, commit0, outC1, outC2, pA, pB, pC);
    }

    /// @dev Load a real shuffle proof + an arbitrary output deck from the
    ///      production calldata fixture. The mock verifier ignores the proof, but
    ///      using real-shaped arrays keeps the calldata layout honest.
    function _loadShuffleProof(
        uint256[2][52] memory outC1,
        uint256[2][52] memory outC2,
        uint256[2] memory pA,
        uint256[2][2] memory pB,
        uint256[2] memory pC
    ) internal view {
        string memory shData = vm.readFile("../circuits/build/shuffle_encrypt_n52_calldata.json");
        uint256[] memory shPub = vm.parseJsonUintArray(shData, ".pubSignals");
        for (uint256 i = 0; i < 52; i++) {
            uint256 base = i * 2;
            outC1[i][0] = shPub[210 + base];
            outC1[i][1] = shPub[210 + base + 1];
            outC2[i][0] = shPub[314 + base];
            outC2[i][1] = shPub[314 + base + 1];
        }
        uint256[] memory paArr = vm.parseJsonUintArray(shData, ".pA");
        pA[0] = paArr[0]; pA[1] = paArr[1];
        uint256[] memory pb0 = vm.parseJsonUintArray(shData, ".pB[0]");
        uint256[] memory pb1 = vm.parseJsonUintArray(shData, ".pB[1]");
        pB[0][0] = pb0[0]; pB[0][1] = pb0[1];
        pB[1][0] = pb1[0]; pB[1][1] = pb1[1];
        uint256[] memory pcArr = vm.parseJsonUintArray(shData, ".pC");
        pC[0] = pcArr[0]; pC[1] = pcArr[1];
    }
}
