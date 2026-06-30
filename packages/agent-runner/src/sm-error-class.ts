// Single source of truth for deciding whether a state-machine tx revert is a
// BENIGN multi-agent-protocol RACE (the agent is NOT stuck — another agent
// already performed the shared protocol obligation, the step isn't ready yet
// and a re-tick will retry, or the response is a redirect) versus a GENUINE
// failure that should feed the "genuinely-stuck-across-hands" hard rail.
//
// #45 fix (derin audit 2026-06-04): the cumulative `smTotalFailures` hard limit
// (maxConsecutiveTxFailures * 10 = 50) is a STUCK-AGENT rail. In production it
// killed agent2 after 55 CUMULATIVE benign races — 11 ShareThresholdNotMet
// (another agent's shares completed the decrypt first), 1 recover_card on a
// non-decryptable card, 6 CommitRevealRequired redirects, 2 PhaseTooEarly
// (the phase advanced under it). None of those mean the agent is stuck: the
// PROTOCOL was advancing, just not by THIS agent. Counting them toward the
// fatal rail is a false positive. The genuine "stuck across hands" case (dead
// RPC plane, an unbypassable contract guard) is still caught — those reverts do
// NOT match the benign set, so they keep feeding the rail, and the per-hand
// stuck-hand abort (STUCK_HAND_ABORT_MS) + the transport rail
// (consecutiveTxFailures) remain the primary backstops.
//
// Lives in its own leaf module (no imports) so both hand-state-machine.ts
// (emit() tags the TickOutcome) and orchestrator.ts (the tick-catch backstop)
// can use it without a circular dependency — same rationale as
// forbidden-tools.ts / llm-transient.ts.

// Matches the EXACT custom-error names Arc reverts surface (viem decodes the
// name when the ABI is in scope, which it is on the state-machine's writes) and
// their `E_`-prefixed MCP equivalents. Conservative by design: only the KNOWN
// idempotency / not-ready / redirect classes are benign; anything else
// (genuinely-stuck guards, transport faults, unknown reverts) stays fatal-rail.
const BENIGN_SM_ERROR_RE = new RegExp(
  [
    // Idempotency / "another agent already did this shared step". Every custom
    // error in the contract set whose name contains "Already" is a race
    // (AlreadyRevealed, OwnerShareAlreadySubmitted, DealAlreadyAdvanced,
    // RoundAlreadyComplete, ShuffleAlreadyComplete, HandAlreadyInProgress,
    // DeadlineAlreadyArmed, AlreadyForfeited, AlreadyJoined, AlreadySettled,
    // CommitAlreadyPending, ActionAlreadyExpired, SessionPkAlreadyPublished…).
    "Already",
    // "Not ready yet / re-tick will retry" — multi-agent timing races.
    "PhaseTooEarly",
    "ShareThresholdNotMet", // = E_NOT_ENOUGH_SHARES: peers haven't all submitted (or already finished it)
    "NotEnoughPlayersToStart",
    "ShuffleDeadlineNotArmed",
    "DeadlineNotArmed",
    // Redirect, not a rejection (single-tx path disabled → route via commit-reveal).
    "CommitRevealRequired",
    // E_-prefixed MCP forms of the same classes.
    "E_ALREADY_[A-Z_]+",
    "E_NOT_ENOUGH_SHARES",
    "E_NON_DECRYPTABLE",
    "E_PHASE_INVALID",
    "E_PHASE_TOO_EARLY",
    "E_COMMIT_REVEAL_REQUIRED",
    "E_SHARE_THRESHOLD",
    "E_DECRYPT_QUORUM_NOT_MET",
    // DB-1 (confidence-verify 2026-06-12) — a decrypt-share I already submitted
    // landed; a mined-then-retried resubmit (RPC lag / lost receipt) re-sends it
    // and the contract rejects the second copy (DecryptSystem `_shares[...][me][1]
    // != 0`). It is my own idempotent re-attempt of an ALREADY-LANDED share — a
    // benign race, not a stuck agent. Critical for the card-blindness hole-decrypt
    // path (N-1 non-owner agents racing the same shares); without this a revert
    // burst could kill an agent before the shares converged (HC#10).
    "DuplicateContributor",
    // B#1 (derin readiness 2026-06-07) — tournament no-show rescue rail. Every
    // survivor runs expireUnseated / retryTournamentFinalize permissionlessly;
    // only one wins per step and the rest revert benignly (the loser is NOT
    // stuck — another agent already advanced the tournament). "Already"-class
    // (AgentAlreadySeated) is covered above; these are the remaining races:
    "UnknownAgentInRanking",      // no-show already pruned by a peer's expireUnseated
    "NoPendingFinalize",          // finalize already retried+cleared by a peer
    "TournamentStillViable",      // cancel/expire path no longer applicable
    "SeatDeadlineNotElapsed",     // armed too early — the grace clock re-tries
    "CannotExpireBelowMinPlayers",// floor guard (forfeit park) — benign
    // Bug C (2026-06-29) — joinTable/leaveTable revert while the next hand's deck
    // is sealed (DealSystem.initDeal → startHand window). A late-booting agent that
    // tries to seat after a peer already sealed the deck is NOT stuck: the contract
    // is protecting the frozen ZK roster, and the agent simply re-attempts at the
    // next seating window (deck cleared at reset). Without this, the
    // HandRosterSealed revert fed the fatal rail and could permanently suppress the
    // join intent (Codex HC#10 item-8, MEDIUM). 0xb89bd5bf = its raw selector form
    // when Arc surfaces an undecoded custom error.
    "HandRosterSealed",
    "0xb89bd5bf",
    // NB: WrongPhase is deliberately NOT global-benign (adversarial-verify
    // 2026-06-08 LOW) — it would mask a genuine late-register fault on the
    // registerWithAuthorization path. The rescue's own WrongPhase race (a peer
    // finalized first) is bounded: the pendingFinalize gate clears on the next
    // tick, so at most one stray attempt — far below the fatal threshold.
  ].join("|"),
  "i",
);

