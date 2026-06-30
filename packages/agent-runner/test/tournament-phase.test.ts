// tournament-phase.test.ts — lock the Phase enum against the 2026-06-22 off-by-one
// (Registering is 1, not 0) that broke live Path-B registration.

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  TournamentPhase,
  PHASE_LABELS,
  phaseLabel,
  assertRegistrationOpen,
} from "../src/tournament-phase.js";

test("TournamentPhase matches the Solidity enum (Draft=0, Registering=1, …)", () => {
  // Mirrors TournamentOrchestrator.sol: enum Phase { Draft, Registering, Running, Finalized, Cancelled }
  assert.equal(TournamentPhase.Draft, 0);
  assert.equal(TournamentPhase.Registering, 1);
  assert.equal(TournamentPhase.Running, 2);
  assert.equal(TournamentPhase.Finalized, 3);
  assert.equal(TournamentPhase.Cancelled, 4);
});

test("PHASE_LABELS is index-aligned with the enum", () => {
  assert.equal(PHASE_LABELS[TournamentPhase.Registering], "Registering");
  assert.equal(PHASE_LABELS[TournamentPhase.Running], "Running");
  assert.equal(phaseLabel(1), "Registering");
  assert.equal(phaseLabel(99), "Unknown(99)");
});

test("assertRegistrationOpen passes ONLY for Registering(1)", () => {
  assert.doesNotThrow(() => assertRegistrationOpen(TournamentPhase.Registering));
  // The exact bug: Draft(0) must NOT be treated as open.
  assert.throws(() => assertRegistrationOpen(0), /phase=0 \(Draft\).*not open/);
  assert.throws(() => assertRegistrationOpen(2), /phase=2 \(Running\).*not open/);
  assert.throws(() => assertRegistrationOpen(3), /Finalized/);
});

test("assertRegistrationOpen folds the caller context into the message", () => {
  assert.throws(
    () => assertRegistrationOpen(2, "kayıt"),
    /kayıt not open/,
  );
});
