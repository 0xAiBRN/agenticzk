import { test } from "node:test";
import assert from "node:assert/strict";
import { stuckHandVerdict, resolveStuckHandAbortMs, buildProgressSig, snapshotProgressToken } from "../src/stuck-hand.js";

const THRESH = 900_000; // 15 min default

test("stuckHandVerdict: signature change → progressed, never abort (even if long elapsed)", () => {
  const v = stuckHandVerdict({
    prevSig: "1:Preflop:Running",
    curSig: "1:Flop:Running",
    lastProgressAtMs: 0,
    nowMs: 10_000_000, // huge elapsed, but signature advanced
    thresholdMs: THRESH,
  });
  assert.equal(v.progressed, true);
  assert.equal(v.abort, false);
});

test("stuckHandVerdict: same signature, elapsed < threshold → no progress, no abort", () => {
  const v = stuckHandVerdict({
    prevSig: "1:Preflop:Running",
    curSig: "1:Preflop:Running",
    lastProgressAtMs: 1_000,
    nowMs: 1_000 + THRESH - 1,
    thresholdMs: THRESH,
  });
  assert.equal(v.progressed, false);
  assert.equal(v.abort, false);
});

test("stuckHandVerdict: same signature, elapsed EXACTLY threshold → no abort (strict >)", () => {
  const v = stuckHandVerdict({
    prevSig: "1:Preflop:Running",
    curSig: "1:Preflop:Running",
    lastProgressAtMs: 1_000,
    nowMs: 1_000 + THRESH,
    thresholdMs: THRESH,
  });
  assert.equal(v.abort, false);
});

test("stuckHandVerdict: same signature, elapsed > threshold → ABORT (the bricked-0.6.0 freeze)", () => {
  // The real scenario: TableSystem.betSystem()==0 → advancePhase reverts forever,
  // hand frozen at "1:Preflop:Running", reads keep succeeding for hours.
  const v = stuckHandVerdict({
    prevSig: "1:Preflop:Running",
    curSig: "1:Preflop:Running",
    lastProgressAtMs: 0,
    nowMs: THRESH + 1,
    thresholdMs: THRESH,
  });
  assert.equal(v.progressed, false);
  assert.equal(v.abort, true);
});

test("stuckHandVerdict: active play (signature advances each tick) NEVER aborts over long wall-clock", () => {
  // Simulate 100 ticks across 5 hours; each tick advances the betting round.
  let lastSig = "";
  let lastProgressAt = 0;
  let everAborted = false;
  for (let i = 0; i < 100; i++) {
    const curSig = `${Math.floor(i / 4)}:phase${i % 4}:Running`; // advances every tick
    const now = i * 180_000; // 3 min between ticks → 5h total, each > threshold/5
    const v = stuckHandVerdict({ prevSig: lastSig, curSig, lastProgressAtMs: lastProgressAt, nowMs: now, thresholdMs: THRESH });
    if (v.abort) everAborted = true;
    if (v.progressed) { lastSig = curSig; lastProgressAt = now; }
  }
  assert.equal(everAborted, false, "advancing signature must never trip the no-progress abort");
});

test("resolveStuckHandAbortMs: undefined / empty / NaN → default 900000", () => {
  assert.equal(resolveStuckHandAbortMs(undefined), 900_000);
  assert.equal(resolveStuckHandAbortMs(""), 900_000);
  assert.equal(resolveStuckHandAbortMs("abc"), 900_000);
  assert.equal(resolveStuckHandAbortMs("4000s"), 900_000); // NaN-ish parse
});

test("resolveStuckHandAbortMs: below min (1min) or above max (2h) → clamp to default", () => {
  assert.equal(resolveStuckHandAbortMs("59999"), 900_000); // < 60s min
  assert.equal(resolveStuckHandAbortMs("0"), 900_000);
  assert.equal(resolveStuckHandAbortMs("7200001"), 900_000); // > 2h max
});

test("resolveStuckHandAbortMs: valid in-range value passes through", () => {
  assert.equal(resolveStuckHandAbortMs("60000"), 60_000); // exactly min
  assert.equal(resolveStuckHandAbortMs("300000"), 300_000); // 5 min
  assert.equal(resolveStuckHandAbortMs("7200000"), 7_200_000); // exactly max
});

// ── Codex 2026-06-04 blocker D: table-observed progress signature ──────────────

const SIG_BASE = {
  handNumber: 1,
  tablePhase: "Preflop",
  tournamentPhase: "Running",
  currentActor: 0,
  pot: "100",
  forwardProgressCount: 0,
  stateProgressToken: "tok0",
};

// Minimal snapshot fixture for snapshotProgressToken (only the fields it reads).
function snap(over: Partial<{ shuffleRound: number; currentActor: number; phase: number; handNumber: bigint; highBet: bigint }> = {}) {
  return {
    table: { handNumber: over.handNumber ?? 1n, phase: over.phase ?? 0, currentActor: over.currentActor ?? 255 },
    round: { highBet: over.highBet ?? 0n, roundComplete: false },
    shuffleRound: over.shuffleRound ?? 0,
    deckInit: false,
    handRoster: [] as number[],
    handSettlement: 0,
    seats: [{ currentBet: 0n, handContribution: 0n, folded: false, allIn: false, chips: 1000n }],
  };
}

test("buildProgressSig: same hand+phase but advancing forwardProgressCount → DIFFERENT signature", () => {
  const a = buildProgressSig({ ...SIG_BASE, forwardProgressCount: 3 });
  const b = buildProgressSig({ ...SIG_BASE, forwardProgressCount: 4 });
  assert.notEqual(a, b, "a landed bet (count++) must change the signature even when hand+phase are constant");
});

