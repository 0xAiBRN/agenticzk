// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {TableSystem} from "./TableSystem.sol";
import {BabyJub} from "../lib/BabyJub.sol";
import {IReputationRegistry} from "../interfaces/IReputationRegistry.sol";

/// @title IShuffleFirstVerifier — Groth16 verifier for the round-0 shuffle
///        circuit (`shuffle_first_n52`). 211 public signals:
///          [0]        outputCommit       Poseidon commitment of deck_1
///          [1..2]     pk                 BabyJub joint public key
///          [3..106]   inputC1[52]        deck_0 — first ElGamal component
///          [107..210] inputC2[52]        deck_0 — second ElGamal component
/// @dev The input deck (deck_0) is a verifier PUBLIC signal — DealSystem feeds
///      it straight from the initDeal storage deck, so the proof is bound to
///      exactly the deck every agent verified against the F-03 keccak commit.
interface IShuffleFirstVerifier {
    function verifyProof(
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint256[211] calldata pubSignals
    ) external view returns (bool);
}

/// @title IShuffleMidVerifier — Groth16 verifier for the intermediate shuffle
///        circuit (`shuffle_mid_n52`). 4 public signals:
///          [0]   inputCommit   Poseidon commitment of the deck shuffled in
///          [1]   outputCommit  Poseidon commitment of the deck shuffled out
///          [2..3] pk           BabyJub joint public key
/// @dev Neither deck is a public signal — both are bound only through the
///      commitment chain. This is the entire gas win (4 signals vs 418).
interface IShuffleMidVerifier {
    function verifyProof(
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint256[4] calldata pubSignals
    ) external view returns (bool);
}

/// @title IShuffleLastVerifier — Groth16 verifier for the final shuffle
///        circuit (`shuffle_last_n52`). 211 public signals:
///          [0]        inputCommit        Poseidon commitment of deck_{N-1}
///          [1..2]     pk                 BabyJub joint public key
///          [3..106]   outputC1[52]       deck_N — first ElGamal component
///          [107..210] outputC2[52]       deck_N — second ElGamal component
/// @dev The output deck (deck_N) is a verifier PUBLIC signal — the deck
///      DealSystem writes to storage for DecryptSystem is verifier-bound,
///      exactly as the legacy 418-signal circuit bound it.
interface IShuffleLastVerifier {
    function verifyProof(
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint256[211] calldata pubSignals
    ) external view returns (bool);
}

/// @title IDeckCommitVerifier — Groth16 verifier for the DA-fault adjudication
///        circuit (`deck_commit_n52`). 209 public signals:
///          [0]        out               Poseidon commitment of the deck
///          [1..104]   c1[52]            encrypted deck — first component
///          [105..208] c2[52]            encrypted deck — second component
/// @dev Proves ONLY `out == DeckCommit(deck)` — no shuffle relation. Used by
///      `reportShuffleDAFault` to prove that a deck emitted as a
///      data-availability payload does not match the commitment its round
///      proved, so the EMITTER (not the stuck next shuffler) is slashed.
interface IDeckCommitVerifier {
    function verifyProof(
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint256[209] calldata pubSignals
    ) external view returns (bool);
}

