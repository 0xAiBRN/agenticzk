// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {FreezableUSDC} from "./mocks/adversarial/FreezableUSDC.sol";
import {BurnableIdentityRegistry} from "./mocks/adversarial/BurnableIdentityRegistry.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";

/// @dev Minimal bind acceptor + finalize bridge (mirrors the stub inside
///      TournamentOrchestrator.t.sol; redeclared here to keep this regression
///      file self-contained). Exposes a settable `handsPlayed` so the F3
///      abandon-settlement watchdog can be driven deterministically.
contract BindStub {
    uint64 private _handsPlayed;
    bool public forfeitReverts;
    error ForfeitViewBroken();

    function acceptTournamentBinding(bytes32, bytes32) external {}
    function preStartForfeited(bytes32, uint256) external view returns (bool) {
        if (forfeitReverts) revert ForfeitViewBroken(); // models a malformed/hostile table
        return false;
    }
    function setForfeitReverts(bool on) external { forfeitReverts = on; }
    function setHandsPlayed(uint64 n) external { _handsPlayed = n; }
    function handsPlayed(bytes32) external view returns (uint64) { return _handsPlayed; }

    // derin audit 2026-06-10 — abandonSettlement now reads this parked-finalize
    // getter. Default 0 = nothing parked (the abandon tests model a dead game,
    // not a parked finalize). `setPendingFinalize` lets a test arm it.
    bytes32 private _pendingFinalize;
    function setPendingFinalize(bytes32 tid) external { _pendingFinalize = tid; }
    function pendingFinalizeTournament(bytes32) external view returns (bytes32) {
        return _pendingFinalize;
    }

    // derin audit 2026-06-11 (Codex HC#10 BLOCKER) — the watchdog now also reads
    // the last on-chain BETTING activity via betSystem().lastActivityAt(). This
    // stub plays both roles: it returns itself as the BetSystem and exposes a
    // settable activity timestamp so a test can model a LIVE long hand (betting
    // progresses, handsPlayed does NOT) and prove it cannot be force-abandoned.
    uint64 private _lastActivityAt;
    function setLastActivityAt(uint64 ts) external { _lastActivityAt = ts; }
    function lastActivityAt(bytes32) external view returns (uint64) { return _lastActivityAt; }
    function betSystem() external view returns (address) { return address(this); }

    function fireFinalize(
        address orch,
        bytes32 tournamentId,
        bytes32 tableId,
        uint256[] memory ranking
    ) external {
        (bool ok, bytes memory ret) = orch.call(
            abi.encodeWithSignature(
                "finalizeFromCallback(bytes32,bytes32,uint256[])",
                tournamentId, tableId, ranking
            )
        );
        if (!ok) {
            assembly { revert(add(ret, 32), mload(ret)) }
        }
    }
}

