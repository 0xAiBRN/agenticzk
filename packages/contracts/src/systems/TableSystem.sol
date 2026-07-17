// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IIdentityRegistry} from "../interfaces/IIdentityRegistry.sol";
import {IProtocolRegistry} from "../interfaces/IProtocolRegistry.sol";

/// @dev Trust-minimized callback into TournamentOrchestrator. TableSystem invokes
///      this once a single survivor remains, supplying the bound `tableId`
///      and the full ranking (winner first, then eliminations in reverse
///      order). H1 (CRIT-01 fix, 2026-05-06): the orchestrator pins both
///      the callback caller (`tableSystemOf`) AND the `tableId`
///      (`tableIdOf`) so a sibling table inside the same TableSystem
///      cannot finalize this tournament.
interface ITournamentOrchestratorCallback {
    function finalizeFromCallback(
        bytes32 tournamentId,
        bytes32 tableId,
        uint256[] calldata ranking
    ) external;

    /// @notice C1 (pre-mainnet audit 2026-05-30) — dedicated PRE-START
    ///         forfeit finalize. Invoked by the bound TableSystem when a
    ///         shuffle-boycotter is eliminated BEFORE any card is dealt and
    ///         exactly one honest survivor remains. Unlike finalizeFromCallback
    ///         the supplied `ranking` is the survivor-only set (the boycotter
    ///         is intentionally excluded from payout); the orchestrator
    ///         normalizes payoutBps to the survivor count so a length-1 ranking
    ///         pays 100% of the pool. The boycotter's entry fee stays in the
    ///         seated pool funding that payout (HC#2 solvency).
    function forfeitFinalizeFromCallback(
        bytes32 tournamentId,
        bytes32 tableId,
        uint256[] calldata ranking
    ) external;

    /// @notice 2026-05-10 — Codex audit High #4 fix: TableSystem.joinTable
    ///         tournament-bound table'da agent'ın orchestrator'a kayıtlı
    ///         olduğunu bu view ile doğrular. Kayıtsız NFT sahibi masaya
    ///         oturup finalize callback ranking'ini kıramaz.
    function isRegistered(bytes32 tournamentId, uint256 agentId) external view returns (bool);
}

/// @notice 2026-05-10 — Codex audit High #7-B fix. TableSystem.advancePhase
///         BetSystem'in mevcut round'unun complete olduğunu bu view ile
///         doğrular; aksi halde "phase'i mid-round atla → next street init
///         edilmemiş bahis state'iyle açılır → tek koltuk free chips alır"
///         yolu açık kalır. Production deploy'da TableSystem ↔ BetSystem
///         circular bağımlılığı one-shot `setBetSystem` setter'ıyla bağlanır.
interface IBetRoundView {
    function isRoundComplete(bytes32 tableId) external view returns (bool);
    /// @dev B3 fix (derin audit 2026-06-10) — was the live round initialized for
    ///      exactly (handNumber, phase)? advancePhase uses it to forbid skipping
    ///      a betting street when initRound was not called for the phase left.
    function roundInitializedFor(bytes32 tableId, uint64 handNumber, uint8 phase)
        external
        view
        returns (bool);
}

