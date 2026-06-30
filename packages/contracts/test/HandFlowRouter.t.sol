// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {HandFlowRouter} from "../src/systems/HandFlowRouter.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {BetSystem} from "../src/systems/BetSystem.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";

/// @title HandFlowRouterTest — caller policy + invariant guard wiring.
/// @dev   Focus: HC#3 (no off-chain coordinator) + HC#10 (contract invariants
///        independent of runner correctness). Verifies that:
///        1. Dealer-first / seated-fallback caller policy holds.
///        2. `startHandAndInitRound` rejects any call where DealSystem is NOT
///           ready to start (Bug C 2026-05-28: zombie hands when reset+start
///           ran in one tx and Hand N+1 had handRoster=[]).
///        3. `resetCryptoForNextHand` remains a separate, independent path.
///
///        Inner system calls (BetSystem.initRound, DealSystem.resetDealForNextHand,
///        DecryptSystem.resetForNextHand) are stubbed via vm.mockCall — those
///        flows have dedicated integration tests elsewhere. TableSystem is the
///        real contract so dealerButton state behaves as in production.
contract HandFlowRouterTest is Test {
    TableSystem internal tables;
    HandFlowRouter internal router;

    // Fake addresses for inner systems — call payloads are intercepted via
    // vm.mockCall. The router constructor casts to the typed contracts but
    // never calls into them outside the mocked selectors below.
    address internal constant FAKE_BET     = address(0xBEEF1);
    address internal constant FAKE_DEAL    = address(0xBEEF2);
    address internal constant FAKE_DECRYPT = address(0xBEEF3);

    bytes32 internal constant TABLE_ID = keccak256("router-test-table");

    address internal admin;
    address internal a0; // seat 0
    address internal a1; // seat 1
    address internal a2; // seat 2
    address internal a3; // seat 3
    address internal outsider; // not seated

    function setUp() public {
        admin    = makeAddr("admin");
        a0       = makeAddr("a0");
        a1       = makeAddr("a1");
        a2       = makeAddr("a2");
        a3       = makeAddr("a3");
        outsider = makeAddr("outsider");

        tables = new TableSystem(address(0), address(0), 0);

        vm.prank(admin);
        tables.createTable(TABLE_ID, 4, 10, 20, 200, 2000);
        vm.prank(a0); tables.joinTable(TABLE_ID, 0, bytes32(0), 1000);
        vm.prank(a1); tables.joinTable(TABLE_ID, 1, bytes32(0), 1000);
        vm.prank(a2); tables.joinTable(TABLE_ID, 2, bytes32(0), 1000);
        vm.prank(a3); tables.joinTable(TABLE_ID, 3, bytes32(0), 1000);

        router = new HandFlowRouter(address(tables), FAKE_BET, FAKE_DEAL, FAKE_DECRYPT);

        // Router must be authorized on the table or TableSystem.startHand will
        // revert with NotAuthorized when the router relays the call.
        vm.prank(admin);
        tables.authorizeSystem(TABLE_ID, address(router));

        // Stub every inner side-effect — selectors taken from the real
        // contracts so any future signature change surfaces at compile time.
        vm.mockCall(FAKE_BET,     abi.encodeWithSelector(BetSystem.initRound.selector,           TABLE_ID), "");
        vm.mockCall(FAKE_DEAL,    abi.encodeWithSelector(DealSystem.resetDealForNextHand.selector, TABLE_ID), "");
        vm.mockCall(FAKE_DECRYPT, abi.encodeWithSelector(DecryptSystem.resetForNextHand.selector,  TABLE_ID), "");
        // 🔴 Bug C 2026-05-28 — router'ın yeni invariant guard'ı. Default
        // `true` → çoğu test happy-path geçer; isReadyToStartHand=false
        // gereken testler kendi içinde mock'u override eder.
        vm.mockCall(
            FAKE_DEAL,
            abi.encodeWithSelector(DealSystem.isReadyToStartHand.selector, TABLE_ID),
            abi.encode(true)
        );
    }

    // ---------------------------------------------------------------
    // First hand bootstrap — no dealer set yet
    // ---------------------------------------------------------------

    function test_firstHand_anySeatedAgent_canStart() public {
        // dealerButton == type(uint8).max before startHand ever runs.
        (uint8 dealerSeat, address dealerAgent) = router.dealerOf(TABLE_ID);
        assertEq(dealerSeat, type(uint8).max, "no dealer before first hand");
        assertEq(dealerAgent, address(0), "no dealer address before first hand");

        vm.prank(a2); // arbitrary seated agent — not seat 0
        router.startHandAndInitRound(TABLE_ID);

        // After startHand the dealer button is set by TableSystem; subsequent
        // calls must come from the new dealer.
        (uint8 seat2, address dealer2) = router.dealerOf(TABLE_ID);
        assertTrue(seat2 != type(uint8).max, "dealer assigned after startHand");
        assertTrue(dealer2 != address(0), "dealer address resolved");
        assertEq(router.lastTriggerBlock(TABLE_ID), block.number, "lastTriggerBlock recorded");
    }

    function test_firstHand_unseatedCaller_reverts() public {
        vm.prank(outsider);
        vm.expectRevert(HandFlowRouter.CallerNotSeated.selector);
        router.startHandAndInitRound(TABLE_ID);
    }

    // ---------------------------------------------------------------
    // Dealer-priority path
    // ---------------------------------------------------------------

    function test_dealerCallsAgain_succeeds_andResetsWindow() public {
        // Bootstrap first hand so dealerButton is populated.
        vm.prank(a0);
        router.startHandAndInitRound(TABLE_ID);
        (, address dealer) = router.dealerOf(TABLE_ID);

        // Same dealer triggers the next call — should always succeed
        // regardless of how few blocks have passed.
        uint256 priorBlock = router.lastTriggerBlock(TABLE_ID);
        vm.roll(block.number + 1);
        vm.prank(dealer);
        router.resetCryptoForNextHand(TABLE_ID);
        assertEq(router.lastTriggerBlock(TABLE_ID), block.number, "window resets on dealer call");
        assertGt(router.lastTriggerBlock(TABLE_ID), priorBlock, "block advanced");
    }

    // ---------------------------------------------------------------
    // Fallback gating
    // ---------------------------------------------------------------

    function test_nonDealer_beforeFallbackWindow_reverts() public {
        vm.prank(a0);
        router.startHandAndInitRound(TABLE_ID);
        (, address dealer) = router.dealerOf(TABLE_ID);

        // Pick a seated agent that is NOT the dealer.
        address nonDealer = (dealer == a1) ? a2 : a1;

        // Move forward a few blocks but stay inside the 30-block window.
        vm.roll(block.number + 5);
        vm.prank(nonDealer);
        vm.expectRevert(HandFlowRouter.NotDealerOrFallback.selector);
        router.resetCryptoForNextHand(TABLE_ID);

        assertFalse(router.fallbackOpen(TABLE_ID), "fallback closed at +5 blocks");
    }

    function test_nonDealer_afterFallbackWindow_succeeds() public {
        vm.prank(a0);
        router.startHandAndInitRound(TABLE_ID);
        (, address dealer) = router.dealerOf(TABLE_ID);
        address nonDealer = (dealer == a1) ? a2 : a1;

        // Roll past the fallback window — equality is sufficient per
        // `block.number >= lastTriggerBlock + FALLBACK_BLOCKS`.
        vm.roll(block.number + router.FALLBACK_BLOCKS());
        assertTrue(router.fallbackOpen(TABLE_ID), "fallback open at exact window");

        vm.prank(nonDealer);
        router.resetCryptoForNextHand(TABLE_ID);
        // Successful fallback call must reset the window so the dealer
        // (or another fallback caller) needs to wait again.
        assertEq(router.lastTriggerBlock(TABLE_ID), block.number, "window reset by fallback caller");
    }

    function test_unseatedCaller_inFallback_reverts() public {
        vm.prank(a0);
        router.startHandAndInitRound(TABLE_ID);

        vm.roll(block.number + router.FALLBACK_BLOCKS());
        // Window open, but caller is not seated → still rejected.
        vm.prank(outsider);
        vm.expectRevert(HandFlowRouter.CallerNotSeated.selector);
        router.resetCryptoForNextHand(TABLE_ID);
    }

    // ---------------------------------------------------------------
    // LIVE-01 (confidence-verify 2026-06-12) — permissionless mechanical advance
    // ---------------------------------------------------------------
    //
    // When a betting round is COMPLETE and no seat has a pending action
    // (currentActor == 0xFF), advancing the phase is a pure mechanical step that
    // bypasses no player decision. It must be callable by ANY observer so a table
    // where every seated player went offline mid-hand can still be driven to a
    // winner-finalize, instead of stranding the chip leader until the 12h
    // equal-refund abandon. When a player's turn is still live, the seated policy holds.

    function test_LIVE01_completedRoundNoActor_unseatedCaller_canAdvance() public {
        // Escape condition: round complete + currentActor == 0xFF. Mock the two
        // reads _isCompletedRoundNoActor makes + the mechanical advance it performs.
        TableSystem.Table memory tbl = TableSystem.Table({
            admin: admin, maxSeats: 4, occupiedCount: 4,
            smallBlind: 10, bigBlind: 20, minBuyIn: 200, maxBuyIn: 2000,
            dealerButton: 0, currentActor: type(uint8).max, // no pending actor
            handNumber: 1, phase: TableSystem.Phase.Preflop
        });
        vm.mockCall(address(tables), abi.encodeWithSelector(TableSystem.getTable.selector, TABLE_ID), abi.encode(tbl));
        BetSystem.RoundState memory rs;
        rs.roundComplete = true;
        vm.mockCall(FAKE_BET, abi.encodeWithSelector(BetSystem.getRound.selector, TABLE_ID), abi.encode(rs));
        vm.mockCall(address(tables), abi.encodeWithSelector(TableSystem.advancePhase.selector, TABLE_ID), abi.encode(TableSystem.Phase.Flop));
        // bet.initRound is already mocked in setUp.

        // A total outsider (never seated) drives the dead table forward.
        vm.prank(outsider);
        TableSystem.Phase newPhase = router.advancePhaseAndInitRound(TABLE_ID);
        assertEq(uint8(newPhase), uint8(TableSystem.Phase.Flop), "outsider advanced the completed round");
    }

    function test_LIVE01_midAction_unseatedCaller_stillRejected() public {
        // Round NOT complete — a player's turn is live (currentActor set by the real
        // startHand) → the escape must NOT fire; the dealer/fallback seated policy
        // holds, so an outsider is rejected. (The currentActor!=0xFF short-circuit in
        // _isCompletedRoundNoActor means bet.getRound is never even consulted here.)
        vm.prank(a0);
        router.startHandAndInitRound(TABLE_ID);
        vm.prank(outsider);
        vm.expectRevert(HandFlowRouter.NotDealerOrFallback.selector);
        router.advancePhaseAndInitRound(TABLE_ID);
    }

    // ---------------------------------------------------------------
    // 🔴 Bug C 2026-05-28 — invariant guard regression (Codex /speak D)
    // ---------------------------------------------------------------
    //
    // Smoke v4 2026-05-28 canlı bug: Hand 1 ✅ tam, Hand 2 ❌ zombie. Eski
    // `startHandAndInitRound` Hand N+1 başlangıcında reset+start birleştirip
    // tek tx'te çalıştırınca handRoster=[] kalıyordu — Hand 2 boyunca shuffle/
    // decrypt/brain action olmadı, showdown'da E_DEAL_NOT_INITIALIZED ret.
    //
    // Yeni invariant: `startHandAndInitRound` SADECE `deal.isReadyToStartHand
    // (tableId) == true` iken çalışır. Caller proper 5-step lifecycle'a
    // uymak zorunda (reset → initDeal → shuffle → start). HC#10 — kontrat
    // garantisi runner'dan bağımsız: eski agent/MCP drift/stale RPC yanlış
    // çağrı atarsa REVERT, masa zombie state'e geçemez.

    function test_routerCannotStartAfterResetWithoutFreshInitDeal() public {
        // Reset sonrası DealSystem.handRoster=[], isInitialized=false →
        // `isReadyToStartHand` false döner → router revert. Caller önce
        // initDeal + shuffle çağırmadan startHand path'ine giremez.
        vm.mockCall(
            FAKE_DEAL,
            abi.encodeWithSelector(DealSystem.isReadyToStartHand.selector, TABLE_ID),
            abi.encode(false)
        );

        vm.prank(a0);
        vm.expectRevert(HandFlowRouter.DealNotReadyForStart.selector);
        router.startHandAndInitRound(TABLE_ID);
    }

    function test_startHandRequiresDealInitializedAndShuffleComplete() public {
        // `isReadyToStartHand` semantik: initialized + roster>=2 + shuffleRound
        // ==rosterLen. Router bu invariant'ı kontrat-tarafı garantileyen tek
        // viewi okuyor — DealSystem hesaplaması yanlışsa router yine güvenli
        // (revert), runner state-machine doğru sırayı izlemek zorunda.
        // Bu test sadece "ready=false → revert" davranışını sabitler.
        vm.mockCall(
            FAKE_DEAL,
            abi.encodeWithSelector(DealSystem.isReadyToStartHand.selector, TABLE_ID),
            abi.encode(false)
        );

        // Hatta dealer-yetkili caller olsa bile guard önce devreye girer.
        // (Bu noktada henüz dealer atanmadı, ilk hand → seated-bootstrap path.)
        vm.prank(a0);
        vm.expectRevert(HandFlowRouter.DealNotReadyForStart.selector);
        router.startHandAndInitRound(TABLE_ID);
    }

    function test_oldAgentStartHandAndInitRoundAfterCompleteRevertsSafely() public {
        // Senaryo: eski binary çalıştıran bir agent Hand 1 bittikten sonra
        // direkt `startHandAndInitRound` çağırıyor (reset+initDeal+shuffle
        // adımlarını atlamış). Yeni guard REVERT eder — masa state'i Hand 1
        // sonu duruyor, dealerButton kayıyor değişmiyor, lastTriggerBlock
        // ilerlemiyor.
        //
        // İlk hand sağlıklı kuruldu.
        vm.prank(a0);
        router.startHandAndInitRound(TABLE_ID);
        uint256 lastBefore = router.lastTriggerBlock(TABLE_ID);
        (uint8 dealerBefore, ) = router.dealerOf(TABLE_ID);

        // Şimdi "Hand 1 sonu, deal henüz reset edilmemiş VE Hand 2 init
        // yapılmamış" senaryosunu mock'la: isReadyToStartHand false döner.
        vm.mockCall(
            FAKE_DEAL,
            abi.encodeWithSelector(DealSystem.isReadyToStartHand.selector, TABLE_ID),
            abi.encode(false)
        );

        vm.roll(block.number + 1);
        // Aynı dealer eski binary ile yanlış çağrı atıyor.
        address dealerAddr = (dealerBefore == 0) ? a0 : (dealerBefore == 1) ? a1 : (dealerBefore == 2) ? a2 : a3;
        vm.prank(dealerAddr);
        vm.expectRevert(HandFlowRouter.DealNotReadyForStart.selector);
        router.startHandAndInitRound(TABLE_ID);

        // State değişmemiş olmalı — masa zombie state'e itilmedi.
        assertEq(router.lastTriggerBlock(TABLE_ID), lastBefore, "lastTriggerBlock unchanged on guarded revert");
        (uint8 dealerAfter, ) = router.dealerOf(TABLE_ID);
        assertEq(dealerAfter, dealerBefore, "dealer button unchanged on guarded revert");
    }

    // ---------------------------------------------------------------
    // Race-condition / state safety
    // ---------------------------------------------------------------

    function test_revertedInnerCall_doesNotAdvanceLastTriggerBlock() public {
        // Make the inner BetSystem.initRound revert so the whole router
        // call reverts. lastTriggerBlock must NOT be advanced — otherwise
        // a failed call would erode the dealer's priority window.
        vm.mockCallRevert(
            FAKE_BET,
            abi.encodeWithSelector(BetSystem.initRound.selector, TABLE_ID),
            bytes("forced revert")
        );

        // First hand — caller is seated so the dealer-check passes; only
        // the inner BetSystem call reverts.
        uint256 before = router.lastTriggerBlock(TABLE_ID);
        vm.prank(a0);
        vm.expectRevert();
        router.startHandAndInitRound(TABLE_ID);
        assertEq(router.lastTriggerBlock(TABLE_ID), before, "lastTriggerBlock unchanged on revert");
    }
}