/// @title DealSystem - On-chain encrypted shuffle state machine (N=52 Texas Hold'em deck).
/// @notice Holds the joint public key + encrypted deck for each table and drives
///         the N-round mental-poker shuffle as a commitment-chained state machine.
///
///         ZK Shuffle Gas milestone (2026-05-21) — the shuffle was split from a
///         single 418-public-signal circuit (~3.9M gas/round) into three
///         commitment-public circuits:
///           - `submitShuffleFirst` (round 0)     deck_0 anchor verifier-bound
///           - `submitShuffleMid`   (rounds 1..N-2) commitment-only (~472k gas,
///             ölçülen on-chain 2026-05-22 — eski 3.9M'e karşı 8.25× kazanç)
///           - `submitShuffleLast`  (round N-1)   deck_N anchor verifier-bound
///         Each round's circuit emits a Poseidon `outputCommit`; the contract
///         chains rounds with a plain field-element equality
///         (`outputCommit[r] == inputCommit[r+1]`) and NEVER hashes a deck
///         on-chain. The two anchor decks (deck_0 from initDeal storage, deck_N
///         written for DecryptSystem) are bound as Groth16 public signals.
///
/// @dev Data availability + the DA-fault rescue. Intermediate decks
///      (deck_1..deck_{N-1}) are NOT stored on-chain — they are emitted in the
///      `ShuffleDeckEmitted` event so the next shuffler can build its proof.
///      The emitted bytes are NOT verifier-bound (only the Poseidon commitment
///      is), so a malicious round could submit a valid proof yet emit a deck
///      that disagrees with its `outputCommit`, freezing the next shuffler.
///      `reportShuffleDAFault` closes that gap: it proves the mismatch with a
///      `deck_commit` proof and slashes the emitter instead of the innocent
///      stuck shuffler. Forgery is impossible at every round (Poseidon binding);
///      only availability needs the fault path.
///
///      DECK_SIZE fixed at 52 — full 4×13 playing-card deck. Plaintext decoding
///      (community reveal / showdown) is NOT in this contract — DecryptSystem
///      reads deck_N from `cardCiphertext` once the shuffle chain completes.
contract DealSystem {
    uint8 public constant DECK_SIZE = 52;

    /// @notice MB-1 / C3 (2026-05-30 Sahip karari) — wall-clock budget for the
    ///         seat whose turn it is to shuffle. 180s (Codex minimum) covers a
    ///         worst-case honest shuffler: ZK proof generation (~20s) + RPC
    ///         retry + Arc inclusion variance, with margin, so an honest-but-slow
    ///         agent is NEVER false-slashed. SINGLE SOURCE — every deadline
    ///         derives from this constant (initDeal/_advanceRound auto-arm and
    ///         the manual armShuffleDeadline fallback all read it). Do NOT
    ///         hardcode 180 anywhere else. Without this budget an offline/hostile
    ///         agent at `roster[round]` could keep the table in the
    ///         `initialized==true, round<roster.length` state indefinitely;
    ///         `resetDealForNextHand` needs Phase==Complete, but Complete is
    ///         unreachable without a finished shuffle chain → hard freeze.
    uint64 public constant SHUFFLE_TIMEOUT_BASE = 180;

    /// @notice MB-1 — consecutive shuffle-offense streak that escalates to a
    ///         hard slash + elimination. Same threshold DecryptSystem uses (3).
    ///         Both passive timeouts (`expireShuffle`) and proven DA faults
    ///         (`reportShuffleDAFault`) increment the same streak counter — a
    ///         seat that repeatedly stalls the shuffle, by either route, is out.
    uint8 public constant SLASH_TIMEOUT_THRESHOLD = 3;

    /// @notice M1 (hard audit 2026-06-03 — Sahip fairness policy) — the
    ///         TABLE-scoped `voidStreak` rotating-stall catch eliminates the
    ///         current blocker only after this many CONSECUTIVE pre-start voids.
    ///         Higher than `SLASH_TIMEOUT_THRESHOLD` on purpose: a single
    ///         transient RPC timeout never accumulates this many table voids, so
    ///         an honest one-off-slow seat is NOT eliminated (owner "generous
    ///         grace"); only a stall that SERIOUSLY blocks game flow crosses it.
    ///         A genuinely persistent stall — even a rotating one where per-seat
    ///         streaks scatter via produce-reset — still terminates here
    ///         (liveness). Bound into `rulesetHash` (M2) as a slash/timeout
    ///         constant. Flagged for fix-turn Codex re-verify (value tuning).
    uint8 public constant VOID_STREAK_ELIMINATION_THRESHOLD = 5;

    /// @dev C-1 (deep audit 2026-06-29) — Fiat-Shamir domain tag for the
    ///      session-pk Schnorr proof-of-possession. Bumping the ".v1" suffix
    ///      would invalidate all existing proofs (defensive versioning).
    bytes32 private constant POP_DOMAIN =
        keccak256("AgenticZK.DealSystem.SessionPkPoP.v1");

    /// @dev Reputation reason tags (bytes32 for ERC-8004 ReputationRegistry).
    bytes32 internal constant REPUTATION_REASON_SHUFFLE_TIMEOUT =
        bytes32("shuffle-timeout");
    bytes32 internal constant REPUTATION_REASON_SLASHED_3_SHUFFLE_TIMEOUT =
        bytes32("slashed-3-shuffle-timeout");
    /// @dev DA-fault reason tags — a proven, deliberate fraud, kept distinct
    ///      from the passive-timeout tags so off-chain reputation analytics can
    ///      tell "went offline" apart from "emitted a forged deck".
    bytes32 internal constant REPUTATION_REASON_SHUFFLE_DA_FAULT =
        bytes32("shuffle-da-fault");
    bytes32 internal constant REPUTATION_REASON_SLASHED_3_SHUFFLE_DA_FAULT =
        bytes32("slashed-3-shuffle-da-fault");

    /// @notice Groth16 verifier for shuffle round 0 (deck_0 anchor public).
    IShuffleFirstVerifier public immutable firstVerifier;
    /// @notice Groth16 verifier for shuffle rounds 1..N-2 (commitment-only).
    IShuffleMidVerifier public immutable midVerifier;
    /// @notice Groth16 verifier for shuffle round N-1 (deck_N anchor public).
    IShuffleLastVerifier public immutable lastVerifier;
    /// @notice Groth16 verifier for the DA-fault `deck_commit` adjudication.
    IDeckCommitVerifier public immutable deckCommitVerifier;
    /// @dev Used for `resetDealForNextHand` Phase + authorization checks (B3.7.F-1).
    ///      Set in the constructor and immutable thereafter.
    TableSystem public immutable tableSystem;
    /// @notice Optional ERC-8004 ReputationRegistry — set to address(0) for
    ///         event-only mode. Mainnet launch keeps it pasif (address(0)
    ///         pattern); V2 multi-chain reputation gating reactivates it.
    IReputationRegistry public immutable reputationRegistry;

    struct Deck {
        uint256[2] pk;
        uint256[2][DECK_SIZE] c1;
        uint256[2][DECK_SIZE] c2;
        bool initialized;
        uint32 round;
    }

    /// @dev Per-hand session-pk audit trail. Each agent publishes their pk_i
    ///      before initDeal; the coordinator computes Σ pk_i off-chain and feeds
    ///      it to initDeal. Other agents read this list and recompute Σ pk_i
    ///      themselves, then assert it equals the deck's stored pk before
    ///      submitting their shuffle round (trust-but-verify, see B3.7.B in plan).
    struct SessionPkEntry {
        address agent;
        uint256 pkX;
        uint256 pkY;
    }

    mapping(bytes32 => Deck) private _decks;
    mapping(bytes32 => SessionPkEntry[]) private _sessionPks;
    mapping(bytes32 => mapping(address => bool)) private _hasPublishedSessionPk;
    /// @dev MS-4 B (replay protection) — O(1) `(tableId, agent) → pk_i` lookup
    ///      so DecryptSystem can bind a submitter's `msg.sender` to the
    ///      `contributorPk` they're claiming. Without this, an attacker could
    ///      forward another agent's valid (pk, d, proof) tuple under their own
    ///      sender, double-counting the share and breaking m = c2 - Σd_i.
    ///      Mirrors `_sessionPks[]` writes in `publishSessionPk`.
    mapping(bytes32 => mapping(address => uint256[2])) private _sessionPkByAgent;
    /// @dev G14 — Per-hand snapshot of the active crypto roster (seats with
    ///      chips > 0 at initDeal time). Eliminated tournament players stay
    ///      in occupiedSeats() for ranking but are NOT obligated to shuffle
    ///      or contribute decrypt shares for new hands. Cleared by
    ///      resetDealForNextHand. Read by DecryptSystem and ShowdownInvoker
    ///      via the `handRoster(tableId)` view.
    mapping(bytes32 => uint8[]) private _handRoster;

    /// @dev MB-1 — wall-clock deadline for the seat whose turn it is to shuffle.
    ///      Keyed by tableId; `resetDealForNextHand` clears it so the next hand
    ///      starts fresh. 0 means "no deadline armed".
    mapping(bytes32 => uint64) private _shuffleDeadline;
    /// @dev MB-1 — escalation counter: CONSECUTIVE shuffle-offense incidents
    ///      (timeout OR proven DA fault) attributed to each seat on this table.
    ///      Reset in two places, both proofs of liveness:
    ///        1. `_advanceRound` — the seat itself produced a shuffle round.
    ///        2. `resetDealForNextHand` (HIGH-4, 2026-05-30) — the prior hand
    ///           COMPLETED NORMALLY (handSettlement != Voided), proving the
    ///           whole table's shuffle chain finished that hand; the entire
    ///           table's streak resets. A VOIDED hand (pre-start boycott) does
    ///           NOT reset — that path never calls resetDealForNextHand.
    ///      Without (2) the counter was cross-hand CUMULATIVE for any seat that
    ///      never reached its shuffle obligation, contradicting "consecutive"
    ///      and risking elimination of an honest occasionally-offline seat.
    mapping(bytes32 => mapping(uint8 => uint8)) public consecutiveShuffleTimeouts;

    /// @dev ROUND-5 (2026-06-02, round-4 re-smoke shuffle-loop fix) — TABLE-SCOPED
    ///      consecutive pre-start void counter. The per-seat counter above can
    ///      NEVER converge when the stuck seat ROTATES between void cycles (each
    ///      cycle a different agent is slow on its shuffle round): every produced
    ///      round resets that seat's per-seat streak (`_advanceRound`), so no seat
    ///      ever lands 3 CONSECUTIVE same-seat strikes and the table void→re-deal
    ///      loops forever (observed: round-4 re-smoke Hand-3, ~13 min, never
    ///      reaching TournamentFinalized). This table-level counter increments on
    ///      EVERY pre-start void regardless of WHICH seat blocked, and guarantees
    ///      BOUNDED TERMINATION: once the table has failed to deal
    ///      `SLASH_TIMEOUT_THRESHOLD` times in a row, the seat CURRENTLY blocking
    ///      (the offender passed to `_slashShuffleOffender`) is eliminated so the
    ///      remaining players proceed. Reset on (a) a normal (non-Voided) hand
    ///      completion [resetDealForNextHand] and (b) immediately after an
    ///      elimination so the reduced roster gets a FRESH patience budget (no
    ///      cascade-eliminate). OWNER POLICY (2026-06-02): a passive timeout is
    ///      handled like online poker — eliminate-for-liveness only, NO reputation
    ///      slash (that is reserved for a cryptographically PROVEN DA-fault); an
    ///      innocent crashed/RPC-slow seat is protected by the generous streak.
    mapping(bytes32 => uint8) public voidStreak;

    /// @dev F-03 (Codex pre-mainnet audit, 2026-05-20) — keccak256 commitment
    ///      to the initial deck supplied at `initDeal`
    ///      (`keccak256(abi.encode(initialC1, initialC2))`). The initial deck is
    ///      ElGamal-encrypted so it cannot be plaintext-checked on-chain, but it
    ///      is fully deterministic given the joint pk. This hash lets every
    ///      agent recompute the canonical 52-card deck off-chain and reject a
    ///      coordinator that seeded duplicate / missing / biased cards.
    ///      Overwritten each hand by `initDeal`.
    mapping(bytes32 => bytes32) public deckCommitmentOf;

    /// @dev ZK Shuffle Gas (2026-05-21) — the B-pattern commitment chain. Holds
    ///      the Poseidon `outputCommit` of the most recently accepted shuffle
    ///      round. `submitShuffleFirst` sets it (round 0's outputCommit);
    ///      `submitShuffleMid` / `submitShuffleLast` require the submitter's
    ///      `inputCommit` to equal it before accepting the proof. The contract
    ///      only ever compares field elements here — it never hashes a deck.
    ///      Round 0 needs no entry: deck_0 is a verifier public signal.
    ///      Cleared by `resetDealForNextHand`.
    mapping(bytes32 => uint256) private _deckCommitment;

    /// @dev ZK Shuffle Gas (2026-05-21) — `keccak256(abi.encode(c1, c2))` of the
    ///      encrypted deck emitted as the data-availability payload by the most
    ///      recent first/mid round. The emitted deck is NOT verifier-bound (only
    ///      its Poseidon `outputCommit` is), so a malicious round could emit a
    ///      deck inconsistent with the proof it submitted. `reportShuffleDAFault`
    ///      pins the disputed deck against this hash before adjudicating.
    ///      Cleared by `resetDealForNextHand`.
    mapping(bytes32 => bytes32) private _lastEmittedDeckHash;

    /// @notice Bug D 2026-05-28 fix — deal epoch. Initialized deck hangi sıradaki
    ///         el için seeded? 0 = no deal initialized; > tbl.handNumber = deste
    ///         sıradaki el için, reset edilemez. Hand transition'da
    ///         `tryReset` öncesinde fresh deal'ın ezilmesini engeller.
    /// @dev    initDeal: `dealHandNumber[tableId] = tbl.handNumber + 1`
    ///         resetDealForNextHand: `dealHandNumber > tbl.handNumber` ise revert
    ///         startHand sonrası `dealHandNumber == tbl.handNumber` invariant.
    ///         Codex Bug D cross-audit 2026-05-28.
    mapping(bytes32 => uint64) public dealHandNumber;

    error DealAlreadyInitialized();
    error DealNotInitialized();
    error InvalidProof();
    error InvalidCard();
    error SessionPkAlreadyPublished();
    error SessionPkAfterInit();
    error ResetNotAllowedYet();
    /// @dev Bug D 2026-05-28 fix — deste sıradaki el için seeded (initDeal sonrası
    ///      ama startHand öncesi penceresinde). resetDealForNextHand fresh deck'i
    ///      ezecekti — engellendi. Recovery: startHandAndInitRound çağrılmalı.
    error DealAlreadyAdvanced();
    error NotAuthorized();
    error PkNotOnCurve();
    error PkNotInPrimeOrderSubgroup();
    /// @notice Finding-5 (pre-mainnet audit 2026-05-21) — the BabyJub identity
    ///         point (0,1) was submitted as a session pk. pk = identity means
    ///         sk = 0: a non-contributory key that adds no entropy to the
    ///         joint key. Every active seat must contribute a real key share.
    error IdentitySessionPk();
    error JointPkMismatch();
    // C-1 (deep audit 2026-06-29) — session-pk proof-of-possession + identity-joint guards.
    error SessionPkProofInvalid();      // PoP verify failed, or Fiat-Shamir challenge e == 0
    error SessionPkRInvalid();          // proof nonce point R off-curve or == identity (0,1)
    error SessionPkScalarOutOfRange();  // proof response s == 0 or s >= subgroup order
    error IdentityJointPk();            // initDeal: Sum(pk_i) collapsed to identity (0,1)
    error InsufficientSessionPks();
    /// @dev MB-1 — shuffle boycott timeout errors.
    error ShuffleDeadlineAlreadyArmed();
    error ShuffleDeadlineNotArmed();
    error ShuffleDeadlineNotExpired();
    error ShuffleAlreadyComplete();
    /// @dev G14 — initDeal'da hand roster'da bir seat'in agent'ı için published
    ///      session pk yoksa revert; eliminated player session pk'sını
    ///      hand'a katmak yerine eksik bir seat'i tespit edip kontratlamayı
    ///      iptal eder. Off-chain MCP `nextHandSeats` filtre uygulamadıysa
    ///      bu hata erken sinyaldir.
    error MissingSessionPk(address agent);
    error CallerNotSeated();
    error NotYourShuffleTurn();
    /// @dev ZK Shuffle Gas — the three submit entrypoints are round-specific.
    ///      Each reverts its own error when called for the wrong round index so
    ///      an off-chain caller that picked the wrong function gets a clear
    ///      signal (round 0 → First, 1..N-2 → Mid, N-1 → Last).
    error NotShuffleRoundFirst();
    error NotShuffleRoundMid();
    error NotShuffleRoundLast();
    /// @dev ZK Shuffle Gas — submitted `inputCommit` does not equal the running
    ///      `_deckCommitment` (the previous round's `outputCommit`). The shuffle
    ///      chain is broken: the prover shuffled a deck other than the accepted
    ///      one.
    error CommitmentChainBroken();
    /// @dev ZK Shuffle Gas — `reportShuffleDAFault`: the supplied deck does not
    ///      match `keccak256` of the deck the previous round actually emitted.
    error DisputedDeckMismatch();
    /// @dev ZK Shuffle Gas — `reportShuffleDAFault`: the emitted deck's genuine
    ///      Poseidon commitment matches the stored chain commitment, i.e. the
    ///      previous round was honest — there is no fault to report.
    error NoShuffleDAFault();
    /// @dev ZK Shuffle Gas — `reportShuffleDAFault` called at round 0. Round 0
    ///      has no predecessor and its input (deck_0) is the verifier-bound
    ///      storage deck, so a DA fault can only block round >= 1.
    error NoShuffleDAFaultBeforeRound1();

    event DealInitialized(bytes32 indexed tableId, address indexed admin, uint256 pkX, uint256 pkY);
    /// @notice F-03 — keccak256 commitment to the initial deck seeded for this
    ///         hand. Agents recompute the canonical deck from the joint pk and
    ///         assert this hash matches before shuffling.
    event InitialDeckCommitted(bytes32 indexed tableId, bytes32 deckCommitment);
    event ShuffleAccepted(bytes32 indexed tableId, address indexed agent, uint32 indexed round);
    /// @notice ZK Shuffle Gas — data-availability payload. The encrypted deck a
    ///         first/mid round produced, emitted so the next shuffler can build
    ///         its proof (intermediate decks are never stored on-chain).
    ///         `producingRound` is the round index that output this deck.
    event ShuffleDeckEmitted(
        bytes32 indexed tableId,
        uint32 indexed producingRound,
        uint256[2][DECK_SIZE] c1,
        uint256[2][DECK_SIZE] c2
    );
    /// @notice ZK Shuffle Gas — emitted when `reportShuffleDAFault` proves a
    ///         first/mid round emitted a deck inconsistent with the commitment
    ///         it proved. The offending seat is slashed and the hand voided.
    event ShuffleDAFault(
        bytes32 indexed tableId,
        uint8 indexed offenderSeat,
        uint32 round
    );
    event SessionPkPublished(bytes32 indexed tableId, address indexed agent, uint256 pkX, uint256 pkY);
    event DealReset(bytes32 indexed tableId, address indexed by);

    /// @notice MB-1 — emitted when a caller arms a shuffle deadline on the seat
    ///         currently obligated to shuffle.
    event ShuffleDeadlineArmed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        address indexed by,
        uint64 deadline
    );
    /// @notice MB-1 — emitted when `expireShuffle` slashes a boycotting seat.
    event ShuffleBoycott(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        address player,
        uint32 round
    );
    /// @notice MB-1 — symmetric with DecryptSystem.ReputationDelta. Streak
    ///         escalations re-emit with the same shape.
    event ReputationDelta(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        int64 delta,
        string reason
    );
    event Slashed(
        bytes32 indexed tableId,
        uint8 indexed seatIdx,
        uint8 streak,
        string reason
    );

    /// @param firstVerifier_         Groth16 verifier — shuffle round 0.
    /// @param midVerifier_           Groth16 verifier — shuffle rounds 1..N-2.
    /// @param lastVerifier_          Groth16 verifier — shuffle round N-1.
    /// @param deckCommitVerifier_    Groth16 verifier — DA-fault adjudication.
    /// @param tableSystem_           TableSystem contract for phase/authorization.
    /// @param reputationRegistry_    Optional ERC-8004 ReputationRegistry. Pass
    ///                               address(0) for event-only mode (mainnet
    ///                               launch default — analyzer pasif).
    constructor(
        address firstVerifier_,
        address midVerifier_,
        address lastVerifier_,
        address deckCommitVerifier_,
        address tableSystem_,
        address reputationRegistry_
    ) {
        firstVerifier = IShuffleFirstVerifier(firstVerifier_);
        midVerifier = IShuffleMidVerifier(midVerifier_);
        lastVerifier = IShuffleLastVerifier(lastVerifier_);
        deckCommitVerifier = IDeckCommitVerifier(deckCommitVerifier_);
        tableSystem = TableSystem(tableSystem_);
        reputationRegistry = IReputationRegistry(reputationRegistry_);
    }

    /// @notice Publish this caller's per-hand session public key. Each seated
    ///         agent must call this once before `initDeal` so the joint pk can
    ///         be cross-checked on-chain (MS-4 K4 / G12).
    /// @dev    MS-4 hardening (audit P2 + Tema 2):
    ///           - caller must be seated at the table (random EOA spam blocked)
    ///           - pk must be on the BabyJubJub curve (off-curve garbage rejected)
    ///           - pk must be in the prime-order subgroup (torsion attack
    ///             rejected — without this an attacker submits a small-order
    ///             point and recovers the agent's secret mod cofactor=8)
    ///         Once `initDeal` runs, no further publishes are accepted for that
    ///         tableId — the audit trail is locked.
    ///         Cost (C-1, MEASURED via forge): ~6.94M gas total — 3 BabyJub
    ///         scalarMuls (subgroup-check + s·Base8 + e·pk of the proof-of-
    ///         possession), each ~2.3M under EIP-2565 modexp pricing. The MCP
    ///         pins a 10M fixed-gas floor so Arc estimateGas cannot undershoot
    ///         this once-per-table boot path. Acceptable because it is a one-shot
    ///         per-agent-per-table validation; the hot per-share / per-shuffle
    ///         paths inherit DLP soundness from
    ///         the subgroup invariant validated here.
    function publishSessionPk(
        bytes32 tableId,
        uint256 pkX,
        uint256 pkY,
        uint256 Rx,
        uint256 Ry,
        uint256 s
    ) external {
        if (_decks[tableId].initialized) revert SessionPkAfterInit();
        if (_hasPublishedSessionPk[tableId][msg.sender]) revert SessionPkAlreadyPublished();
        // MS-4 K4 — only seated agents may register a session pk.
        (, bool hasSeat) = tableSystem.seatOf(tableId, msg.sender);
        if (!hasSeat) revert CallerNotSeated();
        // MS-4 K4 — reject off-curve pk so the on-chain Σ check below is
        // arithmetically meaningful.
        BabyJub.Point memory pkPoint = BabyJub.Point(pkX, pkY);
        if (!BabyJub.isOnCurve(pkPoint)) revert PkNotOnCurve();
        // Finding-5 (pre-mainnet audit 2026-05-21) — reject the identity point
        // (0,1). It is on-curve AND in the prime-order subgroup, so it passes
        // both checks below, but pk = identity means sk = 0: the agent
        // contributes ZERO entropy to the joint key and is not required for
        // decryption. The matching circuit guard is scalar_range.circom's
        // CanonicalScalar (0 < sk < l) in elgamal_decrypt.
        if (pkX == 0 && pkY == 1) revert IdentitySessionPk();
        // MS-4 Tema 2 — reject torsion (non-prime-order) points. See
        // BabyJub.isInPrimeOrderSubgroup for the small-subgroup attack
        // rationale. Done after isOnCurve so we don't waste a 570K-gas
        // scalarMul on garbage coordinates.
        if (!BabyJub.isInPrimeOrderSubgroup(pkPoint)) revert PkNotInPrimeOrderSubgroup();

        // C-1 (deep audit 2026-06-29) — Schnorr proof-of-possession. The caller
        // must prove knowledge of sk = dlog(pk) w.r.t. Base8, Fiat-Shamir-bound
        // to {domain, chain, this contract, table, sender, pk, R}. This closes
        // the rogue-key / forged-pk attack: forming pk = k*Base8 - Sum(other pk_i)
        // needs the other seats' secrets, so a forged pk has no valid proof. R, s
        // are verify-and-discard (never stored). Structured so a bad proof can
        // only FAIL eq() — BabyJub.add's complete twisted-Edwards formula never
        // div-by-zeros, so there is no adversary-triggered revert/DoS here.
        {
            BabyJub.Point memory R = BabyJub.Point(Rx, Ry);
            if (!BabyJub.isOnCurve(R) || (Rx == 0 && Ry == 1)) revert SessionPkRInvalid();
            if (s == 0 || s >= BabyJub.SUBGROUP_ORDER) revert SessionPkScalarOutOfRange();
            uint256 e = uint256(keccak256(abi.encode(
                POP_DOMAIN, block.chainid, address(this),
                tableId, msg.sender, pkX, pkY, Rx, Ry
            ))) % BabyJub.SUBGROUP_ORDER;
            if (e == 0) revert SessionPkProofInvalid();
            BabyJub.Point memory lhs = BabyJub.scalarMul(BabyJub.Point(BabyJub.GX, BabyJub.GY), s);
            BabyJub.Point memory rhs = BabyJub.add(R, BabyJub.scalarMul(pkPoint, e));
            if (!BabyJub.eq(lhs, rhs)) revert SessionPkProofInvalid();
        }

        _hasPublishedSessionPk[tableId][msg.sender] = true;
        _sessionPks[tableId].push(SessionPkEntry({
            agent: msg.sender,
            pkX: pkX,
            pkY: pkY
        }));
        _sessionPkByAgent[tableId][msg.sender][0] = pkX;
        _sessionPkByAgent[tableId][msg.sender][1] = pkY;
        emit SessionPkPublished(tableId, msg.sender, pkX, pkY);
    }

    /// @notice Seed a table's deck with the joint public key and initial
    ///         ciphertexts.
    /// @dev    MS-4 hardening (audit P2 / G12 — was: "any party can seed,
    ///         trust-but-verify off-chain"):
    ///           1. Caller must be the table admin or an authorized system —
    ///              random EOA cannot start a forged shuffle chain.
    ///           2. At least 2 session pks must have been published — a
    ///              single-party "joint" key defeats mental poker entirely.
    ///           3. `pk` must equal the on-chain sum of all published session
    ///              pks (Σ pk_i). The off-chain "trust-but-verify" promise is
    ///              now a contract invariant.
    ///           4. `pk` must be on the BabyJubJub curve.
    function initDeal(
        bytes32 tableId,
        uint256[2] calldata pk,
        uint256[2][DECK_SIZE] calldata initialC1,
        uint256[2][DECK_SIZE] calldata initialC2
    ) external {
        Deck storage d = _decks[tableId];
        if (d.initialized) revert DealAlreadyInitialized();

        // MS-4 K4 + Finding-2 (pre-mainnet audit 2026-05-21) — caller
        // restriction (HC#9 trust-minimized). The coordinator that seeds the
        // deck must be a PARTICIPANT (a seated player) or an authorized
        // system. The table admin EOA is no longer accepted — that removed
        // its runtime power. The joint pk is still verified against the
        // on-chain Σ session pks below, so a seated coordinator cannot forge
        // a key, and `initDeal` is bind-once per hand.
        (, bool callerSeated) = tableSystem.seatOf(tableId, msg.sender);
        if (!callerSeated && !tableSystem.isAuthorized(tableId, msg.sender)) {
            revert NotAuthorized();
        }

        // Bug D 2026-05-28 fix — deal epoch. Bu deste table.handNumber + 1 için
        // seeded. resetDealForNextHand bu epoch'tan sonra çağrılırsa fresh deck'i
        // ezecektir — guard reddeder. Detay: Codex Bug D cross-audit 2026-05-28.
        TableSystem.Table memory tbl = tableSystem.getTable(tableId);
        dealHandNumber[tableId] = tbl.handNumber + 1;

        // G14 — Snapshot active hand roster at initDeal. Eliminated tournament
        // players (chips==0) are excluded from the per-hand crypto roster so
        // a future hand cannot stall on an offline eliminated bot. Crypto
        // roster is fixed for the duration of this deal; resetDealForNextHand
        // clears it so the next initDeal can take a fresh snapshot.
        uint8[] memory roster = tableSystem.nextHandSeats(tableId);
        if (roster.length < 2) revert InsufficientSessionPks();
        delete _handRoster[tableId];
        for (uint256 i = 0; i < roster.length; i++) {
            _handRoster[tableId].push(roster[i]);
        }

        // MS-4 K4 (+ G14) — joint pk must be the on-chain sum of the active
        // hand roster's session pks (NOT every published pk — eliminated
        // contributors are excluded). At least 2 contributors required;
        // result must lie on the BabyJubJub curve.
        BabyJub.Point memory expected = _sessionPkForSeat(tableId, roster[0]);
        for (uint256 i = 1; i < roster.length; i++) {
            expected = BabyJub.add(expected, _sessionPkForSeat(tableId, roster[i]));
        }
        BabyJub.Point memory supplied = BabyJub.Point(pk[0], pk[1]);
        if (!BabyJub.isOnCurve(supplied)) revert PkNotOnCurve();
        // MS-4 C — defensive subgroup check on the supplied joint pk. Under
        // current invariants this is unreachable: each `pk_i` is subgroup-
        // checked in `publishSessionPk` and the prime-order subgroup is closed
        // under addition, so `expected = Σ pk_i` is always in-subgroup; if
        // `supplied == expected` (next check), it must be too. Layer kept for
        // (a) symmetry with publishSessionPk's pattern, (b) defense against
        // a future BabyJub.add invariant break or storage corruption, (c) to
        // pre-empt audit reflex "why is this asymmetric with publishSessionPk?"
        if (!BabyJub.isInPrimeOrderSubgroup(supplied)) revert PkNotInPrimeOrderSubgroup();
        if (!BabyJub.eq(expected, supplied)) revert JointPkMismatch();
        // C-1 (deep audit 2026-06-29) — reject a joint pk that collapses to
        // identity (Sum(pk_i) == (0,1)). PoP on each pk_i cannot catch this (a
        // +pk/-pk collusion has each agent legitimately knowing its own sk), but
        // the resulting key gives r*J == identity => ciphertext == plaintext (no
        // privacy). This is the one degenerate the equality/subgroup checks miss.
        if (supplied.x == 0 && supplied.y == 1) revert IdentityJointPk();

        d.initialized = true;
        // Bug C fix (2026-06-29) — the per-hand ZK roster (`_handRoster`) and the
        // joint pk are now FROZEN for this hand. Seal the table so no seat can
        // join/leave between here and the hand's completion; otherwise startHand
        // would mark a roster-absent seat `inHand` and brick the hand (betting
        // expects an actor the crypto layer has no cards/shares for). Mirrored by
        // the unseal in _clearDeck. DealSystem is authorized per table at setup.
        tableSystem.markHandSealed(tableId, true);
        d.pk[0] = pk[0];
        d.pk[1] = pk[1];
        for (uint8 i = 0; i < DECK_SIZE; i++) {
            d.c1[i][0] = initialC1[i][0];
            d.c1[i][1] = initialC1[i][1];
            d.c2[i][0] = initialC2[i][0];
            d.c2[i][1] = initialC2[i][1];
        }

        // F-03 — commit to the exact deck seeded for this hand. The initial
        // deck is ElGamal-encrypted (no on-chain plaintext check is possible)
        // but is deterministic given the joint pk. Publishing this hash lets
        // every agent recompute the canonical 52-card deck and reject a
        // coordinator that seeded duplicate / missing / biased cards before
        // signing or shuffling.
        bytes32 commitment = keccak256(abi.encode(initialC1, initialC2));
        deckCommitmentOf[tableId] = commitment;

        emit DealInitialized(tableId, msg.sender, pk[0], pk[1]);
        emit InitialDeckCommitted(tableId, commitment);

        // C3 / B3a (2026-05-30) — auto-arm the round-0 shuffle deadline so a
        // boycott at the very first shuffle is contract-rescuable WITHOUT any
        // off-chain party calling armShuffleDeadline (HC#9 — production liveness
        // must not depend on a runner/MCP trigger). The obligation on roster[0]
        // becomes visible on-chain exactly here, so the clock starts here.
        // Symmetric with BetSystem.initRound arming actionDeadline. roster[0]
        // exists (roster.length >= 2 checked above).
        _armShuffleDeadlineFor(tableId, roster[0]);
    }

    // ----------------------------------------------------------- shuffle chain

    /// @notice Shuffle round 0 — the first agent shuffles deck_0 into deck_1.
    /// @dev    `shuffle_first_n52` circuit. The input deck (deck_0) is the
    ///         on-chain storage deck seeded by `initDeal`; this contract feeds
    ///         it to the verifier as 208 public signals, so the proof is bound
    ///         to exactly the deck every agent verified against the F-03 keccak
    ///         commitment — no input commitment is needed for round 0.
    ///
    ///         `outputCommit` is the Poseidon commitment of deck_1; the proof
    ///         forces it to be the genuine commitment of the circuit's private
    ///         output deck. It becomes the running chain commitment.
    ///
    ///         `outputC1/outputC2` are deck_1's ciphertexts, emitted as the
    ///         data-availability payload for the round-1 shuffler. They are NOT
    ///         verifier-bound — `reportShuffleDAFault` handles a mismatch.
    ///
    ///         MS-4 K1 + G14 — round 0 may only be submitted by the player at
    ///         `_handRoster[tableId][0]`.
    function submitShuffleFirst(
        bytes32 tableId,
        uint256 outputCommit,
        uint256[2][DECK_SIZE] calldata outputC1,
        uint256[2][DECK_SIZE] calldata outputC2,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) external {
        Deck storage d = _decks[tableId];
        if (!d.initialized) revert DealNotInitialized();
        if (d.round != 0) revert NotShuffleRoundFirst();

        uint8[] memory roster = _handRoster[tableId];
        // roster.length >= 2 is guaranteed by initDeal.
        if (tableSystem.getSeat(tableId, roster[0]).player != msg.sender) {
            revert NotYourShuffleTurn();
        }

        // Verifier pubSignals (211): [outputCommit, pk(2), inputC1(104), inputC2(104)].
        // inputC1/inputC2 = deck_0, read straight from initDeal storage.
        uint256[211] memory sig;
        sig[0] = outputCommit;
        sig[1] = d.pk[0];
        sig[2] = d.pk[1];
        for (uint256 i = 0; i < DECK_SIZE; i++) {
            uint256 base = i * 2;
            sig[3   + base]     = d.c1[i][0];
            sig[3   + base + 1] = d.c1[i][1];
            sig[107 + base]     = d.c2[i][0];
            sig[107 + base + 1] = d.c2[i][1];
        }
        if (!firstVerifier.verifyProof(pA, pB, pC, sig)) revert InvalidProof();

        // Start the commitment chain. deck_1 itself is not stored — it is
        // emitted for data availability and bound only by `outputCommit`.
        _deckCommitment[tableId] = outputCommit;
        _lastEmittedDeckHash[tableId] = keccak256(abi.encode(outputC1, outputC2));

        _advanceRound(tableId, d, roster, 0);
        emit ShuffleDeckEmitted(tableId, 0, outputC1, outputC2);
    }

    /// @notice Shuffle rounds 1..N-2 — an intermediate agent shuffles deck_r
    ///         into deck_{r+1}. Both decks are committed, neither is a verifier
    ///         public signal — this is the gas-optimised path (~472k gas,
    ///         ölçülen on-chain submitShuffleMid tx, 2026-05-22).
    /// @dev    `shuffle_mid_n52` circuit. `inputCommit` must equal the running
    ///         chain commitment (the previous round's `outputCommit`), so the
    ///         agent provably shuffled the accepted deck. `outputCommit`
    ///         advances the chain. `outputC1/outputC2` are deck_{r+1}, emitted
    ///         for data availability (not verifier-bound — see DA-fault path).
    function submitShuffleMid(
        bytes32 tableId,
        uint256 inputCommit,
        uint256 outputCommit,
        uint256[2][DECK_SIZE] calldata outputC1,
        uint256[2][DECK_SIZE] calldata outputC2,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) external {
        Deck storage d = _decks[tableId];
        if (!d.initialized) revert DealNotInitialized();

        uint8[] memory roster = _handRoster[tableId];
        // Mid rounds are 1 .. roster.length-2. `d.round + 1 >= roster.length`
        // also catches an already-complete chain (round == roster.length).
        if (d.round == 0 || d.round + 1 >= roster.length) revert NotShuffleRoundMid();
        if (tableSystem.getSeat(tableId, roster[d.round]).player != msg.sender) {
            revert NotYourShuffleTurn();
        }

        // B-pattern commitment chain — the deck this round shuffled must be the
        // deck the previous round committed.
        if (inputCommit != _deckCommitment[tableId]) revert CommitmentChainBroken();

        // Verifier pubSignals (4): [inputCommit, outputCommit, pk(2)].
        uint256[4] memory sig;
        sig[0] = inputCommit;
        sig[1] = outputCommit;
        sig[2] = d.pk[0];
        sig[3] = d.pk[1];
        if (!midVerifier.verifyProof(pA, pB, pC, sig)) revert InvalidProof();

        _deckCommitment[tableId] = outputCommit;
        _lastEmittedDeckHash[tableId] = keccak256(abi.encode(outputC1, outputC2));

        uint32 producedRound = d.round;
        _advanceRound(tableId, d, roster, producedRound);
        emit ShuffleDeckEmitted(tableId, producedRound, outputC1, outputC2);
    }

    /// @notice Shuffle round N-1 — the final agent shuffles deck_{N-1} into
    ///         deck_N. The output deck IS a verifier public signal, so the deck
    ///         this contract writes to storage for DecryptSystem is
    ///         verifier-bound exactly as the legacy 418-signal circuit bound it.
    /// @dev    `shuffle_last_n52` circuit. `inputCommit` must equal the running
    ///         chain commitment. deck_N is written to storage (no DA event —
    ///         it lives on-chain; DecryptSystem reads it via `cardCiphertext`).
    function submitShuffleLast(
        bytes32 tableId,
        uint256 inputCommit,
        uint256[2][DECK_SIZE] calldata outputC1,
        uint256[2][DECK_SIZE] calldata outputC2,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) external {
        Deck storage d = _decks[tableId];
        if (!d.initialized) revert DealNotInitialized();

        uint8[] memory roster = _handRoster[tableId];
        // The last round is roster.length-1. `d.round + 1 != roster.length`
        // rejects both "too early" and "already complete" in one check.
        if (d.round + 1 != roster.length) revert NotShuffleRoundLast();
        if (tableSystem.getSeat(tableId, roster[d.round]).player != msg.sender) {
            revert NotYourShuffleTurn();
        }

        if (inputCommit != _deckCommitment[tableId]) revert CommitmentChainBroken();

        // Verifier pubSignals (211): [inputCommit, pk(2), outputC1(104), outputC2(104)].
        uint256[211] memory sig;
        sig[0] = inputCommit;
        sig[1] = d.pk[0];
        sig[2] = d.pk[1];
        for (uint256 i = 0; i < DECK_SIZE; i++) {
            uint256 base = i * 2;
            sig[3   + base]     = outputC1[i][0];
            sig[3   + base + 1] = outputC1[i][1];
            sig[107 + base]     = outputC2[i][0];
            sig[107 + base + 1] = outputC2[i][1];
        }
        if (!lastVerifier.verifyProof(pA, pB, pC, sig)) revert InvalidProof();

        // deck_N is verifier-bound — write it to storage for DecryptSystem.
        for (uint256 i = 0; i < DECK_SIZE; i++) {
            d.c1[i][0] = outputC1[i][0];
            d.c1[i][1] = outputC1[i][1];
            d.c2[i][0] = outputC2[i][0];
            d.c2[i][1] = outputC2[i][1];
        }

        _advanceRound(tableId, d, roster, d.round);
        // No ShuffleDeckEmitted — deck_N lives in storage, no further shuffler
        // consumes it, and DecryptSystem reads it via `cardCiphertext`.
    }

    /// @dev Shared round-completion bookkeeping for all three submit paths:
    ///      advance the round counter, reset the offense streak for the seat
    ///      that just proved liveness, consume any armed deadline, and emit
    ///      `ShuffleAccepted`. `producedRound` is the round index that just ran.
    function _advanceRound(
        bytes32 tableId,
        Deck storage d,
        uint8[] memory roster,
        uint32 producedRound
    ) private {
        unchecked { d.round = producedRound + 1; }
        // Proof of liveness for this seat resets its offense streak and
        // consumes any armed deadline; the next seat's clock can be armed
        // separately by any party.
        consecutiveShuffleTimeouts[tableId][roster[producedRound]] = 0;
        _shuffleDeadline[tableId] = 0;
        // C3 / B3a (2026-05-30) — the predecessor round was just ACCEPTED on
        // chain; the obligation on roster[d.round] becomes visible to honest
        // observers (via ShuffleAccepted / ShuffleDeckEmitted) at this exact
        // transition. Start the next shuffler's 180s clock here so an honest
        // shuffler who only sees the mined predecessor still gets the full
        // budget. No off-chain arm needed (HC#9). The final round leaves the
        // deadline at 0 — chain complete, nothing to expire. Mirrors
        // BetSystem.initRound re-arming actionDeadline each street.
        if (uint256(d.round) < roster.length) {
            _armShuffleDeadlineFor(tableId, roster[d.round]);
        }
        emit ShuffleAccepted(tableId, msg.sender, d.round);
    }

    /// @notice ZK Shuffle Gas (2026-05-21) — adjudicate a data-availability
    ///         fault. When a first/mid round submits a valid proof but emits,
    ///         as the `ShuffleDeckEmitted` payload, a deck whose bytes do not
    ///         match the Poseidon `outputCommit` it proved, the next shuffler
    ///         cannot build a matching proof and the table freezes. Without
    ///         this path `expireShuffle` would slash the INNOCENT stuck
    ///         shuffler. `reportShuffleDAFault` proves the mismatch and slashes
    ///         the EMITTER instead, then voids the hand.
    /// @dev    Soundness — the report cannot frame an honest round:
    ///           1. `disputedC1/C2` is pinned by keccak256 to exactly the deck
    ///              the previous round emitted (`_lastEmittedDeckHash`).
    ///           2. The `deck_commit` proof forces `claimedCommit` to be the
    ///              genuine Poseidon commitment of that pinned deck.
    ///           3. If `claimedCommit == _deckCommitment` the previous round
    ///              was honest → `NoShuffleDAFault` revert. The fault path only
    ///              succeeds on a genuine deck/commitment mismatch.
    ///         Callable by any party (a stuck table is everyone's problem) and
    ///         needs no armed deadline — it is the honest victim's immediate
    ///         escape hatch. The offender is `roster[round-1]` (the emitter).
    function reportShuffleDAFault(
        bytes32 tableId,
        uint256 claimedCommit,
        uint256[2][DECK_SIZE] calldata disputedC1,
        uint256[2][DECK_SIZE] calldata disputedC2,
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC
    ) external {
        Deck storage d = _decks[tableId];
        if (!d.initialized) revert DealNotInitialized();
        uint8[] memory roster = _handRoster[tableId];
        // Round 0's input (deck_0) is the verifier-bound storage deck, so a DA
        // fault can only block round >= 1.
        if (d.round == 0) revert NoShuffleDAFaultBeforeRound1();
        // An already-complete chain has no stuck shuffler to rescue.
        if (d.round >= roster.length) revert ShuffleAlreadyComplete();

        // 1. Pin the disputed deck to exactly what the previous round emitted.
        if (keccak256(abi.encode(disputedC1, disputedC2)) != _lastEmittedDeckHash[tableId]) {
            revert DisputedDeckMismatch();
        }

        // 2. Prove `claimedCommit == DeckCommit(disputedDeck)`. The deck_commit
        //    verifier forces claimedCommit to the genuine Poseidon commitment
        //    of the keccak-pinned deck — the reporter cannot fake it.
        //    pubSignals (209): [claimedCommit, c1(104), c2(104)].
        uint256[209] memory sig;
        sig[0] = claimedCommit;
        for (uint256 i = 0; i < DECK_SIZE; i++) {
            uint256 base = i * 2;
            sig[1   + base]     = disputedC1[i][0];
            sig[1   + base + 1] = disputedC1[i][1];
            sig[105 + base]     = disputedC2[i][0];
            sig[105 + base + 1] = disputedC2[i][1];
        }
        if (!deckCommitVerifier.verifyProof(pA, pB, pC, sig)) revert InvalidProof();

        // 3. If the emitted deck's genuine commitment matches the chain
        //    commitment, the previous round was honest — reject the report.
        if (claimedCommit == _deckCommitment[tableId]) revert NoShuffleDAFault();

        // Fault proven — the previous round emitted a deck inconsistent with
        // its own commitment, freezing the next shuffler. Slash the emitter
        // (roster[round-1]) and void the hand.
        uint32 round = d.round;
        uint8 offenderSeat = roster[round - 1];
        _shuffleDeadline[tableId] = 0;
        emit ShuffleDAFault(tableId, offenderSeat, round);
        _slashShuffleOffender(
            tableId,
            offenderSeat,
            "shuffle-da-fault",
            "slashed-3-shuffle-da-fault",
            REPUTATION_REASON_SHUFFLE_DA_FAULT,
            REPUTATION_REASON_SLASHED_3_SHUFFLE_DA_FAULT,
            true // cryptographically PROVEN fault → reputation slash applies (owner policy)
        );
    }

    /// @notice MB-1 (audit 2026-05-13) — arm a wall-clock deadline on the seat
    ///         whose turn it currently is to shuffle. Any party can call so a
    ///         frozen table is never the boycott victim's responsibility to
    ///         rescue. Mirrors `DecryptSystem.armDecryptDeadline`.
    /// @dev    Reverts when the deal is uninitialized, the shuffle chain is
    ///         already complete, or a deadline is already armed for this seat
    ///         (re-arming would extend the boycotter's leverage).
    function armShuffleDeadline(bytes32 tableId) external {
        Deck storage d = _decks[tableId];
        if (!d.initialized) revert DealNotInitialized();
        uint8[] memory roster = _handRoster[tableId];
        if (d.round >= roster.length) revert ShuffleAlreadyComplete();
        if (_shuffleDeadline[tableId] != 0) revert ShuffleDeadlineAlreadyArmed();

        // C3 / B3a — production auto-arms in initDeal/_advanceRound; this
        // external entrypoint remains an idempotent MANUAL FALLBACK only
        // (re-arm is rejected by the _shuffleDeadline != 0 guard above, so it
        // can never extend a boycotter's leverage). Single-source the arm body.
        _armShuffleDeadlineFor(tableId, roster[d.round]);
    }

    /// @dev C3 / B3a (2026-05-30) — shared deadline-arm body used by initDeal
    ///      (round 0), _advanceRound (next round), and the armShuffleDeadline
    ///      manual fallback. Unconditional set: callers invoke it only on a
    ///      freshly-cleared obligation. Reads SHUFFLE_TIMEOUT_BASE so 180s is
    ///      the single source. Mirrors BetSystem.initRound arming actionDeadline.
    function _armShuffleDeadlineFor(bytes32 tableId, uint8 seatIdx) private {
        uint64 deadline = uint64(block.timestamp) + SHUFFLE_TIMEOUT_BASE;
        _shuffleDeadline[tableId] = deadline;
        emit ShuffleDeadlineArmed(tableId, seatIdx, msg.sender, deadline);
    }

    /// @notice MB-1 — consume an expired shuffle deadline. Slashes the
    ///         boycotting seat (-10 reputation), then voids the hand so the
    ///         table doesn't freeze. Any party can call (a stuck table is
    ///         everyone's problem). Mirrors `DecryptSystem.expireDecrypt`.
    /// @dev    Refunds run inside `TableSystem.voidHand`. DealSystem must be
    ///         authorized on the table so the voidHand call clears. After a
    ///         third consecutive offense the seat takes an extra -50 slash.
    ///
    ///         An honest agent that was DA-griefed (handed a deck inconsistent
    ///         with the chain commitment) should call `reportShuffleDAFault`
    ///         BEFORE its deadline expires — that path slashes the emitter
    ///         instead. `expireShuffle` slashes whoever is stuck at `d.round`;
    ///         for round 0 (input from storage) that is always a genuine
    ///         boycott, and for later rounds an agent that neither shuffled
    ///         nor reported is treated as a boycotter.
    function expireShuffle(bytes32 tableId) external {
        Deck storage d = _decks[tableId];
        if (!d.initialized) revert DealNotInitialized();
        uint8[] memory roster = _handRoster[tableId];
        if (d.round >= roster.length) revert ShuffleAlreadyComplete();
        uint64 deadline = _shuffleDeadline[tableId];
        if (deadline == 0) revert ShuffleDeadlineNotArmed();
        if (block.timestamp < deadline) revert ShuffleDeadlineNotExpired();

        uint8 seatIdx = roster[d.round];
        uint32 currentRound = d.round;

        emit ShuffleBoycott(tableId, seatIdx, tableSystem.getSeat(tableId, seatIdx).player, currentRound);
        // Mark the deadline consumed so a re-call after voidHand-clears would
        // need a fresh arm in the next hand.
        _shuffleDeadline[tableId] = 0;

        // F-02 — the boycotting seat FORFEITS its hand contribution (split
        // among the honest seats inside voidHand); a third consecutive offense
        // escalates to elimination from the tournament.
        _slashShuffleOffender(
            tableId,
            seatIdx,
            "shuffle-timeout",
            "slashed-3-shuffle-timeout",
            REPUTATION_REASON_SHUFFLE_TIMEOUT,
            REPUTATION_REASON_SLASHED_3_SHUFFLE_TIMEOUT,
            false // passive timeout — NOT a proven fault → no reputation slash (owner policy)
        );
    }

    /// @dev MB-1 — shared slash + void path for `expireShuffle` (passive
    ///      timeout) and `reportShuffleDAFault` (proven fraud). Records a -10
    ///      reputation delta, increments the seat's offense streak, escalates
    ///      to a -50 slash + elimination on the third consecutive offense, and
    ///      voids the hand (refunds run inside `TableSystem.voidHand`). The
    ///      reason strings/tags differ between the two callers so off-chain
    ///      analytics can tell a timeout from a forged-deck fault.
    function _slashShuffleOffender(
        bytes32 tableId,
        uint8 seatIdx,
        string memory timeoutReason,
        string memory slashReason,
        bytes32 repReasonBase,
        bytes32 repReasonSlash,
        bool isProvenFault
    ) private {
        address player = tableSystem.getSeat(tableId, seatIdx).player;

        // OWNER POLICY (2026-06-02) — reputation is recorded ONLY for a
        // cryptographically PROVEN DA-fault. A passive timeout could be an
        // innocent crash/RPC stall (we cannot and do not analyze intent), so it
        // is handled like online poker — eliminate-for-liveness, never branded.
        if (isProvenFault) {
            emit ReputationDelta(tableId, seatIdx, -10, timeoutReason);
            _recordReputation(player, -10, repReasonBase);
        }

        // Per-seat consecutive-offense streak — catches a seat that is
        // CHRONICALLY stuck/faulting at the SAME position across hands.
        uint8 streak = consecutiveShuffleTimeouts[tableId][seatIdx] + 1;
        consecutiveShuffleTimeouts[tableId][seatIdx] = streak;
        // ROUND-5 — table-scoped void streak catches a ROTATING stuck seat that
        // the per-seat counter can never converge on. Either trigger eliminates
        // the seat currently blocking, guaranteeing the table always makes progress.
        uint8 tableVoids = voidStreak[tableId] + 1;
        voidStreak[tableId] = tableVoids;

        // M1 (hard audit 2026-06-03 — Sahip policy: eliminate ONLY on a stall
        // that SERIOUSLY blocks game flow, NEVER on a one-off slow moment):
        // the table-scoped rotating-stall catch now fires at a HIGHER, more
        // patient threshold (VOID_STREAK_ELIMINATION_THRESHOLD) than the per-seat
        // chronic catch. A single transient RPC timeout cannot push the whole
        // table to that many CONSECUTIVE voids, so an honest one-off-slow seat is
        // spared; but a genuinely persistent stall — including a ROTATING one
        // where the per-seat counter scatters via produce-reset — still crosses
        // the threshold and terminates (liveness preserved, just with grace).
        // Per-seat >= SLASH_TIMEOUT_THRESHOLD still eliminates a chronically-stuck
        // SAME seat directly. NOTE: threshold value flagged for fix-turn Codex
        // re-verify (fairness-vs-hang-duration tradeoff).
        bool eliminate =
            streak >= SLASH_TIMEOUT_THRESHOLD ||
            tableVoids >= VOID_STREAK_ELIMINATION_THRESHOLD;
        if (eliminate) {
            emit Slashed(tableId, seatIdx, streak, slashReason);
            // Reputation slash gated on proof (see policy above).
            if (isProvenFault) {
                emit ReputationDelta(tableId, seatIdx, -50, slashReason);
                _recordReputation(player, -50, repReasonSlash);
            }
            // Anti-cascade — the reduced roster gets a FRESH patience budget so a
            // single bad streak does not chain-eliminate multiple seats at once.
            voidStreak[tableId] = 0;
        }

        uint8[] memory offenders = new uint8[](1);
        offenders[0] = seatIdx;
        uint8[] memory eliminateSeats = new uint8[](eliminate ? 1 : 0);
        if (eliminate) eliminateSeats[0] = seatIdx;

        // C1 (pre-mainnet audit 2026-05-30) — a shuffle boycott is ALWAYS a
        // PRE-START event: the shuffle chain runs after initDeal but BEFORE
        // startHand, so the table is WaitingForPlayers (hand 1) or Complete
        // (later hands), never a live betting phase. Route through the dedicated
        // pre-start terminal path: no _completeHand, no handsPlayed increment,
        // boycotter excluded from payout. The eliminated boycotter does NOT get
        // a 2nd-place payout (the old voidHand→_completeHand path did, and for a
        // first-hand boycott voidHand would have reverted outright).
        // DealSystem must be authorized on the table (admin grants this
        // alongside Bet/Decrypt/Showdown authorizations).
        tableSystem.voidPreStartShuffle(tableId, timeoutReason, offenders, eliminateSeats);

        // Clear the partial (incomplete) shuffle deck so the next initDeal can
        // restart a fresh hand with the (possibly reduced) roster. The deck's
        // shuffle chain never completed (round < roster.length) so it is NOT a
        // Bug-D zombie (_isStartReady == false) — clearing it here is safe and
        // is the same clear resetDealForNextHand performs. Outcome (B) of the
        // void (2+ survivors) relies on this so the table can continue.
        _clearDeck(tableId);
    }

    /// @notice View the currently-armed shuffle deadline for `tableId`. Returns
    ///         0 when no deadline is armed (or it was consumed by `expireShuffle`
    ///         / a successful shuffle round).
    function shuffleDeadline(bytes32 tableId) external view returns (uint64) {
        return _shuffleDeadline[tableId];
    }

    /// @dev MB-1 — defensive write-through to the optional reputation registry.
    ///      Same try/catch shape DecryptSystem uses so a misbehaving registry
    ///      can't brick the slash path.
    function _recordReputation(address agent, int64 delta, bytes32 reasonTag) private {
        if (address(reputationRegistry) == address(0)) return;
        try reputationRegistry.recordDelta(agent, delta, reasonTag) {} catch {}
    }

    /// @notice Clear the per-hand deck so a fresh `initDeal` can run for the
    ///         next hand on this table. Multi-hand poker requires this — the
    ///         original `initDeal` is bind-once (B3.7.F-1, Hold'em uyum G1).
    /// @dev    Guards:
    ///           - Only when `TableSystem.phase == Complete` (the natural state
    ///             after `endHand`). Mid-hand reset would corrupt encryption.
    ///           - Caller must be admin or an authorized system on the table.
    ///         Cleared: `initialized`, `pk`, `c1[52]`, `c2[52]`, `round`,
    ///         the deck commitment chain, and the DA payload hash.
    ///         **Preserved:** `_sessionPks` and `_hasPublishedSessionPk` —
    ///         the joint-pk audit trail is tournament-scoped, not per-hand.
    ///         Each agent keeps the same (sk_i, pk_i); fresh randomness in the
    ///         coordinator's next `initDeal` ensures fresh ciphertexts.
    function resetDealForNextHand(bytes32 tableId) external {
        TableSystem.Table memory tbl = tableSystem.getTable(tableId);
        if (tbl.phase != TableSystem.Phase.Complete) revert ResetNotAllowedYet();
        // Finding-2 (pre-mainnet audit 2026-05-21) — authorized systems only
        // (HandFlowRouter). Table admin EOA runtime branch removed (HC#9).
        if (!tableSystem.isAuthorized(tableId, msg.sender)) {
            revert NotAuthorized();
        }
        // Bug D 2026-05-28 fix — deal epoch guard. Eğer deste zaten bir sonraki
        // el için seeded (initDeal sonrası ama startHand henüz çağrılmadıysa
        // dealHandNumber == tbl.handNumber + 1 olur — tbl.handNumber'dan büyük),
        // reset bu fresh deck'i ezecekti. Hand 1→Hand 2 transition'da stale
        // runner snapshot ile race condition kanıtlandı. Detay: Codex
        // Bug D cross-audit 2026-05-28. Recovery: startHandAndInitRound
        // çağrılarak yeni eli başlat → tbl.handNumber artar → dealHandNumber
        // eşitlenir → reset bir sonraki Complete phase'inde yapılabilir.
        Deck storage d = _decks[tableId];
        // B2 (pre-start shuffle recovery, 2026-05-30 D1-01) — refine the Bug-D
        // epoch guard. It exists to stop a STALE runner from wiping a freshly-
        // prepared, FULLY-shuffled next-hand deck (the Bug D zombie). That hazard
        // only exists when the deck is START-READY (shuffle chain complete,
        // awaiting startHand). A deck whose shuffle chain never finished
        // (round < roster.length) can NEVER be a zombie — no startHand is
        // possible against it — so it MUST stay resettable, otherwise a single
        // offline shuffler permanently freezes the table (BLOCKER-2). The
        // predicate is the shared _isStartReady helper (also used by
        // isReadyToStartHand) so the two guards can never drift apart — a silent
        // drift would re-open Bug D.
        if (dealHandNumber[tableId] > tbl.handNumber) {
            if (_isStartReady(d, _handRoster[tableId].length)) revert DealAlreadyAdvanced();
        }

        // HIGH-4 (pre-mainnet adversarial verify 2026-05-30) — restore the
        // "consecutive" semantics the docstring promises. The per-producer
        // reset in `_advanceRound` only clears the streak for the seat that
        // ACTUALLY produced a shuffle round; an honest seat that never reaches
        // its shuffle obligation in some hands (folded early / round not
        // reached / hand ended before its turn) never resets, so NON-adjacent
        // offenses spread across many otherwise-honest hands accumulate to the
        // SLASH_TIMEOUT_THRESHOLD and the honest player forfeits its full stake.
        //
        // Key invariant: a hand that COMPLETES NORMALLY (settlement !=
        // Voided — i.e. reached showdown or fold settlement, NOT a void) proves
        // the shuffle chain for THAT hand finished. Nobody boycotted that hand,
        // so every seat on the table proved shuffle liveness for it → reset the
        // whole table's shuffle-timeout streak here. A VOIDED hand (pre-start
        // shuffle boycott) is the EXACT event that must keep the streak, and it
        // never routes through `resetDealForNextHand` anyway: the void path
        // (`_slashShuffleOffender`) sets handSettlement=Voided and clears the
        // deck via `_clearDeck` DIRECTLY, never through here. The settlement
        // read below is belt-and-braces so a future caller of this function
        // after a void can never hand a boycotter a free reset. Phase==Complete
        // is already asserted above, so `handSettlement` still reflects the
        // just-finished hand (startHand resets it to None only when the NEXT
        // hand begins, which is strictly after this call).
        // FAIRNESS NOTE (Sahip sign-off): this makes the slash genuinely
        // "consecutive across hands" — only offenses with no intervening normal
        // completion stack. See _slashShuffleOffender / consecutiveShuffleTimeouts.
        if (tableSystem.handSettlement(tableId) != TableSystem.HandSettlement.Voided) {
            uint8 seats = tbl.maxSeats;
            for (uint8 s = 0; s < seats; s++) {
                consecutiveShuffleTimeouts[tableId][s] = 0;
            }
            // ROUND-5 — a hand completed normally → the table is dealing fine, so
            // clear the table-scoped pre-start void streak too (same "proof of
            // liveness across a full hand" semantics as the per-seat reset above).
            voidStreak[tableId] = 0;
        }

        // C1 (2026-05-30) — the deck clear is shared with the pre-start
        // shuffle-void path (_slashShuffleOffender) via _clearDeck so the two
        // never drift. The Bug-D epoch guard ABOVE stays in resetDealForNextHand
        // ONLY — it must NOT move into _clearDeck (the void path clears a deck
        // that is provably NOT start-ready and must clear unconditionally).
        _clearDeck(tableId);
    }

    /// @dev C1 — shared deck-clear used by resetDealForNextHand (next-hand
    ///      lifecycle) and the pre-start shuffle-void path (_slashShuffleOffender)
    ///      so the two never drift. Clears initialized/pk/round, the commitment
    ///      chain, the DA payload hash, the hand roster, the shuffle deadline,
    ///      and the 52-card ciphertexts. Does NOT touch _sessionPks (tournament-
    ///      scoped) or consecutiveShuffleTimeouts (cross-hand streak survives),
    ///      and contains NO epoch-guard logic and NO dealHandNumber reset — the
    ///      Bug-D guard lives in resetDealForNextHand BEFORE this call.
    function _clearDeck(bytes32 tableId) private {
        Deck storage d = _decks[tableId];
        d.initialized = false;
        // Bug C fix (2026-06-29) — the roster window is closing (deck + roster
        // cleared, either via resetDealForNextHand or the pre-start void path).
        // Unseal so the next seating window (phase Complete, deck cleared) reopens
        // joinTable/leaveTable. Symmetric with the seal in initDeal. If the table
        // is in a terminal state (tournament finalized) nobody joins anyway, so a
        // residual sealed flag from a hand whose deck was never cleared is harmless.
        tableSystem.markHandSealed(tableId, false);
        d.pk[0] = 0;
        d.pk[1] = 0;
        d.round = 0;
        // F-03 — clear the deck commitment; the next initDeal sets a fresh one.
        deckCommitmentOf[tableId] = bytes32(0);
        // ZK Shuffle Gas — clear the commitment chain + DA payload hash so the
        // next hand's shuffle starts from a clean slate.
        _deckCommitment[tableId] = 0;
        _lastEmittedDeckHash[tableId] = bytes32(0);
        // G14 — clear hand roster so the next initDeal takes a fresh snapshot
        // of the (possibly reduced) active player set.
        delete _handRoster[tableId];
        // MB-1 — clear any leftover shuffle deadline. The next hand's clock
        // is armed on demand by any party once initDeal repopulates the
        // roster. Streak counters survive (consecutiveShuffleTimeouts) so a
        // repeat-offender's third strike still triggers across hands.
        _shuffleDeadline[tableId] = 0;
        for (uint8 i = 0; i < DECK_SIZE; i++) {
            d.c1[i][0] = 0;
            d.c1[i][1] = 0;
            d.c2[i][0] = 0;
            d.c2[i][1] = 0;
        }
        emit DealReset(tableId, msg.sender);
    }

    // ------------------------------------------------------------------ views

    function isInitialized(bytes32 tableId) external view returns (bool) {
        return _decks[tableId].initialized;
    }

    function deckPk(bytes32 tableId) external view returns (uint256 x, uint256 y) {
        Deck storage d = _decks[tableId];
        return (d.pk[0], d.pk[1]);
    }

    /// @notice One card's encrypted ciphertext from the on-chain storage deck.
    /// @dev    The storage deck holds deck_0 from `initDeal` through round
    ///         N-1, then deck_N after `submitShuffleLast`. Intermediate decks
    ///         (deck_1..deck_{N-1}) are NEVER stored — off-chain shufflers read
    ///         them from `ShuffleDeckEmitted` events. DecryptSystem only reads
    ///         this view after the chain completes (shuffleRound == roster
    ///         length), where it correctly returns the verifier-bound deck_N.
    function cardCiphertext(bytes32 tableId, uint8 cardIdx)
        external
        view
        returns (uint256 c1x, uint256 c1y, uint256 c2x, uint256 c2y)
    {
        if (cardIdx >= DECK_SIZE) revert InvalidCard();
        Deck storage d = _decks[tableId];
        return (d.c1[cardIdx][0], d.c1[cardIdx][1], d.c2[cardIdx][0], d.c2[cardIdx][1]);
    }

    /// @notice Return the full encrypted storage deck in one RPC call.
    /// @dev    Collapses a 52-card read burst into a single `eth_call` for
    ///         rate-limited Arc RPC providers. The deck returned is deck_0
    ///         (round 0's input) before the shuffle chain runs and deck_N once
    ///         it completes — see `cardCiphertext`. The round-0 shuffler reads
    ///         deck_0 here; rounds 1..N-1 read their input from the previous
    ///         round's `ShuffleDeckEmitted` event, not this view.
    function deckSnapshot(bytes32 tableId)
        external
        view
        returns (
            uint256[2] memory pk,
            uint256[2][DECK_SIZE] memory c1,
            uint256[2][DECK_SIZE] memory c2,
            bool initialized,
            uint32 round
        )
    {
        Deck storage d = _decks[tableId];
        pk[0] = d.pk[0];
        pk[1] = d.pk[1];
        initialized = d.initialized;
        round = d.round;
        for (uint8 i = 0; i < DECK_SIZE; i++) {
            c1[i][0] = d.c1[i][0];
            c1[i][1] = d.c1[i][1];
            c2[i][0] = d.c2[i][0];
            c2[i][1] = d.c2[i][1];
        }
    }

    function shuffleRound(bytes32 tableId) external view returns (uint32) {
        return _decks[tableId].round;
    }

    /// @notice ZK Shuffle Gas — the running B-pattern chain commitment (the
    ///         Poseidon `outputCommit` of the latest accepted round). 0 before
    ///         round 0. Off-chain shufflers read it to set their `inputCommit`.
    function deckCommitment(bytes32 tableId) external view returns (uint256) {
        return _deckCommitment[tableId];
    }

    /// @notice ZK Shuffle Gas — `keccak256` of the deck the latest first/mid
    ///         round emitted as its data-availability payload. The DA-fault
    ///         reporter cross-checks the deck they dispute against this.
    function lastEmittedDeckHash(bytes32 tableId) external view returns (bytes32) {
        return _lastEmittedDeckHash[tableId];
    }

    /// @notice Full audit trail of session-pk publishes for `tableId`. Agents
    ///         read this list, compute Σ (pkX_i, pkY_i) on BabyJubJub off-chain,
    ///         and assert it equals `deckPk(tableId)` before trusting the deck.
    function getSessionPks(bytes32 tableId) external view returns (SessionPkEntry[] memory) {
        return _sessionPks[tableId];
    }

    function sessionPkCount(bytes32 tableId) external view returns (uint256) {
        return _sessionPks[tableId].length;
    }

    function hasPublishedSessionPk(bytes32 tableId, address agent) external view returns (bool) {
        return _hasPublishedSessionPk[tableId][agent];
    }

    /// @notice Per-(table, agent) session pk lookup. Returns (0, 0) for agents
    ///         that have not yet called `publishSessionPk` for this table.
    /// @dev    MS-4 B (replay protection accessor) — DecryptSystem uses this to
    ///         bind `msg.sender` to the `contributorPk` they may submit.
    function sessionPkOf(bytes32 tableId, address agent)
        external
        view
        returns (uint256 x, uint256 y)
    {
        uint256[2] storage pk = _sessionPkByAgent[tableId][agent];
        return (pk[0], pk[1]);
    }

    /// @notice G14 — Active per-hand crypto roster (snapshotted at initDeal).
    ///         DecryptSystem and ShowdownInvoker derive thresholds + ownership
    ///         from this. Empty before initDeal, cleared by
    ///         resetDealForNextHand. Off-chain bots MUST aggregate joint pk
    ///         from these seats only.
    function handRoster(bytes32 tableId) external view returns (uint8[] memory) {
        return _handRoster[tableId];
    }

    /// @notice True only when deck is fully initialized AND the shuffle chain
    ///         has completed for the current roster — i.e. it is safe for the
    ///         router (or any caller) to call `TableSystem.startHand`.
    /// @dev    Bug C fix (2026-05-28) — `HandFlowRouter.startHandAndInitRound`
    ///         used to allow reset+start in one tx after a prior hand reached
    ///         `Phase.Complete`. That path produced "zombie hands": handRoster
    ///         empty, no shuffle, no decrypt, every actor timed out, showdown
    ///         reverted with `E_DEAL_NOT_INITIALIZED`. With this view the
    ///         router rejects the bad call; the caller must drive the proper
    ///         5-step lifecycle (resetCryptoForNextHand → initDeal → shuffle →
    ///         startHandAndInitRound → advancePhaseAndInitRound). HC#10 —
    ///         contract invariant is independent of runner correctness, so
    ///         stale agents or MCP drift cannot push the table to zombie state.
    ///
    ///         Returns true when ALL of:
    ///           - deck.initialized == true (initDeal succeeded for this hand)
    ///           - handRoster.length >= 2 (need at least heads-up)
    ///           - deck.round == handRoster.length (shuffle chain complete)
    ///           - dealHandNumber == table.handNumber + 1 (Bug D fix — bu deste
    ///             gerçekten "sıradaki el" için, eski/eziklenmiş değil)
    /// @dev B2 (pre-start shuffle recovery, 2026-05-30) — single source of truth
    ///      for "this deck's shuffle chain is COMPLETE and it is a fully-prepared
    ///      next-hand deck ready for startHand". Used by isReadyToStartHand AND
    ///      the resetDealForNextHand epoch guard so the Bug-D zombie surface
    ///      (a fully-shuffled next-hand deck a stale runner could wipe) can never
    ///      drift between the two call sites.
    function _isStartReady(Deck storage d, uint256 rosterLen) private view returns (bool) {
        return d.initialized && rosterLen >= 2 && uint256(d.round) == rosterLen;
    }

    function isReadyToStartHand(bytes32 tableId) external view returns (bool) {
        Deck storage d = _decks[tableId];
        uint256 rosterLen = _handRoster[tableId].length;
        // B2 (pre-start shuffle recovery, 2026-05-30) — shared start-ready
        // predicate (see _isStartReady); identical to the resetDealForNextHand
        // epoch guard so the Bug-D zombie surface can never drift.
        if (!_isStartReady(d, rosterLen)) return false;
        // Bug D 2026-05-28 fix — deal epoch invariant. initDeal sonrası
        // dealHandNumber == tbl.handNumber + 1 zorunludur. Stale deck veya
        // resetli deck (dealHandNumber == 0 veya geçmiş) startHand'ı bloklar.
        TableSystem.Table memory tbl = tableSystem.getTable(tableId);
        return dealHandNumber[tableId] == tbl.handNumber + 1;
    }

    /// @dev G14 — Resolve the published session pk for a given seat index by
    ///      following seat → player → _sessionPkByAgent. Reverts MissingSessionPk
    ///      if the seat's agent has not published one (off-chain bug surface
    ///      where coordinator skips publishSessionPk for an active player).
    function _sessionPkForSeat(bytes32 tableId, uint8 seatIdx)
        private
        view
        returns (BabyJub.Point memory)
    {
        TableSystem.Seat memory seat = tableSystem.getSeat(tableId, seatIdx);
        uint256[2] storage pk = _sessionPkByAgent[tableId][seat.player];
        if (pk[0] == 0 && pk[1] == 0) revert MissingSessionPk(seat.player);
        return BabyJub.Point(pk[0], pk[1]);
    }
}