/// @title Rake fund-lock regression (2026-06-09, risk-defteri N6 / audit F1+F2)
/// @notice Proves the PUSH→PULL rake conversion. Before the fix, `_runFinalize`
///         pushed house + organizer rake via `token.transfer` BEFORE writing the
///         per-agent `pendingPayout`s. A frozen/blacklisted houseTreasury or
///         creator (a plain Circle USDC freeze, no attack) reverted that transfer
///         → the whole finalize reverted → EVERY player's prize locked in escrow
///         forever. After the fix rake ACCRUES to `pendingRake` (cannot revert)
///         and is pulled per-recipient via `claimRake`, so one frozen recipient
///         can no longer brick the tournament.
contract RakeFundLockRegression20260609 is Test {
    BurnableIdentityRegistry internal identity;

    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);
    address constant DAVE  = address(0xDA);
    address constant HOUSE = address(0xF0F0FEE);
    address constant ORG   = address(0xC0FFEE);   // organizer / creator

    uint256 constant ENTRY = 1_000_000;           // 1 USDC (6 decimals)
    uint256 constant HOUSE_BPS = 100;             // %1
    uint256 constant ORG_BPS   = 100;             // %1
    bytes32 constant TID      = keccak256("rake-fundlock-001");
    bytes32 constant TABLE_ID = keccak256("rake-fundlock-001-table");

    uint256 internal aAgent;
    uint256 internal bAgent;
    uint256 internal cAgent;
    uint256 internal dAgent;

    function setUp() public {
        identity = new BurnableIdentityRegistry();
        aAgent = identity.registerFor(ALICE, "ipfs://a");
        bAgent = identity.registerFor(BOB,   "ipfs://b");
        cAgent = identity.registerFor(CAROL, "ipfs://c");
        dAgent = identity.registerFor(DAVE,  "ipfs://d");
    }

    function _payout() internal pure returns (uint16[] memory bps, int64[] memory rep) {
        bps = new uint16[](3);
        bps[0] = 5000; bps[1] = 3000; bps[2] = 2000;
        rep = new int64[](3);
    }

    /// @dev Deploy a rake-enabled orchestrator over `tok` with `treasury`,
    ///      drive 4 players from register → start, and bind a finalize stub.
    ///      Returns the orchestrator + the stub so the caller fires finalize.
    function _stage(address tok, address treasury, address creator)
        internal
        returns (TournamentOrchestrator orch, BindStub stub)
    {
        orch = new TournamentOrchestrator(
            address(identity),
            address(0),                          // validationRegistry
            treasury,
            HOUSE_BPS, ORG_BPS,
            false, address(0),
            address(0), 0,
            false, address(0)
        );

        address[4] memory players = [ALICE, BOB, CAROL, DAVE];
        uint256[4] memory agents  = [aAgent, bAgent, cAgent, dAgent];

        // Fund + approve every player in `tok`.
        for (uint256 i = 0; i < players.length; i++) {
            _mint(tok, players[i], 10 * ENTRY);
            vm.prank(players[i]);
            _approve(tok, address(orch));
        }

        (uint16[] memory bps, int64[] memory rep) = _payout();
        vm.prank(creator);
        orch.createTournament(
            TID, tok, ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), bps, rep
        );

        stub = new BindStub();
        vm.prank(creator);
        orch.bindTable(TID, address(stub), TABLE_ID);

        for (uint256 i = 0; i < players.length; i++) {
            vm.prank(players[i]); _transfer(tok, players[i], address(orch), ENTRY);
            vm.prank(players[i]); orch.depositFor(TID, agents[i], ENTRY);
            vm.prank(players[i]); orch.register(TID, agents[i]);
        }
        orch.start(TID);
    }

    function _ranking() internal view returns (uint256[] memory r) {
        r = new uint256[](4);
        r[0] = cAgent; r[1] = aAgent; r[2] = dAgent; r[3] = bAgent;
    }

    // ----------------------------- mint/transfer/approve shims (dual mock) ----
    function _mint(address tok, address to, uint256 amt) internal {
        // both mocks expose mint(address,uint256)
        (bool ok, ) = tok.call(abi.encodeWithSignature("mint(address,uint256)", to, amt));
        require(ok, "mint failed");
    }
    function _approve(address tok, address spender) internal {
        (bool ok, ) = tok.call(abi.encodeWithSignature("approve(address,uint256)", spender, type(uint256).max));
        require(ok, "approve failed");
    }
    function _transfer(address tok, address /*from*/, address to, uint256 amt) internal {
        (bool ok, ) = tok.call(abi.encodeWithSignature("transfer(address,uint256)", to, amt));
        require(ok, "transfer failed");
    }
    function _balanceOf(address tok, address who) internal view returns (uint256 bal) {
        (bool ok, bytes memory ret) = tok.staticcall(abi.encodeWithSignature("balanceOf(address)", who));
        require(ok, "balanceOf failed");
        bal = abi.decode(ret, (uint256));
    }

    // =========================================================================
    // F1+F2 — frozen rake recipient no longer bricks finalize
    // =========================================================================

    function test_frozenHouseTreasury_doesNotBrickFinalize_playersStillPaid() public {
        FreezableUSDC tok = new FreezableUSDC();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);

        // Circle freezes the house treasury AFTER staging (models a real-world
        // blacklist landing between tournament start and finalize).
        tok.setFrozen(HOUSE, true);

        // OLD push-rake: this call reverts (AccountFrozen) → permanent lock.
        // NEW pull-rake: finalize SUCCEEDS — rake merely accrues unclaimed.
        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking());

        // Every player can pull their prize in full — the pool is NOT locked.
        uint256 prizePool = (ENTRY - (ENTRY * HOUSE_BPS / 10_000) - (ENTRY * ORG_BPS / 10_000)) * 4;
        vm.prank(CAROL); orch.claimPayout(TID, cAgent);
        vm.prank(ALICE); orch.claimPayout(TID, aAgent);
        vm.prank(DAVE);  orch.claimPayout(TID, dAgent);
        assertEq(tok.balanceOf(CAROL), 10 * ENTRY - ENTRY + (prizePool * 5000) / 10_000, "carol paid");
        assertEq(tok.balanceOf(ALICE), 10 * ENTRY - ENTRY + (prizePool * 3000) / 10_000, "alice paid");
        assertEq(tok.balanceOf(DAVE),  10 * ENTRY - ENTRY + (prizePool * 2000) / 10_000, "dave paid");

        // House rake is accrued but UNCLAIMABLE while frozen — isolated to the
        // frozen recipient, it does not touch anyone else.
        uint256 totalHouseRake = (ENTRY * HOUSE_BPS / 10_000) * 4;
        assertEq(orch.pendingRake(TID, HOUSE), totalHouseRake, "house rake accrued");
        vm.prank(HOUSE);
        vm.expectRevert(FreezableUSDC.AccountFrozen.selector);
        orch.claimRake(TID);

        // Organizer (not frozen) pulls its rake normally.
        vm.prank(ORG); orch.claimRake(TID);
        assertEq(tok.balanceOf(ORG), (ENTRY * ORG_BPS / 10_000) * 4, "org rake paid");

        // Once Circle unfreezes, the house can finally collect — no value lost.
        tok.setFrozen(HOUSE, false);
        vm.prank(HOUSE); orch.claimRake(TID);
        assertEq(tok.balanceOf(HOUSE), totalHouseRake, "house rake recovered after unfreeze");
        assertEq(orch.pendingRake(TID, HOUSE), 0, "house slot drained");
    }

    function test_frozenCreator_doesNotBrickFinalize_playersStillPaid() public {
        FreezableUSDC tok = new FreezableUSDC();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);

        tok.setFrozen(ORG, true); // organizer-rake recipient frozen

        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking());

        // Players paid in full; house rake claimable; only the frozen creator
        // is stuck (and only its own slot).
        vm.prank(CAROL); orch.claimPayout(TID, cAgent);
        vm.prank(ALICE); orch.claimPayout(TID, aAgent);
        vm.prank(DAVE);  orch.claimPayout(TID, dAgent);
        vm.prank(HOUSE); orch.claimRake(TID);
        assertEq(tok.balanceOf(HOUSE), (ENTRY * HOUSE_BPS / 10_000) * 4, "house rake paid");

        vm.prank(ORG);
        vm.expectRevert(FreezableUSDC.AccountFrozen.selector);
        orch.claimRake(TID);
    }

    // =========================================================================
    // Chip-conservation (HC#2) holds across the accrue → claim window
    // =========================================================================

    function test_chipConservation_balanceEqualsCommittedThenDrainsToZero() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);

        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking());

        // Post-finalize invariant: nothing has LEFT the contract yet (pull
        // model), so the held balance == committed == every entry fee.
        assertEq(tok.balanceOf(address(orch)), 4 * ENTRY, "all entries still escrowed");
        assertEq(orch.totalCommittedByToken(IERC20(address(tok))), 4 * ENTRY, "committed == escrowed");

        // pendingPayout (carol/alice/dave; bob 0) + pendingRake (house+org)
        // sum to exactly the held balance — no value stranded, none double-counted.
        uint256 prizePool = (ENTRY - (ENTRY * HOUSE_BPS / 10_000) - (ENTRY * ORG_BPS / 10_000)) * 4;
        uint256 pendingSum =
            orch.pendingPayout(TID, cAgent) +
            orch.pendingPayout(TID, aAgent) +
            orch.pendingPayout(TID, dAgent) +
            orch.pendingPayout(TID, bAgent) +
            orch.pendingRake(TID, HOUSE) +
            orch.pendingRake(TID, ORG);
        assertEq(pendingSum, 4 * ENTRY, "sum(pending) == 4*entry");
        assertEq(orch.pendingPayout(TID, cAgent) + orch.pendingPayout(TID, aAgent) + orch.pendingPayout(TID, dAgent),
                 prizePool, "sum(payout) == prizePool");

        // Drain everything: every claimant pulls; the contract empties exactly.
        vm.prank(CAROL); orch.claimPayout(TID, cAgent);
        vm.prank(ALICE); orch.claimPayout(TID, aAgent);
        vm.prank(DAVE);  orch.claimPayout(TID, dAgent);
        vm.prank(HOUSE); orch.claimRake(TID);
        vm.prank(ORG);   orch.claimRake(TID);

        assertEq(tok.balanceOf(address(orch)), 0, "contract fully drained");
        assertEq(orch.totalCommittedByToken(IERC20(address(tok))), 0, "committed back to zero");
    }

    // =========================================================================
    // Edge cases
    // =========================================================================

    /// @dev When houseTreasury == creator both rakes target the SAME slot and
    ///      must accumulate (`+=`), not overwrite. A single claim pulls both.
    function test_houseTreasuryEqualsCreator_rakeAccumulatesInOneSlot() public {
        MockERC20 tok = new MockERC20();
        // creator == treasury == ORG
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), ORG, ORG);

        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking());

        uint256 totalHouseRake = (ENTRY * HOUSE_BPS / 10_000) * 4;
        uint256 totalOrgRake   = (ENTRY * ORG_BPS / 10_000) * 4;
        assertEq(orch.pendingRake(TID, ORG), totalHouseRake + totalOrgRake, "both rakes summed in one slot");

        vm.prank(ORG); orch.claimRake(TID);
        assertEq(tok.balanceOf(ORG), totalHouseRake + totalOrgRake, "single claim pulls both rakes");
        assertEq(orch.pendingRake(TID, ORG), 0, "slot drained");
    }

    function test_claimRake_nonRecipientReverts() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);
        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking());

        vm.prank(address(0xBEEF));
        vm.expectRevert(TournamentOrchestrator.NothingToClaim.selector);
        orch.claimRake(TID);
    }

    function test_claimRake_doubleClaimReverts() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);
        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking());

        vm.prank(HOUSE); orch.claimRake(TID);
        vm.prank(HOUSE);
        vm.expectRevert(TournamentOrchestrator.NothingToClaim.selector);
        orch.claimRake(TID);
    }

    // =========================================================================
    // NEW-CRIT-01 (Codex) — burned/unresolvable identity NFT no longer bricks
    // finalize. The owner lookup in the payout loop is event-only.
    // =========================================================================

    function test_burnedIdentity_doesNotBrickFinalize_othersStillPaid() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);

        // CAROL is the 1st-place finisher (a real payout). Her agent NFT becomes
        // unresolvable (ownerOf reverts) before finalize — a burned/broken
        // ERC-8004 identity. OLD: ownerOf(cAgent) in the payout-queue loop
        // reverts → the whole finalize reverts → every prize locks. NEW:
        // _safeOwnerOf swallows it and finalize proceeds.
        identity.burn(cAgent);

        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking()); // must NOT revert

        uint256 prizePool = (ENTRY - (ENTRY * HOUSE_BPS / 10_000) - (ENTRY * ORG_BPS / 10_000)) * 4;
        // The unburned finishers are paid in full — the pool is NOT locked.
        vm.prank(ALICE); orch.claimPayout(TID, aAgent);
        vm.prank(DAVE);  orch.claimPayout(TID, dAgent);
        assertEq(tok.balanceOf(ALICE), 10 * ENTRY - ENTRY + (prizePool * 3000) / 10_000, "alice paid");
        assertEq(tok.balanceOf(DAVE),  10 * ENTRY - ENTRY + (prizePool * 2000) / 10_000, "dave paid");

        // CAROL's prize is queued but unclaimable while her NFT is burned —
        // ISOLATED to her, it does not affect anyone else's claim.
        assertEq(orch.pendingPayout(TID, cAgent), (prizePool * 5000) / 10_000, "carol prize queued");
        vm.prank(CAROL);
        vm.expectRevert(); // identity.ownerOf reverts inside claimPayout
        orch.claimPayout(TID, cAgent);

        // Rake recipients still claim normally.
        vm.prank(HOUSE); orch.claimRake(TID);
        vm.prank(ORG);   orch.claimRake(TID);
    }

    function test_revertingPreStartForfeited_doesNotBrickFinalize() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);

        // A malformed/hostile bound table whose preStartForfeited reverts must
        // NOT brick finalize (adversarial-verify LOW → _safePreStartForfeited:
        // a revert is treated as "not forfeited", so the slot pays normally).
        stub.setForfeitReverts(true);

        stub.fireFinalize(address(orch), TID, TABLE_ID, _ranking()); // must NOT revert

        uint256 prizePool = (ENTRY - (ENTRY * HOUSE_BPS / 10_000) - (ENTRY * ORG_BPS / 10_000)) * 4;
        vm.prank(CAROL); orch.claimPayout(TID, cAgent);
        vm.prank(ALICE); orch.claimPayout(TID, aAgent);
        vm.prank(DAVE);  orch.claimPayout(TID, dAgent);
        assertEq(tok.balanceOf(CAROL), 10 * ENTRY - ENTRY + (prizePool * 5000) / 10_000, "carol paid");
        assertEq(tok.balanceOf(ALICE), 10 * ENTRY - ENTRY + (prizePool * 3000) / 10_000, "alice paid");
        assertEq(tok.balanceOf(DAVE),  10 * ENTRY - ENTRY + (prizePool * 2000) / 10_000, "dave paid");
    }

    // =========================================================================
    // F3 — abandonSettlement stall watchdog (Sahip 2026-06-09: 12h, equal refund)
    // =========================================================================

    function test_abandon_revertsOnNonRunning() public {
        MockERC20 tok = new MockERC20();
        TournamentOrchestrator orch = new TournamentOrchestrator(
            address(identity), address(0),
            HOUSE, HOUSE_BPS, ORG_BPS, false, address(0), address(0), 0,
            false, address(0)
        );
        (uint16[] memory bps, int64[] memory rep) = _payout();
        vm.prank(ORG);
        orch.createTournament(TID, address(tok), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);
        // Registering phase (never started) → WrongPhase.
        vm.expectRevert(TournamentOrchestrator.WrongPhase.selector);
        orch.abandonSettlement(TID);
    }

    function test_abandon_firstCallArmsWatchdog_doesNotSettle() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);
        stub.setHandsPlayed(5);

        orch.abandonSettlement(TID); // arms checkpoint, returns — no settlement
        assertEq(orch.lastProgressHands(TID), 5, "checkpoint hands armed");
        assertEq(uint256(orch.lastProgressAt(TID)), block.timestamp, "checkpoint time armed");
        (, , , , , , TournamentOrchestrator.Phase ph, ) = orch.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Running), "still Running");
    }

    function test_abandon_revertsBeforeTimeout() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);
        stub.setHandsPlayed(5);
        orch.abandonSettlement(TID);             // arm at T0
        vm.warp(block.timestamp + 11 hours);     // not yet 12h
        vm.expectRevert(TournamentOrchestrator.AbandonTimeoutNotElapsed.selector);
        orch.abandonSettlement(TID);
    }

    function test_abandon_deadGameRefundsAfterTimeout() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);
        stub.setHandsPlayed(5);
        orch.abandonSettlement(TID);             // arm
        vm.warp(block.timestamp + 12 hours);     // full stall window, zero progress
        orch.abandonSettlement(TID);             // settles

        (, , , , , , TournamentOrchestrator.Phase ph, ) = orch.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Cancelled), "Cancelled");
        // Every registrant gets a FULL entry-fee refund (rake never moved).
        assertEq(orch.pendingRefund(TID, aAgent), ENTRY, "alice full refund");
        assertEq(orch.pendingRefund(TID, bAgent), ENTRY, "bob full refund");
        assertEq(orch.pendingRefund(TID, cAgent), ENTRY, "carol full refund");
        assertEq(orch.pendingRefund(TID, dAgent), ENTRY, "dave full refund");

        // Refund pulls; escrow drains fully (chip-conservation).
        vm.prank(ALICE); orch.claimRefund(TID, aAgent);
        vm.prank(BOB);   orch.claimRefund(TID, bAgent);
        vm.prank(CAROL); orch.claimRefund(TID, cAgent);
        vm.prank(DAVE);  orch.claimRefund(TID, dAgent);
        assertEq(tok.balanceOf(address(orch)), 0, "escrow drained to zero");
        assertEq(orch.totalCommittedByToken(IERC20(address(tok))), 0, "committed back to zero");
        // No rake accrued — the game never finalized.
        assertEq(orch.pendingRake(TID, HOUSE), 0, "no house rake on abandon");
        assertEq(orch.pendingRake(TID, ORG), 0, "no org rake on abandon");
    }

    function test_abandon_progressResetsClock_liveGameNeverSettles() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);
        stub.setHandsPlayed(5);
        orch.abandonSettlement(TID);                 // arm at (5, T0)
        vm.warp(block.timestamp + 11 hours);

        // A new hand completed → real progress. Re-arm; the clock resets.
        stub.setHandsPlayed(6);
        orch.abandonSettlement(TID);                 // re-arm to (6, T0+11h), no settle
        assertEq(orch.lastProgressHands(TID), 6, "re-armed to 6");

        // 13h since the ORIGINAL arm but only 2h since the re-arm → not
        // settleable. A losing player cannot wait out a slow-but-live game.
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(TournamentOrchestrator.AbandonTimeoutNotElapsed.selector);
        orch.abandonSettlement(TID);

        (, , , , , , TournamentOrchestrator.Phase ph, ) = orch.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Running), "still Running");
    }

    // derin audit 2026-06-11 (Codex HC#10 BLOCKER) — a SINGLE hand can stay LIVE
    // past ABANDON_STALL_TIMEOUT via many valid betting turns + time banks WITHOUT
    // completing (handsPlayed stays frozen). Before the activity-signal fix, a
    // griefer (e.g. a losing player) could call abandonSettlement, wait out 12h of
    // a live-but-slow hand, and force-cancel the tournament into EQUAL refunds —
    // erasing the live chip outcome. The watchdog now re-arms on the last on-chain
    // betting action too, so a live long hand can NEVER be force-abandoned.
    function test_abandon_inHandBettingResetsClock_liveLongHandNeverSettles() public {
        MockERC20 tok = new MockERC20();
        (TournamentOrchestrator orch, BindStub stub) = _stage(address(tok), HOUSE, ORG);
        stub.setHandsPlayed(5);                       // hand 5 in progress, never completes
        // NOTE: activity is modeled with explicit INCREASING markers, not
        // `block.timestamp` captured into a local — under --via-ir the optimizer
        // treats block.timestamp as tx-constant and would cache the pre-warp value
        // across `vm.warp`. The watchdog only needs lastActivityAt to INCREASE to
        // detect betting progress; the stall clock uses block.timestamp read fresh
        // inside each abandonSettlement call (correct across warps).
        stub.setLastActivityAt(100);                  // a betting action (marker #1)
        orch.abandonSettlement(TID);                  // arm at (hands=5, act=100)
        assertEq(orch.lastProgressActivity(TID), 100, "armed activity = 100");

        // 11h pass; a valid betting turn lands — SAME hand, handsPlayed STILL 5.
        vm.warp(block.timestamp + 11 hours);
        stub.setLastActivityAt(200);                  // live in-hand betting progress (marker #2)
        orch.abandonSettlement(TID);                  // re-arms on activity (200>100), no settle
        assertEq(orch.lastProgressActivity(TID), 200, "re-armed on betting activity");
        assertEq(orch.lastProgressHands(TID), 5, "hand never completed (handsPlayed frozen)");

        // 13h since the ORIGINAL arm but only 2h since the last betting action →
        // NOT settleable. The live long hand survives; no equal-refund cancel.
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(TournamentOrchestrator.AbandonTimeoutNotElapsed.selector);
        orch.abandonSettlement(TID);

        (, , , , , , TournamentOrchestrator.Phase ph2, ) = orch.tournamentOf(TID);
        assertEq(uint256(ph2), uint256(TournamentOrchestrator.Phase.Running), "still Running");
    }
}