test("buildProgressSig: currentActor change alone (other player acts) → DIFFERENT signature", () => {
  const a = buildProgressSig({ ...SIG_BASE, currentActor: 2 });
  const b = buildProgressSig({ ...SIG_BASE, currentActor: 3 }); // action moved to next seat
  assert.notEqual(a, b, "the action moving to the next seat is table-level progress");
});

test("buildProgressSig: pot growth alone (a bet landed anywhere) → DIFFERENT signature", () => {
  const a = buildProgressSig({ ...SIG_BASE, pot: "100" });
  const b = buildProgressSig({ ...SIG_BASE, pot: "350" });
  assert.notEqual(a, b, "the pot growing is table-level progress");
});

test("buildProgressSig: stateProgressToken change alone (shuffle/deal advances) → DIFFERENT signature", () => {
  const a = buildProgressSig({ ...SIG_BASE, stateProgressToken: "shuf3" });
  const b = buildProgressSig({ ...SIG_BASE, stateProgressToken: "shuf4" }); // an opponent shuffled
  assert.notEqual(a, b, "a non-betting phase advancing (e.g. shuffleRound) is progress");
});

test("buildProgressSig: identical inputs → identical signature; all-undefined renders ?", () => {
  assert.equal(buildProgressSig({ ...SIG_BASE }), buildProgressSig({ ...SIG_BASE }));
  assert.equal(
    buildProgressSig({
      handNumber: undefined,
      tablePhase: undefined,
      tournamentPhase: undefined,
      currentActor: undefined,
      pot: undefined,
      forwardProgressCount: 0,
      stateProgressToken: undefined,
    }),
    "?:?:?:?:?:0:?",
  );
});

test("Codex round-2 PoC: 8-handed preflop, OTHER 7 players act (3min each, 21min), OUR counter STATIC → NEVER aborts", () => {
  // The action moving seat-by-seat (currentActor) re-arms the clock even though
  // handNumber/phase/our-counter stay constant.
  let lastSig = "";
  let lastProgressAt = 0;
  let everAborted = false;
  for (let seat = 0; seat < 8; seat++) {
    const now = seat * 180_000; // 3 min per player → 21 min (> 15min threshold)
    const curSig = buildProgressSig({ ...SIG_BASE, currentActor: seat, forwardProgressCount: 1 });
    const v = stuckHandVerdict({ prevSig: lastSig, curSig, lastProgressAtMs: lastProgressAt, nowMs: now, thresholdMs: 900_000 });
    if (v.abort) everAborted = true;
    if (v.progressed) { lastSig = curSig; lastProgressAt = now; }
  }
  assert.equal(everAborted, false, "other players acting (currentActor advancing) must keep the live hand alive");
});

test("Codex round-3 PoC: SHUFFLE phase, OTHER 7 opponents shuffle one-by-one (150s each, 1050s), betting fields STATIC → NEVER aborts", () => {
  // The round-3 false-abort: during the sequential mental-poker shuffle, betting
  // fields are inert — currentActor=0xFF, pot="0", and our own counter is static
  // after we shuffled. The ONLY thing advancing is shuffleRound, surfaced via the
  // state-machine progress token. It must re-arm the clock.
  let lastSig = "";
  let lastProgressAt = 0;
  let everAborted = false;
  for (let round = 1; round <= 7; round++) {
    const now = round * 150_000; // 150s per opponent shuffle → 1050s = 17.5min (> 15min)
    const curSig = buildProgressSig({
      ...SIG_BASE,
      tablePhase: "Shuffle",
      currentActor: 255, // 0xFF — no betting actor during shuffle
      pot: "0",
      forwardProgressCount: 1, // we shuffled once; static while we wait
      stateProgressToken: snapshotProgressToken(snap({ shuffleRound: round, currentActor: 255 })),
    });
    const v = stuckHandVerdict({ prevSig: lastSig, curSig, lastProgressAtMs: lastProgressAt, nowMs: now, thresholdMs: 900_000 });
    if (v.abort) everAborted = true;
    if (v.progressed) { lastSig = curSig; lastProgressAt = now; }
  }
  assert.equal(everAborted, false, "shuffleRound advancing (opponents shuffling) must keep the live hand alive");
});

test("snapshotProgressToken: shuffleRound change → DIFFERENT token; identical snapshot → identical token", () => {
  assert.notEqual(snapshotProgressToken(snap({ shuffleRound: 3 })), snapshotProgressToken(snap({ shuffleRound: 4 })));
  assert.equal(snapshotProgressToken(snap({ shuffleRound: 5 })), snapshotProgressToken(snap({ shuffleRound: 5 })));
});

test("snapshotProgressToken: a seat's bet/contribution change → DIFFERENT token (betting progress)", () => {
  const a = snapshotProgressToken(snap());
  const withBet = { ...snap(), seats: [{ currentBet: 250n, handContribution: 250n, folded: false, allIn: false, chips: 750n }] };
  assert.notEqual(a, snapshotProgressToken(withBet));
});

test("bricked freeze: EVERYTHING static incl. stateProgressToken (advancePhase reverts) → ABORT", () => {
  // advancePhase reverts BetSystemNotConfigured every tick — nothing moves
  // anywhere: betting fields, our counter, AND the snapshot token are all frozen.
  const frozen = buildProgressSig({ ...SIG_BASE, currentActor: 2, pot: "300", forwardProgressCount: 5, stateProgressToken: "frozen-token" });
  const v = stuckHandVerdict({ prevSig: frozen, curSig: frozen, lastProgressAtMs: 0, nowMs: 900_001, thresholdMs: 900_000 });
  assert.equal(v.abort, true, "a truly frozen table (nothing moves anywhere) must still abort");
});
