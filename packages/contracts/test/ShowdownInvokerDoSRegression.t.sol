// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {DealSystem} from "../src/systems/DealSystem.sol";
import {DecryptSystem} from "../src/systems/DecryptSystem.sol";
import {ShowdownSystem} from "../src/systems/ShowdownSystem.sol";
import {ShowdownInvoker} from "../src/systems/ShowdownInvoker.sol";
import {CardPointLookup} from "../src/lib/CardPointLookup.sol";
import {MockBetSystem} from "./mocks/MockBetSystem.sol";

/// @title ShowdownInvokerDoSRegression — audit 2026-05-13 MB-3 fix.
/// @notice ShowdownInvoker.invokeShowdown is intentionally permissionless
///         ("Anyone can call" — header doc). Audit flagged the absence of any
///         regression covering the obvious DoS-griefing path:
///           - attacker calls invokeShowdown before all required shares are
///             posted → MissingOwnerShare revert.
///         No persistent state corruption results (a valid call after share
///         completion still succeeds), but absent any sticky test even a phase
///         guard regression could land silently. This file pins:
///
///           1. Phase != Showdown → NotInShowdown revert.
///           2. Phase = Showdown but DealSystem never initialized for the
///              table (no roster) → TableHasNoPlayers revert.
///           3. Hands-off invariant: the permissionless surface area never
///              touches storage on revert, so a griefing call costs the
///              attacker gas but leaves table state untouched.
contract ShowdownInvokerDoSRegressionTest is Test {
    TableSystem internal ts;
    DealSystem internal deals;
    DecryptSystem internal decrypts;
    ShowdownSystem internal showdownSys;
    CardPointLookup internal cardLookup;
    ShowdownInvoker internal invoker;

    bytes32 constant TABLE = keccak256("showdown-invoker-dos-regression");
    address constant ATTACKER = address(0xBADBABE);
    address internal alice = address(0xA11CE);
    address internal bob   = address(0xB0B);

    function setUp() public {
        // Dummy verifier addresses — neither verifier is ever invoked along
        // the failure paths under test. Using address(0) keeps the fixture
        // independent of the shuffle/decrypt verifier IC blobs.
        address verifierStub = address(0xDEAD);

        ts = new TableSystem(address(0), address(0), 0);
        deals = new DealSystem(
            verifierStub, verifierStub, verifierStub, verifierStub, address(ts), address(0)
        );
        decrypts = new DecryptSystem(address(deals), verifierStub, address(ts), address(0));
        showdownSys = new ShowdownSystem();

        // CardPointLookup needs the canonical 52 BabyJubJub points. Re-use
        // the same JSON the production deploy + CardPointLookup.t.sol consume.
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
            address(deals),
            address(decrypts),
            address(ts),
            address(showdownSys),
            address(cardLookup)
        );

        // advancePhase requires an authorized BetSystem that returns
        // canAdvance==true. Phase tests below need only the guard, so a
        // permissive mock is enough.
        ts.setBetSystem(address(new MockBetSystem()));
        ts.createTable(TABLE, 6, 10, 20, 200, 1_000);
        ts.authorizeSystem(TABLE, address(invoker));

        vm.prank(alice); ts.joinTable(TABLE, 0, bytes32(0), 1_000);
        vm.prank(bob);   ts.joinTable(TABLE, 1, bytes32(0), 1_000);
    }

    /// @notice MB-3.1 — invokeShowdown called while the table is still in
    ///         pre-showdown phase must revert with NotInShowdown. Anyone
    ///         (including an attacker who has never sat at the table) can
    ///         attempt the call; the guard is purely phase-driven and the
    ///         transaction does no state work before reverting.
    function test_invokeShowdown_revertsIfPhaseNotShowdown() public {
        // Table is fresh — never reached startHand → phase == None.
        vm.prank(ATTACKER);
        vm.expectRevert(ShowdownInvoker.NotInShowdown.selector);
        invoker.invokeShowdown(TABLE);
    }

    /// @notice MB-3.2 — even if an attacker somehow walked the table into
    ///         Phase.Showdown (here via the betSystem mock + startHand +
    ///         advancePhase chain), the invoker hard-stops on an empty
    ///         DealSystem roster. DealSystem was never initialized for this
    ///         table, so handRoster() returns length-0 and we get a clean
    ///         TableHasNoPlayers revert without touching any payout path.
    function test_invokeShowdown_revertsIfRosterEmpty() public {
        // Walk phase → Showdown using the permissive mock BetSystem.
        address mockMutator = address(this);
        ts.authorizeSystem(TABLE, mockMutator);
        ts.startHand(TABLE);
        ts.advancePhase(TABLE); // Flop
        ts.advancePhase(TABLE); // Turn
        ts.advancePhase(TABLE); // River
        ts.advancePhase(TABLE); // Showdown

        // DealSystem.initDeal was never called → handRoster([]).
        vm.prank(ATTACKER);
        vm.expectRevert(ShowdownInvoker.TableHasNoPlayers.selector);
        invoker.invokeShowdown(TABLE);
    }

    /// @notice MB-3.3 — defense-in-depth: an attacker calling invokeShowdown
    ///         on a pre-showdown table must NOT mutate any visible TableSystem
    ///         state (phase, settlement, hand number, seat chips). The guard
    ///         is the first statement in invokeShowdown, so the revert costs
    ///         the attacker gas but leaves the table in lockstep with its
    ///         pre-call snapshot. This pins that invariant.
    function test_invokeShowdown_revertLeavesTableUntouched() public {
        TableSystem.Table memory before_ = ts.getTable(TABLE);
        TableSystem.HandSettlement settlementBefore = ts.handSettlement(TABLE);
        TableSystem.Seat memory aliceBefore = ts.getSeat(TABLE, 0);
        TableSystem.Seat memory bobBefore = ts.getSeat(TABLE, 1);

        vm.prank(ATTACKER);
        try invoker.invokeShowdown(TABLE) {
            revert("expected NotInShowdown");
        } catch (bytes memory data) {
            // Tolerate any revert reason here — the invariant under test is
            // state-immutability, not the exact selector (other test covers).
            data;
        }

        TableSystem.Table memory after_ = ts.getTable(TABLE);
        TableSystem.HandSettlement settlementAfter = ts.handSettlement(TABLE);
        TableSystem.Seat memory aliceAfter = ts.getSeat(TABLE, 0);
        TableSystem.Seat memory bobAfter = ts.getSeat(TABLE, 1);

        assertEq(uint8(after_.phase), uint8(before_.phase), "phase moved");
        assertEq(uint8(settlementAfter), uint8(settlementBefore), "settlement moved");
        assertEq(after_.handNumber, before_.handNumber, "handNumber moved");
        assertEq(aliceAfter.chips, aliceBefore.chips, "alice chips moved");
        assertEq(bobAfter.chips, bobBefore.chips, "bob chips moved");
    }
}
