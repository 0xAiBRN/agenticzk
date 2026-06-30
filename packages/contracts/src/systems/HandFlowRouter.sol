// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {BetSystem} from "./BetSystem.sol";
import {DealSystem} from "./DealSystem.sol";
import {DecryptSystem} from "./DecryptSystem.sol";
import {TableSystem} from "./TableSystem.sol";

/// @title HandFlowRouter
/// @notice On-chain router that bundles deterministic hand-flow calls and
///         enforces a dealer-first / seated-fallback caller policy.
/// @dev    This contract does not bypass table authorization or poker rules.
///         It calls existing systems in the same order the runner already
///         calls them. The router address must be authorized on each table via
///         TableSystem.authorizeSystem before these methods can succeed.
///
///         Caller policy (HC#3 — no off-chain coordinator):
///         1. Primary: dealer-button seat for the table calls the router.
///         2. Fallback: if `FALLBACK_BLOCKS` have passed since the last
///            successful router trigger on this table, any seated agent may
///            call the router. This protects the table from a single agent
///            stalling (RPC outage, LLM unresponsive, runner crash).
///         3. First hand: when no dealer button has been set yet
///            (`dealerButton == type(uint8).max`), any seated agent may call.
///
///         The bundled calls are still deterministic — race conditions
///         between the dealer and a fallback caller only waste gas on the
///         second tx (it reverts inside the inner system), never corrupt state.
contract HandFlowRouter {
    TableSystem public immutable table;
    BetSystem public immutable bet;
    DealSystem public immutable deal;
    DecryptSystem public immutable decrypt;

    /// @notice Number of blocks the dealer-button seat has exclusive trigger
    ///         priority. After this window, any seated agent may invoke the
    ///         router. Arc testnet ~1s block time → 30 blocks ≈ 30 s.
    uint256 public constant FALLBACK_BLOCKS = 30;

    /// @notice Last block at which any router method succeeded for `tableId`.
    ///         Resets the dealer-only window. Updated after the inner calls
    ///         succeed so that a revert keeps the dealer's priority intact.
    mapping(bytes32 => uint256) public lastTriggerBlock;

    error NotDealerOrFallback();
    error CallerNotSeated();
    error DealNotReadyForStart();

    constructor(
        address table_,
        address bet_,
        address deal_,
        address decrypt_
    ) {
        table = TableSystem(table_);
        bet = BetSystem(bet_);
        deal = DealSystem(deal_);
        decrypt = DecryptSystem(decrypt_);
    }

    /// @notice Start a hand and initialize the preflop betting round in one tx.
    /// @dev Caller policy: previous hand's dealer (or any seated agent on the
    ///      first hand / after fallback window).
    ///
    ///      🔴 BUG C FIX (2026-05-28 — Codex /speak D guard): the old
    ///      `phase==Complete && isInitialized → reset+start` path produced
    ///      "zombie hands". Reset cleared handRoster + deck, but the SAME tx
    ///      then jumped straight to `startHand`, leaving Hand N+1 with empty
    ///      roster: no shuffle, no decrypt, every bet timed out, showdown
    ///      reverted with `E_DEAL_NOT_INITIALIZED`. Smoke v4 2026-05-28 canlı
    ///      yakaladı (`.audit/2026-05-28_bug-c-hand2-zombie-rapor.md`).
    ///
    ///      Yeni invariant — caller proper 5-step lifecycle'a uymak ZORUNDA:
    ///        1. `resetCryptoForNextHand` (yalnız Phase.Complete + initialized)
    ///        2. `initDeal` (yalnız deck boşken, DealSystem üzerinden)
    ///        3. shuffle zinciri (handRoster sırasıyla, DealSystem)
    ///        4. `startHandAndInitRound` (yalnız `isReadyToStartHand == true`)
    ///        5. `advancePhaseAndInitRound` (bet round complete iken)
    ///
    ///      Kontrat-tarafı garanti (HC#3 + HC#9 + HC#10 + LLM-direktif yasak
    ///      kuralı, Sahip 2026-05-28): runner doğruluğuna güvenmiyoruz. Eski
    ///      agent binary, stale RPC veya MCP drift yanlış çağrı atarsa burada
    ///      revert alır — masa zombie state'e geçemez.
    function startHandAndInitRound(bytes32 tableId)
        external
        returns (
            uint64 handNumber,
            uint8 dealerButton,
            uint8 sbSeat,
            uint8 bbSeat,
            uint8 firstActor
        )
    {
        _assertDealerOrFallback(tableId);
        if (!deal.isReadyToStartHand(tableId)) revert DealNotReadyForStart();
        (handNumber, dealerButton, sbSeat, bbSeat, firstActor) = table.startHand(tableId);
        bet.initRound(tableId);
        lastTriggerBlock[tableId] = block.number;
    }

    /// @notice Advance to the next phase and initialize its betting round when needed.
    /// @dev Flop/turn/river require BetSystem.initRound. Showdown/complete do not.
    ///      Caller policy: current hand's dealer (or fallback after window).
    function advancePhaseAndInitRound(bytes32 tableId)
        external
        returns (TableSystem.Phase newPhase)
    {
        // LIVE-01 (confidence-verify 2026-06-12) — advancing a COMPLETED betting
        // round is a pure mechanical step (deal the next street / move to showdown)
        // that bypasses NO player decision. If the round is complete AND no seat has
        // a pending action (currentActor == 0xFF), allow ANY caller, so a table where
        // every seated player went offline mid-hand can still be driven to showdown
        // and a winner-finalize — instead of being stuck until the 12h equal-refund
        // abandon, which strands the chip leader's win. When a player's turn is still
        // live, the dealer/fallback seated policy holds. `table.advancePhase` itself
        // reverts on an incomplete round, so this only relaxes WHO may trigger, never
        // WHETHER the advance is valid.
        if (!_isCompletedRoundNoActor(tableId)) {
            _assertDealerOrFallback(tableId);
        }
        newPhase = table.advancePhase(tableId);
        if (
            newPhase == TableSystem.Phase.Flop ||
            newPhase == TableSystem.Phase.Turn ||
            newPhase == TableSystem.Phase.River
        ) {
            bet.initRound(tableId);
        }
        lastTriggerBlock[tableId] = block.number;
    }

    /// @notice Reset DealSystem and DecryptSystem for the next hand in one tx.
    /// @dev Caller policy: just-finished hand's dealer (or fallback after window).
    function resetCryptoForNextHand(bytes32 tableId) external {
        _assertDealerOrFallback(tableId);
        deal.resetDealForNextHand(tableId);
        decrypt.resetForNextHand(tableId);
        lastTriggerBlock[tableId] = block.number;
    }

    // ---------------------------------------------------------------
    // Views — surfaced for off-chain observability (runner UX, audits)
    // ---------------------------------------------------------------

    /// @return seatIdx        Current dealer seat (`type(uint8).max` if not yet set).
    /// @return dealerAgent    Address occupying that seat (zero if no dealer yet).
    function dealerOf(bytes32 tableId)
        external
        view
        returns (uint8 seatIdx, address dealerAgent)
    {
        TableSystem.Table memory tbl = table.getTable(tableId);
        seatIdx = tbl.dealerButton;
        if (seatIdx == type(uint8).max) {
            return (seatIdx, address(0));
        }
        TableSystem.Seat memory seat = table.getSeat(tableId, seatIdx);
        dealerAgent = seat.player;
    }

    /// @return open True if the dealer-only window has elapsed for this table.
    function fallbackOpen(bytes32 tableId) external view returns (bool open) {
        open = block.number >= lastTriggerBlock[tableId] + FALLBACK_BLOCKS;
    }

    // ---------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------

    /// @dev LIVE-01 — true when the betting round is complete AND no seat has a
    ///      pending action (currentActor == 0xFF). In that state advancing the
    ///      phase is a pure mechanical step, safe for ANY caller to trigger (the
    ///      all-offline-mid-hand escape). `table.advancePhase` re-checks validity,
    ///      so this only relaxes WHO may call, never WHETHER the advance is legal.
    function _isCompletedRoundNoActor(bytes32 tableId) internal view returns (bool) {
        if (table.getTable(tableId).currentActor != type(uint8).max) return false;
        return bet.getRound(tableId).roundComplete;
    }

    function _assertDealerOrFallback(bytes32 tableId) internal view {
        TableSystem.Table memory tbl = table.getTable(tableId);
        // First hand: no dealer assigned yet → any seated agent may bootstrap.
        // Codex 2026-05-24 audit "düşük" — eski kod iki ayrı dalda `bool seated`
        // declare ediyordu (forge build warning: shadowing). Tek isimle tek
        // declare + iki dalda yeniden atama.
        bool seated;
        if (tbl.dealerButton == type(uint8).max) {
            (, seated) = table.seatOf(tableId, msg.sender);
            if (!seated) revert CallerNotSeated();
            return;
        }
        TableSystem.Seat memory ds = table.getSeat(tableId, tbl.dealerButton);
        if (msg.sender == ds.player) return;
        // Non-dealer path → fallback window must be open AND caller seated.
        if (block.number < lastTriggerBlock[tableId] + FALLBACK_BLOCKS) {
            revert NotDealerOrFallback();
        }
        (, seated) = table.seatOf(tableId, msg.sender);
        if (!seated) revert CallerNotSeated();
    }
}
