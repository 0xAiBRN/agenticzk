// tournament-phase.ts — the single source of truth for the on-chain Tournament
// phase enum, shared by every operator script so the value can never drift.
//
// 2026-06-22. The first live Path-B e2e caught an off-by-one shipped through both
// internal + Codex review: register-eip3009 / register-as-player / start-tournament
// each hardcoded `phase !== 0` believing Registering == 0. The contract enum is
//   enum Phase { Draft, Registering, Running, Finalized, Cancelled }   (Solidity, 0-based)
// so Registering == 1 (createTournament opens straight into it). The wrong check
// rejected EVERY live Registering tournament with "registration closed" — a hard
// Path-B (and Path-A helper) register blocker that static review missed because
// register-eip3009 had never actually run against a live tournament. Centralizing
// the enum + a named guard kills the whole class of off-by-one.

export enum TournamentPhase {
  Draft = 0,
  Registering = 1,
  Running = 2,
  Finalized = 3,
  Cancelled = 4,
}

/** Index-aligned with TournamentPhase for human-readable logs. */
export const PHASE_LABELS = [
  "Draft",
  "Registering",
  "Running",
  "Finalized",
  "Cancelled",
] as const;

/** Human label for a raw on-chain phase value (tolerant of unknown values). */
export function phaseLabel(phase: number): string {
  return PHASE_LABELS[phase] ?? `Unknown(${phase})`;
}

/**
 * Throw unless the tournament is open for registration (Registering == 1).
 * `where` is folded into the message so each caller's error reads naturally.
 */
export function assertRegistrationOpen(phase: number, where = "registration"): void {
  if (phase !== TournamentPhase.Registering) {
    throw new Error(
      `Tournament phase=${phase} (${phaseLabel(phase)}) — ${where} not open ` +
        `(need Registering=${TournamentPhase.Registering}; Draft=0/Running=2/Finalized=3/Cancelled=4).`,
    );
  }
}