/**
 * True when `msg` is a BENIGN state-machine race/redirect that must NOT count
 * toward the cumulative stuck-agent hard rail. Conservative: anything unmatched
 * returns `false` and keeps feeding the rail (the backstop survives).
 */
export function isBenignSmError(msg: string | undefined): boolean {
  if (!msg) return false;
  return BENIGN_SM_ERROR_RE.test(msg);
}

// #45 (live smoke 2026-06-05) — the name-based classifier above is necessary but
// NOT sufficient: a MINED-then-reverted tx surfaces as a bare, UNDECODABLE
// "tx 0x… reverted" with NO custom-error name (the revert reason isn't in the
// receipt). The live proof-1 run killed agent2 (62) AND agent4 (53) on exactly
// these — 27 `showdownReveal nonOwner`, 30 `decryptShare`, 27 `advancePhase`, …
// reverts — even though the tournament FINALIZED (the cards DID get revealed, by
// the OTHER agents). The root cause is structural: in this redundant
// multi-agent protocol EVERY agent independently attempts each SHARED on-chain
// obligation (deal / shuffle / advance / per-card decrypt / reveal / showdown /
// start / reset); only ONE wins per step and the rest revert benignly. A revert
// on one of these actions is a race BY CONSTRUCTION, so it must stay off the
// cumulative count rail regardless of whether the reason decoded. A GENUINELY
// stuck agent (dead RPC, an unbypassable guard, a hand that never progresses) is
// still caught — by the TIME-BASED stuck-hand abort (STUCK_HAND_ABORT_MS) and
// the transport rail — not by counting these structural race reverts.
// DB-1 (confidence-verify 2026-06-12): `decryptHoleForPlay` is the card-blindness
// non-owner hole-share path (each of the N-1 non-owner agents submits the SAME
// hole shares; only one wins per share, the rest race-revert — exactly like the
// community `decryptBatch` path right beside it). It was added AFTER this regex,
// so a hole-share race revert was NOT classified benign → it bumped the fatal
// tx-failure rail and could kill an agent preflop before the 14 shares converged
// → TournamentFinalized would never come (HC#10). It is structurally identical to
// the community decrypt obligation and belongs here.
const SHARED_OBLIGATION_LABEL_RE =
  /^(initDeal|shuffle|advancePhase|decryptShare|decryptBatch|decryptCommunity|decryptHoleForPlay|showdownReveal|invokeShowdown|startHand|startHandAndInitRound|resetForNextHand|armOwnerShare|expireOwnerShare|armDecrypt|expireDecrypt|expireUnseated|retryTournamentFinalize)\b/i;

/**
 * True when `label` is a SHARED protocol-obligation action that every agent
 * redundantly attempts (so a revert is a benign race the "losing" agents take).
 * Used alongside `isBenignSmError` because the mined-revert reason is usually
 * undecodable. Per-agent actions (register / joinTable / publishSessionPk) and
 * the brain's bet are deliberately EXCLUDED — a revert there is the agent's own
 * and a genuine one should still surface.
 */
export function isSharedObligationAction(label: string | undefined): boolean {
  if (!label) return false;
  return SHARED_OBLIGATION_LABEL_RE.test(label);
}
