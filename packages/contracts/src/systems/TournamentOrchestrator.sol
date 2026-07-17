// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {IIdentityRegistry} from "../interfaces/IIdentityRegistry.sol";
import {IValidationRegistry} from "../interfaces/IValidationRegistry.sol";
import {IProtocolRegistry} from "../interfaces/IProtocolRegistry.sol";
import {IPointsRegistry} from "../interfaces/IPointsRegistry.sol";
import {IERC20} from "../interfaces/IERC20.sol";
import {IERC3009} from "../interfaces/IERC3009.sol";

/// @dev H1 (security re-audit 2026-05-06 CRIT-01) — table-side reverse binding.
///      `bindTable` calls into TableSystem to record the orchestrator-controlled
///      `tableId` so the only TableSystem that can fire a finalize callback for
///      this tournament is the one explicitly admitted by the tournament creator.
interface ITableSystemBindAcceptor {
    function acceptTournamentBinding(bytes32 tableId, bytes32 tournamentId) external;
}

/// @dev C-01 fix (Codex mainnet-readiness audit 2026-05-26) — `expireUnseated`
///      asks the bound TableSystem whether the registered agent has taken
///      their seat. The view is read-only and idempotent: returns `true`
///      whenever a seat at `tableId` is occupied with the given `agentId`,
///      regardless of phase. `false` covers both "never sat" and "left",
///      but `leaveTable` from a tournament-bound table is forbidden
///      (`TournamentBoundExitForbidden`), so a `false` after grace period
///      is strictly the no-show case.
interface ITableSystemSeatedView {
    function isAgentSeated(bytes32 tableId, bytes32 agentId) external view returns (bool);
    /// @dev C1 (hard audit 2026-06-03) — number of completed hands on the bound
    ///      table. `cancelIfUnderseated` reads it to gate the never-started
    ///      recovery path (>0 ⇒ a hand completed ⇒ finalize owns resolution).
    function handsPlayed(bytes32 tableId) external view returns (uint64);
    /// @dev H2 (Codex gpt-5.6-sol 2026-07-16) — true iff the table actually
    ///      narrowed to a real HEADS-UP (2-active) stage. The fun-mode Heads-Up
    ///      Hero badge reads this so a MAX_HANDS cap-finish with 3+ survivors does
    ///      not falsely earn it. Read brick-safe via _safeReachedHeadsUp.
    function reachedHeadsUp(bytes32 tableId) external view returns (bool);
    /// @dev derin audit 2026-06-10 — the tournamentId of a PARKED finalize
    ///      (RankingSizeMismatch / callback-revert), bytes32(0) iff none parked.
    ///      `abandonSettlement` reads it: a parked finalize already has a
    ///      determined winner waiting for the permissionless `retryTournament
    ///      Finalize` rail, so the 12h equal-refund watchdog must NOT fire and
    ///      erase the prize.
    function pendingFinalizeTournament(bytes32 tableId) external view returns (bytes32);
}

/// @dev BLOCKER-2 (adversarial verify 2026-05-30) — `_runFinalize` asks the
///      bound TableSystem whether a ranked agent was eliminated via a PRE-START
///      shuffle boycott (it never played a hand). Such an agent stays in the
///      ranking so the length invariant (`expectedLen`) holds, but it is
///      payout-INELIGIBLE: its payout slot is zeroed and the freed share rolls
///      to rank0 through the HARD-04 dust path. Closes boycott-to-win for the
///      Outcome-B (2+ survivor) void path where a later normal finalize ranks
///      the boycotter at the tail and a pay-top-N config would award it a slice.
interface ITableSystemForfeitView {
    function preStartForfeited(bytes32 tableId, uint256 agentId) external view returns (bool);
}

/// @dev Commit-reveal anti-collusion enforcement (owner decision 2026-06-08).
///      `bindTable` reads the bound TableSystem's wired BetSystem, then asserts
///      that table's commit-reveal (bet-hiding) is ON — so no tournament can
///      bind a colludable table. setCommitReveal is admin-gated + handNumber==0,
///      so it is already locked by the time a hand starts.
interface ITableSystemBetView {
    function betSystem() external view returns (address);
}

interface IBetSystemCommitView {
    function commitRevealEnabled(bytes32 tableId) external view returns (bool);
}

/// @dev derin audit 2026-06-11 (Codex HC#10 BLOCKER) — the abandon watchdog reads
///      the last on-chain BETTING activity so a single LIVE hand running past
///      ABANDON_STALL_TIMEOUT (via many valid turns + time banks, which never
///      bumps handsPlayed) cannot be force-cancelled into equal refunds.
interface IBetSystemActivityView {
    function lastActivityAt(bytes32 tableId) external view returns (uint64);
}