/// @title TableSystem - Texas Hold'em table lifecycle + seat/chip tracking
/// @notice Owns table config, seat assignments, chip balances, hand phase state.
///         Does NOT handle betting actions (fold/call/raise) — that is BetSystem.
/// @dev Monolithic single-contract by design (M2'de MUD v2 deploy başarısız oldu;
///      standalone mapping-based Solidity'ye düşüldü ve Faz 1+2 boyunca kanıtlandı).
///      Future ECS refactor backlog'da — multi-table refactor Phase 3+'de yeniden değerlendirilir.
///
///      Authorization model (MVP):
///        - Table admin: creator of the table (`createTable`)
///        - Other systems (Bet/Deal/Showdown): must be authorized per-table via
///          `authorizeSystem()`; only authorized systems can mutate round state.
///
///      Phases flow: WaitingForPlayers -> Preflop -> Flop -> Turn -> River -> Showdown -> Complete.
contract TableSystem {
    // ---------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------
    error InvalidMaxSeats();
    error InvalidBlinds();
    error InvalidBuyInRange();
    error TableNotFound();
    error TableFull();
    error SeatTaken();
    error SeatOutOfRange();
    error NotSeated();
    error NotEnoughPlayersToStart();
    error HandAlreadyInProgress();
    error HandNotInProgress();
    error BuyInOutOfRange();
    error AlreadyJoined();
    error WrongPhase();
    error NotAuthorized();
    error MustLeaveBetweenHands();
    /// @notice Bug C (2026-06-29) — the next hand's ZK roster has been frozen by
    ///         DealSystem.initDeal (deck sealed) but the hand has not started yet
    ///         (phase still Complete/WaitingForPlayers). Joining/leaving in that
    ///         window would desync the seat set from the immutable `_handRoster`
    ///         snapshot the deck was keyed for → a seat marked `inHand` by
    ///         startHand but absent from the crypto roster → permanent brick.
    error HandRosterSealed();
    error InvalidSchedule();
    error SetupLocked();
    error AlreadyBound();
    error InvalidBinding();
    error OrchestratorNotConfigured();
    error AgentNotOwned();
    /// @notice 2026-05-10 — Codex audit High #3 fix. `endHand` settlement state
    ///         set edilmeden çağrılamaz (showdown/fold/void path'lerinden biri
    ///         markSettled çağırmalı).
    error HandNotSettled();
    /// @notice 2026-05-10 — markSettled None değerine set edilemez (bu reset).
    error InvalidSettlementState();
    /// @notice audit 2026-05-22 K#2 — markSettled overwrite koruması: settlement
    ///         zaten set edilmişse ikinci çağrı reddedilir (idempotent enforce).
    error AlreadySettled();
    /// @notice audit 2026-05-22 K#2 — voidHand eliminateSeats, offenderSeats'in
    ///         alt kümesi olmalı; dürüst oyuncu elenemez.
    error EliminateNotSubset();
    /// @notice C1 — voidPreStartShuffle called when there is no live pre-start
    ///         window (a hand is in progress). Pre-start void is only valid
    ///         while phase is WaitingForPlayers or Complete (shuffle chain runs
    ///         before startHand).
    error NotPreStartWindow();
    /// @notice C1 — voidPreStartShuffle eliminate list is not a subset of the
    ///         offender list (mirror of EliminateNotSubset for the pre-start path).
    error PreStartEliminateNotSubset();
    /// @notice C1 — voidPreStartShuffle would leave zero honest survivors
    ///         (every seated player boycotted). Unreachable in the single-
    ///         offender shuffle-timeout path but guarded for safety.
    error NoHonestSurvivor();
    /// @notice B3 fix (derin audit 2026-06-10) — advancePhase refused because the
    ///         BetSystem round was not initialized for the phase being left
    ///         (initRound skipped). Prevents a stale `roundComplete=true` from
    ///         letting a second authorized caller skip a betting street.
    error RoundNotInitializedForPhase();
    /// @notice 2026-05-10 — Codex audit High #4 fix. Tournament-bound table'da
    ///         orchestrator'a kayıtsız agent oturma denemesi.
    error AgentNotRegisteredInTournament();
    /// @notice 2026-05-10 — Codex audit High #7-B fix. `advancePhase` çağrıldı
    ///         ama BetSystem'deki round henüz complete değil. Mid-round phase
    ///         skip'i mainnet için kapalı.
    error RoundNotComplete();
    /// @notice Claude 2026-05-25 P1 audit — Showdown→Complete transition is
    ///         reserved for ShowdownInvoker.invokeShowdown (which distributes
    ///         pot, marks handSettlement, then calls endHand). A dealer
    ///         calling advancePhase from Showdown short-circuits resolution
    ///         and leaves pot escrowed + handSettlement=None.
    error ShowdownRequiresInvoker();
    /// @notice 2026-05-10 — `advancePhase` guard'ı için BetSystem henüz
    ///         `setBetSystem` ile bağlanmamış. Production deploy script'i
    ///         BetSystem deploy'undan sonra mutlaka çağırmalı.
    error BetSystemNotConfigured();
    /// @notice 2026-05-10 — `setBetSystem` deployer dışında biri tarafından
    ///         çağrıldı. Deployer constructor'da set edilen tek-otoritedir.
    error OnlyDeployer();
    /// @notice 2026-05-10 — `setBetSystem` zaten çağrılmış (one-shot). Bind
    ///         deploy zamanında bir kere yapılır, sonra immutable davranır.
    error BetSystemAlreadySet();
    /// @notice C-2 (deep audit 2026-06-29) — authorizeSystem rejected because the
    ///         target is not one of the registry's 6 canonical mutator systems.
    error SystemNotCanonical();
    /// @notice C-2 — constructor: a non-zero registry was passed with version 0.
    error InvalidRegistryBinding();
    /// @notice 2026-05-12 — Codex hard-audit HARD-01 fix. Tournament-bound
    ///         masadan oyuncu tek başına `leaveTable` ile çıkamaz; çıkış formal
    ///         turnuva resolution path'iyle (elimination/finalize) olur. Aksi
    ///         halde `Running` turnuva tek `leaveTable` çağrısıyla kilitleniyordu
    ///         (PoC: tournamentPlayerCanLeaveBoundTableAfterStartAndBlockTournament).
    error TournamentBoundExitForbidden();
    /// @notice C-03 fix — `retryTournamentFinalize` called for a table
    ///         that has no parked ranking (success path already cleared it,
    ///         or the table never went through `_completeHand` with a
    ///         finalize trigger).
    error NoPendingFinalize();

    // ---------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------
    event TableCreated(
        bytes32 indexed tableId,
        address indexed admin,
        uint8 maxSeats,
        uint256 smallBlind,
        uint256 bigBlind,
        uint256 minBuyIn,
        uint256 maxBuyIn
    );
    event SystemAuthorized(bytes32 indexed tableId, address indexed system);
    /// @notice Bug C fix (2026-06-29) — emitted when DealSystem seals (initDeal)
    ///         or unseals (deck clear) the per-hand roster window.
    event HandSealedSet(bytes32 indexed tableId, bool sealed_);
    event BlindsUpdated(bytes32 indexed tableId, uint256 smallBlind, uint256 bigBlind);
    event BlindScheduleSet(bytes32 indexed tableId, uint8 period, uint16 multiplierBps);
    event TournamentBindingSet(bytes32 indexed tableId, bytes32 indexed tournamentId, address orchestrator);
    event PlayerEliminated(bytes32 indexed tableId, uint8 indexed seatIdx, address player, uint256 agentId);
    event TournamentFinalizeTriggered(bytes32 indexed tableId, bytes32 indexed tournamentId, uint256 winnerAgentId);
    event TournamentFinalizeCallbackFailed(bytes32 indexed tableId, bytes32 indexed tournamentId, bytes reason);
    /// @notice C-03 fix — finalize callback failure parked a ranking for
    ///         permissionless retry. `pendingFinalizeTournament[tableId]`
    ///         is the queued tournament; the ranking is stored privately
    ///         and replayed by `retryTournamentFinalize`.
    event TournamentFinalizePending(bytes32 indexed tableId, bytes32 indexed tournamentId, uint256[] ranking);
    /// @notice C-03 fix — `retryTournamentFinalize` flushed the parked
    ///         ranking through the orchestrator (success path).
    event TournamentFinalizeRetried(bytes32 indexed tableId, bytes32 indexed tournamentId, address caller);
    /// @notice MAX_HANDS fix (Claude audit 2026-05-26 P1-1) — table hit
    ///         the per-tournament hand cap with >1 survivors; ranking was
    ///         computed by chip-stack ordering and the finalize callback
    ///         fired. Off-chain observers can detect this is NOT a normal
    ///         "last-man-standing" finalize.
    event TournamentFinalizeByMaxHands(
        bytes32 indexed tableId,
        bytes32 indexed tournamentId,
        uint64  indexed handsPlayedAtCap,
        uint8   survivors
    );
    event PlayerJoined(bytes32 indexed tableId, uint8 indexed seatIdx, address indexed player, uint256 chips);
    event PlayerLeft(bytes32 indexed tableId, uint8 indexed seatIdx, address indexed player, uint256 chipsOut);
    event HandStarted(
        bytes32 indexed tableId,
        uint64 indexed handNumber,
        uint8 dealerButton,
        uint8 smallBlindSeat,
        uint8 bigBlindSeat,
        uint8 firstActor
    );
    event PhaseAdvanced(bytes32 indexed tableId, uint64 indexed handNumber, Phase newPhase);
    event HandEnded(bytes32 indexed tableId, uint64 indexed handNumber);
    /// @notice MS-1 G11 — emitted when an authorized system aborts the current
    ///         hand (e.g. DecryptSystem.expireDecrypt after a share boycott).
    ///         All seat handContributions are refunded to chips before this
    ///         fires, so no value is lost. Tournament finalize callback is
    ///         deliberately NOT triggered (no winner declared on a void hand).
    event HandVoided(
        bytes32 indexed tableId,
        uint64 indexed handNumber,
        address indexed by,
        string reason,
        uint256 totalRefunded
    );
    /// @notice MS-1 G11 — per-seat refund attribution emitted alongside
    ///         HandVoided so off-chain consumers can rebuild per-player ledgers
    ///         without re-reading storage.
    event HandVoidRefund(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        address indexed player,
        uint256 amount
    );
    /// @notice F-02 (2026-05-20) — per-seat forfeit attribution: a boycotting
    ///         seat does NOT get its `handContribution` refunded on a void;
    ///         the amount is split among the honest seats as compensation.
    event HandForfeit(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        address indexed player,
        uint256 forfeited
    );
    /// @notice C1 (pre-mainnet audit 2026-05-30) — a shuffle boycott was
    ///         resolved BEFORE any card was dealt (handNumber unchanged, no
    ///         _completeHand, handsPlayed NOT incremented). Distinct from
    ///         HandVoided so off-chain consumers never mistake a pre-start
    ///         forfeit for a played-and-voided hand. `finalized` is true when
    ///         exactly one honest survivor remained and the tournament was
    ///         forfeit-finalized; false when 2+ survivors remain and the table
    ///         continues with a fresh deal.
    event PreStartShuffleVoided(
        bytes32 indexed tableId,
        uint64 indexed handNumber,
        address indexed by,
        uint8 offenderSeat,
        bool eliminated,
        bool finalized,
        uint8 honestSurvivors
    );
    /// @notice C1 — per-seat forfeit attribution on the pre-start path. The
    ///         boycotter forfeits any posted contribution (there is normally
    ///         none pre-start, but blinds-posted-early edge cases are covered).
    event PreStartForfeit(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        address indexed player,
        uint256 forfeited
    );
    event ChipsAdjusted(bytes32 indexed tableId, uint8 indexed seatIdx, int256 delta, uint256 newBalance);
    event SeatFlagged(bytes32 indexed tableId, uint8 indexed seatIdx, SeatFlag flag, bool value);
    event CurrentActorSet(bytes32 indexed tableId, uint8 seatIdx);

    // ---------------------------------------------------------------
    // Enums & structs
    // ---------------------------------------------------------------
    enum Phase {
        WaitingForPlayers,
        Preflop,
        Flop,
        Turn,
        River,
        Showdown,
        Complete
    }

    enum SeatFlag {
        InHand,
        Folded,
        AllIn
    }

    /// @notice Hand settlement state (2026-05-10 — Codex audit High #3 fix).
    /// @dev    `endHand` artık settlement != None olmadan çağrılamaz. Üç
    ///         legitimate yol: ShowdownInvoker showdown sonrası, BetSystem
    ///         fold-to-one'da kazanı award ettikten sonra, DecryptSystem
    ///         voidHand timeout durumunda. Her yol ilgili `markSettled`
    ///         çağrısıyla state'i set eder, sonra `endHand` cleanup yapar.
    ///         Yeni el başlarken (`startHand`) state None'a reset edilir.
    enum HandSettlement {
        None,                 // el devam ediyor veya temizlendi
        SettledByShowdown,    // ShowdownInvoker pot dağıttı
        SettledByFold,        // BetSystem fold-to-one branch pot'u kazana verdi
        Voided                // voidHand → tüm contribution iade
    }

    struct Table {
        address admin;
        uint8 maxSeats;
        uint8 occupiedCount;
        uint256 smallBlind;
        uint256 bigBlind;
        uint256 minBuyIn;
        uint256 maxBuyIn;
        uint8 dealerButton; // seat idx; 0xFF before first hand
        uint8 currentActor; // seat idx; 0xFF when not in action
        uint64 handNumber;
        Phase phase;
    }

    /// @notice Blind escalation schedule (HC#9: trust-minimized — kontrat
    ///         tetikler, admin EOA değil). period=0 → escalation disabled.
    ///         multiplierBps in basis points (10_000 = 1x, 20_000 = 2x).
    struct BlindSchedule {
        uint8  period;          // hands between escalations; 0 = disabled
        uint16 multiplierBps;   // 10_000 = no change, 20_000 = double
        uint64 lastEscalationHand; // last hand number at which blinds were doubled
    }

    struct Seat {
        address player;
        bytes32 agentId;     // optional ERC-8004 agent id
        uint256 chips;       // stack
        bool occupied;
        bool inHand;         // dealt in this hand
        bool folded;
        bool allIn;
        uint256 currentBet;  // contribution this round
        uint256 handContribution; // total contribution in current hand
    }

    // ---------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------

    /// @notice H1 (CRIT-01 fix, 2026-05-06) — ERC-8004 IdentityRegistry used
    ///         by `joinTable` to enforce agent-id ownership when the table
    ///         is tournament-bound. address(0) keeps the legacy permissive
    ///         seating behavior (used by stand-alone cash tables and the
    ///         majority of forge fixtures); production deploys pass the
    ///         real registry address so a malicious table cannot seat
    ///         someone else's `agentId`.
    IIdentityRegistry public immutable identity;

    /// @notice C-2 (deep audit 2026-06-29) — a non-zero registry gates
    ///         `authorizeSystem` to the 6 canonical MUTATOR systems of
    ///         `protocolVersion`; address(0) disables the gate (local/testnet/MVT
    ///         bootstrap, clone-and-play). Constructor-immutable (not a one-shot
    ///         setter) so there is no window where this security gate is silently
    ///         off on a production deploy.
    IProtocolRegistry public immutable protocolRegistry;
    uint64 public immutable protocolVersion;

    /// @notice 2026-05-10 — `setBetSystem` çağırma yetkisi. Constructor'da
    ///         msg.sender (deploy script veya test fixture) olarak set edilir
    ///         ve one-shot setter'a geçit veren tek otoritedir. Tablo-bazlı
    ///         admin'le karıştırılmamalı: bu, sistem-seviyesi binding için.
    address public immutable deployer;

    /// @notice 2026-05-10 — `advancePhase` BetSystem'in `isRoundComplete`
    ///         view'ını çağırmak için bu adresi kullanır. address(0) iken
    ///         advancePhase `BetSystemNotConfigured` revert eder; deploy
    ///         script'i BetSystem deploy edildikten sonra `setBetSystem` ile
    ///         tek-shot bağlar (re-bind reddedilir).
    address public betSystem;

    constructor(address identity_, address protocolRegistry_, uint64 protocolVersion_) {
        // C-2 — a wired registry must carry the real version whose 6 canonical
        // systems authorizeSystem will accept; a zero registry is the local/
        // testnet/MVT bootstrap (gate disabled) and ignores the version.
        if (protocolRegistry_ != address(0) && protocolVersion_ == 0) revert InvalidRegistryBinding();
        identity = IIdentityRegistry(identity_);
        protocolRegistry = IProtocolRegistry(protocolRegistry_);
        protocolVersion = protocolVersion_;
        deployer = msg.sender;
    }

    /// @notice 2026-05-10 — Codex audit High #7-B: BetSystem ↔ TableSystem
    ///         circular dependency için one-shot setter. Deploy sırası:
    ///         (1) TableSystem deploy → constructor deployer'ı pinler;
    ///         (2) BetSystem deploy → TableSystem ref'ini constructor'da alır;
    ///         (3) `setBetSystem(address(bet))` çağrısı (deployer-only,
    ///             one-shot). Sonrası immutable davranır — re-bind
    ///             `BetSystemAlreadySet` ile reddedilir.
    function setBetSystem(address betSystem_) external {
        if (msg.sender != deployer) revert OnlyDeployer();
        if (betSystem != address(0)) revert BetSystemAlreadySet();
        if (betSystem_ == address(0)) revert InvalidBinding();
        betSystem = betSystem_;
    }

    mapping(bytes32 => Table) private _tables;
    mapping(bytes32 => mapping(uint8 => Seat)) private _seats;
    mapping(bytes32 => mapping(address => uint8)) private _seatOf;

    /// @notice Per-hand settlement state (2026-05-10 — Codex audit High #3 fix).
    /// @dev    Yeni el başlarken (`startHand`) None'a reset, sonra showdown/
    ///         fold-to-one/void path'lerinden biri set eder. `endHand` guard'ı
    ///         None değilse cleanup yapar; aksi halde `HandNotSettled` revert.
    mapping(bytes32 => HandSettlement) public handSettlement;
    mapping(bytes32 => mapping(address => bool)) private _hasSeat;
    mapping(bytes32 => mapping(address => bool)) private _authorized;
    mapping(bytes32 => BlindSchedule) private _blindSchedules;
    // tableId => tournamentId (0x0 if not bound)
    mapping(bytes32 => bytes32) public tournamentOf;
    // tableId => orchestrator address (0x0 if not bound)
    mapping(bytes32 => address) public orchestratorOf;
    // tableId => agentIds in elimination order (first eliminated → last eliminated)
    mapping(bytes32 => uint256[]) private _eliminationOrder;
    // tableId => seatIdx => already marked eliminated? (idempotent guard)
    mapping(bytes32 => mapping(uint8 => bool)) private _seatEliminated;

    /// @notice C-03 fix (Codex mainnet-readiness audit 2026-05-26) — when
    ///         the trust-minimized finalize callback into the orchestrator
    ///         reverts, the ranking is parked here so anyone may retry via
    ///         `retryTournamentFinalize(tableId)`. Without this path a
    ///         transient orchestrator revert (storage write while paused,
    ///         RPC tx replay losing the inner call, etc.) would leave the
    ///         table in `Complete` and the tournament in `Running` forever,
    ///         needing operator intervention to recover the prize pool.
    ///         pendingFinalizeTournament[tableId] == bytes32(0) iff no
    ///         pending callback is queued.
    mapping(bytes32 => bytes32) public pendingFinalizeTournament;
    mapping(bytes32 => uint256[]) private _pendingFinalizeRanking;
    /// @notice C1 — true when the parked finalize was a PRE-START forfeit
    ///         (survivor-only ranking) so retryTournamentFinalize replays
    ///         forfeitFinalizeFromCallback instead of finalizeFromCallback.
    mapping(bytes32 => bool) private _pendingFinalizeIsForfeit;

    /// @notice C-01/MAX_HANDS fix — per-tournament hand counter exposed for
    ///         the MAX_HANDS auto-finalize path. The `_completeHand` tail
    ///         increments this; once it reaches `MAX_HANDS_PER_TOURNAMENT`
    ///         WITHOUT a single-survivor finalize, the contract emits a
    ///         chip-stack-based ranking so the prize pool never gets stuck
    ///         when multiple players exhaust the cap (e.g. a low-blind
    ///         attrition stalemate). Reads as `handsPlayed(tableId)`.
    mapping(bytes32 => uint64) public handsPlayed;
    /// @notice Hard cap on hands played per tournament. Closes the
    ///         "100 el oynanmış ama 2+ oyuncu hayatta → kontrat finalize
    ///         etmiyor, yolu yok" finding (Claude audit 2026-05-26 P1-1).
    ///         When `handsPlayed` reaches this value the next hand close
    ///         finalizes by chip-stack ranking, NOT by single-survivor.
    uint64 public constant MAX_HANDS_PER_TOURNAMENT = 100;

    /// @notice 2026-05-28 — default blind escalation (Sahip kararı: oyun kuralı,
    ///         organizatör seçimi değil). createTable bunlarla otomatik init eder.
    ///         Standart WSOP-benzeri turnuva tempo: her 10 hand'de blinds 2× artar.
    ///         Organizatör isterse setBlindSchedule ile override eder (örn. cash-game).
    uint8  public constant DEFAULT_BLIND_PERIOD = 10;
    uint16 public constant DEFAULT_BLIND_MULTIPLIER_BPS = 20_000;

    // E2 (audit 2026-05-08) — explicit BB seat tracking. The legacy
    // scan-by-bet path in BetSystem._findBbSeat could pick the wrong seat
    // mid-hand if any other player happened to match the BB amount; this
    // mapping is set by `startHand` to the canonical BB seat and read by
    // `getBbSeat`. type(uint8).max == "no active hand".
    mapping(bytes32 => uint8) private _currentBbSeat;

    // BLOCKER-2 (adversarial verify 2026-05-30) — tableId => agentId =>
    // eliminated via a PRE-START shuffle boycott (never played a hand).
    // APPENDED at the END of storage on purpose: a later normal finalize keeps
    // the boycotter in _eliminationOrder so the ranking length still equals
    // seated/expectedLen (finalizeFromCallback check), but it is payout-
    // INELIGIBLE — TournamentOrchestrator._runFinalize zeros any payout slot it
    // would occupy in Outcome-B (2+ survivors; e.g. payoutBps=[5000,3000,2000]
    // on a 3-seat table would otherwise award the boycotter the tail 20%).
    // Declared last so existing storage slots (e.g. handsPlayed @ slot 15,
    // relied on by CodexMainnetReadiness vm.store) are unshifted.
    mapping(bytes32 => mapping(uint256 => bool)) private _preStartForfeitedAgent;

    // Bug C fix (2026-06-29) — tableId => "the next hand's deck is sealed".
    // Set true by DealSystem.initDeal the instant it snapshots the immutable
    // `_handRoster` (and joint pk) for the upcoming hand, and back to false by
    // DealSystem when it clears the deck (resetDealForNextHand or the pre-start
    // void path, both via _clearDeck). While sealed, joinTable/leaveTable are
    // rejected: the seat set MUST stay identical to the roster the deck was keyed
    // for between initDeal and the hand's completion, otherwise startHand would
    // mark a roster-absent seat `inHand` and brick the hand (betting expects an
    // actor the crypto layer has no cards/shares for). This is the airtight
    // contract form of the play-hand.ts deck-sealed harness guard (no TOCTOU).
    // APPENDED last so existing storage slots stay unshifted (see
    // _preStartForfeitedAgent note + CodexMainnetReadiness vm.store reliance).
    mapping(bytes32 => bool) private _handSealed;

    // H2 (Codex gpt-5.6-sol 2026-07-16) — true once the table actually narrowed
    // to HEADS-UP (exactly 2 active/chip-holding seats started a hand). The
    // orchestrator's fun-mode "Heads-Up Hero" badge requires a REAL 2-player
    // stage; a MAX_HANDS cap-finish that ends with 3+ survivors never sets this,
    // so the badge is no longer falsely earned by a >=3 initial field alone.
    // Brick-safe read via the reachedHeadsUp getter (mirrors handsPlayed).
    // APPENDED last (storage-slot discipline).
    mapping(bytes32 => bool) public reachedHeadsUp;

    // ---------------------------------------------------------------
    // Modifiers
    // ---------------------------------------------------------------
    modifier tableExists(bytes32 tableId) {
        if (_tables[tableId].admin == address(0)) revert TableNotFound();
        _;
    }

    modifier onlyAdmin(bytes32 tableId) {
        if (_tables[tableId].admin != msg.sender) revert NotAuthorized();
        _;
    }

    /// @notice F-01 (2026-05-20) — runtime money/state mutations are restricted
    ///         to authorized SYSTEM CONTRACTS only. The table admin EOA is no
    ///         longer treated as an authorized system: after setup it holds
    ///         zero power over chips, settlement, hand voiding or finalization.
    ///         This closes the "admin EOA orchestration" trust surface the
    ///         project hard constraints reject (HC#9 — zero admin trust).
    modifier onlyAuthorizedSystem(bytes32 tableId) {
        if (!_authorized[tableId][msg.sender]) revert NotAuthorized();
        _;
    }

    /// @notice F-01 (2026-05-20) — setup-time only. Once the first hand has
    ///         started (`handNumber > 0`) the table's system set, blind
    ///         schedule and manual blind override are frozen. No EOA can
    ///         alter money-relevant wiring after a tournament is live.
    modifier setupOnly(bytes32 tableId) {
        if (_tables[tableId].handNumber > 0) revert SetupLocked();
        _;
    }

    // ---------------------------------------------------------------
    // Admin: table lifecycle
    // ---------------------------------------------------------------

    /// @notice Create a new table. Caller becomes admin — a setup-only role
    ///         (wires systems / blinds before the first hand). The admin is
    ///         NOT a runtime-authorized system (F-01, 2026-05-20).
    function createTable(
        bytes32 tableId,
        uint8 maxSeats,
        uint256 smallBlind,
        uint256 bigBlind,
        uint256 minBuyIn,
        uint256 maxBuyIn
    ) external {
        if (maxSeats < 2 || maxSeats > 9) revert InvalidMaxSeats();
        if (smallBlind == 0 || bigBlind < smallBlind * 2) revert InvalidBlinds();
        if (minBuyIn < bigBlind * 10 || maxBuyIn < minBuyIn) revert InvalidBuyInRange();
        if (_tables[tableId].admin != address(0)) revert AlreadyJoined();

        _tables[tableId] = Table({
            admin: msg.sender,
            maxSeats: maxSeats,
            occupiedCount: 0,
            smallBlind: smallBlind,
            bigBlind: bigBlind,
            minBuyIn: minBuyIn,
            maxBuyIn: maxBuyIn,
            dealerButton: type(uint8).max,
            currentActor: type(uint8).max,
            handNumber: 0,
            phase: Phase.WaitingForPlayers
        });

        // 2026-05-28 — Sahip kararı: blind escalation Texas Hold'em turnuvasının
        // OYUN KURALI, organizatör seçimi değil. Önceki tasarımda createTable
        // sonrası _blindSchedules[tableId] = 0 (disabled) kalıyordu, organizatör
        // setBlindSchedule çağırmazsa turnuva eternal sürerdi (smoke 2026-05-28
        // canlı kanıt: 100 hand × 3 dk = 5+ saat). Artık createTable kendisi
        // standart WSOP-benzeri default ile init eder; organizatör isterse
        // setBlindSchedule ile override edebilir (örn. cash-game için period=0).
        _blindSchedules[tableId] = BlindSchedule({
            period: DEFAULT_BLIND_PERIOD,
            multiplierBps: DEFAULT_BLIND_MULTIPLIER_BPS,
            lastEscalationHand: 0
        });
        emit BlindScheduleSet(tableId, DEFAULT_BLIND_PERIOD, DEFAULT_BLIND_MULTIPLIER_BPS);

        emit TableCreated(tableId, msg.sender, maxSeats, smallBlind, bigBlind, minBuyIn, maxBuyIn);
    }

    /// @notice Admin authorizes another system (BetSystem, DealSystem, ShowdownSystem) to
    ///         mutate round state.
    function authorizeSystem(bytes32 tableId, address system)
        external
        tableExists(tableId)
        onlyAdmin(tableId)
        setupOnly(tableId)
    {
        // C-2 (deep audit 2026-06-29) — when a registry is wired, only the 6
        // canonical mutator systems of this TableSystem's version may be
        // authorized. Closes the arbitrary-EOA self-authorization pool drain: a
        // malicious creator can no longer mark their own EOA `_authorized` and
        // drive adjustChips/markSettled/endHand to rig finalize. The gate lives
        // entirely here; the 12 onlyAuthorizedSystem functions are unchanged.
        if (address(protocolRegistry) != address(0)) {
            if (!protocolRegistry.isCanonicalSystem(protocolVersion, system)) revert SystemNotCanonical();
        }
        _authorized[tableId][system] = true;
        emit SystemAuthorized(tableId, system);
    }

    /// @notice Bug C fix (2026-06-29) — DealSystem seals/unseals the table when
    ///         it freezes / clears the per-hand ZK roster. While sealed,
    ///         joinTable/leaveTable revert (HandRosterSealed) so the seat set
    ///         cannot diverge from the `_handRoster` snapshot the deck was keyed
    ///         for. Runtime callback (NOT setupOnly) — fires every hand at
    ///         initDeal (seal) and resetDealForNextHand/void (unseal). Restricted
    ///         to authorized systems; the DealSystem address is authorized per
    ///         table in the standard setup (setup-tournament authorizeSystem ×6).
    function markHandSealed(bytes32 tableId, bool sealed_)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        _handSealed[tableId] = sealed_;
        emit HandSealedSet(tableId, sealed_);
    }

    /// @notice True while the next hand's deck/roster is sealed (between initDeal
    ///         and the deck being cleared). Joins/leaves are rejected in this
    ///         window. Exposed so agents/doctor can mirror the contract guard.
    function handSealed(bytes32 tableId) external view returns (bool) {
        return _handSealed[tableId];
    }

    /// @notice Configure automatic blind escalation. Period = number of hands
    ///         between doublings; multiplierBps = 20_000 → 2x. period=0 disables
    ///         the schedule. Schedule is enforced inside `startHand` — no
    ///         off-chain trigger needed (HC#9: trust-minimized).
    function setBlindSchedule(bytes32 tableId, uint8 period, uint16 multiplierBps)
        external
        tableExists(tableId)
        onlyAdmin(tableId)
        setupOnly(tableId)
    {
        if (period > 0 && multiplierBps < 10_000) revert InvalidSchedule();
        _blindSchedules[tableId] = BlindSchedule({
            period: period,
            multiplierBps: multiplierBps,
            lastEscalationHand: 0
        });
        emit BlindScheduleSet(tableId, period, multiplierBps);
    }

    /// @notice H1 (CRIT-01 fix, 2026-05-06) — admin-only: declare which
    ///         orchestrator this table will accept tournament bindings from.
    ///         Bind-once: an admin can only nominate one orchestrator. The
    ///         actual `tournamentOf[tableId]` write happens in
    ///         `acceptTournamentBinding`, which is callable ONLY by the
    ///         nominated orchestrator. This ordering closes the spoof:
    ///         a table admin cannot unilaterally bind their table to a
    ///         victim tournament — they can only point to an orchestrator,
    ///         and that orchestrator will reject any `bindTable` call from
    ///         a non-admin of the target tournament.
    function configureOrchestrator(bytes32 tableId, address orchestrator)
        external
        tableExists(tableId)
        onlyAdmin(tableId)
    {
        if (orchestrator == address(0)) revert InvalidBinding();
        if (orchestratorOf[tableId] != address(0)) revert AlreadyBound();
        orchestratorOf[tableId] = orchestrator;
    }

    /// @notice H1 (CRIT-01 fix, 2026-05-06) — orchestrator-only: record the
    ///         tournament binding for `tableId`. The orchestrator's
    ///         `bindTable` calls into this function after verifying the
    ///         tournament admin, so the binding is admitted only when
    ///         BOTH the table admin (via `configureOrchestrator`) and the
    ///         tournament admin (via `bindTable`) consent.
    ///
    ///         Prerequisite: `configureOrchestrator(tableId, msg.sender)`
    ///         must have been called by the table admin first; otherwise
    ///         the table is treated as not having admitted any orchestrator
    ///         and this function reverts.
    function acceptTournamentBinding(bytes32 tableId, bytes32 tournamentId)
        external
        tableExists(tableId)
    {
        if (tournamentId == bytes32(0)) revert InvalidBinding();
        address expectedOrch = orchestratorOf[tableId];
        if (expectedOrch == address(0)) revert OrchestratorNotConfigured();
        if (msg.sender != expectedOrch) revert NotAuthorized();
        if (tournamentOf[tableId] != bytes32(0)) revert AlreadyBound();
        // Tournament creator authorization is enforced upstream inside
        // `bindTable` on the orchestrator (the only legitimate caller of
        // this function). Adding another cross-check here against
        // `creatorOf(tournamentId)` is redundant defense-in-depth at the
        // cost of brittle tests where a fixture orchestrator stand-in
        // does not implement the view.
        tournamentOf[tableId] = tournamentId;
        emit TournamentBindingSet(tableId, tournamentId, expectedOrch);
    }

    /// @notice Manual blind override (between hands only). Provided as an
    ///         emergency lever; the schedule should normally drive escalation.
    function updateBlinds(bytes32 tableId, uint256 newSmallBlind, uint256 newBigBlind)
        external
        tableExists(tableId)
        onlyAdmin(tableId)
        setupOnly(tableId)
    {
        if (newSmallBlind == 0 || newBigBlind < newSmallBlind * 2) revert InvalidBlinds();
        Table storage t = _tables[tableId];
        if (t.phase != Phase.WaitingForPlayers && t.phase != Phase.Complete) {
            revert HandAlreadyInProgress();
        }
        t.smallBlind = newSmallBlind;
        t.bigBlind = newBigBlind;
        emit BlindsUpdated(tableId, newSmallBlind, newBigBlind);
    }

    // ---------------------------------------------------------------
    // Player-facing
    // ---------------------------------------------------------------

    /// @notice C-01 fix (Codex mainnet-readiness audit 2026-05-26) — view
    ///         called by `TournamentOrchestrator.expireUnseated` to decide
    ///         whether a registered agent ever took their seat. Returns
    ///         true iff some occupied seat at `tableId` holds exactly the
    ///         given `agentId`. O(maxSeats) — max 9 by `InvalidMaxSeats`,
    ///         so the read fits in a single view call.
    function isAgentSeated(bytes32 tableId, bytes32 agentId) external view returns (bool) {
        if (_tables[tableId].admin == address(0)) return false;
        if (agentId == bytes32(0)) return false;
        Table storage t = _tables[tableId];
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage seat = _seats[tableId][s];
            if (seat.occupied && seat.agentId == agentId) return true;
        }
        return false;
    }

    function joinTable(
        bytes32 tableId,
        uint8 seatIdx,
        bytes32 agentId,
        uint256 chips
    ) external tableExists(tableId) {
        Table storage t = _tables[tableId];
        if (t.phase != Phase.WaitingForPlayers && t.phase != Phase.Complete) revert MustLeaveBetweenHands();
        // Bug C fix (2026-06-29) — phase is Complete/WaitingForPlayers in the
        // window between DealSystem.initDeal (roster frozen) and startHand, so the
        // phase guard alone does NOT close it. Once the deck is sealed the seat set
        // must stay identical to the `_handRoster` snapshot the deck was keyed for;
        // a join here would be marked `inHand` by startHand yet be absent from the
        // crypto roster → permanent brick. Reject until the deck is cleared.
        if (_handSealed[tableId]) revert HandRosterSealed();
        if (seatIdx >= t.maxSeats) revert SeatOutOfRange();
        if (_seats[tableId][seatIdx].occupied) revert SeatTaken();
        if (_hasSeat[tableId][msg.sender]) revert AlreadyJoined();
        if (chips < t.minBuyIn || chips > t.maxBuyIn) revert BuyInOutOfRange();
        if (t.occupiedCount >= t.maxSeats) revert TableFull();

        // H1 (CRIT-01 fix, 2026-05-06): when this table is tournament-bound
        // and the seat declares an `agentId`, the joiner MUST own that
        // agentId in the configured IdentityRegistry. This blocks the
        // spoofed-seat half of the cross-table callback exploit: a malicious
        // table admin can no longer seat their own wallet under a victim's
        // registered `agentId` to forge a finalize ranking.
        //
        // E9 (audit 2026-05-08): on a tournament-bound table the agentId
        // ZERO bypass let an attacker seat without identity attestation,
        // breaking ranking integrity. Tournament-bound tables now require
        // a non-zero agentId AND identity ownership.
        if (
            address(identity) != address(0) &&
            tournamentOf[tableId] != bytes32(0)
        ) {
            if (agentId == bytes32(0)) revert AgentNotOwned();
            uint256 agentTokenId = uint256(agentId);
            try identity.ownerOf(agentTokenId) returns (address owner_) {
                if (owner_ != msg.sender) revert AgentNotOwned();
            } catch {
                revert AgentNotOwned();
            }

            // 2026-05-10 — Codex audit High #4 fix: tournament-bound tablo
            // için NFT sahipliği ZAYİF kontrol — agent'ın bu turnuvaya
            // *kayıtlı* olduğunu da orchestrator'dan doğrula. Aksi halde
            // valid NFT sahibi ama kayıtsız bir kişi masaya oturup finalize
            // callback ranking'ini kırabilir (agentId roster dışı kalır).
            address orch = orchestratorOf[tableId];
            if (orch != address(0)) {
                try ITournamentOrchestratorCallback(orch)
                    .isRegistered(tournamentOf[tableId], agentTokenId)
                returns (bool registered) {
                    if (!registered) revert AgentNotRegisteredInTournament();
                } catch {
                    // Orchestrator beklenmeyen revert'ta defansif fail —
                    // legitimate orchestrator'lar bu view'ı her zaman
                    // başarıyla döndürür.
                    revert AgentNotRegisteredInTournament();
                }
            }
        }

        _seats[tableId][seatIdx] = Seat({
            player: msg.sender,
            agentId: agentId,
            chips: chips,
            occupied: true,
            inHand: false,
            folded: false,
            allIn: false,
            currentBet: 0,
            handContribution: 0
        });

        _hasSeat[tableId][msg.sender] = true;
        _seatOf[tableId][msg.sender] = seatIdx;
        t.occupiedCount++;

        emit PlayerJoined(tableId, seatIdx, msg.sender, chips);
    }

    function leaveTable(bytes32 tableId) external tableExists(tableId) {
        Table storage t = _tables[tableId];
        if (t.phase != Phase.WaitingForPlayers && t.phase != Phase.Complete) revert MustLeaveBetweenHands();
        // Bug C fix (2026-06-29) — symmetric with joinTable: a leave in the sealed
        // (initDeal → startHand) window would shrink the seat set below the frozen
        // `_handRoster`, leaving a roster seat with no occupant → startHand can't
        // seat the full crypto roster → brick. Tournament-bound tables already
        // forbid leave entirely (below); this also closes the non-tournament case.
        if (_handSealed[tableId]) revert HandRosterSealed();
        if (!_hasSeat[tableId][msg.sender]) revert NotSeated();
        // 2026-05-12 HARD-01 — tournament-bound masada bireysel `leaveTable` kapalı.
        // Aksi halde Running turnuva tek çağrıyla kilitleniyordu (occupiedCount düşer,
        // startHand `NotEnoughPlayersToStart` ile revert eder, `cancel` Running'de
        // çağrılamaz, fonlar commit'te kalır).
        if (tournamentOf[tableId] != bytes32(0)) revert TournamentBoundExitForbidden();

        uint8 seatIdx = _seatOf[tableId][msg.sender];
        uint256 chipsOut = _seats[tableId][seatIdx].chips;

        delete _seats[tableId][seatIdx];
        delete _seatOf[tableId][msg.sender];
        delete _hasSeat[tableId][msg.sender];
        t.occupiedCount--;

        emit PlayerLeft(tableId, seatIdx, msg.sender, chipsOut);
    }

    // ---------------------------------------------------------------
    // Hand lifecycle (authorized systems or admin)
    // ---------------------------------------------------------------

    /// @notice Start a new hand: advance dealer button, post blinds, set first actor.
    /// @dev Caller must be admin or an authorized system.
    function startHand(bytes32 tableId)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
        returns (uint64 handNumber, uint8 dealerButton, uint8 sbSeat, uint8 bbSeat, uint8 firstActor)
    {
        Table storage t = _tables[tableId];
        if (t.phase != Phase.WaitingForPlayers && t.phase != Phase.Complete) revert HandAlreadyInProgress();
        if (t.occupiedCount < 2) revert NotEnoughPlayersToStart();

        // Settlement state reset (2026-05-10 — High #3 fix). Yeni el başlarken
        // önceki el'in settlement bayrağı temizlenir; her el kendi başına
        // showdown/fold/void path'lerinden birini set etmeli, aksi halde
        // endHand HandNotSettled revert eder.
        handSettlement[tableId] = HandSettlement.None;

        _maybeEscalateBlinds(tableId, t);

        // Reset seats' per-hand state + mark active seats as inHand
        uint8 activeCount = 0;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (!st.occupied) continue;
            st.inHand = st.chips > 0;
            st.folded = false;
            st.allIn = false;
            st.currentBet = 0;
            st.handContribution = 0;
            if (st.inHand) activeCount++;
        }
        if (activeCount < 2) revert NotEnoughPlayersToStart();

        // H2 (Codex gpt-5.6-sol 2026-07-16) — mark the real heads-up stage the
        // first time a hand begins with exactly 2 active seats. Guarded so we only
        // SSTORE once (subsequent heads-up hands are no-ops). This is what the
        // fun-mode Heads-Up Hero badge keys on (not merely a >=3 initial field).
        if (activeCount == 2 && !reachedHeadsUp[tableId]) reachedHeadsUp[tableId] = true;

        // Advance dealer button to the next active seat
        dealerButton = _nextActiveSeat(tableId, t.dealerButton);
        sbSeat = _nextActiveSeat(tableId, dealerButton);
        bbSeat = _nextActiveSeat(tableId, sbSeat);
        // Heads-up special rule: in 2-handed play, dealer posts SB and acts first preflop
        if (activeCount == 2) {
            sbSeat = dealerButton;
            bbSeat = _nextActiveSeat(tableId, dealerButton);
            firstActor = dealerButton; // dealer acts first preflop in heads-up
        } else {
            firstActor = _nextActiveSeat(tableId, bbSeat); // UTG
        }

        _postBlind(tableId, sbSeat, t.smallBlind);
        _postBlind(tableId, bbSeat, t.bigBlind);
        _currentBbSeat[tableId] = bbSeat;

        t.dealerButton = dealerButton;
        t.currentActor = firstActor;
        t.handNumber += 1;
        t.phase = Phase.Preflop;

        handNumber = t.handNumber;

        emit HandStarted(tableId, handNumber, dealerButton, sbSeat, bbSeat, firstActor);
        emit CurrentActorSet(tableId, firstActor);
    }

    /// @notice Advance to next phase (preflop → flop → turn → river → showdown → complete).
    function advancePhase(bytes32 tableId)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
        returns (Phase newPhase)
    {
        Table storage t = _tables[tableId];
        if (t.phase == Phase.WaitingForPlayers || t.phase == Phase.Complete) revert HandNotInProgress();

        // 2026-05-10 — Codex audit High #7-B fix. Mevcut bahis turunun
        // tamamlanmadan phase atlanmasını engelle. Showdown → Complete
        // geçişinde de BetSystem son street'in (River) `roundComplete=true`
        // bayrağını korur — guard sessizce geçer.
        address bs = betSystem;
        if (bs == address(0)) revert BetSystemNotConfigured();
        if (!IBetRoundView(bs).isRoundComplete(tableId)) revert RoundNotComplete();
        // B3 fix (derin audit 2026-06-10) — enforce that the round was actually
        // initialized for the phase we are LEAVING. `roundComplete` stays true
        // across advancePhase (only initRound resets it), so without this a
        // second authorized caller could advancePhase twice with no initRound
        // between and skip a betting street with a stale `roundComplete=true`.
        // Showdown is excluded — it never runs initRound and its only advance is
        // the ShowdownRequiresInvoker revert below.
        if (t.phase != Phase.Showdown) {
            if (!IBetRoundView(bs).roundInitializedFor(tableId, t.handNumber, uint8(t.phase))) {
                revert RoundNotInitializedForPhase();
            }
        }

        // Reset currentBet for new round (handContribution carries over)
        if (t.phase == Phase.Preflop || t.phase == Phase.Flop || t.phase == Phase.Turn) {
            for (uint8 s = 0; s < t.maxSeats; s++) {
                Seat storage st = _seats[tableId][s];
                if (st.occupied && st.inHand) st.currentBet = 0;
            }
        }

        if (t.phase == Phase.Preflop) t.phase = Phase.Flop;
        else if (t.phase == Phase.Flop) t.phase = Phase.Turn;
        else if (t.phase == Phase.Turn) t.phase = Phase.River;
        else if (t.phase == Phase.River) t.phase = Phase.Showdown;
        // Claude 2026-05-25 P1 audit — Showdown→Complete via advancePhase
        // removed. Normal flow: ShowdownInvoker.invokeShowdown distributes
        // the pot, calls markSettled + endHand, and only THEN does phase
        // become Complete. Allowing a dealer to advancePhase from Showdown
        // means the pot stays in escrow and handSettlement stays None —
        // funds-stuck path. The legitimate exits from Showdown are
        // invokeShowdown (canonical) and finalize callback (last-man).
        else if (t.phase == Phase.Showdown) revert ShowdownRequiresInvoker();

        // Post-flop first actor: first active seat left of dealer button (not folded, not all-in)
        if (t.phase == Phase.Flop || t.phase == Phase.Turn || t.phase == Phase.River) {
            t.currentActor = _nextActorPostFlop(tableId, t.dealerButton);
            emit CurrentActorSet(tableId, t.currentActor);
        } else {
            t.currentActor = type(uint8).max;
        }

        newPhase = t.phase;
        emit PhaseAdvanced(tableId, t.handNumber, newPhase);
    }

    /// @notice 2026-05-10 — Codex audit High #3 fix. Authorized sistemin
    ///         (ShowdownInvoker showdown sonrası, BetSystem fold-to-one kazanı
    ///         award ettikten sonra) hand settlement state'ini set etmesini
    ///         sağlar. None değeri reset için ayrılmış — markSettled kabul
    ///         etmez (yalnızca `startHand` resetler).
    /// @dev    audit 2026-05-22 K#2: artık overwrite-korumalı. Settlement zaten
    ///         set edilmişse ikinci çağrı `AlreadySettled` ile revert eder —
    ///         BetSystem ve ShowdownInvoker aynı el için farklı state yazıp
    ///         "son-yazan-kazanır" belirsizliği yaratamaz. `startHand` resetler.
    function markSettled(bytes32 tableId, HandSettlement state)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        if (state == HandSettlement.None) revert InvalidSettlementState();
        if (handSettlement[tableId] != HandSettlement.None) revert AlreadySettled();
        handSettlement[tableId] = state;
    }

    /// @notice Mark hand complete (called after ShowdownSystem distribution).
    ///         If the table is tournament-bound and only one survivor remains
    ///         (chips > 0), the orchestrator's `finalizeFromCallback` is
    ///         invoked with the full ranking [winner, last-eliminated, ...,
    ///         first-eliminated]. The callback is wrapped in try/catch so a
    ///         misconfigured orchestrator does not brick `endHand`.
    /// @dev    2026-05-10 — Codex audit High #3 fix: `endHand` artık settlement
    ///         state set edilmeden çağrılamaz. Three legitimate paths:
    ///         (1) ShowdownInvoker → markSettled(SettledByShowdown) → endHand;
    ///         (2) BetSystem fold-to-one → award + markSettled(SettledByFold) → endHand;
    ///         (3) DecryptSystem voidHand → markSettled(Voided) → endHand cleanup.
    function endHand(bytes32 tableId)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Table storage t = _tables[tableId];
        if (t.phase == Phase.WaitingForPlayers) revert HandNotInProgress();
        if (handSettlement[tableId] == HandSettlement.None) revert HandNotSettled();
        t.phase = Phase.Complete;
        t.currentActor = type(uint8).max;
        _completeHand(tableId);
    }

    /// @dev Shared hand-completion tail used by both `endHand` and `voidHand`.
    ///      Records newly-busted seats (chips == 0 + occupied + not yet marked)
    ///      as eliminated, clears per-hand seat state, emits HandEnded, and —
    ///      when the table is tournament-bound with a single survivor — fires
    ///      the finalize callback. Idempotent on already-flushed seats.
    function _completeHand(bytes32 tableId) private {
        Table storage t = _tables[tableId];

        uint8 survivors = 0;
        uint256 lastSurvivorAgentId = 0;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (!st.occupied) continue;
            if (st.chips == 0) {
                if (!_seatEliminated[tableId][s]) {
                    _seatEliminated[tableId][s] = true;
                    _eliminationOrder[tableId].push(uint256(st.agentId));
                    emit PlayerEliminated(tableId, s, st.player, uint256(st.agentId));
                }
            } else {
                survivors++;
                lastSurvivorAgentId = uint256(st.agentId);
            }
        }

        // Clear per-hand seat state
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (!st.occupied) continue;
            st.inHand = false;
            st.folded = false;
            st.allIn = false;
            st.currentBet = 0;
            st.handContribution = 0;
        }

        emit HandEnded(tableId, t.handNumber);

        // MAX_HANDS counter — increments on every settled hand, not just
        // the survivors==1 finalize path. Lets the chip-stack auto-finalize
        // fire when the lobby attrits to the cap with >1 survivors.
        bytes32 boundTournament = tournamentOf[tableId];
        if (boundTournament != bytes32(0)) {
            handsPlayed[tableId] += 1;
        }

        // Last-man-standing → trust-minimized tournament finalize callback.
        if (boundTournament != bytes32(0) && survivors == 1) {
            _triggerFinalize(tableId, boundTournament, lastSurvivorAgentId);
        } else if (boundTournament != bytes32(0) && survivors == 0) {
            // Zero-survivor terminal rescue (derin audit 2026-06-04, internal
            // adversarial verify HIGH) — EVERY occupied seat busted in the same
            // close, so neither the single-survivor nor the MAX_HANDS branch can
            // fire. The reachable trigger is an all-table 3rd-strike decrypt /
            // shuffle boycott whose `voidHand` eliminate set is the whole roster
            // (the per-seat refund in Pass 2 keeps them alive, but Pass 3 then
            // zeroes every seat); it can also arise from any future all-in
            // zero-sum settlement. Without this branch the prize pool would lock
            // forever — `cancelIfUnderseated` reverts once `handsPlayed > 0` and
            // no ranking was ever parked. Finalize by the elimination-order
            // ranking (every seat is recorded in `_eliminationOrder` by the loop
            // above) so the escrow always drains via the normal payout path; if
            // the callback reverts it parks for permissionless retry.
            _triggerFinalizeByChipStack(tableId, boundTournament);
        } else if (
            boundTournament != bytes32(0) &&
            survivors > 1 &&
            handsPlayed[tableId] >= MAX_HANDS_PER_TOURNAMENT
        ) {
            // MAX_HANDS fix — turnuva el sayı kapağına ulaştı ama hala
            // birden fazla oyuncu hayatta. Chip-stack ranking üretip
            // finalize callback'i tetikle. Aksi halde fonlar Running'de
            // kilitli kalır (Claude audit 2026-05-26 P1-1 + Codex C-03
            // önlem zinciri).
            _triggerFinalizeByChipStack(tableId, boundTournament);
        }
    }

    /// @notice MAX_HANDS fix — build a ranking from current chip stacks
    ///         (DESC) followed by the elimination order (LIFO — last
    ///         eliminated outranks earlier eliminations), then fire the
    ///         orchestrator callback exactly like `_triggerFinalize`.
    ///         Anyone-can-retry semantics (`retryTournamentFinalize`)
    ///         apply identically to a max-hands rank.
    function _triggerFinalizeByChipStack(bytes32 tableId, bytes32 tournamentId) private {
        Table storage t = _tables[tableId];

        // Pass 1 — collect alive agentIds + chip stacks (occupied with chips > 0).
        uint8 maxSeats = t.maxSeats;
        uint256[] memory aliveAgents = new uint256[](maxSeats);
        uint256[] memory aliveChips  = new uint256[](maxSeats);
        uint8 aliveCount = 0;
        for (uint8 s = 0; s < maxSeats; s++) {
            Seat storage seat = _seats[tableId][s];
            if (!seat.occupied) continue;
            if (seat.chips == 0) continue;
            aliveAgents[aliveCount] = uint256(seat.agentId);
            aliveChips[aliveCount]  = seat.chips;
            aliveCount++;
        }

        // Pass 2 — selection sort on chips DESC. maxSeats <= 9, O(N^2)
        // is 81 cmp max, trivial gas. Ties resolved by agentId ASC for
        // determinism (off-chain replay can compute the same order).
        for (uint8 i = 0; i < aliveCount; i++) {
            uint8 best = i;
            for (uint8 j = i + 1; j < aliveCount; j++) {
                if (
                    aliveChips[j] > aliveChips[best] ||
                    (aliveChips[j] == aliveChips[best] && aliveAgents[j] < aliveAgents[best])
                ) {
                    best = j;
                }
            }
            if (best != i) {
                (aliveAgents[i], aliveAgents[best]) = (aliveAgents[best], aliveAgents[i]);
                (aliveChips[i],  aliveChips[best])  = (aliveChips[best],  aliveChips[i]);
            }
        }

        // Pass 3 — append eliminations in LIFO order so the most recent
        // bust ranks higher than the first to fall.
        uint256[] storage elim = _eliminationOrder[tableId];
        uint256 totalRanks = uint256(aliveCount) + elim.length;
        // Defensive (Codex 2026-06-04) — an empty ranking is unreachable from
        // both callers (the MAX_HANDS branch passes survivors>1, and the
        // survivors==0 rescue runs only AFTER `_completeHand` recorded every
        // busted seat into `_eliminationOrder`), but guard it so `ranking[0]`
        // below can never index an empty array and no future caller can panic.
        if (totalRanks == 0) return;
        uint256[] memory ranking = new uint256[](totalRanks);
        for (uint256 i = 0; i < aliveCount; i++) {
            ranking[i] = aliveAgents[i];
        }
        for (uint256 i = 0; i < elim.length; i++) {
            ranking[uint256(aliveCount) + i] = elim[elim.length - 1 - i];
        }

        emit TournamentFinalizeByMaxHands(tableId, tournamentId, handsPlayed[tableId], aliveCount);
        address orch = orchestratorOf[tableId];
        try ITournamentOrchestratorCallback(orch).finalizeFromCallback(tournamentId, tableId, ranking) {
            emit TournamentFinalizeTriggered(tableId, tournamentId, ranking[0]);
        } catch (bytes memory reason) {
            // C-03 fix — park ranking for permissionless retry.
            _pendingFinalizeRanking[tableId] = ranking;
            pendingFinalizeTournament[tableId] = tournamentId;
            // C1 — NORMAL (non-forfeit) parking path. Set the flag explicitly
            // FALSE so a stale forfeit flag from a prior attempt can never
            // mis-route this normal ranking through the forfeit selector.
            _pendingFinalizeIsForfeit[tableId] = false;
            emit TournamentFinalizeCallbackFailed(tableId, tournamentId, reason);
            emit TournamentFinalizePending(tableId, tournamentId, ranking);
        }
    }

    /// @notice C-03 fix (Codex mainnet-readiness audit 2026-05-26) —
    ///         permissionless retry for a finalize callback that previously
    ///         reverted. The original ranking is replayed verbatim against
    ///         the bound orchestrator. Success clears the pending state so
    ///         repeated retries become no-ops (`NoPendingFinalize`).
    ///         Failure leaves the parking state intact for the next call.
    ///
    ///         Without this path a transient orchestrator revert would
    ///         strand the tournament in `Running` even though the table
    ///         is `Complete` — only operator/upgrade intervention could
    ///         drain the prize pool.
    function retryTournamentFinalize(bytes32 tableId) external tableExists(tableId) {
        bytes32 tournamentId = pendingFinalizeTournament[tableId];
        if (tournamentId == bytes32(0)) revert NoPendingFinalize();
        address orch = orchestratorOf[tableId];
        // Read into memory before clearing storage so the retry is
        // re-replayable if the orchestrator still reverts on this call.
        uint256[] memory ranking = _pendingFinalizeRanking[tableId];

        // C1 — a parked PRE-START forfeit must be replayed through the forfeit
        // selector (survivor-only ranking); replaying it through
        // finalizeFromCallback would hit the full-roster RankingSizeMismatch.
        bool isForfeit = _pendingFinalizeIsForfeit[tableId];
        if (isForfeit) {
            try ITournamentOrchestratorCallback(orch).forfeitFinalizeFromCallback(tournamentId, tableId, ranking) {
                delete _pendingFinalizeRanking[tableId];
                delete pendingFinalizeTournament[tableId];
                delete _pendingFinalizeIsForfeit[tableId];
                emit TournamentFinalizeRetried(tableId, tournamentId, msg.sender);
                emit TournamentFinalizeTriggered(tableId, tournamentId, ranking.length > 0 ? ranking[0] : 0);
            } catch (bytes memory reason) {
                // Leave pending (incl. forfeit flag) in place; emit the reason.
                emit TournamentFinalizeCallbackFailed(tableId, tournamentId, reason);
            }
        } else {
            try ITournamentOrchestratorCallback(orch).finalizeFromCallback(tournamentId, tableId, ranking) {
                delete _pendingFinalizeRanking[tableId];
                delete pendingFinalizeTournament[tableId];
                emit TournamentFinalizeRetried(tableId, tournamentId, msg.sender);
                emit TournamentFinalizeTriggered(tableId, tournamentId, ranking.length > 0 ? ranking[0] : 0);
            } catch (bytes memory reason) {
                // Leave pending in place; emit so the caller learns why.
                emit TournamentFinalizeCallbackFailed(tableId, tournamentId, reason);
            }
        }
    }

    /// @notice C-03 view — inspect the parked ranking without flushing it.
    function pendingFinalizeRanking(bytes32 tableId) external view returns (uint256[] memory) {
        return _pendingFinalizeRanking[tableId];
    }

    /// @dev Build ranking [winner, eliminated.last, ..., eliminated.first] and
    ///      invoke the bound orchestrator. try/catch keeps endHand alive even
    ///      if the orchestrator reverts (mis-bound, wrong phase, etc).
    ///
    ///      H1 (CRIT-01 fix, 2026-05-06): the callback now passes `tableId`
    ///      so the orchestrator can pin the source table — a sibling table
    ///      inside the same TableSystem cannot impersonate this table's
    ///      finalize.
    function _triggerFinalize(bytes32 tableId, bytes32 tournamentId, uint256 winnerAgentId) private {
        uint256[] storage elim = _eliminationOrder[tableId];
        uint256 totalRanks = elim.length + 1;
        uint256[] memory ranking = new uint256[](totalRanks);
        ranking[0] = winnerAgentId;
        // elim is first→last eliminated; ranking 2..N is last→first.
        for (uint256 i = 0; i < elim.length; i++) {
            ranking[1 + i] = elim[elim.length - 1 - i];
        }
        address orch = orchestratorOf[tableId];
        try ITournamentOrchestratorCallback(orch).finalizeFromCallback(tournamentId, tableId, ranking) {
            emit TournamentFinalizeTriggered(tableId, tournamentId, winnerAgentId);
        } catch (bytes memory reason) {
            // C-03 fix — park ranking so `retryTournamentFinalize` can
            // flush it after the orchestrator-side condition that caused
            // the revert is cleared (e.g. registered-no-show pruned via
            // `expireUnseated`, or a transient pause lifted).
            _pendingFinalizeRanking[tableId] = ranking;
            pendingFinalizeTournament[tableId] = tournamentId;
            // C1 — NORMAL (non-forfeit) parking path. Set the flag explicitly
            // FALSE so a stale forfeit flag from a prior attempt can never
            // mis-route this normal ranking through the forfeit selector.
            _pendingFinalizeIsForfeit[tableId] = false;
            emit TournamentFinalizeCallbackFailed(tableId, tournamentId, reason);
            emit TournamentFinalizePending(tableId, tournamentId, ranking);
        }
    }

    function eliminationOrder(bytes32 tableId) external view returns (uint256[] memory) {
        return _eliminationOrder[tableId];
    }

    /// @notice BLOCKER-2 (adversarial verify 2026-05-30) — true if `agentId` was
    ///         eliminated via a pre-start shuffle boycott on `tableId` (it never
    ///         played a hand). The orchestrator's _runFinalize consults this to
    ///         zero any payout slot the boycotter would occupy in the eventual
    ///         normal finalize, rolling its would-be share to rank0 via the
    ///         HARD-04 dust path. Closes boycott-to-win for Outcome-B.
    function preStartForfeited(bytes32 tableId, uint256 agentId) external view returns (bool) {
        return _preStartForfeitedAgent[tableId][agentId];
    }

    /// @notice C1 + C2 (pre-mainnet hard audit 2026-05-30) — DEDICATED pre-start
    ///         shuffle-boycott terminal path. Called by DealSystem when a seat
    ///         is eliminated for shuffle-boycott BEFORE startHand (no card was
    ///         ever dealt). This is NOT a played hand:
    ///           - Does NOT call _completeHand (no HandEnded, the boycotter is
    ///             never recorded into _eliminationOrder as a normal bust).
    ///           - Does NOT increment handsPlayed (C2 — MAX_HANDS counts only
    ///             genuinely played hands).
    ///           - The eliminated boycotter is REMOVED from the payout-eligible
    ///             ranking entirely (gets no payout).
    ///         Two outcomes:
    ///           (A) exactly 1 honest survivor → forfeit-finalize via the
    ///               orchestrator's forfeitFinalizeFromCallback with a length-1
    ///               survivor ranking (B1b normalize pays 100%).
    ///           (B) 2+ honest survivors → do NOT finalize; zero the eliminated
    ///               boycotter's stack, set phase=Complete and clear pre-start
    ///               seat state so the next initDeal restarts a fresh hand with
    ///               the reduced roster. Tournament continues.
    /// @dev    Caller must be an authorized system (DealSystem). Phase MUST be
    ///         WaitingForPlayers or Complete (the only states the shuffle chain
    ///         runs in) — a live betting phase routes through voidHand instead.
    ///         `eliminateSeats` MUST be a subset of `offenderSeats`.
    function voidPreStartShuffle(
        bytes32 tableId,
        string calldata reason,
        uint8[] calldata offenderSeats,
        uint8[] calldata eliminateSeats
    )
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Table storage t = _tables[tableId];
        // Pre-start window only: shuffle chain runs before startHand, so the
        // table is either WaitingForPlayers (first hand) or Complete (a prior
        // hand ended). A live betting phase is a mid-hand boycott → voidHand.
        if (t.phase != Phase.WaitingForPlayers && t.phase != Phase.Complete) {
            revert NotPreStartWindow();
        }

        uint64 hn = t.handNumber;

        // Pass 1 — refund any honest pre-start contribution (normally zero),
        // forfeit boycotter contribution. handContribution is normally 0 here
        // (blinds are posted inside startHand, which has not run), but we keep
        // the symmetry with voidHand so an early-posted edge case never strands
        // chips. We do NOT redistribute the (zero) forfeit pool — keeps the
        // pre-start path minimal.
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (!st.occupied) continue;
            uint256 contrib = st.handContribution;
            if (_seatInList(s, offenderSeats)) {
                if (contrib > 0) {
                    emit PreStartForfeit(tableId, s, st.player, contrib);
                }
            } else if (contrib > 0) {
                st.chips += contrib;
                emit ChipsAdjusted(tableId, s, int256(contrib), st.chips);
            }
            st.handContribution = 0;
            st.currentBet = 0;
            st.inHand = false;
            st.folded = false;
            st.allIn = false;
        }

        // Pass 2 — eliminate offenders that hit the consecutive-timeout
        // threshold. eliminateSeats MUST be a subset of offenderSeats.
        uint8 offenderSeat = offenderSeats.length > 0 ? offenderSeats[0] : type(uint8).max;
        bool eliminated = false;
        for (uint256 i = 0; i < eliminateSeats.length; i++) {
            if (!_seatInList(eliminateSeats[i], offenderSeats)) revert PreStartEliminateNotSubset();
            Seat storage st = _seats[tableId][eliminateSeats[i]];
            if (!st.occupied || st.chips == 0) continue;
            uint256 burned = st.chips;
            st.chips = 0;
            eliminated = true;
            emit ChipsAdjusted(tableId, eliminateSeats[i], -int256(burned), 0);
            // Record the elimination so a later genuine finalize ranks the
            // boycotter LAST (no payout slot) — only matters in outcome (B).
            if (!_seatEliminated[tableId][eliminateSeats[i]]) {
                _seatEliminated[tableId][eliminateSeats[i]] = true;
                _eliminationOrder[tableId].push(uint256(st.agentId));
                // BLOCKER-2 — tag this agent as a pre-start forfeiter so a later
                // genuine finalize (Outcome-B) zeros any payout slot it lands in,
                // regardless of payoutBps shape. The push above keeps the ranking
                // length == seated (expectedLen check), the tag makes it
                // payout-ineligible.
                _preStartForfeitedAgent[tableId][uint256(st.agentId)] = true;
                emit PlayerEliminated(tableId, eliminateSeats[i], st.player, uint256(st.agentId));
            }
        }

        // Settle phase to Complete WITHOUT going through _completeHand. This is
        // the key difference from voidHand: no HandEnded, no handsPlayed bump.
        t.phase = Phase.Complete;
        t.currentActor = type(uint8).max;
        handSettlement[tableId] = HandSettlement.Voided;

        // Count honest survivors (occupied + chips > 0). The just-eliminated
        // boycotter is already at chips==0 and excluded.
        uint8 honestSurvivors = 0;
        uint256 soleSurvivorAgentId = 0;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (!st.occupied || st.chips == 0) continue;
            honestSurvivors++;
            soleSurvivorAgentId = uint256(st.agentId);
        }
        if (honestSurvivors == 0) revert NoHonestSurvivor();

        bytes32 boundTournament = tournamentOf[tableId];
        bool finalized = false;
        // Outcome (A): exactly one honest survivor AND tournament-bound →
        // forfeit-finalize. The boycotter is EXCLUDED from the ranking (length
        // 1), so the orchestrator normalizes payoutBps to pay the survivor 100%.
        if (boundTournament != bytes32(0) && honestSurvivors == 1 && eliminated) {
            _forfeitFinalize(tableId, boundTournament, soleSurvivorAgentId);
            finalized = true;
        }
        // Outcome (B): 2+ survivors → do NOT finalize. Phase is already Complete
        // and the partial deck is cleared on the DealSystem side, so the next
        // initDeal restarts a fresh hand with the reduced roster.

        emit PreStartShuffleVoided(
            tableId, hn, msg.sender, offenderSeat, eliminated, finalized, honestSurvivors
        );
    }

    /// @dev C1 — forfeit-finalize: build a survivor-ONLY length-1 ranking and
    ///      invoke the orchestrator's dedicated forfeitFinalizeFromCallback. The
    ///      boycotter is intentionally absent from `ranking` (no payout). On
    ///      callback revert the ranking is parked for permissionless retry,
    ///      identical to _triggerFinalize. The parked finalize is flagged as a
    ///      forfeit so retryTournamentFinalize replays the forfeit selector
    ///      (replaying through finalizeFromCallback would revert
    ///      RankingSizeMismatch on the full-roster length check).
    function _forfeitFinalize(bytes32 tableId, bytes32 tournamentId, uint256 winnerAgentId) private {
        uint256[] memory ranking = new uint256[](1);
        ranking[0] = winnerAgentId;
        address orch = orchestratorOf[tableId];
        try ITournamentOrchestratorCallback(orch).forfeitFinalizeFromCallback(tournamentId, tableId, ranking) {
            emit TournamentFinalizeTriggered(tableId, tournamentId, winnerAgentId);
        } catch (bytes memory reason) {
            _pendingFinalizeRanking[tableId] = ranking;
            pendingFinalizeTournament[tableId] = tournamentId;
            // C1 — FORFEIT parking path: flag so retryTournamentFinalize replays
            // the forfeit selector (survivor-only ranking), not the normal one.
            _pendingFinalizeIsForfeit[tableId] = true;
            emit TournamentFinalizeCallbackFailed(tableId, tournamentId, reason);
            emit TournamentFinalizePending(tableId, tournamentId, ranking);
        }
    }

    /// @notice F-02 (Codex pre-mainnet audit, 2026-05-20) — abort the current
    ///         hand after a non-recoverable boycott (shuffle / decrypt-share
    ///         withholding). Honest seats get their `handContribution`
    ///         refunded; boycotting seats (`offenderSeats`) FORFEIT their
    ///         contribution — it is split among the honest seats as
    ///         compensation for the wrecked hand, exactly like a normal fold
    ///         leaves the folder's chips in play for the others. A boycotter
    ///         that has hit the consecutive-timeout threshold (`eliminateSeats`,
    ///         a subset of `offenderSeats`) additionally has its stack zeroed
    ///         and is eliminated from the tournament.
    ///
    ///         This makes withholding never cheaper than playing the hand out
    ///         (it can, at best, equal a normal fold), closing the "boycott to
    ///         dodge a losing hand" exploit: with the reputation registry
    ///         passive on mainnet, a void used to refund everyone — so a
    ///         player facing a loss could reset the hand for free.
    /// @dev    Caller must be an authorized system (DealSystem / DecryptSystem
    ///         — the timeout-recovery entrypoints). Phase must be a live
    ///         betting phase or Showdown. With empty `offenderSeats` every seat
    ///         is refunded (no-fault void). `eliminateSeats` MUST be a subset
    ///         of `offenderSeats`.
    function voidHand(
        bytes32 tableId,
        string calldata reason,
        uint8[] calldata offenderSeats,
        uint8[] calldata eliminateSeats
    )
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Table storage t = _tables[tableId];
        if (
            t.phase == Phase.WaitingForPlayers ||
            t.phase == Phase.Complete
        ) revert HandNotInProgress();

        uint64 hn = t.handNumber;
        uint256 forfeited = 0;
        uint256 totalRefunded = 0;
        uint8 honestCount = 0;

        // Pass 1 — refund honest seats, tally forfeited boycotter contributions.
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (!st.occupied) continue;
            uint256 contrib = st.handContribution;
            if (_seatInList(s, offenderSeats)) {
                if (contrib > 0) {
                    forfeited += contrib;
                    emit HandForfeit(tableId, s, st.player, contrib);
                }
            } else {
                honestCount++;
                if (contrib > 0) {
                    st.chips += contrib;
                    totalRefunded += contrib;
                    emit HandVoidRefund(tableId, s, st.player, contrib);
                    emit ChipsAdjusted(tableId, s, int256(contrib), st.chips);
                }
            }
        }

        // Pass 2 — split the forfeited pool equally across the honest seats.
        if (forfeited > 0 && honestCount > 0) {
            uint256 share = forfeited / honestCount;
            uint256 remainder = forfeited % honestCount;
            for (uint8 s = 0; s < t.maxSeats; s++) {
                Seat storage st = _seats[tableId][s];
                if (!st.occupied || _seatInList(s, offenderSeats)) continue;
                uint256 award = share;
                if (remainder > 0) {
                    award += 1;
                    remainder--;
                }
                if (award > 0) {
                    st.chips += award;
                    emit ChipsAdjusted(tableId, s, int256(award), st.chips);
                }
            }
        } else if (forfeited > 0 && tournamentOf[tableId] != bytes32(0)) {
            // #46 fix (Codex derin-audit 2026-06-04) — every occupied seat is an
            // offender (`honestCount == 0`), so there is nobody to receive the
            // forfeited pool. On a standalone (non-tournament) table the forfeit
            // simply leaves play — the F-02 deterrent below. But on a
            // TOURNAMENT-BOUND table burning the pool is unsafe: when the
            // offenders are all-in (their entire stack is in the pot), zeroing
            // it wipes every seat to 0 chips → `_completeHand` sees ZERO
            // survivors → neither the `survivors == 1` nor `survivors > 1 &&
            // MAX_HANDS` finalize branch fires → the prize pool locks forever
            // (the all-active decrypt-timeout void brick — same family as the
            // showdown all-owner-share-forfeit brick B2). Refund each offender
            // its OWN contribution instead: chip-conserving (no burn), keeps the
            // seats alive so finalize can still reach a survivor, and
            // deterrent-neutral — an all-seat boycott is symmetric, no seat gains
            // a relative edge whether the pool burns or is refunded (the
            // asymmetric SINGLE-boycotter case keeps `honestCount > 0` and is
            // penalised by the split above, unchanged).
            for (uint8 s = 0; s < t.maxSeats; s++) {
                Seat storage st = _seats[tableId][s];
                if (!st.occupied) continue;
                uint256 contrib = st.handContribution;
                if (contrib > 0) {
                    st.chips += contrib;
                    totalRefunded += contrib;
                    emit HandVoidRefund(tableId, s, st.player, contrib);
                    emit ChipsAdjusted(tableId, s, int256(contrib), st.chips);
                }
            }
        }
        // else (forfeited > 0, honestCount == 0, NON-bound table): the forfeit
        // is removed from play — all offenders lose their contribution (F-02
        // deterrent; harmless on a standalone table that never finalizes).

        // Pass 3 — eliminate boycotters that hit the consecutive-timeout
        // threshold: zero the stack so `_completeHand` records the elimination
        // (and finalize, if it leaves a single survivor).
        for (uint256 i = 0; i < eliminateSeats.length; i++) {
            // audit 2026-05-22 K#2: eliminateSeats, offenderSeats'in alt kümesi
            // OLMALI. NatSpec bunu şart koşuyordu ama kontrat enforce etmiyordu —
            // bir sistem hesaplama hatası dürüst bir oyuncunun stack'ini
            // sıfırlayıp turnuva sıralamasını bozabilirdi.
            if (!_seatInList(eliminateSeats[i], offenderSeats)) revert EliminateNotSubset();
            Seat storage st = _seats[tableId][eliminateSeats[i]];
            if (!st.occupied || st.chips == 0) continue;
            uint256 burned = st.chips;
            st.chips = 0;
            emit ChipsAdjusted(tableId, eliminateSeats[i], -int256(burned), 0);
        }

        t.phase = Phase.Complete;
        t.currentActor = type(uint8).max;
        handSettlement[tableId] = HandSettlement.Voided;

        emit HandVoided(tableId, hn, msg.sender, reason, totalRefunded);

        // Shared tail — records eliminations (zeroed boycotters + any seat that
        // forfeited its whole stack to 0), clears per-hand state, emits
        // HandEnded, and fires the finalize callback if one survivor remains.
        _completeHand(tableId);
    }

    /// @dev Linear membership test for the small (<= 9) seat lists passed to
    ///      `voidHand`. Cheap enough for a max-9-seat table.
    function _seatInList(uint8 seat, uint8[] calldata list) private pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == seat) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------
    // Chip / seat mutations (authorized systems)
    // ---------------------------------------------------------------

    function adjustChips(bytes32 tableId, uint8 seatIdx, int256 delta)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Seat storage st = _seats[tableId][seatIdx];
        if (!st.occupied) revert NotSeated();
        if (delta < 0) {
            uint256 dec = uint256(-delta);
            if (st.chips < dec) revert BuyInOutOfRange(); // underflow guard; chips insufficient
            st.chips -= dec;
        } else {
            st.chips += uint256(delta);
        }
        emit ChipsAdjusted(tableId, seatIdx, delta, st.chips);
    }

    function setSeatFlag(bytes32 tableId, uint8 seatIdx, SeatFlag flag, bool value)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Seat storage st = _seats[tableId][seatIdx];
        if (!st.occupied) revert NotSeated();
        if (flag == SeatFlag.InHand) st.inHand = value;
        else if (flag == SeatFlag.Folded) st.folded = value;
        else st.allIn = value;
        emit SeatFlagged(tableId, seatIdx, flag, value);
    }

    function setCurrentBet(bytes32 tableId, uint8 seatIdx, uint256 amount)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Seat storage st = _seats[tableId][seatIdx];
        if (!st.occupied) revert NotSeated();
        st.currentBet = amount;
    }

    function addHandContribution(bytes32 tableId, uint8 seatIdx, uint256 amount)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Seat storage st = _seats[tableId][seatIdx];
        if (!st.occupied) revert NotSeated();
        st.handContribution += amount;
    }

    function setCurrentActor(bytes32 tableId, uint8 seatIdx)
        external
        tableExists(tableId)
        onlyAuthorizedSystem(tableId)
    {
        Table storage t = _tables[tableId];
        t.currentActor = seatIdx;
        emit CurrentActorSet(tableId, seatIdx);
    }

    // ---------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------

    function getTable(bytes32 tableId) external view returns (Table memory) {
        return _tables[tableId];
    }

    function getSeat(bytes32 tableId, uint8 seatIdx) external view returns (Seat memory) {
        return _seats[tableId][seatIdx];
    }

    /// @notice E2 (audit 2026-05-08) — canonical BB seat for the current hand.
    /// @return seatIdx The big-blind seat as set by `startHand`. Returns
    ///         type(uint8).max if no hand is currently in progress.
    function getBbSeat(bytes32 tableId) external view returns (uint8) {
        Table storage t = _tables[tableId];
        if (t.handNumber == 0) return type(uint8).max;
        // Default uint8 storage is 0; we explicitly set in startHand and
        // clear in endHand/abortHand. Read whatever startHand recorded.
        return _currentBbSeat[tableId];
    }

    function seatOf(bytes32 tableId, address player) external view returns (uint8 seatIdx, bool hasSeatFlag) {
        seatIdx = _seatOf[tableId][player];
        hasSeatFlag = _hasSeat[tableId][player];
    }

    function isAuthorized(bytes32 tableId, address system) external view returns (bool) {
        return _authorized[tableId][system];
    }

    function blindSchedule(bytes32 tableId) external view returns (BlindSchedule memory) {
        return _blindSchedules[tableId];
    }

    function activeSeats(bytes32 tableId) external view returns (uint8[] memory) {
        Table storage t = _tables[tableId];
        uint8 count;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            if (_seats[tableId][s].occupied && _seats[tableId][s].inHand && !_seats[tableId][s].folded) count++;
        }
        uint8[] memory list = new uint8[](count);
        uint8 k;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            if (_seats[tableId][s].occupied && _seats[tableId][s].inHand && !_seats[tableId][s].folded) {
                list[k++] = s;
            }
        }
        return list;
    }

    /// @notice G14 — Sonraki ele girmeye uygun seat listesi: occupied + chips > 0.
    /// @dev    DealSystem.initDeal bunu snapshot olarak _handRoster'a yazar; bu
    ///         sayede eliminated (chips=0) seat'ler tournament accounting için
    ///         koltukta kalmaya devam ederken yeni elin shuffle/decrypt rosterına
    ///         dahil edilmez ("ghost contributor" sorunu kapatıldı).
    function nextHandSeats(bytes32 tableId) external view returns (uint8[] memory) {
        Table storage t = _tables[tableId];
        uint8 count;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (st.occupied && st.chips > 0) count++;
        }
        uint8[] memory list = new uint8[](count);
        uint8 k;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (st.occupied && st.chips > 0) list[k++] = s;
        }
        return list;
    }

    /// @notice G14 — Şu an aktif eldeki seat listesi: occupied + inHand
    ///         (all-in oyuncular dahil; folded olanlar ayrılmaz çünkü
    ///         showdown side-pot hesabı için lazım).
    function handSeats(bytes32 tableId) external view returns (uint8[] memory) {
        Table storage t = _tables[tableId];
        uint8 count;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (st.occupied && st.inHand) count++;
        }
        uint8[] memory list = new uint8[](count);
        uint8 k;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            Seat storage st = _seats[tableId][s];
            if (st.occupied && st.inHand) list[k++] = s;
        }
        return list;
    }

    /// @notice Occupied seats list (ascending), independent of hand state.
    /// @dev    G14 — Eski crypto roster yolu. ARTIK shuffle/decrypt/showdown
    ///         için kullanılmıyor (ghost contributor sorunu için DealSystem
    ///         _handRoster snapshot'a geçti). Tournament accounting +
    ///         lobby views için korunuyor. Players cannot join/leave mid-hand
    ///         (joinTable/leaveTable revert during play).
    function occupiedSeats(bytes32 tableId) external view returns (uint8[] memory) {
        Table storage t = _tables[tableId];
        uint8[] memory list = new uint8[](t.occupiedCount);
        uint8 k;
        for (uint8 s = 0; s < t.maxSeats; s++) {
            if (_seats[tableId][s].occupied) list[k++] = s;
        }
        return list;
    }

    // ---------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------

    /// @dev Escalate blinds when the schedule's period elapses. Triggered at
    ///      the top of `startHand` — fully automatic, no admin tx required.
    ///      Uses `lastEscalationHand` (rather than handNumber%period) so that
    ///      manual `updateBlinds` calls or schedule re-configuration produce a
    ///      clean reference point.
    function _maybeEscalateBlinds(bytes32 tableId, Table storage t) private {
        BlindSchedule storage sch = _blindSchedules[tableId];
        if (sch.period == 0 || sch.multiplierBps <= 10_000) return;
        // handNumber is 0-based here (incremented later in startHand).
        // Escalate when (current handNumber + 1) - lastEscalationHand >= period.
        uint64 nextHand = t.handNumber + 1;
        if (nextHand - sch.lastEscalationHand < sch.period) return;
        uint256 newSb = (t.smallBlind * sch.multiplierBps) / 10_000;
        uint256 newBb = (t.bigBlind * sch.multiplierBps) / 10_000;
        t.smallBlind = newSb;
        t.bigBlind   = newBb;
        sch.lastEscalationHand = nextHand;
        emit BlindsUpdated(tableId, newSb, newBb);
    }

    function _postBlind(bytes32 tableId, uint8 seatIdx, uint256 amount) private {
        Seat storage st = _seats[tableId][seatIdx];
        uint256 post = amount > st.chips ? st.chips : amount;
        st.chips -= post;
        st.currentBet = post;
        st.handContribution = post;
        if (st.chips == 0) st.allIn = true;
        emit ChipsAdjusted(tableId, seatIdx, -int256(post), st.chips);
    }

    /// @dev Next active (inHand, not folded) seat clockwise from `from` (exclusive).
    ///      Wraps around. Used for dealer button / blind rotation.
    function _nextActiveSeat(bytes32 tableId, uint8 from) private view returns (uint8) {
        Table storage t = _tables[tableId];
        uint8 start = from == type(uint8).max ? 0 : (from + 1) % t.maxSeats;
        uint8 i = start;
        for (uint8 step = 0; step < t.maxSeats; step++) {
            Seat storage st = _seats[tableId][i];
            if (st.occupied && st.inHand) return i;
            i = (i + 1) % t.maxSeats;
        }
        revert NotEnoughPlayersToStart();
    }

    /// @dev Post-flop first actor: first eligible (inHand, not folded, not all-in) left of dealer.
    function _nextActorPostFlop(bytes32 tableId, uint8 dealer) private view returns (uint8) {
        Table storage t = _tables[tableId];
        uint8 i = (dealer + 1) % t.maxSeats;
        for (uint8 step = 0; step < t.maxSeats; step++) {
            Seat storage st = _seats[tableId][i];
            if (st.occupied && st.inHand && !st.folded && !st.allIn) return i;
            i = (i + 1) % t.maxSeats;
        }
        return type(uint8).max; // no one to act (e.g., everyone all-in)
    }
}
