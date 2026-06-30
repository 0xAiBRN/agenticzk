// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {TableSystem} from "./TableSystem.sol";
import {IReputationRegistry} from "../interfaces/IReputationRegistry.sol";

/// @title BetSystem v1 — fold/check/call/raise state machine (classical raise rule)
/// @notice Drives betting rounds for a single Hold'em table. Pairs with TableSystem:
///         BetSystem must be authorized on each table it drives (`TableSystem.authorizeSystem`).
/// @dev Classical min-raise rule (v1): each raise must bump the high-bet by at least
///      the size of the previous raise. Starts at bigBlind preflop (since BB is a
///      forced bet of that size) and tracks dynamically afterward.
///      Example: BB=20. Alice raises to 60 (increment 40; minRaise now = 40).
///        Bob re-raise must be >=100. Carol then must be >= 60+40=100 over Bob's raise.
///
///      MS-3 G3 (2026-05-03): TDA Rule 44 incomplete-raise (short all-in) supported.
///      A player who raises all-in for less than a full raise increment bumps the
///      currentBet but does NOT reset minRaise/lastAggressor — the action is not
///      re-opened for players who have already acted. Players who haven't acted yet
///      may still make a full raise (which DOES reopen). The clamping is automatic:
///      `act(Raise, totalBet)` with `totalBet - currentBet > chips` is treated as
///      "all-in for whatever I have," not a revert.
///
///      Simplifications kept from v0 (revisit as product matures):
///      - No explicit AllIn action — Call matches to chips, Raise pays the full
///        total bet; a seat goes all-in automatically when `paid == chips`.
///      - Round-end detection only; TableSystem phase advancement is the caller's
///        job (lets the tournament orchestrator stage deals between rounds).
contract BetSystem {
    enum Action { Fold, Check, Call, Raise }

    /// @notice MS-1 G4 base action timeout (seconds). MS-1 K8 layers an extra
    ///         per-hand reservoir on top — see TIME_BANK_UNIT_SECONDS /
    ///         TIME_BANK_MAX_UNITS and `useTimeBank`.
    uint256 public constant ACTION_TIMEOUT_BASE = 60;

    /// @notice MS-1 K8 time-bank: one unit extends the current actor's
    ///         deadline by 30s. Each seat may consume up to 4 units per hand
    ///         (120s total reservoir on top of the 60s base).
    uint64 public constant TIME_BANK_UNIT_SECONDS = 30;
    uint8  public constant TIME_BANK_MAX_UNITS = 4;

    /// @notice MS-1 K5 — number of consecutive `expireAction` defaults that
    ///         trigger a heavy slash. Resets on any successful `act` by the
    ///         same seat. The behavior bond burn (MS-5) hooks off of the
    ///         `Slashed` event; MS-1 only emits the event + ReputationDelta.
    uint8 public constant SLASH_TIMEOUT_THRESHOLD = 3;

    /// @notice MS-5 K5 — reason tags written to the on-chain ReputationRegistry.
    ///         Pre-hashed at compile time so off-chain analyzers can match by
    ///         literal hash without computing keccak in their hot path. Mirrors
    ///         the string label emitted via the legacy `ReputationDelta` event.
    bytes32 public constant REPUTATION_REASON_ACTION_TIMEOUT = keccak256("action-timeout");
    bytes32 public constant REPUTATION_REASON_SLASHED_3_TIMEOUT = keccak256("slashed-3-timeout");

    error NotAuthorized();
    error NotYourTurn();
    error NotInHand();
    error AlreadyFoldedOrAllIn();
    error CannotCheck();
    /// @dev TDA Rule 44 — an already-acted seat may not re-raise off a SHORT
    ///      all-in (incomplete raise) that did not re-open the action.
    error CannotReraiseShortAllIn();
    error RaiseTooSmall();
    error RaiseNotEnoughChips();
    error RoundAlreadyComplete();
    error RoundNotComplete();
    /// @notice 2026-05-10 — Codex audit High #7 partial fix. Aynı (handNumber,
    ///         phase) ikilisi için `initRound` tekrar çağrıldı.
    error RoundAlreadyInitialized();
    error TableNotInitialized();
    error ActionNotExpired();
    error NoCurrentActor();
    error NoActiveDeadline();
    error TimeBankExhausted();
    error ActionAlreadyExpired();
    /// @notice MS-5 K2 — commit-reveal MEV protection mode is ON for this
    ///         table; clients must call commitAction → revealAction instead
    ///         of the legacy single-tx `act` (so observer mempool sees only
    ///         the hash, never the action+amount).
    error CommitRevealRequired();
    /// @notice Finding-2/7 (pre-mainnet audit 2026-05-21) — commit-reveal mode
    ///         is a SETUP-ONLY table config. Once the first hand has started
    ///         (`handNumber > 0`) it is frozen, so a table admin can no longer
    ///         flip MEV protection off mid-tournament (last-mover advantage).
    error CommitRevealLocked();
    /// @notice 2026-06-08 (Codex bundle review BLOCKER) — commit-reveal cannot be
    ///         DISABLED on a table already bound to a tournament. `bindTable`'s
    ///         anti-collusion guard checks commit-reveal is ON only ONCE at bind
    ///         time; because binding happens while `handNumber == 0`, a malicious
    ///         admin could otherwise re-flip it OFF AFTER binding and re-open the
    ///         live bound table to mempool MEV/collusion. Disabling on a bound
    ///         table is forbidden — the protection bind required stays latched ON.
    error CommitRevealBoundLocked();
    /// @notice MS-5 K2 — commit-reveal mode is OFF for this table; the
    ///         commit/reveal endpoints reject so clients fall back to `act`.
    error CommitRevealNotEnabled();
    error CommitAlreadyPending();
    error NoCommitPending();
    /// @notice 2026-05-12 — Codex hard-audit HARD-03 fix. `commitHash == bytes32(0)`
    ///         pending commit sentinel'iyle çakışır: pendingCommit[tableId]==bytes32(0)
    ///         "boş" anlamına gelir, dolayısıyla zero hash kabul edilirse reveal/expire
    ///         yolları `NoCommitPending` döndürür, `act` `CommitRevealRequired` atar
    ///         → tablo admin intervention'sız donar
    ///         (PoC: zeroCommitHashFreezesCommitRevealUntilAdminIntervention).
    error InvalidCommitHash();
    /// @notice C-03 (audit codextest2 2026-05-08) — `expireAction` çağrıldı
    ///         ama tabloda hâlâ pendingCommit var (commit-reveal yolundayız).
    ///         Doğru kapanış `expireReveal`. Eski kod `expireAction`'ı pending
    ///         commit'i temizlemeden seat'i ilerletip tabloyu kilitliyordu.
    error StaleCommitPresent();
    error CommitRevealMismatch();
    error RevealNotExpired();

    event RoundInitialized(
        bytes32 indexed tableId,
        uint64 indexed handNumber,
        uint256 currentBet,
        uint256 minRaise,
        uint8 lastAggressor
    );
    event Acted(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        Action action,
        uint256 amountPaid,
        uint256 newCurrentBet
    );
    event RoundCompleted(
        bytes32 indexed tableId,
        uint64 indexed handNumber,
        uint8 cause // 0 = all matched, 1 = all but one folded, 2 = all remaining all-in
    );
    /// @notice MS-1 G4 — fired when anyone-callable `expireAction` consumes a
    ///         missed turn. defaultAction is Check (no bet pending) or Fold
    ///         (bet pending) per K9 online-poker convention.
    event ActionExpired(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        Action defaultAction,
        uint64 expiredDeadline
    );
    /// @notice MS-1 G4 / MS-5 K5 hook — emitted alongside ActionExpired so
    ///         off-chain reputation aggregators can apply slashing weights.
    ///         Faz 2 MS-5 wires this into the on-chain ReputationRegistry.
    event ReputationDelta(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        int64 delta,
        string reason
    );
    /// @notice MS-1 K8 — fired when the current actor consumes one time-bank
    ///         unit. `unitsUsed` is the post-increment count for this hand,
    ///         `newDeadline` is the extended deadline (block.timestamp basis).
    event TimeBankUsed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        uint64 indexed handNumber,
        uint8 unitsUsed,
        uint64 newDeadline
    );
    /// @notice MS-1 K5 — fired the first time `consecutiveTimeouts` reaches
    ///         `SLASH_TIMEOUT_THRESHOLD` (and on every additional timeout
    ///         after that until the seat acts successfully). MS-5 wires this
    ///         into the on-chain ReputationRegistry + behavior-bond burn.
    event Slashed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        uint8 timeoutCount,
        string reason
    );

    struct RoundState {
        uint64 handNumber;
        uint256 currentBet;   // highest bet this round
        uint256 minRaise;     // minimum raise increment — DYNAMIC: updated to the last raise size each raise (no-limit rule)
        uint8 lastAggressor;  // seat that last opened/raised; 0xFF if none (postflop start)
        uint16 actedBitmap;   // bit s set if seat s voluntarily acted this round
                              // (preflop: BB's blind post does not count; BB gets option)
        bool roundComplete;
        /// @dev 2026-05-10 — Codex audit High #7 (partial fix): aynı el +
        ///      aynı street için `initRound` tekrar çağrılırsa state
        ///      overwrite riskini engellemek için son init edilen phase'i
        ///      tut. Yeni el başlarken (`startHand` + `initRound(Preflop)`)
        ///      veya yeni street'e geçişte (`advancePhase` + `initRound`)
        ///      değişir; aynı (handNumber, phase) ikilisi için tekrar
        ///      başlatma `RoundAlreadyInitialized` revert eder.
        TableSystem.Phase initializedPhase;
    }

    TableSystem public immutable table;
    /// @notice MS-5 K5 — optional ERC-8004 ReputationRegistry. address(0) =
    ///         legacy event-only mode (Faz 1 behaviour). When non-zero, every
    ///         `ReputationDelta` emit is mirrored to an on-chain `recordDelta`
    ///         call, wrapped in try/catch so a misconfigured registry cannot
    ///         brick play. See `_recordReputation` for the call site +
    ///         failure-event hook.
    IReputationRegistry public immutable reputationRegistry;
    mapping(bytes32 => RoundState) private _rounds;
    /// @notice MS-1 G4 action timeout per table — the timestamp by which the
    ///         currentActor must `act` (or use a time-bank extension via
    ///         `useTimeBank`). After this point anyone may call
    ///         `expireAction(tableId)` to default the missed turn.
    mapping(bytes32 => uint64) public actionDeadline;
    /// @notice Abandon-watchdog liveness signal — the block.timestamp of the last
    ///         on-chain BETTING activity for this table (derin audit 2026-06-11,
    ///         Codex HC#10 BLOCKER). `TournamentOrchestrator.abandonSettlement`
    ///         re-arms its 12h stall clock on this AND `handsPlayed`. Rationale:
    ///         handsPlayed only bumps on hand COMPLETION, but a single hand can
    ///         legitimately run past ABANDON_STALL_TIMEOUT via many valid betting
    ///         turns + time banks WITHOUT completing — without this, a griefer
    ///         could force-cancel a LIVE tournament into equal refunds. Betting is
    ///         the ONLY phase that can keep a hand live for 12h (deal/decrypt/
    ///         showdown are minute-scale + self-expiring); bumped on every executed
    ///         action (`_doAct`), commit, time-bank extension, and round open.
    mapping(bytes32 => uint64) public lastActivityAt;
    /// @notice MS-1 K8 time-bank consumption per (table, seat, hand). Counted
    ///         per hand so each new deal restores the full 4-unit reservoir,
    ///         matching standard online-poker conventions.
    mapping(bytes32 => mapping(uint8 => mapping(uint64 => uint8))) private _timeBankUsed;
    /// @notice MS-1 K5 consecutive-action-timeout streak per (table, seat).
    ///         Survives across hands (no handNumber sub-key) — a slow agent
    ///         that times out hand-after-hand is exactly what should trigger
    ///         the heavy slash. Reset to 0 on any successful `act` by the
    ///         same seat.
    mapping(bytes32 => mapping(uint8 => uint8)) public consecutiveTimeouts;

    // -----------------------------------------------------------------
    // MS-5 K2 — commit-reveal MEV protection
    //
    // When `commitRevealEnabled[tableId]` is true, the current actor must:
    //   1. Submit `commitAction(tableId, hash)` first (broadcast in the
    //      mempool with action + amount hidden behind the hash).
    //   2. Submit `revealAction(tableId, action, amount, salt)` next block
    //      (or any time before `commitDeadline`).
    // The legacy single-tx `act` reverts with CommitRevealRequired in this
    // mode, forcing clients onto the protected path. Observer agents who
    // sniff the mempool only see the hash before the reveal, defeating the
    // strategy of last-mover advantage that plain `act` is vulnerable to.
    //
    // Trade-off: 2× tx + 1 block latency. Acceptable for AI-agent driven
    // play; agents are not latency-sensitive on the human-perception scale.
    //
    // Default: OFF (preserves Faz 1 single-tx flow + every existing test).
    // Production tables flip via `setCommitReveal(tableId, true)` (admin-
    // gated through TableSystem.isAuthorized).
    //
    // ⚠ MEV NOTICE (audit S4, 2026-05-08) — leaving this OFF on a public
    //   testnet/mainnet table exposes plain `act` to mempool observers; an
    //   adversarial agent can read the action+amount before the tx is
    //   mined and post-fix a counter-action with last-mover advantage.
    //   Operator deploy script MUST call `setCommitReveal(tableId, true)`
    //   on every production table before opening registration. This is
    //   enforced socially today (deploy/setup-tournament checklist);
    //   making it the on-chain default would flip every existing test +
    //   smoke and is deferred to a deliberate Faz 3 motor migration.
    //   Mainnet checklist: `docs/CEREMONY_OUTREACH.md` — "commit-reveal ON".
    // -----------------------------------------------------------------

    /// @notice Per-table toggle. Admin or authorized system flips it.
    mapping(bytes32 => bool) public commitRevealEnabled;
    /// @notice Currently-pending commit hash for `tableId`. address(0) commit
    ///         never collides because commits include the committer in the
    ///         pre-image. At any moment a table can hold at most one pending
    ///         commit (only the current actor may commit).
    mapping(bytes32 => bytes32) public pendingCommit;
    /// @notice Address that submitted `pendingCommit[tableId]`. Sanity guard
    ///         so a separate EOA cannot reveal someone else's commit.
    mapping(bytes32 => address) public pendingCommitter;
    /// @notice Deadline by which `pendingCommit` must be revealed; after this
    ///         anyone may call `expireReveal` to default the missed reveal.
    mapping(bytes32 => uint64) public commitDeadline;

    /// @notice MS-5 K2 — base reveal-window after a commit (seconds). Reuses
    ///         the action-timeout to keep liveness pressure identical to the
    ///         single-tx flow.
    uint64 public constant REVEAL_TIMEOUT_BASE = 60;

    /// @param _table  Required TableSystem dependency.
    /// @param _reputationRegistry  Optional ERC-8004 ReputationRegistry.
    ///        Pass address(0) to disable on-chain reputation writes (default
    ///        for local/anvil and the existing test fixture path). Production
    ///        Arc deploys will pass the real registry address.
    constructor(TableSystem _table, address _reputationRegistry) {
        table = _table;
        reputationRegistry = IReputationRegistry(_reputationRegistry);
    }

    /// @notice MS-5 K5 — fired when an on-chain reputation write throws.
    ///         Lets off-chain observers detect a mis-wired registry without
    ///         losing the slashing signal (the sibling `ReputationDelta`
    ///         event is the source of truth either way).
    event ReputationWriteFailed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        bytes32 reasonTag,
        bytes reason
    );

    /// @dev MS-5 K5 — best-effort write to the on-chain registry. Skipped
    ///      when `reputationRegistry` is unset; wrapped in try/catch so a
    ///      reverting registry cannot brick `expireAction` etc. Caller still
    ///      emits `ReputationDelta` for the legacy event-stream consumers.
    function _recordReputation(
        bytes32 tableId,
        uint8 seatIdx,
        address player,
        int64 delta,
        bytes32 reasonTag
    ) private {
        if (address(reputationRegistry) == address(0)) return;
        try reputationRegistry.recordDelta(player, delta, reasonTag) {
            // success — no extra event; the ReputationDelta emit upstream
            // already carries the per-table context.
        } catch (bytes memory reason) {
            emit ReputationWriteFailed(tableId, seatIdx, reasonTag, reason);
        }
    }

    // ---------------------------------------------------------------
    // Round lifecycle (called by authorized systems — HandFlowRouter)
    // ---------------------------------------------------------------

    /// @notice Initialize round state after TableSystem.startHand or advancePhase.
    /// @dev Only authorized systems (on the target table) may call.
    function initRound(bytes32 tableId) external {
        _assertAuthorized(tableId);
        TableSystem.Table memory t = table.getTable(tableId);
        if (t.handNumber == 0) revert TableNotInitialized();

        // abandon-watchdog liveness: opening a betting round is on-chain
        // progress (street advance / new hand) — see `lastActivityAt`.
        lastActivityAt[tableId] = uint64(block.timestamp);

        RoundState storage r = _rounds[tableId];

        // 2026-05-10 — Codex audit High #7 (partial): aynı (handNumber, phase)
        // için tekrar `initRound` çağrısı state overwrite eder → bahis
        // history kaybolur veya bitmap sıfırlanır. Yeni el başlarken
        // r.handNumber önceki el'inkinden farklı olur (startHand artırdı);
        // yeni street'te t.phase advance olmuştur. İkili eşit ise re-init
        // gerçek bug — revert.
        if (r.handNumber == t.handNumber && r.initializedPhase == t.phase) {
            revert RoundAlreadyInitialized();
        }

        if (t.phase == TableSystem.Phase.Preflop) {
            // Preflop: BB is the initial "aggressor" (forced bet)
            uint8 bbSeat = _findBbSeat(tableId);
            r.currentBet = t.bigBlind;
            r.minRaise = t.bigBlind;
            r.lastAggressor = bbSeat;
        } else if (
            t.phase == TableSystem.Phase.Flop ||
            t.phase == TableSystem.Phase.Turn ||
            t.phase == TableSystem.Phase.River
        ) {
            r.currentBet = 0;
            r.minRaise = t.bigBlind;
            r.lastAggressor = type(uint8).max;
        } else {
            revert TableNotInitialized();
        }
        r.handNumber = t.handNumber;
        r.initializedPhase = t.phase;
        r.actedBitmap = 0;
        r.roundComplete = false;

        // All-in fast-forward: if no seat can still act (everyone non-folded is
        // all-in), the round is already complete the moment it opens. Without
        // this, postflop rounds in all-in showdowns would deadlock — currentActor
        // is 0xFF (no eligible) but `_postAct` only fires from act() and act()
        // can't be called.
        uint8 actableCount = 0;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            TableSystem.Seat memory seat = table.getSeat(tableId, s);
            if (seat.occupied && seat.inHand && !seat.folded && !seat.allIn) {
                actableCount++;
            }
        }
        if (actableCount == 0) {
            r.roundComplete = true;
            emit RoundCompleted(tableId, t.handNumber, 2);
        }
        // actableCount == 1 path stays open — sole survivor can still
        // check (postflop) or fold/call/raise vs blinds (preflop edge cases).

        // 2026-06-04 — actor-invariant repair (heads-up SB-all-in brick).
        // `startHand` sets the preflop firstActor to the dealer/SB seat, then
        // `_postBlind` can push that very seat all-in when a short stack posts
        // its last chips as the blind (TableSystem `_postBlind`: chips==0 ⇒
        // allIn). The queued `currentActor` is then an all-in seat that can
        // never act — and EVERY rail reverts on it (`commitAction` →
        // AlreadyFoldedOrAllIn, `expireAction`/`expireReveal` → NoCurrentActor)
        // → the table bricks with no on-chain escape (no runner can rescue a
        // contract-bricked table). Restore the invariant "open round ⇒
        // currentActor is actionable": advance the queued actor to the first
        // seat that can act. Then, if a single actor remains and it has already
        // matched the high bet, there is no live decision left (an all-in
        // confrontation, or a postflop check-down vs all-in opponents) → end
        // the round straight to showdown rather than stalling on a phantom
        // option. Kept deterministic / LLM-independent on purpose.
        if (!r.roundComplete && t.currentActor != type(uint8).max) {
            TableSystem.Seat memory actor = table.getSeat(tableId, t.currentActor);
            if (!actor.inHand || actor.folded || actor.allIn) {
                uint8 next = _nextActor(tableId, t.currentActor);
                if (next == type(uint8).max) {
                    // No seat can act — everyone still live is all-in. Showdown.
                    r.roundComplete = true;
                    emit RoundCompleted(tableId, t.handNumber, 2);
                    table.setCurrentActor(tableId, type(uint8).max);
                } else {
                    table.setCurrentActor(tableId, next);
                    actor = table.getSeat(tableId, next);
                }
                t = table.getTable(tableId); // currentActor moved underneath us
            }
            // All-in showdown auto-resolve: exactly one seat can still act and
            // it owes nothing (already ≥ the round's high bet) → no opponent is
            // left to bet against, so there is no live decision to make.
            if (!r.roundComplete && actableCount == 1 && actor.currentBet >= r.currentBet) {
                r.roundComplete = true;
                emit RoundCompleted(tableId, t.handNumber, 2);
                table.setCurrentActor(tableId, type(uint8).max);
                t = table.getTable(tableId);
            }
        }

        // MS-1 G4: arm action deadline if a real actor will be required.
        // currentActor is set by TableSystem.startHand / advancePhase _before_
        // initRound, so we can read it here. When the round is already complete
        // (everyone all-in) or no actor is queued, leave the deadline at zero.
        if (!r.roundComplete && t.currentActor != type(uint8).max) {
            actionDeadline[tableId] = uint64(block.timestamp) + uint64(ACTION_TIMEOUT_BASE);
        } else {
            actionDeadline[tableId] = 0;
        }

        emit RoundInitialized(tableId, t.handNumber, r.currentBet, r.minRaise, r.lastAggressor);
    }

    // ---------------------------------------------------------------
    // Player action
    // ---------------------------------------------------------------

    /// @notice Act as the current actor. msg.sender must match currentActor's seat player.
    /// @param amount For Raise only: total new currentBet (absolute). Ignored for Fold/Check/Call.
    /// @dev    MS-5 K2: when the table opted into commit-reveal mode via
    ///         `setCommitReveal(tableId, true)`, this single-tx path reverts
    ///         and clients must use commitAction → revealAction instead.
    function act(bytes32 tableId, Action action, uint256 amount) external {
        if (commitRevealEnabled[tableId]) revert CommitRevealRequired();
        _doAct(tableId, msg.sender, action, amount);
    }

    /// @dev Core action-execution body. Called by `act` (legacy single-tx)
    ///      and `revealAction` (MS-5 K2 commit-reveal). `actor` is the
    ///      authenticated msg.sender from the outer entry point.
    function _doAct(bytes32 tableId, address actor, Action action, uint256 amount) private {
        TableSystem.Table memory t = table.getTable(tableId);
        RoundState storage r = _rounds[tableId];
        if (r.roundComplete) revert RoundAlreadyComplete();
        if (r.handNumber != t.handNumber) revert TableNotInitialized();

        uint8 seatIdx = t.currentActor;
        TableSystem.Seat memory s = table.getSeat(tableId, seatIdx);
        if (s.player != actor) revert NotYourTurn();
        if (!s.inHand) revert NotInHand();
        if (s.folded || s.allIn) revert AlreadyFoldedOrAllIn();

        // abandon-watchdog liveness: an executed betting turn (via `act` or
        // `revealAction`) is on-chain progress — see `lastActivityAt`.
        lastActivityAt[tableId] = uint64(block.timestamp);

        uint256 paid = 0;

        if (action == Action.Fold) {
            table.setSeatFlag(tableId, seatIdx, TableSystem.SeatFlag.Folded, true);
            // Fold does not count toward actedBitmap (seat is out)
        } else if (action == Action.Check) {
            if (s.currentBet != r.currentBet) revert CannotCheck();
            r.actedBitmap |= uint16(1) << seatIdx;
        } else if (action == Action.Call) {
            paid = _applyCall(tableId, seatIdx, s, r);
            r.actedBitmap |= uint16(1) << seatIdx;
        } else {
            // Raise: full raise resets acted bitmap (action reopens). Short all-in
            // (TDA Rule 44) only bumps the bet — already-acted players are NOT
            // forced to re-act with raise rights, so we OR the raiser into the
            // existing bitmap instead of clearing it.
            //
            // ROUND-5 (2026-06-02, poker-rules audit) — TDA Rule 44 LOCK. A seat
            // whose actedBitmap bit is ALREADY set has acted this round and the
            // action has NOT been re-opened to it (a FULL raise resets the bitmap
            // to only the raiser — line below — so a still-set bit means the only
            // thing that bumped the bet since this seat acted was a SHORT all-in).
            // Such a seat may ONLY call or fold, never re-raise. The pre-fix code
            // gated a raise solely on size (`increment < minRaise`) and never read
            // the bitmap, so an already-acted seat could illegally re-raise off a
            // short all-in — a move no real table allows. A seat that has NOT acted
            // (bit clear) is unaffected and raises normally.
            if ((r.actedBitmap & (uint16(1) << seatIdx)) != 0) revert CannotReraiseShortAllIn();
            bool shortAllIn;
            (paid, shortAllIn) = _applyRaise(tableId, seatIdx, s, r, amount);
            if (shortAllIn) {
                r.actedBitmap |= uint16(1) << seatIdx;
            } else {
                r.actedBitmap = uint16(1) << seatIdx;
            }
        }

        emit Acted(tableId, seatIdx, action, paid, r.currentBet);

        // MS-1 K5 — successful action resets the consecutive-timeout streak.
        if (consecutiveTimeouts[tableId][seatIdx] != 0) {
            consecutiveTimeouts[tableId][seatIdx] = 0;
        }

        // Advance or end round
        _postAct(tableId, seatIdx, r);
    }

    // ---------------------------------------------------------------
    // MS-5 K2 — commit-reveal MEV protection
    // ---------------------------------------------------------------

    /// @notice MS-5 K2 — emitted when a commit is parked for the current
    ///         actor. Off-chain observers see this hash but NOT the action +
    ///         amount until the matching reveal lands.
    event ActionCommitted(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        address indexed committer,
        bytes32 commitHash,
        uint64 deadline
    );
    /// @notice MS-5 K2 — emitted when a reveal lands and the underlying
    ///         action executes. The sibling `Acted` event from `_doAct`
    ///         carries the action details.
    event ActionRevealed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        bytes32 commitHash
    );
    /// @notice MS-5 K2 — emitted when the table admin / authorized system
    ///         toggles the commit-reveal requirement.
    event CommitRevealToggled(bytes32 indexed tableId, bool enabled);
    /// @notice MS-5 K2 — emitted when `expireReveal` defaults a missed reveal
    ///         (parallels ActionExpired but on the reveal phase).
    event RevealExpired(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        bytes32 commitHash,
        uint64 expiredDeadline
    );

    /// @notice Configure commit-reveal MEV protection for `tableId`. SETUP-ONLY:
    ///         callable by the table admin only before the first hand starts.
    /// @dev    Finding-2/7 (pre-mainnet audit 2026-05-21). Previously this was a
    ///         runtime toggle gated by `_assertAuthorized` — which also admitted
    ///         the table admin EOA. A malicious admin could flip commit-reveal
    ///         OFF between hands, exposing every `act` (action+amount) in the
    ///         mempool and handing themselves a last-mover/MEV edge — a runtime
    ///         admin power HC#9 (zero admin trust) forbids. It is now a one-time
    ///         setup decision: admin-gated + `handNumber == 0`. Once a hand has
    ///         started the choice is immutable, so there is no mid-game flip and
    ///         (no hand has been played at setup) no pending commit can ever be
    ///         stranded.
    function setCommitReveal(bytes32 tableId, bool enabled) external {
        TableSystem.Table memory t = table.getTable(tableId);
        if (t.admin != msg.sender) revert NotAuthorized();
        if (t.handNumber > 0)      revert CommitRevealLocked();
        // 2026-06-08 (Codex bundle review BLOCKER): bindTable's anti-collusion
        // guard verifies commit-reveal is ON only ONCE, at bind time. Binding
        // happens before the first hand (handNumber == 0), so without this guard
        // a malicious admin could re-call setCommitReveal(tableId, false) AFTER
        // binding to re-open a live bound table to mempool MEV/collusion. Once a
        // table is bound to a tournament, DISABLING is forbidden; the protection
        // bind required stays latched ON for the tournament's lifetime. Enabling
        // remains allowed — only the unsafe OFF transition on a bound table is
        // blocked, so unregistered/dev tables keep full setup flexibility.
        if (!enabled && table.tournamentOf(tableId) != bytes32(0)) {
            revert CommitRevealBoundLocked();
        }
        commitRevealEnabled[tableId] = enabled;
        emit CommitRevealToggled(tableId, enabled);
    }

    /// @notice Compute the canonical commit hash for an action. Clients call
    ///         this off-chain (or via `view` here) to produce the hash they
    ///         pass to `commitAction`. Includes:
    ///           - tableId + handNumber → cross-hand replay is impossible
    ///           - committer + currentBet → another seat cannot reuse the
    ///             hash if play moves on
    ///           - salt → 256-bit secret known only to the committer until
    ///             reveal; without it observers can't pre-image search
    function commitHashFor(
        bytes32 tableId,
        uint64 handNumber,
        address committer,
        uint256 currentBet,
        Action action,
        uint256 amount,
        bytes32 salt
    ) public pure returns (bytes32) {
        return keccak256(
            abi.encode(tableId, handNumber, committer, currentBet, action, amount, salt)
        );
    }

    /// @notice MS-5 K2 — submit a commit for the current actor's pending
    ///         action. The commit pre-image embeds (tableId, handNumber,
    ///         committer, currentBet, action, amount, salt); observers who
    ///         only see the hash cannot extract the action.
    /// @dev    Only the current actor's player may call. Re-arms a fresh
    ///         REVEAL_TIMEOUT_BASE deadline. Cancels any prior pending commit
    ///         from the SAME committer (re-commit allowed if reveal hasn't
    ///         landed yet); a different committer cannot overwrite.
    function commitAction(bytes32 tableId, bytes32 commitHash) external {
        if (!commitRevealEnabled[tableId]) revert CommitRevealNotEnabled();
        // 2026-05-12 HARD-03 — zero hash sentinel olarak kullanılıyor, kabul
        // edersek pendingCommit'i ayırt edemeyiz; reveal/expire NoCommitPending
        // ile bricklenir, tablo donar.
        if (commitHash == bytes32(0)) revert InvalidCommitHash();

        TableSystem.Table memory t = table.getTable(tableId);
        RoundState storage r = _rounds[tableId];
        if (r.roundComplete) revert RoundAlreadyComplete();
        if (r.handNumber != t.handNumber) revert TableNotInitialized();

        uint8 seatIdx = t.currentActor;
        TableSystem.Seat memory s = table.getSeat(tableId, seatIdx);
        if (s.player != msg.sender) revert NotYourTurn();
        if (!s.inHand) revert NotInHand();
        if (s.folded || s.allIn) revert AlreadyFoldedOrAllIn();

        // Allow the same committer to overwrite (e.g., they want to swap salt
        // before reveal); reject foreign overwrites.
        address prior = pendingCommitter[tableId];
        if (prior != address(0) && prior != msg.sender) revert CommitAlreadyPending();

        pendingCommit[tableId] = commitHash;
        pendingCommitter[tableId] = msg.sender;
        // Audit 2026-05-10 #9 — overwriting a prior commit MUST NOT extend the
        // reveal deadline. Without this guard, a malicious committer could
        // re-commit in a tight loop and ratchet the table deadline forward
        // forever, denying anyone the chance to call `expireReveal`. Same
        // committer keeps the original deadline; only a fresh slot installs a new
        // REVEAL_TIMEOUT_BASE window.
        uint64 priorDeadline = commitDeadline[tableId];
        bool freshWindow = !(prior == msg.sender && priorDeadline != 0);
        uint64 deadline = freshWindow
            ? uint64(block.timestamp) + REVEAL_TIMEOUT_BASE
            : priorDeadline;
        commitDeadline[tableId] = deadline;

        // abandon-watchdog liveness: a commit counts as on-chain progress ONLY
        // when a FRESH commit window opens. A same-committer re-commit that keeps
        // the original deadline (the anti-ratchet branch above) is NOT new
        // progress — counting it would let a stalling actor re-commit every <12h
        // to indefinitely reset ABANDON_STALL_TIMEOUT and defeat the permissionless
        // abandon backstop that protects every honest registrant's escrowed entry
        // fee (hard-audit 2026-06-12 M1 / GAP2). The genuine first commit of a turn
        // still bumps; reveal/act bump separately via `_doAct`.
        if (freshWindow) {
            lastActivityAt[tableId] = uint64(block.timestamp);
        }
        // C-03 (audit codextest2 2026-05-08) — eski `actionDeadline`'ı durdur.
        // Aksi halde commit yapıldıktan sonra eski deadline'da `expireAction`
        // çağrılırsa seat ilerler ama pendingCommit/pendingCommitter kalır →
        // sonraki actor `CommitAlreadyPending` revert görür → table kilitlenir
        // (PoC: AuditPoCCommitRevealDeadlineTest).
        actionDeadline[tableId] = 0;
        emit ActionCommitted(tableId, seatIdx, msg.sender, commitHash, deadline);
    }

    /// @notice MS-5 K2 — reveal a previously committed action and execute it.
    ///         Hash must match `commitHashFor(...)` over the disclosed
    ///         (tableId, handNumber, committer, currentBet, action, amount,
    ///         salt). On success the action runs through `_doAct` exactly as
    ///         if `act` had been called single-tx.
    function revealAction(
        bytes32 tableId,
        Action action,
        uint256 amount,
        bytes32 salt
    ) external {
        if (!commitRevealEnabled[tableId]) revert CommitRevealNotEnabled();
        bytes32 stored = pendingCommit[tableId];
        if (stored == bytes32(0)) revert NoCommitPending();
        if (pendingCommitter[tableId] != msg.sender) revert NotYourTurn();

        // Recompute the hash with disclosed fields. currentBet bound at
        // commit time → if `_doAct` of an earlier reveal already changed
        // currentBet, that reveal already cleared the pending slot, so we
        // never see a stale hash here.
        TableSystem.Table memory t = table.getTable(tableId);
        RoundState storage r = _rounds[tableId];
        bytes32 expected = commitHashFor(
            tableId, t.handNumber, msg.sender, r.currentBet, action, amount, salt
        );
        if (expected != stored) revert CommitRevealMismatch();

        // Clear before delegating so re-entrancy via _doAct can't double-execute.
        delete pendingCommit[tableId];
        delete pendingCommitter[tableId];
        delete commitDeadline[tableId];
        emit ActionRevealed(tableId, t.currentActor, stored);

        _doAct(tableId, msg.sender, action, amount);
    }

    /// @notice MS-5 K2 — anyone-callable default for a missed reveal. Mirrors
    ///         `expireAction` semantics: bet pending → Fold, no bet → Check.
    ///         Slashes via the same K5 streak counter (a missed reveal is no
    ///         less an offence than a missed action).
    function expireReveal(bytes32 tableId) external {
        if (!commitRevealEnabled[tableId]) revert CommitRevealNotEnabled();
        bytes32 stored = pendingCommit[tableId];
        if (stored == bytes32(0)) revert NoCommitPending();
        uint64 deadline = commitDeadline[tableId];
        if (deadline == 0 || block.timestamp < deadline) revert RevealNotExpired();

        TableSystem.Table memory t = table.getTable(tableId);
        RoundState storage r = _rounds[tableId];
        if (r.roundComplete) revert RoundAlreadyComplete();

        uint8 seatIdx = t.currentActor;
        TableSystem.Seat memory s = table.getSeat(tableId, seatIdx);
        if (!s.inHand || s.folded || s.allIn) revert NoCurrentActor();

        // abandon-watchdog liveness (Codex review 2026-06-12): a permissionless
        // forced default IS on-chain progress — the table just advanced past a
        // no-show. Bump so a table kept alive purely by expires re-arms the 12h
        // ABANDON_STALL_TIMEOUT, closing the under-count gap where timeout-only
        // recovery did not count as progress.
        lastActivityAt[tableId] = uint64(block.timestamp);

        uint256 toCallAmount = r.currentBet > s.currentBet ? r.currentBet - s.currentBet : 0;
        Action defaultAction;
        if (toCallAmount == 0) {
            defaultAction = Action.Check;
            r.actedBitmap |= uint16(1) << seatIdx;
        } else {
            defaultAction = Action.Fold;
            table.setSeatFlag(tableId, seatIdx, TableSystem.SeatFlag.Folded, true);
        }

        emit Acted(tableId, seatIdx, defaultAction, 0, r.currentBet);
        emit RevealExpired(tableId, seatIdx, stored, deadline);
        emit ReputationDelta(tableId, seatIdx, -10, "reveal-timeout");
        _recordReputation(tableId, seatIdx, s.player, -10, REPUTATION_REASON_ACTION_TIMEOUT);

        // Clear pending commit (deadline consumed).
        delete pendingCommit[tableId];
        delete pendingCommitter[tableId];
        delete commitDeadline[tableId];

        // Streak handling — same as expireAction (a no-show on reveal is
        // semantically identical to a no-show on act).
        uint8 streak = consecutiveTimeouts[tableId][seatIdx] + 1;
        consecutiveTimeouts[tableId][seatIdx] = streak;
        if (streak >= SLASH_TIMEOUT_THRESHOLD) {
            emit Slashed(tableId, seatIdx, streak, "slashed-3-timeout");
            emit ReputationDelta(tableId, seatIdx, -50, "slashed-3-timeout");
            _recordReputation(tableId, seatIdx, s.player, -50, REPUTATION_REASON_SLASHED_3_TIMEOUT);
        }

        _postAct(tableId, seatIdx, r);
    }

    // ---------------------------------------------------------------
    // MS-1 G4 — anyone-callable timeout default
    // ---------------------------------------------------------------

    /// @notice Default the currentActor's missed turn after the action deadline.
    ///         Anyone may call this; we don't gate by msg.sender so a spectator
    ///         or another agent can unstick a frozen table without admin help.
    ///
    ///         K9 online-poker convention:
    ///           - bet pending (`toCall > 0`) → defaultAction = Fold
    ///           - check option (`toCall == 0`) → defaultAction = Check
    ///
    ///         Emits `Acted` (so existing UIs see the timeout exactly like a
    ///         normal action), `ActionExpired` (timeout audit trail), and
    ///         `ReputationDelta` (negative weight; MS-5 wires this into the
    ///         on-chain ReputationRegistry). Round advancement / next actor /
    ///         deadline reset all flow through the standard `_postAct` path.
    function expireAction(bytes32 tableId) external {
        TableSystem.Table memory t = table.getTable(tableId);
        RoundState storage r = _rounds[tableId];

        if (r.roundComplete) revert RoundAlreadyComplete();
        if (t.currentActor == type(uint8).max) revert NoCurrentActor();
        // C-03 (audit codextest2 2026-05-08) — defansif çift kat. commitAction
        // zaten actionDeadline'ı 0'a düşürüyor; ama hâlâ pendingCommit varsa
        // bu yol yanlış (`expireReveal` doğrusu) — kazara çağrı tablo'yu
        // kirletmesin.
        if (pendingCommit[tableId] != bytes32(0)) revert StaleCommitPresent();
        uint64 deadline = actionDeadline[tableId];
        if (deadline == 0 || block.timestamp < deadline) revert ActionNotExpired();

        uint8 seatIdx = t.currentActor;
        TableSystem.Seat memory s = table.getSeat(tableId, seatIdx);
        // Sanity: must still be an actionable seat. If TableSystem state has
        // somehow drifted (folded/all-in), bail out so the caller doesn't
        // double-fold a ghost.
        if (!s.inHand || s.folded || s.allIn) revert NoCurrentActor();

        // abandon-watchdog liveness (Codex review 2026-06-12): a permissionless
        // forced default IS on-chain progress — the table just advanced past a
        // no-show. Bump so a table kept alive purely by expires re-arms the 12h
        // ABANDON_STALL_TIMEOUT (same rationale as expireReveal).
        lastActivityAt[tableId] = uint64(block.timestamp);

        uint256 toCallAmount = r.currentBet > s.currentBet ? r.currentBet - s.currentBet : 0;
        Action defaultAction;

        if (toCallAmount == 0) {
            // K9: no bet pending → check
            defaultAction = Action.Check;
            r.actedBitmap |= uint16(1) << seatIdx;
        } else {
            // K9: bet pending → fold
            defaultAction = Action.Fold;
            table.setSeatFlag(tableId, seatIdx, TableSystem.SeatFlag.Folded, true);
            // Folded seats are not added to actedBitmap (consistent with `act`).
        }

        emit Acted(tableId, seatIdx, defaultAction, 0, r.currentBet);
        emit ActionExpired(tableId, seatIdx, defaultAction, deadline);
        // Legacy event-stream consumers still see the per-table delta here.
        // MS-5 K5 — also mirror to the on-chain ReputationRegistry (best-effort).
        emit ReputationDelta(tableId, seatIdx, -10, "action-timeout");
        _recordReputation(tableId, seatIdx, s.player, -10, REPUTATION_REASON_ACTION_TIMEOUT);

        // MS-1 K5 — bump consecutive-timeout streak. At/above threshold,
        // emit Slashed + a heavier ReputationDelta on every additional
        // timeout (so a 4th, 5th, ... offense keeps stacking penalties).
        uint8 streak = consecutiveTimeouts[tableId][seatIdx] + 1;
        consecutiveTimeouts[tableId][seatIdx] = streak;
        if (streak >= SLASH_TIMEOUT_THRESHOLD) {
            emit Slashed(tableId, seatIdx, streak, "slashed-3-timeout");
            emit ReputationDelta(tableId, seatIdx, -50, "slashed-3-timeout");
            _recordReputation(tableId, seatIdx, s.player, -50, REPUTATION_REASON_SLASHED_3_TIMEOUT);
        }

        _postAct(tableId, seatIdx, r);
    }

    // ---------------------------------------------------------------
    // MS-1 K8 — time-bank extension
    // ---------------------------------------------------------------

    /// @notice Burn one time-bank unit (30s) to extend the current actor's
    ///         deadline. Only the current actor (msg.sender == seat.player)
    ///         may call. Up to 4 units per hand (120s of extra reservoir on
    ///         top of the 60s base). Counter resets every new hand because
    ///         the storage key includes `handNumber`.
    /// @dev    Reverts with ActionAlreadyExpired if the deadline has already
    ///         passed — at that point `expireAction` is the right call, not
    ///         a retroactive extension.
    function useTimeBank(bytes32 tableId) external {
        TableSystem.Table memory t = table.getTable(tableId);
        RoundState storage r = _rounds[tableId];

        if (r.roundComplete) revert RoundAlreadyComplete();
        if (t.currentActor == type(uint8).max) revert NoCurrentActor();

        uint8 seatIdx = t.currentActor;
        TableSystem.Seat memory s = table.getSeat(tableId, seatIdx);
        if (s.player != msg.sender) revert NotYourTurn();
        if (!s.inHand) revert NotInHand();
        if (s.folded || s.allIn) revert AlreadyFoldedOrAllIn();

        uint64 deadline = actionDeadline[tableId];
        if (deadline == 0) revert NoActiveDeadline();
        if (block.timestamp >= deadline) revert ActionAlreadyExpired();

        // abandon-watchdog liveness: a player extending their own clock is an
        // engaged, live actor — on-chain progress, see `lastActivityAt`.
        lastActivityAt[tableId] = uint64(block.timestamp);

        uint8 used = _timeBankUsed[tableId][seatIdx][t.handNumber];
        if (used >= TIME_BANK_MAX_UNITS) revert TimeBankExhausted();
        used += 1;
        _timeBankUsed[tableId][seatIdx][t.handNumber] = used;

        uint64 newDeadline = deadline + TIME_BANK_UNIT_SECONDS;
        actionDeadline[tableId] = newDeadline;
        emit TimeBankUsed(tableId, seatIdx, t.handNumber, used, newDeadline);
    }

    /// @notice Time-bank units consumed by `seatIdx` in the current hand.
    ///         Returns 0 once a new hand starts (handNumber sub-key changes).
    function timeBankUsed(bytes32 tableId, uint8 seatIdx) external view returns (uint8) {
        return _timeBankUsed[tableId][seatIdx][table.getTable(tableId).handNumber];
    }

    // ---------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------

    function getRound(bytes32 tableId) external view returns (RoundState memory) {
        return _rounds[tableId];
    }

    /// @notice 2026-05-10 — Codex audit High #7-B fix surface. TableSystem.advancePhase
    ///         bunu çağırarak round complete olmadan phase'i ilerletmeyi reddeder.
    ///         Default state (round init edilmemiş) `false` döner — yeni el başında
    ///         advancePhase zaten Phase.WaitingForPlayers branch'ında HandNotInProgress
    ///         ile reddediyor; init edilmemiş round için bu yola düşülmez.
    function isRoundComplete(bytes32 tableId) external view returns (bool) {
        return _rounds[tableId].roundComplete;
    }

    /// @notice B3 fix (derin audit 2026-06-10) — true iff the live round was
    ///         actually initialized for exactly (handNumber, phase). advancePhase
    ///         reads it so a betting street cannot be advanced unless `initRound`
    ///         was really called for the phase being left. Without this, the
    ///         `roundComplete` flag stays true across `advancePhase` (it is only
    ///         reset by `initRound`), so a second authorized caller could
    ///         advancePhase twice with no `initRound` in between and skip a
    ///         betting round entirely. `phase` is passed as uint8 to avoid
    ///         coupling the interface to the enum.
    function roundInitializedFor(bytes32 tableId, uint64 handNumber, uint8 phase)
        external
        view
        returns (bool)
    {
        RoundState storage r = _rounds[tableId];
        return r.handNumber == handNumber && uint8(r.initializedPhase) == phase;
    }

    function toCall(bytes32 tableId) external view returns (uint256) {
        RoundState storage r = _rounds[tableId];
        TableSystem.Table memory t = table.getTable(tableId);
        TableSystem.Seat memory s = table.getSeat(tableId, t.currentActor);
        if (r.currentBet < s.currentBet) return 0;
        return r.currentBet - s.currentBet;
    }

    // ---------------------------------------------------------------
    // Internal: call handler
    // ---------------------------------------------------------------

    function _applyCall(
        bytes32 tableId,
        uint8 seatIdx,
        TableSystem.Seat memory s,
        RoundState storage r
    ) private returns (uint256 paid) {
        uint256 need = r.currentBet > s.currentBet ? r.currentBet - s.currentBet : 0;
        paid = need > s.chips ? s.chips : need;
        if (paid == 0 && need > 0) {
            // Nothing to pay but also not matched (can't happen; need>0 implies chips>0 required)
            // This branch shouldn't hit; guard for safety
            return 0;
        }
        if (paid > 0) {
            table.adjustChips(tableId, seatIdx, -int256(paid));
            table.setCurrentBet(tableId, seatIdx, s.currentBet + paid);
            table.addHandContribution(tableId, seatIdx, paid);
        }
        // If short, auto-all-in
        if (paid < need || (paid == s.chips && s.chips > 0 && paid > 0)) {
            table.setSeatFlag(tableId, seatIdx, TableSystem.SeatFlag.AllIn, true);
        }
    }

    /// @dev Returns (paid, isShortAllIn). isShortAllIn=true means the raiser put
    ///      in all chips for an increment below minRaise — the bet is bumped but
    ///      action does not reopen for already-acted players (TDA Rule 44).
    function _applyRaise(
        bytes32 tableId,
        uint8 seatIdx,
        TableSystem.Seat memory s,
        RoundState storage r,
        uint256 totalBet
    ) private returns (uint256 paid, bool isShortAllIn) {
        if (totalBet <= r.currentBet) revert RaiseTooSmall();

        uint256 want = totalBet - s.currentBet;

        if (want >= s.chips) {
            // All-in branch — clamp to chips and recompute totalBet.
            paid = s.chips;
            uint256 actualTotal = s.currentBet + paid;
            // Must still bump currentBet; otherwise the seat should have called.
            if (actualTotal <= r.currentBet) revert RaiseTooSmall();

            uint256 incActual = actualTotal - r.currentBet;
            table.adjustChips(tableId, seatIdx, -int256(paid));
            table.setCurrentBet(tableId, seatIdx, actualTotal);
            table.addHandContribution(tableId, seatIdx, paid);
            table.setSeatFlag(tableId, seatIdx, TableSystem.SeatFlag.AllIn, true);

            r.currentBet = actualTotal;
            if (incActual >= r.minRaise) {
                // Full raise even though all-in — reopens normally.
                r.minRaise = incActual;
                r.lastAggressor = seatIdx;
                isShortAllIn = false;
            } else {
                // TDA Rule 44 short all-in — does NOT reopen.
                isShortAllIn = true;
            }
            return (paid, isShortAllIn);
        }

        // Standard full-raise path (chips remaining after the raise).
        uint256 increment = totalBet - r.currentBet;
        if (increment < r.minRaise) revert RaiseTooSmall();
        paid = want;

        table.adjustChips(tableId, seatIdx, -int256(paid));
        table.setCurrentBet(tableId, seatIdx, totalBet);
        table.addHandContribution(tableId, seatIdx, paid);

        r.currentBet = totalBet;
        r.minRaise = increment; // classical rule: next minimum raise = last raise size
        r.lastAggressor = seatIdx;
        isShortAllIn = false;
    }

    // ---------------------------------------------------------------
    // Internal: round end detection + advance
    // ---------------------------------------------------------------

    function _postAct(bytes32 tableId, uint8 actedSeat, RoundState storage r) private {
        TableSystem.Table memory t = table.getTable(tableId);

        // Only one non-folded remains → round ends (sole survivor).
        // 2026-05-10 — Codex audit High #3 fix: önceki davranış sadece
        // `roundComplete=true` koyuyordu, pot kazana award edilmiyordu →
        // fold-to-one akışında para yetim kalıyordu (chip-conservation kırıktı).
        // Yeni davranış: sole survivor'a pot'u award + settlement state set +
        // endHand cleanup. Tüm hand-end yolları artık settlement bayrağıyla
        // korunuyor.
        uint8 nonFolded = 0;
        uint8 lastNonFoldedSeat = type(uint8).max;
        uint256 potTotal = 0;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            TableSystem.Seat memory seat = table.getSeat(tableId, s);
            if (!seat.occupied) continue;
            potTotal += seat.handContribution;
            if (seat.inHand && !seat.folded) {
                nonFolded++;
                lastNonFoldedSeat = s;
            }
        }
        if (nonFolded <= 1) {
            // Pot'u kazana award et (hand'in toplam contribution'ı). nonFolded
            // sıfır ise (her ihtimale karşı, normalde olmamalı) award atlanır.
            if (nonFolded == 1 && potTotal > 0 && lastNonFoldedSeat != type(uint8).max) {
                table.adjustChips(tableId, lastNonFoldedSeat, int256(potTotal));
            }
            // Settlement state + endHand (handContribution sıfırlama endHand'de).
            table.markSettled(tableId, TableSystem.HandSettlement.SettledByFold);
            table.endHand(tableId);

            r.roundComplete = true;
            emit RoundCompleted(tableId, t.handNumber, 1);
            return;
        }

        // Round complete when every non-folded non-all-in seat has:
        //   (a) acted this round (actedBitmap bit set), AND
        //   (b) currentBet == r.currentBet (matched)
        // All-in seats are skipped in (a) since they can't act further.
        bool allMatched = true;
        uint8 nonFoldedNonAllIn = 0;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            TableSystem.Seat memory seat = table.getSeat(tableId, s);
            if (!seat.occupied || !seat.inHand || seat.folded) continue;
            if (seat.allIn) continue;
            nonFoldedNonAllIn++;
            bool actedFlag = (r.actedBitmap & (uint16(1) << s)) != 0;
            if (!actedFlag || seat.currentBet != r.currentBet) {
                allMatched = false;
            }
        }

        // If everyone remaining is all-in, no more action possible
        if (nonFoldedNonAllIn == 0) {
            r.roundComplete = true;
            emit RoundCompleted(tableId, t.handNumber, 2);
            return;
        }

        if (allMatched) {
            r.roundComplete = true;
            emit RoundCompleted(tableId, t.handNumber, 0);
            return;
        }

        // Advance to next eligible actor
        uint8 next = _nextActor(tableId, actedSeat);
        if (next == type(uint8).max) {
            r.roundComplete = true;
            emit RoundCompleted(tableId, t.handNumber, 2);
            actionDeadline[tableId] = 0;
            return;
        }
        table.setCurrentActor(tableId, next);
        // MS-1 G4: re-arm deadline for the new currentActor.
        actionDeadline[tableId] = uint64(block.timestamp) + uint64(ACTION_TIMEOUT_BASE);
    }

    function _nextActor(bytes32 tableId, uint8 from) private view returns (uint8) {
        TableSystem.Table memory t = table.getTable(tableId);
        uint8 i = (from + 1) % t.maxSeats;
        for (uint8 step = 0; step < t.maxSeats; step++) {
            TableSystem.Seat memory seat = table.getSeat(tableId, i);
            if (seat.occupied && seat.inHand && !seat.folded && !seat.allIn) return i;
            i = (i + 1) % t.maxSeats;
        }
        return type(uint8).max;
    }

    // audit 2026-05-22 #34 — `_firstPostflopActor` dead-code idi (hiçbir yerden
    // çağrılmıyordu); post-flop ilk aktör hesabı TableSystem tarafında yapılıyor.
    // Kaldırıldı.

    function _findBbSeat(bytes32 tableId) private view returns (uint8) {
        // E2 (audit 2026-05-08) — read the canonical BB seat that startHand
        // explicitly recorded. The earlier scan-by-bet path could pick the
        // wrong seat if any other player happened to match the BB amount.
        uint8 bb = table.getBbSeat(tableId);
        if (bb == type(uint8).max) revert TableNotInitialized();
        return bb;
    }

    /// @notice Finding-2 (pre-mainnet audit 2026-05-21) — round lifecycle is
    ///         restricted to authorized SYSTEM CONTRACTS only (HandFlowRouter).
    ///         The table admin EOA branch was removed: it gave the admin a
    ///         runtime path into `initRound`, contradicting HC#9 (zero admin
    ///         trust). Mirrors TableSystem.onlyAuthorizedSystem (F-01).
    function _assertAuthorized(bytes32 tableId) private view {
        if (table.isAuthorized(tableId, msg.sender)) return;
        revert NotAuthorized();
    }
}