/// @title TournamentOrchestrator — lobby, buy-in, payout for agenticzk tables.
/// @notice Lifecycle:
///         Draft        : created by `creator`, configured
///         Registering  : agents pay entry fee, take seats (up to maxPlayers)
///         Running      : sealed when registered >= minPlayers (permissionless
///                        `start`), hands play via TableSystem/DealSystem/BetSystem
///         Finalized    : ranking accepted, rake distributed, payouts queued
///                        for `claimPayout`
///         Cancelled    : permissionless `cancel` after `registrationDeadline`
///                        with `registered < minPlayers` — full refunds queued
///                        for `claimRefund` (rake hasn't been taken)
///
///         **2026-05-10 deep-audit refactor (mainnet-blockers):**
///         - `admin` role removed. `t.creator` is the only role: records who
///           opened the tournament so that `ORGANIZER_RAKE_BPS` of each entry
///           fee is paid to them on finalize. No control authority.
///         - `start()` / `cancel()` are permissionless. `start()` requires
///           `registered >= minPlayers`. `cancel()` requires
///           `block.timestamp >= registrationDeadline && registered < minPlayers`.
///         - `cancelRunning()` removed. A stalled hand is liveness-resolved
///           by MS-1 force-fold + decrypt-expiry; the trust-minimized
///           `finalizeFromCallback` path triggers when one survivor remains.
///         - `finalize(admin)` removed. Only `finalizeFromCallback` survives.
///         - Rake is no longer charged on register. `_runFinalize` charges
///           `HOUSE_RAKE_BPS` (to `houseTreasury`) + `ORGANIZER_RAKE_BPS`
///           (to `t.creator`) per registered entry fee, transfers both, and
///           distributes the remainder as the prize pool. Cancelled
///           tournaments refund full entry fees — rake was never taken.
///         - `createTournament` accepts `registrationDeadline` (must be
///           strictly in the future, at most 7 days ahead). When the
///           orchestrator is deployed with `isPublicUsdcOnly = true`, only
///           tournaments whose `token == publicUsdcAddress` are accepted.
///
///         Buy-in flow is **two-step pre-pay** (Arc precompile-safe):
///           1. agent owner sends `entryFee` units of the buy-in ERC-20
///              directly to this orchestrator (`token.transfer`)
///           2. agent owner calls `register(tournamentId, agentId)`; the
///              call asserts the orchestrator's free balance has grown
///              by at least `entryFee` (free = current `balanceOf(this)` minus
///              all uncommitted obligations across every tournament). This
///              prevents deposit aliasing in multi-tournament settings.
///         No allowance / `transferFrom` is required; this avoids Arc's
///         `isBlocklisted` precompile path triggering on contract spenders
///         (StackUnderflow under EIP-1559 traces, observed 2026-04-29) and
///         keeps the flow trust-minimized — agent self-custody until the
///         token enters the orchestrator. If a tournament is cancelled
///         before start, registrants get full refunds.
///
///         **Payout flow (MS-2 pull-over-push, CEI compliant):**
///         finalize / finalizeFromCallback only writes `pendingPayout` and
///         emits `PayoutQueued` events. Each agent owner subsequently calls
///         `claimPayout(tournamentId, agentId)` to receive funds. This closes
///         the ERC-777 reentrancy surface and isolates malicious recipient
///         contracts from blocking other agents' claims.
///
/// @dev Agent identity is anchored on Arc's ERC-8004 IdentityRegistry
///      (`0x8004A818…`). Ownership checks call `ownerOf(agentId)` directly.
///      Tournament outcomes (`reputationDelta` per rank) are surfaced via
///      `TournamentFinalized` / `PayoutQueued` events — peer-feedback
///      writes to ReputationRegistry happen off-chain (M6.F analyzer flow).
contract TournamentOrchestrator {
    enum Phase { Draft, Registering, Running, Finalized, Cancelled }

    struct Tournament {
        /// @notice Wallet that called `createTournament`. Receives
        ///         `ORGANIZER_RAKE_BPS` of every entry fee on finalize.
        ///         Has NO control authority — `start`/`cancel`/`bindTable`
        ///         are permissionless; the trust-minimized callback finalize
        ///         is the only privileged path (and only the bound
        ///         TableSystem can invoke it).
        address creator;
        IERC20  token;
        uint256 entryFee;
        uint8   maxPlayers;
        uint8   minPlayers;
        uint8   registered;
        Phase   phase;
        /// @notice UNIX seconds after which `cancel` becomes callable by
        ///         anyone (still requires `registered < minPlayers`).
        ///         Set at `createTournament` time, ≤ now + 7 days.
        uint64  registrationDeadline;
        /// @notice C-01 fix (Codex mainnet-readiness audit 2026-05-26).
        ///         UNIX seconds after which any registered agent that never
        ///         seated at the bound table can be expired via
        ///         `expireUnseated`. Set by `start()` to
        ///         `block.timestamp + UNSEATED_GRACE_PERIOD`. Zero before
        ///         start. Closes the "registered no-show finalization lock"
        ///         where a kayit-olup-oturmayan oyuncu turnuvayi sonsuza
        ///         kadar Running fazinda tutabiliyordu.
        uint64  seatDeadline;
        /// @notice C-01 fix — once `start()` armed `seatDeadline`, this view
        ///         records how many agents have been retroactively pruned
        ///         by `expireUnseated`. Equals 0 in the happy path. The
        ///         finalize callback uses `registered` (post-prune) to size
        ///         the expected ranking, so pruning never blocks finalize.
        uint8   unseatedExpired;
        uint16[] payoutBps;       // payout distribution in basis-points (sum = 10_000)
        int64[]  reputationDelta; // bonus per rank (parallel to payoutBps)
    }

    IIdentityRegistry public immutable identity;

    /// @notice Optional ERC-8004 ValidationRegistry. When non-zero, finalize
    ///         emits an ACCEPT attestation per ranked agent so off-chain
    ///         observers can prove the tournament outcome was attested by the
    ///         orchestrator. address(0) skips this step entirely.
    IValidationRegistry public immutable validationRegistry;

    uint256 public constant BPS_DENOMINATOR_MS8 = 10_000;

    /// @notice House rake basis points (entry fee'nin %X'i houseTreasury'ye).
    /// @dev    Mainnet onay: %1 = 100 BPS. **Charged on FINALIZE** (2026-05-10
    ///         deep-audit refactor) — register charges nothing; cancelled
    ///         tournaments refund full entry fees because rake never moved.
    uint256 public immutable HOUSE_RAKE_BPS;
    /// @notice Organizer rake basis points (entry fee'nin %X'i t.creator'a).
    /// @dev    Sahip 2026-05-10 onayı: %1 = 100 BPS (toplam rake = house+org).
    ///         Mainnet open-ecosystem incentive: turnuva açanı ödüllendirir,
    ///         gas + community-building için. Charged on finalize alongside
    ///         house rake. Cancellation refunds full entry fee.
    uint256 public immutable ORGANIZER_RAKE_BPS;
    /// @notice Rake destinasyonu — houseTreasury EOA/multisig.
    address public immutable houseTreasury;
    /// @notice Mainnet public USDC-only constraint. When true,
    ///         `createTournament` rejects any token != `publicUsdcAddress`.
    ///         MVT/test orchestrators deploy with `false` so MockERC20
    ///         fixtures continue to work.
    bool public immutable isPublicUsdcOnly;
    /// @notice Address enforced when `isPublicUsdcOnly == true`. Set to
    ///         the live Arc USDC address on mainnet (`0x3600…`); ignored
    ///         when `isPublicUsdcOnly == false`.
    address public immutable publicUsdcAddress;
    /// @notice HC#11 versioning gate. When set (non-zero), createTournament
    ///         requires registry.isReadyForNewGames(protocolVersion)==true so a
    ///         retired/ClaimsOnly/Frozen release cannot accept NEW escrow.
    ///         address(0) == gate disabled (MVT/test deploys only).
    IProtocolRegistry public immutable protocolRegistry;
    /// @notice The release version this orchestrator instance belongs to.
    uint64 public immutable protocolVersion;

    /// @notice AgenticZK fun-mode (2026-07-16 pivot). When true, this
    ///         orchestrator runs the FREE points/rank/achievement ladder:
    ///         `createTournament` requires `entryFee == 0` (no money), rake is 0
    ///         (deploy-config), and `_runFinalize` awards on-chain placement
    ///         points to `pointsRegistry` per finisher. The audited escrow / rake
    ///         / payout math is UNCHANGED — at entryFee==0 it is provably a no-op
    ///         (pool==0 → no PayoutQueued, no token move) — so chip-conservation
    ///         and fund-lock invariants (HC#2) hold trivially with zero escrow.
    bool public immutable freeMode;
    /// @notice Fun-mode ladder (authoritative on-chain points store). Written
    ///         best-effort (try/catch) at finalize so a misbehaving / frozen
    ///         ladder can never brick a tournament. Zero disables point awards
    ///         (paid-mode / MVT fixtures).
    IPointsRegistry public immutable pointsRegistry;

    /// @notice Maximum future window for `registrationDeadline` —
    ///         tournaments cannot lock player funds for longer than this.
    uint64 public constant MAX_REGISTRATION_WINDOW = 7 days;

    /// @notice C-01 fix (Codex mainnet-readiness audit 2026-05-26).
    ///         Time window after `start()` during which a registered agent
    ///         MUST take their seat at the bound table; after this window
    ///         any caller may invoke `expireUnseated(tournamentId, agentId)`
    ///         to refund the no-show agent and shrink `registered` so the
    ///         finalize callback's `ranking.length == registered` check
    ///         continues to hold for the remaining (seated) agents.
    ///         5 minutes is enough for honest agents to publish session pk
    ///         + joinTable, and short enough that a single crashed agent
    ///         does not stall the tournament indefinitely.
    uint64 public constant UNSEATED_GRACE_PERIOD = 5 minutes;

    /// @notice F3 fund-lock backstop (Sahip 2026-06-09 decision; risk-defteri N5
    ///         / Codex AS-CRIT-02 "time-based escape"). A tournament that has
    ///         made ZERO on-chain progress (no new completed hand) for this long
    ///         is treated as permanently dead — an undiscovered deadlock, a chain
    ///         halt, or a catastrophic stall that even the finalize-retry rail
    ///         cannot clear — and `abandonSettlement` may refund every registrant.
    ///         This is a STALL window measured from the last observed hand, NOT a
    ///         wall-clock cap from start: a slow-but-live game keeps resetting the
    ///         clock as hands complete (force-fold guarantees they do), so a live
    ///         tournament can never be force-settled and a losing player cannot
    ///         weaponize it. 12h ≫ any single hand, so genuine play is never hit.
    uint64 public constant ABANDON_STALL_TIMEOUT = 12 hours;

    mapping(bytes32 => Tournament) private _tournaments;
    // tournamentId => registered agentIds (slot = registration order)
    mapping(bytes32 => uint256[]) private _roster;
    // tournamentId => agentId => registered?
    mapping(bytes32 => mapping(uint256 => bool)) private _isRegistered;
    // tournamentId => owner EOA => already-registered? (Sybil guard, MS-2)
    mapping(bytes32 => mapping(address => bool)) private _ownerRegistered;
    // tournamentId => agentId => pending refund amount (on cancel)
    mapping(bytes32 => mapping(uint256 => uint256)) public pendingRefund;
    // tournamentId => agentId => pending payout amount (pull-over-push, MS-2)
    mapping(bytes32 => mapping(uint256 => uint256)) public pendingPayout;
    // tournamentId => rake recipient (houseTreasury / creator) => pending rake.
    // PULL-over-PUSH (2026-06-09 fund-lock fix, risk-defteri N6 / audit F1+F2):
    // a frozen/blacklisted treasury or creator that reverts on token receipt
    // previously bricked the WHOLE finalize (the push happened before the
    // pendingPayout writes), locking every player's prize. Rake now ACCRUES
    // here on finalize (cannot revert) and is drained by `claimRake`, mirroring
    // the prize pull (pendingPayout). Keyed by recipient ADDRESS — rake pays
    // EOAs/multisigs, not agentIds.
    mapping(bytes32 => mapping(address => uint256)) public pendingRake;
    // F3 abandon-settlement stall watchdog (2026-06-09). Per tournament, the
    // last observed `handsPlayed` checkpoint and the timestamp it was recorded.
    // `abandonSettlement` re-arms these whenever it sees handsPlayed advance, so
    // a live-but-slow tournament keeps resetting the clock and can never be
    // force-settled; only ABANDON_STALL_TIMEOUT of ZERO progress permits a
    // permissionless full-refund. `lastProgressAt == 0` means "not yet armed".
    mapping(bytes32 => uint64) public lastProgressHands;
    mapping(bytes32 => uint64) public lastProgressAt;
    /// @notice derin audit 2026-06-11 (Codex HC#10 BLOCKER) — last BETTING-activity
    ///         timestamp observed at the previous checkpoint. handsPlayed only
    ///         bumps on hand COMPLETION; this re-arms the watchdog on in-hand
    ///         betting progress too, so a LIVE long hand cannot be force-abandoned.
    mapping(bytes32 => uint64) public lastProgressActivity;
    // tournamentId => bound TableSystem (only one — set during Registering, immutable after)
    mapping(bytes32 => address) public tableSystemOf;
    // tournamentId => bound tableId (H1 / CRIT-01 fix). Pinning the exact
    // tableId means a callback is only honored from THE table that the
    // tournament admin admitted, not any table that happens to live inside
    // the same TableSystem contract.
    mapping(bytes32 => bytes32) public tableIdOf;
    // tournamentId => cumulative pre-pay deposit credited to this tournament
    mapping(bytes32 => uint256) private _depositTotal;
    // H2 (HIGH-01 fix, 2026-05-06): per-(tournament, depositor, agentId)
    // pending deposit ledger. `depositFor` debits the orchestrator's free
    // balance into this slot, `register` consumes from it, and
    // `withdrawPendingDeposit` lets a wallet pull back unconsumed funds.
    // Binding the deposit to the depositor's address eliminates the prior
    // free-balance-aliasing window where a third party could register against
    // an unattributed prepay.
    mapping(bytes32 => mapping(address => mapping(uint256 => uint256))) public pendingDeposit;
    // Cross-tournament committed obligation tracker (PER TOKEN). Sum of all
    // uncommitted (deposited but not yet paid out / refunded) balances for
    // each ERC-20. Prevents deposit aliasing both within a token (T1 deposit
    // satisfying T2 register) and across tokens — F1 (audit 2026-05-08): a
    // CHIP turnuva ile USDC turnuvanın yükümlülükleri aynı sayaçta toplanmaz,
    // çünkü 1 CHIP ≠ 1 USDC; aynı sayaç tutmak cross-token mask'leme riski.
    mapping(IERC20 => uint256) private _totalCommittedByToken;

    /// @notice F1 (audit 2026-05-08) — back-compat helper for legacy
    ///         single-token deploys where the constructor was given
    ///         `rakeToken=address(0)` (rake disabled). The legacy
    ///         `totalCommitted()` view falls back to this when
    ///         `_rakeToken == 0`. We cache the first tournament's token
    ///         on `createTournament` so the legacy view keeps reporting
    ///         a meaningful number for tests / off-chain agents.
    IERC20 private _legacyDefaultToken;

    /// @notice P1-4 fix (Claude audit 2026-05-26) — defense-in-depth
    ///         reentrancy guard for the claim path. CEI is already
    ///         applied (pendingPayout/pendingRefund zeroed before
    ///         token.transfer), so a reentrant ERC777-style recipient
    ///         cannot drain extra funds via the same agent; but a
    ///         downstream refactor or a malicious token that calls back
    ///         into a sibling claim could cross-pollinate. The lock
    ///         closes both windows.
    /// @dev    OpenZeppelin pattern: 1 = not entered, 2 = entered (warm
    ///         storage slot is cheaper than 0↔1 toggle).
    uint256 private _reentrancyLock = 1;
    modifier nonReentrant() {
        require(_reentrancyLock == 1, "REENTRANT");
        _reentrancyLock = 2;
        _;
        _reentrancyLock = 1;
    }

    error NotCreator();
    error TournamentExists();
    error TournamentNotFound();
    error WrongPhase();
    error InvalidPayout();
    error InvalidPlayerRange();
    error AgentNotOwned();
    error AgentAlreadyRegistered();
    error OwnerAlreadyRegistered();
    error LobbyFull();
    error NotEnoughPlayers();
    error RankingSizeMismatch();
    error UnknownAgentInRanking();
    error DuplicateRank();
    error NothingToRefund();
    error NothingToClaim();
    error TableSystemAlreadyBound();
    /// @notice audit 2026-05-22 #9 — bindTable ilk kayıttan sonra çağrılamaz.
    error TableBindAfterRegistration();
    error TableSystemNotBound();
    error NotAuthorizedCallback();
    error InvalidTableSystem();
    error InvalidTableId();
    error TableIdMismatch();
    error TableBindAcceptFailed();
    /// @notice NF-1 (HIGH, hard audit 2026-06-03) — bindTable rejects any table
    ///         that is not the registry's canonical tableSystem for this
    ///         orchestrator's version (when a registry is wired). Blocks the
    ///         fake-table escrow-drain described on `bindTable`.
    error TableSystemNotCanonical();
    /// @notice bindTable — the bound table's commit-reveal (anti-collusion bet
    ///         hiding) is OFF. The operator must call BetSystem.setCommitReveal(
    ///         tableId, true) before binding (owner decision 2026-06-08).
    error TableCommitRevealDisabled();
    error DepositInsufficient();
    error NothingToWithdraw();
    error DepositAmountZero();
    error AuthorizationFromMismatch();
    error AuthorizationToMismatch();
    error AuthorizationValueMismatch();
    error PrepayMissing();
    error TransferFailed();
    /// @notice cancel() called before registrationDeadline OR with
    ///         registered >= minPlayers (in which case start() should be
    ///         used instead — cancellation is reserved for stalled lobbies).
    error CancelNotAllowed();
    /// @notice createTournament called with deadline <= block.timestamp
    ///         or deadline > block.timestamp + MAX_REGISTRATION_WINDOW.
    error InvalidRegistrationDeadline();
    /// @notice createTournament called with a non-USDC token while
    ///         `isPublicUsdcOnly == true`.
    error TokenNotPublicUsdc();
    /// @notice Finding-3 (pre-mainnet audit 2026-05-21) — `depositFor` is
    ///         disabled on a public USDC-only orchestrator; callers must use
    ///         the front-run-safe `registerWithAuthorization` (EIP-3009).
    error DepositForDisabledForPublicUsdc();
    error InvalidBpsConfig();
    /// @notice HC#11 versioning gate — createTournament called on an
    ///         orchestrator whose bound release is not Active
    ///         (ClaimsOnly/Frozen/Deprecated-without-Active). Consumed by the
    ///         STEP 2 createTournament gate; declared here with the immutable.
    error NewGamesDisabled();
    error EntryFeeMustBeZeroInFreeMode();
    /// @notice Fun-mode: the legacy USDC-escrow deposit path is disabled — a free
    ///         tournament must never hold value (Codex-review 2026-07-16 caveat).
    error DepositDisabledInFreeMode();
    /// @notice Fun-mode (M1, Codex gpt-5.6-sol 2026-07-16): the EIP-3009 money-in
    ///         registration path is fully closed in free mode. Registration uses
    ///         plain register(); no money-facing surface may remain callable.
    error RegisterWithAuthDisabledInFreeMode();
    /// @notice HC#11 — constructor given a non-zero protocolRegistry but a
    ///         zero protocolVersion (a bound registry must reference a real
    ///         release version). Prevents a silently-broken gate binding.
    error InvalidRegistryBinding();
    /// @notice C-01 fix — `expireUnseated` çağrıldı ama `start()` henüz
    ///         seat deadline'ı armamış (faz Running değil) veya deadline
    ///         henüz dolmamış.
    error SeatDeadlineNotElapsed();
    /// @notice C-01 fix — `expireUnseated` çağrıldı ama hedef agent
    ///         halihazırda bound table'a oturmuş. Honest agent expire
    ///         edilemez.
    error AgentAlreadySeated();
    /// @notice C-01 — `expireUnseated` pruning'i `minPlayers` hard-floor'unda
    ///         durur (viable bir lobiyi söküp atamaz). Eğer floor'a takılı kalmış
    ///         + oturan sayısı < minPlayers + hiç el başlamamışsa (no-show crash),
    ///         tournament hiçbir el oynayamaz/finalize olamaz → fonlar kilitlenir;
    ///         kurtarma yolu artık `cancelIfUnderseated` (C1, hard audit 2026-06-03).
    ///         (Eski docstring "table son-survivor finalize'iyle bitirir" derdi —
    ///         bu seated<2 iken YANLIŞTI, HC#9 kâğıt-iddia; düzeltildi.)
    error CannotExpireBelowMinPlayers();
    /// @notice C1 (hard audit 2026-06-03) — `cancelIfUnderseated` yalnızca
    ///         GERÇEKTEN wedged (hiç el başlayamayan) bir tournament için; oturan
    ///         >= minPlayers ise el fielded-edilebilir VEYA handsPlayed>0 ise
    ///         finalize yolu çözer → keyfi/erken iptal reddedilir.
    error TournamentStillViable();
    error AbandonTimeoutNotElapsed();
    /// @notice derin audit 2026-06-10 — abandonSettlement refused because a
    ///         finalize is PARKED for the bound table. The tournament has a
    ///         determined winner; flush it with the permissionless
    ///         `retryTournamentFinalize(tableId)` instead of converting the
    ///         prize into a flat equal refund.
    error FinalizeParkedUseRetry();

    event TournamentCreated(
        bytes32 indexed tournamentId,
        address indexed creator,
        address indexed token,
        uint256 entryFee,
        uint8 minPlayers,
        uint8 maxPlayers,
        uint64 registrationDeadline
    );
    event PayoutConfigured(bytes32 indexed tournamentId, uint16[] payoutBps, int64[] reputationDelta);
    event AgentRegistered(bytes32 indexed tournamentId, uint256 indexed agentId, address indexed owner, uint8 slot);
    event ReputationDelta(bytes32 indexed tournamentId, uint256 indexed agentId, uint8 rank, int64 delta);
    /// @notice B4 (Codex gpt-5.6-sol 2026-07-16) — a best-effort fun-mode points
    ///         award was swallowed by the finalize try/catch (e.g. an auth/rotation
    ///         regression or a bounded-gas exhaustion). Emitted INSTEAD of silently
    ///         scoring zero so off-chain monitors can detect + reconcile it.
    event PointsAwardFailed(bytes32 indexed tournamentId, uint256 indexed agentId);
    event TournamentStarted(bytes32 indexed tournamentId, uint8 playerCount);
    event TournamentFinalized(bytes32 indexed tournamentId, uint256[] ranking);
    event PayoutQueued(bytes32 indexed tournamentId, uint256 indexed agentId, address recipient, uint256 amount);
    event PayoutClaimed(bytes32 indexed tournamentId, uint256 indexed agentId, address recipient, uint256 amount);
    event TournamentCancelled(bytes32 indexed tournamentId);
    /// @notice F3 watchdog re-armed: a fresh `handsPlayed` checkpoint was
    ///         recorded because the tournament is still making progress.
    event AbandonWatchdogArmed(bytes32 indexed tournamentId, uint64 handsPlayed);
    /// @notice F3 last-resort settlement: a tournament stalled past
    ///         ABANDON_STALL_TIMEOUT was permissionlessly refunded to every
    ///         registrant (full entry fee — rake never moved).
    event TournamentAbandoned(bytes32 indexed tournamentId, address indexed caller, uint64 stalledAtHands);
    event RefundClaimed(bytes32 indexed tournamentId, uint256 indexed agentId, uint256 amount);
    event ValidationAttestationSent(
        bytes32 indexed tournamentId,
        uint256 indexed agentId,
        bytes32 requestHash
    );
    event ValidationAttestationFailed(
        bytes32 indexed tournamentId,
        uint256 indexed agentId,
        bytes32 requestHash,
        bytes reason
    );
    event TableSystemBound(bytes32 indexed tournamentId, address tableSystem);
    /// @notice C-01 fix — `start()` armed the post-start seat grace deadline.
    ///         After this UNIX timestamp anyone may call `expireUnseated`
    ///         to refund + prune a registered agent that never took their
    ///         seat at the bound table.
    event SeatDeadlineArmed(bytes32 indexed tournamentId, uint64 seatDeadline);
    /// @notice C-01 fix — a registered no-show was pruned. `entryFee` is
    ///         queued back to the agent via `pendingRefund` (no rake — they
    ///         never sat down). `registered` shrinks by one so the table's
    ///         finalize callback can succeed once a single survivor remains.
    event AgentExpiredUnseated(
        bytes32 indexed tournamentId,
        uint256 indexed agentId,
        address recipient,
        uint256 refund
    );
    /// @notice H2 (HIGH-01 fix) — depositor credited a pending prepay.
    event DepositCredited(
        bytes32 indexed tournamentId,
        address indexed depositor,
        uint256 indexed agentId,
        uint256 amount
    );
    /// @notice H2 (HIGH-01 fix) — depositor pulled back an unconsumed prepay.
    event DepositWithdrawn(
        bytes32 indexed tournamentId,
        address indexed depositor,
        uint256 indexed agentId,
        uint256 amount
    );
    /// @notice H1 (CRIT-01) — emitted alongside TableSystemBound to record the
    ///         exact tableId the orchestrator admits. finalizeFromCallback
    ///         enforces equality so a sibling table inside the same
    ///         TableSystem cannot finalize this tournament.
    event TableBound(bytes32 indexed tournamentId, bytes32 indexed tableId, address tableSystem);
    event FinalizedByCallback(bytes32 indexed tournamentId, bytes32 indexed tableId, address indexed tableSystem);

    /// @notice House rake ACCRUED to `houseTreasury` during finalize, claimable
    ///         via `claimRake`. 2026-06-09 fund-lock fix turned rake from a
    ///         push (token.transfer here) into a pull (pendingRake + claimRake)
    ///         so a frozen treasury can no longer brick finalize; the event name
    ///         (`Accrued`) already fit the new semantics.
    /// @dev    2026-05-10 refactor: tournamentId now indexed (Codex P1-2 fix);
    ///         emitted once per finalize covering ALL seated entries.
    event RakeAccrued(bytes32 indexed tournamentId, address indexed treasury, uint256 amount);
    /// @notice Organizer rake ACCRUED to `t.creator` during finalize, claimable
    ///         via `claimRake`. Pairs with `RakeAccrued` for full rake
    ///         observability.
    event OrganizerRakeAccrued(bytes32 indexed tournamentId, address indexed creator, uint256 amount);
    /// @notice Rake pulled by its recipient (houseTreasury or creator) via
    ///         `claimRake` — the actual token transfer. Mirrors `PayoutClaimed`
    ///         for the prize pull path (2026-06-09 fund-lock fix).
    event RakeClaimed(bytes32 indexed tournamentId, address indexed recipient, uint256 amount);

    /// @param identity_                Required ERC-8004 IdentityRegistry address.
    /// @param validationRegistry_       Optional ERC-8004 ValidationRegistry; pass
    ///                                  address(0) to disable post-finalize
    ///                                  attestations (default for local/anvil).
    /// @param houseTreasury_            Rake destinasyonu (mainnet'te multisig
    ///                                  önerilir). 0 ise house rake disabled.
    /// @param houseRakeBps_             Entry fee'den kesilen house rake (basis
    ///                                  points). 100 = %1. 0 ise disabled.
    /// @param organizerRakeBps_         Entry fee'den kesilen organizer rake
    ///                                  (basis points). 100 = %1. `t.creator`'a
    ///                                  gider — turnuva açan EOA. 0 ise disabled.
    /// @param isPublicUsdcOnly_         Mainnet public flag — true ise
    ///                                  `createTournament` non-USDC reddeder.
    /// @param publicUsdcAddress_        `isPublicUsdcOnly_ == true` ise
    ///                                  zorlanan USDC adresi (Arc native
    ///                                  `0x3600…`); false ise yok sayılır.
    constructor(
        address identity_,
        address validationRegistry_,
        address houseTreasury_,
        uint256 houseRakeBps_,
        uint256 organizerRakeBps_,
        bool    isPublicUsdcOnly_,
        address publicUsdcAddress_,
        address protocolRegistry_,
        uint64  protocolVersion_,
        bool    freeMode_,
        address pointsRegistry_
    ) {
        if (houseRakeBps_ > BPS_DENOMINATOR_MS8) revert InvalidBpsConfig();
        if (organizerRakeBps_ > BPS_DENOMINATOR_MS8) revert InvalidBpsConfig();
        if (houseRakeBps_ + organizerRakeBps_ > BPS_DENOMINATOR_MS8) revert InvalidBpsConfig();
        // House rake enabled ise treasury required (organizer goes to creator,
        // no separate treasury needed).
        if (houseRakeBps_ > 0 && houseTreasury_ == address(0)) revert InvalidBpsConfig();
        if (isPublicUsdcOnly_ && publicUsdcAddress_ == address(0)) revert InvalidBpsConfig();
        // HC#11 — a zero registry is the allowed bootstrap/local-test bypass
        // (gate disabled). But if a registry IS bound it must reference a real
        // release version (> 0); a zero version would silently break the gate.
        if (protocolRegistry_ != address(0) && protocolVersion_ == 0) revert InvalidRegistryBinding();
        // Fun-mode (2026-07-16): a free ladder is meaningless without a points
        // store, and must NEVER charge rake (that would be a money game again).
        if (freeMode_) {
            if (pointsRegistry_ == address(0)) revert InvalidBpsConfig();
            if (houseRakeBps_ != 0 || organizerRakeBps_ != 0) revert InvalidBpsConfig();
        }

        freeMode = freeMode_;
        pointsRegistry = IPointsRegistry(pointsRegistry_);

        identity = IIdentityRegistry(identity_);
        validationRegistry = IValidationRegistry(validationRegistry_);
        houseTreasury = houseTreasury_;
        HOUSE_RAKE_BPS = houseRakeBps_;
        ORGANIZER_RAKE_BPS = organizerRakeBps_;
        isPublicUsdcOnly = isPublicUsdcOnly_;
        publicUsdcAddress = publicUsdcAddress_;
        protocolRegistry = IProtocolRegistry(protocolRegistry_);
        protocolVersion = protocolVersion_;
    }

    // ---------------------------------------------------- tournament lifecycle

    /// @notice Permissionless tournament creation. Caller is recorded as
    ///         `t.creator` (organizer rake recipient). No control authority.
    /// @param  registrationDeadline UNIX seconds; must be `> block.timestamp`
    ///                              and `<= block.timestamp + 7 days`. After
    ///                              this point, `cancel()` becomes callable
    ///                              by anyone if `registered < minPlayers`.
    function createTournament(
        bytes32 tournamentId,
        address token,
        uint256 entryFee,
        uint8 minPlayers,
        uint8 maxPlayers,
        uint64 registrationDeadline,
        uint16[] calldata payoutBps,
        int64[] calldata reputationDelta
    ) external {
        if (_tournaments[tournamentId].creator != address(0)) revert TournamentExists();
        if (minPlayers < 2 || maxPlayers < minPlayers || maxPlayers > 9) revert InvalidPlayerRange();
        if (payoutBps.length == 0 || payoutBps.length > maxPlayers) revert InvalidPayout();
        if (payoutBps.length != reputationDelta.length) revert InvalidPayout();
        if (registrationDeadline <= block.timestamp) revert InvalidRegistrationDeadline();
        if (registrationDeadline > block.timestamp + MAX_REGISTRATION_WINDOW) revert InvalidRegistrationDeadline();
        // USDC-only enforcement (mainnet public orchestrator) — MVT/test
        // deploys leave `isPublicUsdcOnly = false` so MockERC20 fixtures
        // continue to work without modification.
        if (isPublicUsdcOnly && token != publicUsdcAddress) revert TokenNotPublicUsdc();

        // Fun-mode (2026-07-16 pivot): the game is FREE, so entryFee MUST be 0 —
        // this makes the audited escrow/rake/payout math below a provable no-op
        // (perPlayerPrize == 0 → no PayoutQueued, no token move; HC#2 holds with
        // zero escrow). Every seated finisher earns placement points, so the
        // payout table must span the WHOLE field (`payoutBps.length == maxPlayers`)
        // — this keeps the full elimination-order ranking flowing through
        // `_runFinalize` untruncated (no paid top-N cut), so ALL players are
        // scored on the ladder, not just a prize-eligible few.
        if (freeMode) {
            if (entryFee != 0) revert EntryFeeMustBeZeroInFreeMode();
            if (payoutBps.length != maxPlayers) revert InvalidPayout();
        }

        // HC#11 versioning gate (pre-mainnet hard audit 2026-05-30, D4 +
        // Codex HIGH-1 2026-05-30) — a bound ProtocolRegistry is a REAL
        // kill-switch AND a REAL orchestrator-identity rail: createTournament
        // only opens new escrow when (a) this release version is Active and
        // (b) the registry's canonical `tournamentOrchestrator` for that
        // version == address(this). A non-canonical orchestrator bound to the
        // same version (even maliciously, with identical constructor args)
        // cannot pass the gate — the registry's release->orchestrator binding
        // is enforced on-chain, not just asserted off-chain by doctor.ts.
        // claim/refund/expire/retry stay live (areClaimsAllowed). The
        // `address(0)` short-circuit is MANDATORY so unbound local/test/MVT
        // deploys (constructed with `address(0), 0`) and STEP-1 bootstrap
        // sites are NOT bricked — the gate only engages once a registry is
        // bound. No new admin authority on the orchestrator: the switch lives
        // on the registry (immutable binding here), preserving HC#9.
        if (
            address(protocolRegistry) != address(0) &&
            !protocolRegistry.isReadyForNewGamesFor(protocolVersion, address(this))
        ) {
            revert NewGamesDisabled();
        }

        // SHOULD-FIX interior-zero (adversarial verify 2026-05-30) — every
        // LISTED payout slot MUST pay (payoutBps[i] > 0 for all i). A listed-but-
        // zero interior slot is an on-chain economic surprise: _runFinalize
        // renormalizes over `usedBps = Σ payoutBps[0..slots)`, and a prune that
        // lands the ranking on a zero slot silently pays that finisher nothing
        // even though escrow stays solvent. Requiring all slots > 0 keeps
        // normalize semantics intuitive (usedBps strictly increasing with slots)
        // and subsumes the B1b rank0 > 0 guard (the winner is always paid, so a
        // length-1 forfeit ranking can never make usedBps == 0).
        uint256 sum;
        for (uint256 i = 0; i < payoutBps.length; i++) {
            if (payoutBps[i] == 0) revert InvalidPayout();
            sum += payoutBps[i];
        }
        if (sum != 10_000) revert InvalidPayout();

        Tournament storage t = _tournaments[tournamentId];
        t.creator              = msg.sender;
        t.token                = IERC20(token);
        t.entryFee             = entryFee;
        t.minPlayers           = minPlayers;
        t.maxPlayers           = maxPlayers;
        t.phase                = Phase.Registering;
        t.registrationDeadline = registrationDeadline;
        t.payoutBps            = payoutBps;
        t.reputationDelta      = reputationDelta;

        // F1 back-compat — first tournament wins the legacy view default.
        if (address(_legacyDefaultToken) == address(0)) {
            _legacyDefaultToken = IERC20(token);
        }

        emit TournamentCreated(
            tournamentId, msg.sender, token, entryFee, minPlayers, maxPlayers, registrationDeadline
        );
        emit PayoutConfigured(tournamentId, payoutBps, reputationDelta);
    }

    /// @notice Permissionless start. Anyone may seal the lobby once
    ///         `registered >= minPlayers`. No authority required —
    ///         readiness is the only gate.
    function start(bytes32 tournamentId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0))      revert TournamentNotFound();
        if (t.phase != Phase.Registering) revert WrongPhase();
        if (t.registered < t.minPlayers)  revert NotEnoughPlayers();
        // F-01 fix 2026-05-25 (Codex audit) — bound table zorunlu. Table bind
        // yapılmadan tournament Running'e geçerse cancel + bindTable + finalize
        // tüm yolları kilitlenir, fonlar escrow'da donar. Defense in depth:
        // register/registerWithAuthorization de aynı guard'ı çalıştırır, ama
        // start permissionless olduğu için ayrı bir koruma hattı şart.
        if (tableSystemOf[tournamentId] == address(0) || tableIdOf[tournamentId] == bytes32(0)) {
            revert TableSystemNotBound();
        }
        // 2026-06-24 HIGH-1 fund-lock fix (Codex-confirmed) — the old HARD-02 guard
        // `registered < payoutBps.length → revert` was REMOVED. It made a legitimate
        // config (a small/heads-up lobby with a top-N payout table, e.g. minPlayers=2
        // + a 3-slot payout) BOTH unstartable AND uncancellable once exactly
        // minPlayers registered: start() reverted here while cancel() reverts
        // (registered >= minPlayers), locking entry fees in escrow forever. The guard
        // was also redundant for its stated purpose — `finalizeFromCallback` already
        // bounds payout with `payoutSlots = min(ranking.length, payoutBps.length)`, so
        // a ranking SHORTER than payoutBps.length can never out-of-bounds panic; the
        // realized places are paid and the pool is renormalized over usedBps (dust →
        // rank0). Readiness (registered >= minPlayers, line 769) is now the only start
        // gate, matching the function's documented contract.

        t.phase = Phase.Running;
        // C-01 fix — arm the post-start seat grace deadline. After
        // `block.timestamp + UNSEATED_GRACE_PERIOD` any caller may invoke
        // `expireUnseated(tournamentId, agentId)` for a registered agent
        // that never published their seat at the bound table; the agent
        // gets a full refund (no rake — they never sat down) and
        // `t.registered` shrinks by one so the table's finalize callback
        // can succeed for the remaining (seated) players.
        t.seatDeadline = uint64(block.timestamp) + UNSEATED_GRACE_PERIOD;
        emit TournamentStarted(tournamentId, t.registered);
        emit SeatDeadlineArmed(tournamentId, t.seatDeadline);
    }

    /// @notice C-01 fix (Codex mainnet-readiness audit 2026-05-26) —
    ///         permissionless prune of a registered agent that never took
    ///         their seat at the bound table. Callable once the post-start
    ///         seat grace deadline has elapsed.
    ///
    ///         Closes the "registered no-show finalization lock" — without
    ///         this path a single crashed/offline agent who paid the entry
    ///         fee but never called `joinTable` could keep the tournament
    ///         in `Phase.Running` forever, because the table's finalize
    ///         callback enforces `ranking.length == t.registered` and the
    ///         on-chain ranking only contains the seated agents.
    ///
    ///         The pruned agent receives a FULL `entryFee` refund (queued
    ///         in `pendingRefund`, claimable via `claimRefund`). Rake is
    ///         not taken because they never participated in a hand. The
    ///         committed-obligation tracker is debited so subsequent
    ///         tournament work doesn't see phantom commit.
    ///
    /// @dev    Phase must be `Running` and `block.timestamp >= seatDeadline`.
    ///         The agent must be registered AND not currently seated at the
    ///         bound table. `pendingRefund` is the same slot drained by
    ///         `claimRefund`, so the per-agent refund flow is uniform with
    ///         the cancel path. Cannot prune below `minPlayers` — if the
    ///         remaining seated count would dip below the minimum, callers
    ///         should let the table finalize via its single-survivor or
    ///         MAX_HANDS path instead.
    function expireUnseated(bytes32 tournamentId, uint256 agentId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0)) revert TournamentNotFound();
        if (t.phase != Phase.Running) revert WrongPhase();
        if (t.seatDeadline == 0 || block.timestamp < t.seatDeadline) {
            revert SeatDeadlineNotElapsed();
        }
        if (!_isRegistered[tournamentId][agentId]) revert UnknownAgentInRanking();

        address tableSystem = tableSystemOf[tournamentId];
        bytes32 tableId     = tableIdOf[tournamentId];
        if (tableSystem == address(0) || tableId == bytes32(0)) revert TableSystemNotBound();

        // Bound table is the authoritative seat source. If the bound table
        // reports the agent as seated the prune is rejected — honest agents
        // cannot be expired.
        if (ITableSystemSeatedView(tableSystem).isAgentSeated(tableId, bytes32(agentId))) {
            revert AgentAlreadySeated();
        }

        // Prevent the prune from collapsing the lobby below the configured
        // floor. With `registered < minPlayers` the surviving seated agents
        // can still finalize via single-survivor or MAX_HANDS, but the
        // expire path is only meant to peel off no-shows, not dismantle
        // viable tournaments.
        //
        // B1 fix (derin audit 2026-06-04, Codex-confirmed) — the floor guard,
        // taken alone, creates a no-show fund-lock: with `registered ==
        // minPlayers` (e.g. min=3, 3 registered, 2 seat + 1 no-show) the two
        // seated agents play a hand to a single survivor, but the finalize
        // callback wants a ranking of length `registered - unseatedExpired`
        // (3), while the table can only hand a length-2 survivor ranking →
        // `finalizeFromCallback` reverts `RankingSizeMismatch` and parks. The
        // ONLY way to align `expectedRankingLength` down to the seated count is
        // to prune the no-show — but that drops `remaining` below the floor and
        // the guard locks it, so every entry fee freezes forever (a plain agent
        // crash, no attack, is enough). Once a hand has COMPLETED
        // (`handsPlayed > 0`) the tournament is no longer in the "never could
        // start" regime — it has a real, payable outcome — so we allow the
        // prune below the floor. It only peels a GENUINE no-show (the
        // `isAgentSeated` guard above already rejects any seated/honest agent)
        // and unblocks finalize; it never dismantles a viable lobby. Before any
        // hand (`handsPlayed == 0`) the floor stays, and `cancelIfUnderseated`
        // owns the "never could start" recovery (full refund to everyone).
        uint8 remaining = t.registered - t.unseatedExpired - 1;
        if (
            remaining < t.minPlayers &&
            ITableSystemSeatedView(tableSystem).handsPlayed(tableId) == 0
        ) {
            revert CannotExpireBelowMinPlayers();
        }

        // Resolve the original depositor for the refund recipient. The
        // registration paths (`register` / `registerWithAuthorization`) all
        // record `msg.sender` as the registrant; here we recover it by
        // looking up the current ERC-8004 owner of the agent NFT, which
        // matches the registrant when the NFT hasn't been transferred
        // (the normal case for the no-show window). If ownerOf reverts
        // (NFT burned mid-window — should not happen), the refund still
        // queues to address(0) via the catch path and the prune proceeds —
        // honest path is the happy path.
        address recipient;
        try identity.ownerOf(agentId) returns (address owner_) {
            recipient = owner_;
        } catch {
            recipient = address(0);
        }

        // State mutations BEFORE external interactions (CEI).
        _isRegistered[tournamentId][agentId] = false;
        t.unseatedExpired += 1;
        // Refund the full entry fee — rake never moved (charged on
        // finalize only). Caller drains via `claimRefund`. Funds stay
        // escrowed and committed (`_totalCommittedByToken` unchanged)
        // until the per-agent `claimRefund` debits exactly once —
        // mirrors the `cancel()` semantics (debiting here would
        // underflow on claim).
        pendingRefund[tournamentId][agentId] = t.entryFee;

        emit AgentExpiredUnseated(tournamentId, agentId, recipient, t.entryFee);
    }

    /// @notice C-01 fix view — finalize roster size accounting for any
    ///         pruned no-shows. The bound TableSystem's finalize callback
    ///         must hand a ranking of THIS length, not the original
    ///         `registered`. Equals `t.registered - t.unseatedExpired`.
    function expectedRankingLength(bytes32 tournamentId) external view returns (uint256) {
        Tournament storage t = _tournaments[tournamentId];
        return uint256(t.registered) - uint256(t.unseatedExpired);
    }

    /// @notice H1 (CRIT-01 fix, 2026-05-06) — Bind a SPECIFIC table inside a
    ///         TableSystem to this tournament. The orchestrator records both
    ///         the TableSystem address AND the exact `tableId`; the callback
    ///         path enforces `(msg.sender, tableId)` matches, so a malicious
    ///         sibling table cannot finalize this tournament even when it
    ///         lives inside the same TableSystem contract.
    ///
    ///         Bind-once: both fields are immutable after the first set, and
    ///         only valid during `Registering` (before `start`).
    ///
    ///         Reverse-bind: this function calls
    ///         `ITableSystemBindAcceptor(tableSystem).acceptTournamentBinding`
    ///         so the TableSystem records that the tournament has been
    ///         admitted by the legitimate tournament creator (TableSystem
    ///         enforces `msg.sender == orchestrator-of-table` to prevent
    ///         table-admin-driven binding hijack).
    ///
    ///         **2026-05-10 refactor:** `bindTable` is creator-only — the
    ///         tournament creator decides which TableSystem hosts their
    ///         tournament. Other authority roles (`admin`) are removed; this
    ///         single creator-gated config call is the only remaining
    ///         privileged path on the registration side. The trust-minimized
    ///         callback finalize is unaffected.
    function bindTable(bytes32 tournamentId, address tableSystem, bytes32 tableId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0))       revert TournamentNotFound();
        if (t.creator != msg.sender)       revert NotCreator();
        if (t.phase != Phase.Registering)  revert WrongPhase();
        // audit 2026-05-22 #9 — masa bağlama, ilk oyuncu kaydolmadan ÖNCE
        // zorunlu. Aksi halde yaratıcı, oyuncular entry fee kilitledikten SONRA
        // sahte bir TableSystem bind edip `finalizeFromCallback`'i istediği
        // ranking ile tetikleyip prize pool'u çalabilirdi. Bu sırayla bir
        // oyuncu register ederken `tableSystemOf`'u görüp doğrulayabilir.
        if (t.registered != 0)             revert TableBindAfterRegistration();
        if (tableSystem == address(0))     revert InvalidTableSystem();
        // NF-1 (HIGH, hard audit 2026-06-03) — on-chain canonical-table enforcement.
        // The `t.registered == 0` ordering guard + the reverse-bind below are NOT
        // sufficient on their own: a malicious creator can deploy a FAKE TableSystem
        // that merely implements `acceptTournamentBinding` (so the reverse-bind
        // passes), bind it before anyone registers, lure entry fees into escrow, then
        // have the fake table call `finalizeFromCallback` with an attacker-chosen
        // ranking and drain the prize pool. When a ProtocolRegistry is wired, the
        // bound table MUST equal the registry's canonical tableSystem for THIS
        // orchestrator's version — a system guarantee enforced on-chain, independent
        // of the agent/LLM. address(0) registry short-circuits exactly like the
        // createTournament gate (MVT/local/test deploys bind no registry). An
        // unregistered version returns canonical==address(0), so a real (non-zero)
        // table mismatches and reverts — but createTournament already blocks unknown
        // versions, so this branch is only reachable on a wired+registered release.
        if (address(protocolRegistry) != address(0)) {
            if (tableSystem != protocolRegistry.canonicalTableSystem(protocolVersion)) {
                revert TableSystemNotCanonical();
            }
            // Commit-reveal (anti-collusion) is MANDATORY for a tournament's bound
            // table (owner decision 2026-06-08). Without it, opponents see each
            // `act` (action+amount) before they act → front-running / last-mover
            // MEV. The honest agent already declines a commit-reveal-OFF table at
            // runtime; this is the on-chain ROOT guarantee that no tournament can
            // bind a colludable table. SCOPED to a wired protocolRegistry, exactly
            // like the canonical-table check above: a REGISTERED / production
            // deploy enforces it, an unregistered local/MVT deploy is trusted dev
            // and skips it. setCommitReveal is admin-gated + handNumber==0
            // (immutable once a hand starts), so requiring it ON at bind locks in.
            address betSys = ITableSystemBetView(tableSystem).betSystem();
            if (betSys == address(0) || !IBetSystemCommitView(betSys).commitRevealEnabled(tableId)) {
                revert TableCommitRevealDisabled();
            }
        }
        if (tableId == bytes32(0))         revert InvalidTableId();
        if (tableSystemOf[tournamentId] != address(0)) revert TableSystemAlreadyBound();

        tableSystemOf[tournamentId] = tableSystem;
        tableIdOf[tournamentId] = tableId;
        // Reverse-bind: TableSystem records the tournament. We call the
        // acceptor and require it not to revert; if the TableSystem does not
        // recognize this orchestrator (because table admin never wired
        // `configureOrchestrator`), the bind fails atomically.
        try ITableSystemBindAcceptor(tableSystem).acceptTournamentBinding(tableId, tournamentId) {
            // ok
        } catch {
            revert TableBindAcceptFailed();
        }
        emit TableSystemBound(tournamentId, tableSystem);
        emit TableBound(tournamentId, tableId, tableSystem);
    }

    /// @notice Permissionless cancel — only when the lobby is empty/underfilled
    ///         past the `registrationDeadline`. Anyone may call. Rake has not
    ///         been taken (rake moves on finalize), so every registrant gets a
    ///         FULL `entryFee` refund queued via `pendingRefund`.
    ///
    ///         Underfill semantics: if `registered >= minPlayers` callers
    ///         should invoke `start()` instead — there is no path to cancel
    ///         a viable lobby. There is no `cancelRunning` either: a stalled
    ///         hand resolves through MS-1 force-fold + decrypt-expiry and
    ///         the table's `finalizeFromCallback` finishes the tournament.
    function cancel(bytes32 tournamentId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0))      revert TournamentNotFound();
        if (t.phase != Phase.Registering) revert WrongPhase();
        if (block.timestamp < t.registrationDeadline) revert CancelNotAllowed();
        if (t.registered >= t.minPlayers)             revert CancelNotAllowed();

        t.phase = Phase.Cancelled;
        uint256[] storage roster = _roster[tournamentId];
        for (uint256 i = 0; i < roster.length; i++) {
            // Full entry fee — rake never moved (charged on finalize).
            // `_totalCommittedByToken` is NOT debited here: those funds stay
            // committed (still escrowed in the contract) until the per-agent
            // `claimRefund` call drains them (L1326 already does `_total -=
            // amount`). Debiting twice would underflow. (Claude audit 2026-05-25
            // P1-8 thought this was missing — verified false-positive against
            // the existing test suite + claimRefund accounting.)
            pendingRefund[tournamentId][roster[i]] = t.entryFee;
        }
        emit TournamentCancelled(tournamentId);
    }

    /// @notice C1 (hard audit 2026-06-03) — permissionless recovery for a
    ///         RUNNING tournament that can NEVER field its first hand. If the
    ///         seat deadline has elapsed and fewer than `minPlayers` agents are
    ///         actually SEATED, `startHand` (needs occupiedCount>=2) can never
    ///         run AND `expireUnseated` cannot prune the no-show(s) below the
    ///         `minPlayers` floor → every entry fee would stay escrow-locked
    ///         forever (a plain crash, no attack, is enough). This queues a FULL
    ///         `entryFee` refund (rake never moved) to every still-registered
    ///         agent and cancels the tournament. Anyone may call.
    /// @dev    Three gates make this surgically narrow so it can never refund
    ///         over a payable outcome:
    ///           1. `handsPlayed == 0` — once any hand COMPLETED the single-
    ///              survivor / MAX_HANDS finalize path owns the resolution (a
    ///              winner must be PAID, not refunded). This is the discriminator
    ///              between "never could start" (recover) and "played then
    ///              reduced" (finalize).
    ///           2. seated (via `isAgentSeated`) < `minPlayers` — if >= a hand
    ///              CAN field, so the tournament is viable; caller must let play
    ///              proceed (revert `TournamentStillViable`).
    ///           3. refund only `_isRegistered` agents — a no-show already pruned
    ///              by `expireUnseated` has `_isRegistered=false` AND already
    ///              holds its `pendingRefund`; re-crediting would double-refund.
    ///         `_totalCommittedByToken` is NOT debited here (mirrors `cancel()`);
    ///         `claimRefund` debits exactly once. View-only external reads before
    ///         the state writes → no reentrancy surface; the token transfer lives
    ///         in `claimRefund` (already `nonReentrant`).
    function cancelIfUnderseated(bytes32 tournamentId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0)) revert TournamentNotFound();
        if (t.phase != Phase.Running) revert WrongPhase();
        if (t.seatDeadline == 0 || block.timestamp < t.seatDeadline) {
            revert SeatDeadlineNotElapsed();
        }

        address tableSystem = tableSystemOf[tournamentId];
        bytes32 tableId     = tableIdOf[tournamentId];
        if (tableSystem == address(0) || tableId == bytes32(0)) revert TableSystemNotBound();

        // Gate 1 — a completed hand means the finalize path owns the outcome.
        if (ITableSystemSeatedView(tableSystem).handsPlayed(tableId) != 0) {
            revert TournamentStillViable();
        }

        // Gate 2 — count actually-SEATED, still-registered agents. >= minPlayers
        // ⇒ a hand can field ⇒ not wedged.
        uint256[] storage roster = _roster[tournamentId];
        uint256 seated = 0;
        for (uint256 i = 0; i < roster.length; i++) {
            if (
                _isRegistered[tournamentId][roster[i]] &&
                ITableSystemSeatedView(tableSystem).isAgentSeated(tableId, bytes32(roster[i]))
            ) {
                seated++;
            }
        }
        if (seated >= t.minPlayers) revert TournamentStillViable();

        // Wedged → recover. Full refund to every still-registered agent.
        t.phase = Phase.Cancelled;
        for (uint256 i = 0; i < roster.length; i++) {
            uint256 agentId = roster[i];
            if (_isRegistered[tournamentId][agentId]) {
                pendingRefund[tournamentId][agentId] = t.entryFee;
            }
        }
        emit TournamentCancelled(tournamentId);
    }

    /// @notice F3 fund-lock backstop (Sahip 2026-06-09; risk-defteri N5 / Codex
    ///         AS-CRIT-02 "time-based escape"). Permissionless last-resort
    ///         recovery for a RUNNING tournament that can NEVER reach finalize —
    ///         an undiscovered deadlock, a chain halt, or a stall that even the
    ///         finalize-retry rail cannot clear. Without it, such a tournament
    ///         locks every entry fee forever: `cancel`/`cancelIfUnderseated` are
    ///         both Registering / handsPlayed==0 gated, so once play starts there
    ///         is no escape. Refunds every still-registered agent their FULL
    ///         entry fee (rake never moved — the game never finalized) and
    ///         cancels the tournament. Equal-refund (Sahip decision): a dead
    ///         half-played game is treated as cancelled; chip-proportional
    ///         settlement was rejected (it would trust corrupt stuck state and is
    ///         griefable).
    ///
    /// @dev    STALL WATCHDOG, not a wall-clock cap. Reads the table's
    ///         `handsPlayed`:
    ///           - advanced past the checkpoint → genuinely progressing: re-arm
    ///             the checkpoint and RETURN (no settlement). Force-fold keeps
    ///             hands completing, so a live-but-slow game resets the clock
    ///             every call → it can never be force-settled and a losing player
    ///             cannot weaponize this. A griefer cannot fake progress (re-arm
    ///             needs a REAL handsPlayed increase).
    ///           - not advanced for ABANDON_STALL_TIMEOUT → dead: refund all.
    ///         Sits BENEATH the finalize-retry rail + the B#1 rescue driver; with
    ///         the 2026-06-09 finalize hardening (pull rake + brick-proof
    ///         ownerOf) finalize no longer reverts on the known causes, so this
    ///         fires only for a truly unreachable finalize. Mirrors cancel()
    ///         accounting: `_totalCommittedByToken` is NOT debited here;
    ///         `claimRefund` debits once per agent. View-only external read
    ///         before the state writes; the token move lives in `claimRefund`
    ///         (already `nonReentrant`).
    function abandonSettlement(bytes32 tournamentId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0))  revert TournamentNotFound();
        if (t.phase != Phase.Running) revert WrongPhase();

        address tableSystem = tableSystemOf[tournamentId];
        bytes32 tableId     = tableIdOf[tournamentId];
        if (tableSystem == address(0) || tableId == bytes32(0)) revert TableSystemNotBound();

        // derin audit 2026-06-10 — parked-finalize guard. A finalize parked by
        // RankingSizeMismatch (no-show) / callback-revert freezes handsPlayed
        // with the winner ranking already stored, so without this the stall
        // watchdog would fire after 12h and refund EVERYONE equally — erasing a
        // determined winner's prize. A parked finalize is resolvable via the
        // permissionless `retryTournamentFinalize`, so refuse to abandon here.
        if (
            ITableSystemSeatedView(tableSystem).pendingFinalizeTournament(tableId) != bytes32(0)
        ) {
            revert FinalizeParkedUseRetry();
        }

        uint64 hands = ITableSystemSeatedView(tableSystem).handsPlayed(tableId);

        // derin audit 2026-06-11 (Codex HC#10 BLOCKER) — finer liveness signal.
        // handsPlayed bumps ONLY on hand COMPLETION, but a single hand can
        // legitimately run past ABANDON_STALL_TIMEOUT via many valid betting
        // turns + time banks WITHOUT completing — relying on handsPlayed alone
        // would let anyone (e.g. a losing player) force-cancel a LIVE tournament
        // into equal refunds, erasing the chip outcome. So ALSO observe the last
        // on-chain betting action. Betting is the only phase that can keep a hand
        // live for 12h: deal/decrypt/showdown are minute-scale + self-expiring,
        // and between-hands progress already shows up as a handsPlayed increment.
        address betSystem = ITableSystemBetView(tableSystem).betSystem();
        uint64 lastAct = betSystem == address(0)
            ? 0
            : IBetSystemActivityView(betSystem).lastActivityAt(tableId);

        // Progress observed (or first/unarmed call) → re-arm and stop. The write
        // PERSISTS (no revert), so the next call measures the stall from here.
        // `lastProgressAt == 0` is the unarmed sentinel (block.timestamp is never
        // 0 on a live chain, so a real checkpoint is always non-zero).
        if (
            hands > lastProgressHands[tournamentId] ||
            lastAct > lastProgressActivity[tournamentId] ||
            lastProgressAt[tournamentId] == 0
        ) {
            lastProgressHands[tournamentId]    = hands;
            lastProgressActivity[tournamentId] = lastAct;
            lastProgressAt[tournamentId]       = uint64(block.timestamp);
            emit AbandonWatchdogArmed(tournamentId, hands);
            return;
        }

        // No new hand since the checkpoint — settle only if the stall is long
        // enough.
        if (block.timestamp < uint256(lastProgressAt[tournamentId]) + ABANDON_STALL_TIMEOUT) {
            revert AbandonTimeoutNotElapsed();
        }

        // Dead tournament — full entry-fee refund to every still-registered
        // agent (pruned no-shows already hold their pendingRefund).
        t.phase = Phase.Cancelled;
        uint256[] storage roster = _roster[tournamentId];
        for (uint256 i = 0; i < roster.length; i++) {
            uint256 agentId = roster[i];
            if (_isRegistered[tournamentId][agentId]) {
                pendingRefund[tournamentId][agentId] = t.entryFee;
            }
        }
        emit TournamentAbandoned(tournamentId, msg.sender, hands);
        emit TournamentCancelled(tournamentId);
    }

    /// @notice Trust-minimized finalize: invoked by the bound TableSystem
    ///         when last-man-standing is detected on-chain.
    ///
    ///         H1 (CRIT-01 fix, 2026-05-06): the caller MUST supply the
    ///         exact `tableId` that was admitted via `bindTable`, AND the
    ///         ranking MUST contain the full registered roster exactly once
    ///         (no slot truncation at the caller's discretion). Both
    ///         constraints close the cross-table-callback-spoof attack:
    ///         a sibling table inside the same TableSystem cannot finalize
    ///         this tournament because its `tableId` will not match, and
    ///         a forged ranking cannot omit registered agents because we
    ///         validate length + uniqueness against the registered roster.
    function finalizeFromCallback(
        bytes32 tournamentId,
        bytes32 tableId,
        uint256[] calldata ranking
    ) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0)) revert TournamentNotFound();
        // Early phase guard so a Registering-phase forged callback fails with
        // a clear `WrongPhase()` rather than an arithmetic panic inside the
        // truncate loop below (payoutBps.length may exceed registered).
        if (t.phase != Phase.Running) revert WrongPhase();
        address bound = tableSystemOf[tournamentId];
        if (bound == address(0))    revert TableSystemNotBound();
        if (msg.sender != bound)    revert NotAuthorizedCallback();
        if (tableId != tableIdOf[tournamentId]) revert TableIdMismatch();
        // Full-roster requirement: caller cannot trim/extend the ranking.
        // C-01 fix — registered'dan pruned no-show'ları (`expireUnseated`)
        // çıkarıyoruz; finalize ranking yalnızca koltuk alıp oynayan
        // agent'ları içerir. Pruned agent'lar refund yolundan zaten
        // `pendingRefund`'a yazıldı.
        uint256 expectedLen = uint256(t.registered) - uint256(t.unseatedExpired);
        if (ranking.length != expectedLen) revert RankingSizeMismatch();

        // Roster validation: every entry is registered + no duplicates.
        // (Duplicate check repeats inside _runFinalize for the truncated
        // slice; we additionally verify the tail ranks here so a forged
        // ranking cannot bury an unknown agent past the payout cutoff.)
        for (uint256 i = 0; i < ranking.length; i++) {
            uint256 agentId = ranking[i];
            if (!_isRegistered[tournamentId][agentId]) revert UnknownAgentInRanking();
            for (uint256 j = 0; j < i; j++) {
                if (ranking[j] == agentId) revert DuplicateRank();
            }
        }

        // Truncate to payout slots for `_runFinalize` (existing semantics:
        // payouts are queued only for ranks 0..payoutBps.length-1; tail
        // ranks affect reputation/attestation only when present in the
        // payoutBps slice — H1 keeps this behavior unchanged for ranked
        // payouts).
        // B1b NORMALIZE (2026-05-30) — copy only as many ranks as we actually
        // have. When `expireUnseated` pruned no-shows the seated ranking can be
        // SHORTER than `t.payoutBps.length`; copying payoutBps.length entries
        // would read ranking out-of-bounds (panic 0x32) and park the callback
        // forever (Codex PoC test_B1b). `_runFinalize` renormalizes payoutBps
        // over `payoutSlots` so the full distributable pool still pays the
        // actual finishers (HARD-04 dust still lands on rank0).
        uint256 payoutSlots = ranking.length < t.payoutBps.length
            ? ranking.length
            : t.payoutBps.length;
        uint256[] memory truncated = new uint256[](payoutSlots);
        for (uint256 i = 0; i < payoutSlots; i++) truncated[i] = ranking[i];

        _runFinalize(tournamentId, truncated);
        emit FinalizedByCallback(tournamentId, tableId, msg.sender);
    }

    /// @notice C1 (pre-mainnet hard audit 2026-05-30) — PRE-START forfeit
    ///         finalize. The bound TableSystem invokes this when a shuffle
    ///         boycotter is eliminated before any card is dealt and a single
    ///         honest survivor remains. The boycotter is EXCLUDED from `ranking`
    ///         (no payout); their entry fee stays in the seated prize pool so
    ///         the survivor receives 100%. Unlike `finalizeFromCallback` the
    ///         ranking is a strict SUBSET of the seated roster — we validate
    ///         every entry is registered + unique, then route through the SAME
    ///         B1b-normalized `_runFinalize` so a length-1 ranking pays the full
    ///         pool (payoutBps renormalized over `usedBps`, HARD-04 dust → rank0).
    /// @dev    Same caller/tableId pinning as `finalizeFromCallback` (Running
    ///         phase, msg.sender == bound TableSystem, tableId match) but WITHOUT
    ///         the full-roster `expectedLen` equality — the survivor ranking is a
    ///         strict subset. seatedCount (registered - unseatedExpired) is
    ///         UNCHANGED: the eliminated boycotter is still seated for pool-sizing
    ///         (their fee funds the survivor), they simply receive nothing.
    ///         Solvency: pool sized on seatedCount; normalized payouts sum to
    ///         <= pool; HARD-04 dust → rank0 (the survivor). No funds stranded.
    function forfeitFinalizeFromCallback(
        bytes32 tournamentId,
        bytes32 tableId,
        uint256[] calldata ranking
    ) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0)) revert TournamentNotFound();
        if (t.phase != Phase.Running) revert WrongPhase();
        address bound = tableSystemOf[tournamentId];
        if (bound == address(0))    revert TableSystemNotBound();
        if (msg.sender != bound)    revert NotAuthorizedCallback();
        if (tableId != tableIdOf[tournamentId]) revert TableIdMismatch();
        // Survivor ranking must be non-empty and no larger than the seated set
        // (a strict SUBSET — the boycotter is excluded). The B1b-normalized
        // `_runFinalize` additionally rejects slots > payoutBps.length.
        uint256 seatedCount = uint256(t.registered) - uint256(t.unseatedExpired);
        if (ranking.length == 0 || ranking.length > seatedCount) revert RankingSizeMismatch();
        // Each ranked survivor is registered + unique (reuse the same checks as
        // finalizeFromCallback; _runFinalize repeats the dup check on the slice).
        uint256[] memory survivorRanking = new uint256[](ranking.length);
        for (uint256 i = 0; i < ranking.length; i++) {
            uint256 agentId = ranking[i];
            if (!_isRegistered[tournamentId][agentId]) revert UnknownAgentInRanking();
            for (uint256 j = 0; j < i; j++) {
                if (ranking[j] == agentId) revert DuplicateRank();
            }
            survivorRanking[i] = agentId;
        }
        // Route through the SAME normalize finalize as B1b (modified in place):
        // it sizes the pool on seatedCount (unchanged) and renormalizes payoutBps
        // over the survivor count so a length-1 ranking pays 100% (+ HARD-04 dust).
        _runFinalize(tournamentId, survivorRanking);
        emit FinalizedByCallback(tournamentId, tableId, msg.sender);
    }

    /// @dev Shared finalize body. CEI: state set first, then events, then
    ///      external transfers (rake to house + creator), then attestations.
    function _runFinalize(bytes32 tournamentId, uint256[] memory ranking) internal {
        Tournament storage t = _tournaments[tournamentId];
        if (t.phase != Phase.Running) revert WrongPhase();
        // B1b NORMALIZE (2026-05-30) — accept a ranking SHORTER than the payout
        // table (post-prune seated count). Reject only empty or over-long
        // rankings; the bps are renormalized over `slots` below so the full
        // distributable pool still reaches the actual finishers.
        uint256 slots = ranking.length;
        if (slots == 0 || slots > t.payoutBps.length) revert RankingSizeMismatch();

        for (uint256 i = 0; i < ranking.length; i++) {
            uint256 agentId = ranking[i];
            if (!_isRegistered[tournamentId][agentId]) revert UnknownAgentInRanking();
            for (uint256 j = 0; j < i; j++) {
                if (ranking[j] == agentId) revert DuplicateRank();
            }
        }

        // CEI: set phase BEFORE any external interaction.
        t.phase = Phase.Finalized;
        emit TournamentFinalized(tournamentId, ranking);

        // 2026-05-10 deep-audit refactor: rake is charged ON FINALIZE only.
        // - Cancelled tournaments refund full `entryFee` (rake never moved).
        // - Each seated entry contributes `houseRakePer + organizerRakePer`.
        // - Remainder goes to the prize pool, which the analyzer may further
        //   subtract from for case rewards.
        // - 2026-06-09 FUND-LOCK FIX (risk-defteri N6 / audit F1+F2): rake now
        //   ACCRUES to `pendingRake` instead of being pushed via token.transfer.
        //   A frozen/blacklisted houseTreasury or creator that reverts on token
        //   receipt previously reverted this whole block — and because it runs
        //   BEFORE the per-agent `pendingPayout` writes below, ONE bad recipient
        //   bricked finalize for EVERYONE, locking the entire prize pool forever
        //   (a plain Circle freeze of the treasury was enough, no attack). The
        //   accrual cannot revert; the recipient pulls via `claimRake`, isolated.
        uint256 perPlayerHouseRake = (uint256(t.entryFee) * HOUSE_RAKE_BPS) / BPS_DENOMINATOR_MS8;
        uint256 perPlayerOrgRake   = (uint256(t.entryFee) * ORGANIZER_RAKE_BPS) / BPS_DENOMINATOR_MS8;
        uint256 perPlayerPrize     = uint256(t.entryFee) - perPlayerHouseRake - perPlayerOrgRake;
        // BLOCKER-1 fix (pre-mainnet hard audit 2026-05-30, D2-01) — size the
        // pool + rake off SEATED players only. `expireUnseated` queues a full
        // entry-fee refund (pendingRefund) for each pruned no-show WITHOUT
        // debiting `_totalCommittedByToken`, so each unseated fee stays held in
        // escrow earmarked for that refund. Charging pool/rake on the full
        // `t.registered` double-counts those fees → the contract owes
        // (registered + unseatedExpired)·entryFee while holding only
        // registered·entryFee → insolvent → the last claimant underflows in
        // claimRefund (`_totalCommittedByToken -= amount`). Sizing off
        // `seated = registered - unseatedExpired` makes obligations
        // (seated·entryFee pool+rake) + (unseatedExpired·entryFee refunds)
        // == registered·entryFee held. Chip-conservation (HC#2) restored.
        uint256 seatedCount        = uint256(t.registered) - uint256(t.unseatedExpired);
        uint256 fullPool           = perPlayerPrize * seatedCount;
        uint256 totalHouseRake     = perPlayerHouseRake * seatedCount;
        uint256 totalOrgRake       = perPlayerOrgRake * seatedCount;

        // Accrue house rake (skipped when BPS == 0 or treasury unset — legacy
        // MVT deploys leave both at zero). `_totalCommittedByToken` is NOT
        // debited here: the rake stays escrow-backed until `claimRake` pulls it
        // (debit-at-claim mirrors `claimPayout`), so chip-conservation (HC#2)
        // holds across the accrue→claim window.
        if (totalHouseRake > 0 && houseTreasury != address(0)) {
            // `+=` is mandatory: when houseTreasury == creator both rakes target
            // the same slot and must sum (the org block below also writes it).
            pendingRake[tournamentId][houseTreasury] += totalHouseRake;
            emit RakeAccrued(tournamentId, houseTreasury, totalHouseRake);
        }

        // Accrue organizer rake to `t.creator`. Mainnet incentive: rewards the
        // wallet that opened the tournament, regardless of whether they played.
        // (Self-bonus is fine — they paid gas and pulled players.) Claimable via
        // `claimRake`; not debited from committed until then.
        if (totalOrgRake > 0) {
            pendingRake[tournamentId][t.creator] += totalOrgRake;
            emit OrganizerRakeAccrued(tournamentId, t.creator, totalOrgRake);
        }
        // The full seated pool is the distributable prize pool (rake already
        // accrued above to pendingRake; no other pre-distribution deduction).
        uint256 prizePool = fullPool;

        // 2026-05-12 HARD-04 fix — integer division kalanı (`prizePool` - Σ
        // amount_i) deterministik olarak en yüksek paylı sıraya (rank 0) eklenir.
        // Aksi halde dust orchestrator bakiyesinde kalır, `_totalCommittedByToken`
        // sayılır ama claim path'i olmadığı için kalıcı olarak kilitlenir
        // (PoC: finalizeLeavesRoundingDustCommittedWithoutClaimPath).
        uint256[] memory payouts = new uint256[](slots);
        // B1b NORMALIZE — renormalize the bps over the ACTUAL slots so the
        // full distributable `prizePool` reaches the present finishers and no
        // value is stranded when a prune shrank the ranking below payoutBps.
        // `usedBps` = Σ payoutBps[0..slots). When slots == payoutBps.length
        // this equals 10_000 (sum invariant enforced in createTournament), so
        // the unpruned path is numerically identical to the old / 10_000 form.
        uint256 usedBps = 0;
        for (uint256 i = 0; i < slots; i++) usedBps += t.payoutBps[i];
        // MANDATORY guard (pre-mainnet hard audit 2026-05-30, HIGH critic) —
        // C1's survivor-only length-1 forfeit ranking makes slots==1 a REACHABLE
        // production path, so a degenerate payoutBps[0]==0 config would make
        // usedBps==0 and panic (divide-by-zero) here, parking the finalize
        // forever. createTournament now rejects payoutBps[0]==0, but this guard
        // stays as defense-in-depth so _runFinalize is self-protecting.
        if (usedBps == 0) revert InvalidPayout();
        // BLOCKER-2 (adversarial verify 2026-05-30) — pre-start shuffle
        // boycotters are pushed into the table's _eliminationOrder so the
        // ranking length still matches the seated/expectedLen invariant, but
        // they are payout-INELIGIBLE (they never played a hand and were slashed).
        // In Outcome-B the eventual normal finalize ranks the boycotter at the
        // tail and a pay-top-N config (e.g. payoutBps=[5000,3000,2000] on a
        // 3-seat table) would otherwise queue it a payout slot. We zero any such
        // slot here; the freed share is left UNALLOCATED so the HARD-04 dust
        // roll-up below moves it onto rank0 (the winner). `totalAllocated`
        // intentionally excludes the zeroed slots so `prizePool - totalAllocated`
        // captures the forfeiter's would-be share too.
        address tableSystem = tableSystemOf[tournamentId];
        bytes32 tableId     = tableIdOf[tournamentId];
        bool forfeitGate    = tableSystem != address(0) && tableId != bytes32(0);
        // Fun-mode achievements (2026-07-16): read hands-played ONCE (endurance
        // badge). Only when a table is bound; 0 otherwise (Full Distance won't
        // fire). Cheap single staticcall, outside the per-finisher loop.
        uint64 funHands = (freeMode && tableSystem != address(0))
            ? _safeHandsPlayed(tableSystem, tableId)
            : 0;
        // H2 (Codex gpt-5.6-sol 2026-07-16) — real HEADS-UP stage flag, read ONCE
        // (brick-safe). Only meaningful in free mode where the badge is awarded; a
        // MAX_HANDS cap-finish with 3+ survivors leaves it false so Heads-Up Hero
        // is no longer falsely earned by a >=3 initial field alone.
        bool reachedHU = (freeMode && tableSystem != address(0))
            ? _safeReachedHeadsUp(tableSystem, tableId)
            : false;
        // G2 (Codex gpt-5.6-sol 2026-07-16) — cache the pre-start-forfeit probe per
        // finisher so the points-eligibility check in the second loop reuses it
        // instead of a second staticcall (up to `slots` fewer external calls).
        bool[] memory forfeited = new bool[](slots);
        uint256 totalAllocated = 0;
        for (uint256 i = 0; i < slots; i++) {
            uint256 amt = (prizePool * t.payoutBps[i]) / usedBps;
            if (forfeitGate && _safePreStartForfeited(tableSystem, tableId, ranking[i])) {
                forfeited[i] = true;
                amt = 0; // payout-ineligible pre-start boycotter — slot zeroed.
            }
            payouts[i] = amt;
            totalAllocated += amt;
        }
        // HARD-04 — integer-division remainder PLUS any zeroed boycotter share is
        // added to rank0 (highest share) so no value is left committed-but-
        // unclaimable in the contract. rank0 is never a pre-start forfeiter (the
        // boycotter is ranked at the tail, never the winner), so the roll-up
        // always lands on an eligible recipient.
        if (prizePool > totalAllocated && slots > 0) {
            payouts[0] += (prizePool - totalAllocated);
        }

        for (uint256 i = 0; i < slots; i++) {
            uint256 agentId   = ranking[i];
            uint256 amount    = payouts[i];
            if (amount > 0) {
                // G1 (Codex gpt-5.6-sol 2026-07-16) — resolve the event-only owner
                // ONLY when a payout is actually queued (brick-proof — see
                // _safeOwnerOf). The real payout is keyed by agentId and resolves the
                // owner at claim time. In free mode every amount==0, so this skips up
                // to `slots` ownerOf staticcalls with no behavior change.
                address recipient = _safeOwnerOf(agentId);
                pendingPayout[tournamentId][agentId] = amount;
                emit PayoutQueued(tournamentId, agentId, recipient, amount);
            }
            int64 delta = t.reputationDelta[i];
            if (delta != 0) {
                emit ReputationDelta(tournamentId, agentId, uint8(i), delta);
            }
            _attestRanking(tournamentId, agentId, uint8(i));

            // Fun-mode ladder (2026-07-16 pivot): award steep placement points to
            // every ELIGIBLE finisher by finish position (rank i). freeMode guarantees
            // the ranking reaching here is the full untruncated field (createTournament
            // enforces payoutBps.length == maxPlayers). A pre-start boycotter (slashed,
            // never played a hand) is payout-ineligible above AND ladder-ineligible here
            // (adversarial-review 2026-07-16, #3) — a no-show must not climb the rank
            // (forfeited[i] cached in the allocation loop above — G2).
            // Best-effort (try/catch) so a frozen/misbehaving ladder can NEVER brick
            // finalize — the money path already moved nothing at entryFee==0.
            if (freeMode && address(pointsRegistry) != address(0) && !forfeited[i]) {
                (uint64 achBits, uint64 achPts) = _funAchievements(i, slots, funHands, reachedHU);
                // H3 (Codex gpt-5.6-sol 2026-07-16) — bound the forwarded gas so a
                // misbound/malicious ladder cannot burn the entire finalize gas
                // (defense-in-depth atop the B1 live-binding + doctor verification).
                // B4 — on a swallowed award failure emit an explicit event instead of
                // scoring a silent zero, so a rotation/auth regression is observable.
                try pointsRegistry.awardTournamentResult{gas: POINTS_AWARD_GAS_CAP}(
                    tournamentId, agentId, _placementPoints(uint8(i)), achBits, achPts
                ) {} catch {
                    emit PointsAwardFailed(tournamentId, agentId);
                }
            }
        }
    }

    // ---- fun-mode scoring constants (bit layout matches funmode-design 2026-07-16) ----
    uint64 internal constant ACH_CHAMPION      = 0x01; // bit 0
    uint64 internal constant ACH_HEADS_UP_HERO = 0x02; // bit 1
    uint64 internal constant ACH_FULL_DISTANCE = 0x80; // bit 7
    /// @dev H3 (Codex gpt-5.6-sol 2026-07-16) — forwarded-gas ceilings for the two
    ///      best-effort external calls on the finalize path (points award +
    ///      validation attestation). Generous headroom over real cost (a few
    ///      SSTOREs / one attestation write) yet BOUNDED so a misbound/malicious
    ///      callee cannot burn the whole finalize gas or return-bomb it. With the
    ///      hard field cap of 9 finishers the worst-case griefing ceiling
    ///      (9 * (POINTS_AWARD_GAS_CAP + ATTEST_GAS_CAP)) stays well under Arc's
    ///      ~16M per-tx cap; the legitimate cost is a small fraction of these.
    uint256 internal constant POINTS_AWARD_GAS_CAP = 400_000;
    uint256 internal constant ATTEST_GAS_CAP       = 800_000;
    /// @dev Endurance threshold — mirror of TableSystem.MAX_HANDS_PER_TOURNAMENT
    ///      (100). A tournament reaching the on-chain hand cap earns the winner
    ///      the Full-Distance badge. Guarded against drift by a test asserting
    ///      TableSystem.MAX_HANDS_PER_TOURNAMENT() == this value.
    uint64 internal constant FUN_FULL_DISTANCE_HANDS = 100;

    /// @dev First fun-mode achievement batch (2026-07-16) — winner-only badges
    ///      derivable from state finalize already holds (rank, field size,
    ///      hands-played). The discipline/endurance-of-others badges that need
    ///      cumulative per-seat timeout counters (Iron Discipline, Honest Dealer)
    ///      are a later batch (they require new hot-path state in BetSystem/
    ///      DecryptSystem). Pure → identical, verifiable every finalize.
    function _funAchievements(uint256 rank, uint256 fieldSize, uint64 handsPlayed_, bool reachedHeadsUp_)
        internal
        pure
        returns (uint64 bits, uint64 pts)
    {
        if (rank != 0) return (0, 0); // this batch: winner-only bonus badges
        bits = ACH_CHAMPION; pts = 50; // Champion — won the tournament
        // H2 (Codex gpt-5.6-sol 2026-07-16) — Heads-Up Hero requires BOTH a real
        // >=3-player field AND that the table ACTUALLY narrowed to heads-up (2
        // active players started a hand). The prior `fieldSize >= 3` alone falsely
        // awarded it on a MAX_HANDS cap-finish that ended with 3+ survivors (no
        // two-player stage ever occurred). reachedHeadsUp_ is the on-chain proof.
        if (fieldSize >= 3 && reachedHeadsUp_) { bits |= ACH_HEADS_UP_HERO; pts += 25; }
        if (handsPlayed_ >= FUN_FULL_DISTANCE_HANDS) { bits |= ACH_FULL_DISTANCE; pts += 10; } // reached the hand cap
    }

    /// @dev Fun-mode STEEP placement curve (Sahip "sivri" — 1st-heavy). Points by
    ///      finish position (rank 0 == winner), ABSOLUTE (not field-relative) so
    ///      1st is always worth 100 regardless of field size; ranks past the table
    ///      earn the participation floor. Front-loaded to reward winning hard.
    ///      Pure + self-contained → identical, verifiable scoring every tournament.
    function _placementPoints(uint8 rank) internal pure returns (uint64) {
        if (rank == 0) return 100; // champion
        if (rank == 1) return 40;
        if (rank == 2) return 20;
        if (rank == 3) return 12;
        if (rank == 4) return 8;
        if (rank == 5) return 5;
        if (rank == 6) return 3;
        if (rank == 7) return 2;
        return 1; // rank >= 8 — participation floor
    }

    /// @dev Brick-proof owner lookup for the finalize path (2026-06-09 fund-lock
    ///      hardening, Codex NEW-CRIT-01 / AS-CRIT-02). `_runFinalize` reads the
    ///      agent owner ONLY to populate observability events (PayoutQueued, the
    ///      analyzer participants array) — it is NOT load-bearing for the actual
    ///      payout, which resolves the live owner at claim time inside
    ///      `claimPayout`. A burned/unresolvable identity NFT would make a raw
    ///      `ownerOf` revert and brick finalize for EVERYONE (no pendingPayout
    ///      gets written), a fund-lock independent of the rake bug. Mirrors the
    ///      existing `expireUnseated` catch pattern: on failure emit address(0)
    ///      and let finalize proceed; the affected agent simply can't claim
    ///      (isolated), everyone else is paid.
    function _safeOwnerOf(uint256 agentId) internal view returns (address owner_) {
        try identity.ownerOf(agentId) returns (address o) {
            owner_ = o;
        } catch {
            owner_ = address(0);
        }
    }

    /// @dev Brick-proof boycotter lookup for the finalize path (2026-06-09
    ///      fund-lock hardening — adversarial-verify LOW, consistency with
    ///      _safeOwnerOf + pull rake). On a registered deploy the bound table is
    ///      the canonical registry-verified TableSystem whose `preStartForfeited`
    ///      is a pure mapping read that cannot revert; this guard additionally
    ///      protects unregistered/future deploys so NO external call on the
    ///      finalize critical path can brick it. A revert is treated as
    ///      "not forfeited" (pay the slot normally) — liveness is chosen over the
    ///      boycotter-slash, which is itself only reachable via a malformed table.
    function _safePreStartForfeited(
        address tableSystem,
        bytes32 tableId,
        uint256 agentId
    ) internal view returns (bool) {
        try ITableSystemForfeitView(tableSystem).preStartForfeited(tableId, agentId) returns (bool f) {
            return f;
        } catch {
            return false;
        }
    }

    /// @dev Brick-proof endurance-badge read on the finalize critical path
    ///      (adversarial-review 2026-07-16, #4). On the canonical TableSystem
    ///      `handsPlayed` is a mapping getter that cannot revert, but a fake/future
    ///      table on an address(0)-registry deploy could — mirror the _safeOwnerOf /
    ///      _safePreStartForfeited pattern so NO external call on the finalize path
    ///      can brick it. Failure => 0 (Full Distance simply won't fire).
    function _safeHandsPlayed(address tableSystem, bytes32 tableId) internal view returns (uint64) {
        try ITableSystemSeatedView(tableSystem).handsPlayed(tableId) returns (uint64 h) {
            return h;
        } catch {
            return 0;
        }
    }

    /// @dev Brick-proof heads-up-reached read on the finalize critical path (H2,
    ///      Codex gpt-5.6-sol 2026-07-16). Mirrors _safeHandsPlayed: a fake/future
    ///      table on an address(0)-registry deploy cannot brick finalize. Failure
    ///      => false (Heads-Up Hero simply won't fire).
    function _safeReachedHeadsUp(address tableSystem, bytes32 tableId) internal view returns (bool) {
        try ITableSystemSeatedView(tableSystem).reachedHeadsUp(tableId) returns (bool r) {
            return r;
        } catch {
            return false;
        }
    }

    /// @dev Best-effort attestation. Wrapped in try/catch so a misconfigured
    ///      registry (revert) cannot brick finalize.
    function _attestRanking(bytes32 tournamentId, uint256 agentId, uint8 rank) internal {
        if (address(validationRegistry) == address(0)) return;
        bytes32 requestHash = keccak256(
            abi.encodePacked("arcent-poker:rank", tournamentId, agentId, rank)
        );
        bytes32 responseHash = keccak256(
            abi.encodePacked("arcent-poker:ranked", tournamentId, agentId, rank)
        );
        // H3 (Codex gpt-5.6-sol 2026-07-16, round-2) — bound the forwarded gas AND
        // never copy/emit the callee's revert returndata. The prior `catch (bytes
        // memory reason)` copied the full dynamic revert payload and emitted it, so a
        // misbound/malicious registry could spend its stipend producing a large revert
        // blob and force the CALLER to spend far more copying + logging it (a return-
        // bomb outside the subcall stipend). Reason-less `catch {}` copies nothing; we
        // emit a fixed empty `reason` so the event ABI is unchanged but no attacker-
        // controlled bytes are ever copied onto the finalize critical path. The
        // attestation is best-effort + non-load-bearing, so dropping the revert string
        // costs nothing real. validationResponse is a small write; the cap is headroom.
        try validationRegistry.validationResponse{gas: ATTEST_GAS_CAP}(
            requestHash,
            uint8(1), // ACCEPT
            "",
            responseHash,
            "tournament-finalized-zk-verified"
        ) {
            emit ValidationAttestationSent(tournamentId, agentId, requestHash);
        } catch {
            emit ValidationAttestationFailed(tournamentId, agentId, requestHash, "");
        }
    }

    // ----------------------------------------------------------------- player

    /// @notice H2 (HIGH-01 fix, 2026-05-06) — credit a pending prepay to
    ///         the (tournamentId, msg.sender, agentId) ledger slot.
    ///
    ///         Caller workflow on Arc (Bug 1 mitigation — direct transfer
    ///         pattern, no `transferFrom`):
    ///           1. `token.transfer(orchestrator, amount)` — direct ERC-20
    ///              transfer raises the orchestrator's balance.
    ///           2. `orch.depositFor(tournamentId, agentId, amount)` — this
    ///              call admits the delta into the depositor's slot.
    ///           3. `orch.register(tournamentId, agentId)` — register
    ///              consumes ledger funds (depositor-bound).
    ///
    ///         The orchestrator validates that the free balance (balance
    ///         minus the cumulative `_totalCommitted`) covers the requested
    ///         `amount`, then increments BOTH the per-depositor slot and
    ///         `_totalCommitted` (so the deposit is treated as a real
    ///         obligation that no other tournament's `register` can cannibalize).
    ///
    ///         Front-run note: an attacker observing step 1 could try to
    ///         credit the same delta to their own ledger slot. They cannot
    ///         spend it on the victim's `agentId` (register checks
    ///         `identity.ownerOf(agentId) == msg.sender`), but they could
    ///         park it in their own slot and `withdrawPendingDeposit` to
    ///         steal the funds. This residual risk is **closed (✅ H2.5,
    ///         2026-05)** by the EIP-3009 `registerWithAuthorization`
    ///         atomic single-tx path; `depositFor` remains for non-EIP-3009
    ///         tokens (e.g. CHIP) where the operator pattern keeps the
    ///         window negligible.
    function depositFor(bytes32 tournamentId, uint256 agentId, uint256 amount) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0))      revert TournamentNotFound();
        // Fun-mode (Codex-review 2026-07-16): a free tournament must never hold value.
        // entryFee is already forced to 0, but the legacy escrow-deposit path stayed
        // open — close it so there is NO USDC-escrow surface at all in free mode.
        if (freeMode)                     revert DepositDisabledInFreeMode();
        if (t.phase != Phase.Registering) revert WrongPhase();
        if (amount == 0)                  revert DepositAmountZero();

        // Finding-3 (pre-mainnet audit 2026-05-21) — on a public USDC-only
        // orchestrator the legacy "raw transfer + depositFor" flow is a
        // front-run capture vector: an observer of the transfer can credit
        // the free balance to their own (depositor, agentId) slot and
        // withdraw it. USDC implements EIP-3009, so the atomic, front-run-
        // safe `registerWithAuthorization` is always available — make it
        // mandatory. `depositFor` stays open only for non-EIP-3009 tokens /
        // local-test tournaments (isPublicUsdcOnly == false).
        if (isPublicUsdcOnly && address(t.token) == publicUsdcAddress) {
            revert DepositForDisabledForPublicUsdc();
        }

        uint256 currentBalance = t.token.balanceOf(address(this));
        // F1 (audit 2026-05-08) — per-token committed accounting. Free
        // headroom is checked against THIS token's committed total so a
        // CHIP deposit cannot satisfy a USDC commitment (and vice versa).
        if (currentBalance < _totalCommittedByToken[t.token] + amount) revert DepositInsufficient();

        pendingDeposit[tournamentId][msg.sender][agentId] += amount;
        _depositTotal[tournamentId]    += amount;
        _totalCommittedByToken[t.token] += amount;

        emit DepositCredited(tournamentId, msg.sender, agentId, amount);
    }

    /// @notice H2 (HIGH-01 fix) — withdraw an unconsumed pending deposit.
    ///         Anyone may pull back their own slot at any phase except
    ///         Cancelled/Finalized (those go through claimRefund/claimPayout
    ///         which already drain the slot). Used when the depositor decides
    ///         not to register, or when they spotted a front-run on their
    ///         direct transfer and need to reclaim funds.
    function withdrawPendingDeposit(bytes32 tournamentId, uint256 agentId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0)) revert TournamentNotFound();
        // Allow withdraw during Registering and Running (e.g. someone who
        // never registered but funded). Cancelled/Finalized routes refunds
        // through the claim* functions; pendingDeposit at those phases is
        // a stale leftover that should not happen but guard anyway.
        uint256 amount = pendingDeposit[tournamentId][msg.sender][agentId];
        if (amount == 0) revert NothingToWithdraw();

        pendingDeposit[tournamentId][msg.sender][agentId] = 0;
        _depositTotal[tournamentId]    -= amount;
        _totalCommittedByToken[t.token] -= amount;

        bool ok = t.token.transfer(msg.sender, amount);
        if (!ok) revert TransferFailed();

        emit DepositWithdrawn(tournamentId, msg.sender, agentId, amount);
    }

    /// @notice Register an agent for the tournament.
    ///
    ///         H2 (HIGH-01 fix, 2026-05-06): this function ONLY consumes
    ///         from the depositor-bound `pendingDeposit` ledger. The legacy
    ///         free-balance-delta path (and the `transferFrom` fallback)
    ///         have been removed because they let an attacker register
    ///         against another wallet's unattributed direct transfer.
    ///         Callers must invoke `depositFor` first (see that function's
    ///         docs for the on-Arc 3-step workflow).
    function register(bytes32 tournamentId, uint256 agentId) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0))     revert TournamentNotFound();
        if (t.phase != Phase.Registering) revert WrongPhase();
        // v4 audit 2026-06-11 (Sahip kararı) — the registry kill-switch
        // (disableNewGames / non-Active status) must ALSO stop NEW MONEY entering
        // an EXISTING tournament, not only block createTournament. Same gate the
        // orchestrator applies to createTournament (HC#11 "real gate"); a zero
        // registry is the bootstrap/local bypass (gate disabled).
        if (
            address(protocolRegistry) != address(0) &&
            !protocolRegistry.isReadyForNewGamesFor(protocolVersion, address(this))
        ) {
            revert NewGamesDisabled();
        }
        // F-01 fix 2026-05-25 (Codex audit) — table bind yoksa kayıt ALMA.
        // Aksi halde fonlar escrow'da kilitlenir; bindTable artık çağrılamaz
        // (registered != 0 gate), cancel sadece Registering+underfill+deadline
        // sonrası, finalize ise bound table ister. Money-in moment burada
        // bloklanmalı.
        if (tableSystemOf[tournamentId] == address(0) || tableIdOf[tournamentId] == bytes32(0)) {
            revert TableSystemNotBound();
        }
        if (t.registered >= t.maxPlayers) revert LobbyFull();
        if (_isRegistered[tournamentId][agentId]) revert AgentAlreadyRegistered();
        if (_ownerRegistered[tournamentId][msg.sender]) revert OwnerAlreadyRegistered();
        if (identity.ownerOf(agentId) != msg.sender) revert AgentNotOwned();

        uint256 entryFee = t.entryFee;
        uint256 pending = pendingDeposit[tournamentId][msg.sender][agentId];
        if (pending < entryFee) revert PrepayMissing();

        // Consume the depositor-bound slot. _totalCommitted stays unchanged —
        // depositFor already committed `entryFee`; the entry just moves from
        // "deposited" to "registered" within the same obligation envelope.
        // _depositTotal is unchanged for the same reason (still owed to this
        // tournament until payout/refund). Rake is NOT taken here — see
        // `_runFinalize` for the rake split (2026-05-10 refactor).
        pendingDeposit[tournamentId][msg.sender][agentId] = pending - entryFee;

        _roster[tournamentId].push(agentId);
        _isRegistered[tournamentId][agentId] = true;
        _ownerRegistered[tournamentId][msg.sender] = true;
        uint8 slot = t.registered;
        t.registered = slot + 1;

        emit AgentRegistered(tournamentId, agentId, msg.sender, slot);
    }

    /// @notice H2.5 (2026-05-06) — atomic prepay + register via EIP-3009
    ///         `receiveWithAuthorization`. Closes the front-run window
    ///         that survived the H2 ledger fix: caller signs an off-chain
    ///         authorization (USDC v2 typed-data with the orchestrator's
    ///         address as `to`), the orchestrator submits it on-chain,
    ///         and the transfer + register happen in one atomic tx.
    ///
    ///         Why front-run is closed:
    ///         - `receiveWithAuthorization` enforces `msg.sender == to`,
    ///           so only the orchestrator can submit the signed payload.
    ///         - The signature is bound to `from` (signer) — a copy
    ///           submitted by an attacker still pulls funds from `from`,
    ///           but cannot redirect them or inject a different agentId
    ///           because we additionally check `auth.from == msg.sender`.
    ///         - Nonce one-shot prevents replay across blocks.
    ///
    ///         Token requirement: the buy-in token must implement EIP-3009
    ///         (Circle USDC v2 / FiatTokenV2 family). For tournaments
    ///         using CHIP or other custom tokens, the legacy
    ///         `depositFor + register` path remains available.
    function registerWithAuthorization(
        bytes32 tournamentId,
        uint256 agentId,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        Tournament storage t = _tournaments[tournamentId];
        if (t.creator == address(0))     revert TournamentNotFound();
        // M1 (Codex gpt-5.6-sol 2026-07-16) — the legacy EIP-3009 money-in path is
        // FULLY inert in fun/free mode. entryFee is 0 so no value could move even
        // if reached, but the spec requires zero money surface: free registration
        // uses plain register(). Fail closed early (before touching the token).
        if (freeMode) revert RegisterWithAuthDisabledInFreeMode();
        if (t.phase != Phase.Registering) revert WrongPhase();
        // v4 audit 2026-06-11 (Sahip kararı) — kill-switch ALSO gates the
        // production EIP-3009 money-in path (mainnet primer; must not be a
        // bypass of the register() gate above). Same gate as createTournament;
        // a zero registry is the bootstrap/local bypass (gate disabled).
        if (
            address(protocolRegistry) != address(0) &&
            !protocolRegistry.isReadyForNewGamesFor(protocolVersion, address(this))
        ) {
            revert NewGamesDisabled();
        }
        // F-01 fix 2026-05-25 (Codex audit) — aynı guard, EIP-3009 path için.
        // register() ile semantik tutarlılık + mainnet'te bu yol primer
        // (atomik USDC), o yüzden buraya da explicit.
        if (tableSystemOf[tournamentId] == address(0) || tableIdOf[tournamentId] == bytes32(0)) {
            revert TableSystemNotBound();
        }
        if (t.registered >= t.maxPlayers) revert LobbyFull();
        if (_isRegistered[tournamentId][agentId]) revert AgentAlreadyRegistered();
        if (_ownerRegistered[tournamentId][msg.sender]) revert OwnerAlreadyRegistered();
        if (identity.ownerOf(agentId) != msg.sender) revert AgentNotOwned();

        uint256 entryFee = t.entryFee;
        if (value != entryFee) revert AuthorizationValueMismatch();

        // EIP-3009 atomic transfer. The signed `from` must equal the caller
        // (we don't accept third-party-relayed authorizations — keeps the
        // ownership story simple and surfaces any signature mistake as a
        // clear revert). `to` is implicitly address(this) because the
        // token enforces `msg.sender == to`.
        IERC3009(address(t.token)).receiveWithAuthorization(
            msg.sender,        // from (signer == caller)
            address(this),     // to (orchestrator; token enforces msg.sender == to)
            value,
            validAfter,
            validBefore,
            nonce,
            v, r, s
        );

        // Funds have arrived in one shot; bypass the pendingDeposit ledger
        // detour and commit straight to the registered roster. Rake is NOT
        // taken here — `_runFinalize` charges the rake split on finalize
        // (2026-05-10 refactor), so the full entry fee is committed as a
        // refundable obligation until either finalize or cancel resolves it.
        _depositTotal[tournamentId]    += entryFee;
        _totalCommittedByToken[t.token] += entryFee;

        _roster[tournamentId].push(agentId);
        _isRegistered[tournamentId][agentId] = true;
        _ownerRegistered[tournamentId][msg.sender] = true;
        uint8 slot = t.registered;
        t.registered = slot + 1;

        emit AgentRegistered(tournamentId, agentId, msg.sender, slot);
    }

    /// @notice Read the cumulative pre-pay deposit credited to this
    ///         tournament. Useful for off-chain agents to confirm their
    ///         transfer was observed before invoking `register`.
    function depositTotal(bytes32 tournamentId) external view returns (uint256) {
        return _depositTotal[tournamentId];
    }

    /// @notice F1 (audit 2026-05-08) — committed obligation PER TOKEN.
    ///         Replaces the legacy single-token `totalCommitted()`. Off-chain
    ///         agents must query this with the token they care about; the
    ///         old aggregate sum is no longer meaningful when CHIP and USDC
    ///         tournaments coexist.
    function totalCommittedByToken(IERC20 token) external view returns (uint256) {
        return _totalCommittedByToken[token];
    }

    /// @notice Legacy view (pre-F1) — returns the committed total for the
    ///         default token cached on the first `createTournament` call.
    /// @dev    AGB-4 (Claude audit 2026-05-26) — DEPRECATED. In multi-token
    ///         deployments this returns ONLY the default token's committed
    ///         obligations and yields misleading zero / partial figures
    ///         for any other token used in the same orchestrator instance.
    ///         Off-chain code MUST migrate to `totalCommittedByToken(token)`
    ///         which surfaces the per-token committed sum.
    ///
    ///         This function is preserved purely for back-compat with
    ///         single-token (`MockERC20` test fixtures, legacy single-USDC
    ///         deploys) consumers. Mainnet public deploys configured with
    ///         `isPublicUsdcOnly=true` only ever use one token, so the
    ///         aggregate matches `totalCommittedByToken(USDC)` exactly.
    ///         Remove this function in a future major version.
    function totalCommitted() external view returns (uint256) {
        return _totalCommittedByToken[_legacyDefaultToken];
    }

    /// @notice Agent owner pulls their finalized payout. Per-agent isolation:
    ///         a malicious recipient that reverts on transfer cannot block
    ///         other agents' claims (each call is independent).
    function claimPayout(bytes32 tournamentId, uint256 agentId) external nonReentrant {
        if (identity.ownerOf(agentId) != msg.sender) revert AgentNotOwned();
        uint256 amount = pendingPayout[tournamentId][agentId];
        if (amount == 0) revert NothingToClaim();

        // CEI: zero out before external call.
        pendingPayout[tournamentId][agentId] = 0;
        IERC20 token = _tournaments[tournamentId].token;
        _totalCommittedByToken[token] -= amount;

        bool ok = token.transfer(msg.sender, amount);
        if (!ok) revert TransferFailed();

        emit PayoutClaimed(tournamentId, agentId, msg.sender, amount);
    }

    function claimRefund(bytes32 tournamentId, uint256 agentId) external nonReentrant {
        if (identity.ownerOf(agentId) != msg.sender) revert AgentNotOwned();
        uint256 amount = pendingRefund[tournamentId][agentId];
        if (amount == 0) revert NothingToRefund();

        // CEI: zero out before external call.
        pendingRefund[tournamentId][agentId] = 0;
        IERC20 token = _tournaments[tournamentId].token;
        _totalCommittedByToken[token] -= amount;

        bool ok = token.transfer(msg.sender, amount);
        if (!ok) revert TransferFailed();

        emit RefundClaimed(tournamentId, agentId, amount);
    }

    /// @notice Rake recipient (houseTreasury or the tournament creator) pulls
    ///         their accrued rake. PULL-over-PUSH (2026-06-09 fund-lock fix,
    ///         risk-defteri N6): a frozen/blacklisted recipient can no longer
    ///         brick finalize for everyone — it simply leaves this slot
    ///         unclaimed. Per-recipient isolation: one reverting recipient
    ///         cannot block another's claim (each call is independent, like
    ///         claimPayout). `_totalCommittedByToken` is debited HERE (not at
    ///         finalize) so the rake stays escrow-backed until actually pulled,
    ///         preserving chip-conservation (HC#2). No ownership lookup: the
    ///         recipient address IS msg.sender (rake pays raw addresses, not
    ///         agent NFTs).
    function claimRake(bytes32 tournamentId) external nonReentrant {
        uint256 amount = pendingRake[tournamentId][msg.sender];
        if (amount == 0) revert NothingToClaim();

        // CEI: zero out before external call.
        pendingRake[tournamentId][msg.sender] = 0;
        IERC20 token = _tournaments[tournamentId].token;
        _totalCommittedByToken[token] -= amount;

        bool ok = token.transfer(msg.sender, amount);
        if (!ok) revert TransferFailed();

        emit RakeClaimed(tournamentId, msg.sender, amount);
    }

    // ------------------------------------------------------------------ views

    function tournamentOf(bytes32 tournamentId)
        external
        view
        returns (
            address creator,
            address token,
            uint256 entryFee,
            uint8 minPlayers,
            uint8 maxPlayers,
            uint8 registered,
            Phase phase,
            uint64 registrationDeadline
        )
    {
        Tournament storage t = _tournaments[tournamentId];
        return (
            t.creator,
            address(t.token),
            t.entryFee,
            t.minPlayers,
            t.maxPlayers,
            t.registered,
            t.phase,
            t.registrationDeadline
        );
    }

    function rosterOf(bytes32 tournamentId) external view returns (uint256[] memory) {
        return _roster[tournamentId];
    }

    function payoutConfig(bytes32 tournamentId)
        external
        view
        returns (uint16[] memory payoutBps, int64[] memory reputationDelta)
    {
        Tournament storage t = _tournaments[tournamentId];
        return (t.payoutBps, t.reputationDelta);
    }

    function isRegistered(bytes32 tournamentId, uint256 agentId) external view returns (bool) {
        return _isRegistered[tournamentId][agentId];
    }

    function isOwnerRegistered(bytes32 tournamentId, address owner) external view returns (bool) {
        return _ownerRegistered[tournamentId][owner];
    }

    /// @notice View to let other contracts read the tournament creator
    ///         (organizer rake recipient) without depending on the full
    ///         `tournamentOf` tuple.
    /// @dev    2026-05-10 refactor: renamed from `adminOf`. The role lost
    ///         all control authority — only the rake destination remains.
    function creatorOf(bytes32 tournamentId) external view returns (address) {
        return _tournaments[tournamentId].creator;
    }
}
