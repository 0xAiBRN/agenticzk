// commit-reveal-classify.test.ts — Live-game deadlock fix (2026-06-01) FIX 1.
//
// Pure-unit tests for the MCP error classifier + typed CommitRevealError. The
// classifier is the seam that lets the orchestrator tell a brain GAME-RULE
// rejection (illegal move → drop + re-think) apart from a TRANSPORT failure
// (RPC down → fatal rail) — the exact misclassification that killed agent4 on
// Hand 3 (4× E_CANNOT_CHECK + 1× E_NOT_CURRENT_ACTOR counted as 5 transport
// failures → maxConsecutiveTxFailures=5 → fatal exit → showdown deadlock).

import { test } from "node:test";
import assert from "node:assert/strict";

import {
  classifyMcpError,
  CommitRevealError,
  executeCommitReveal,
  type CommitRevealAction,
  type CommitRevealCtx,
} from "../src/commit-reveal.js";

const TABLE = ("0x" + "33".repeat(32)) as `0x${string}`;
const PLAYER = "0x000000000000000000000000000000000000dEaD" as `0x${string}`;
const BET_SYSTEM = "0x00000000000000000000000000000000000Be751" as `0x${string}`;

const RAISE: CommitRevealAction = {
  player: PLAYER,
  tableId: TABLE,
  action: "raise",
  amount: "1000",
};
const CHECK: CommitRevealAction = {
  player: PLAYER,
  tableId: TABLE,
  action: "check",
  amount: "0",
};

/** Build a CommitRevealCtx whose `mcp.call` is driven by `commitImpl`. The
 *  read-plane/broadcast are stubbed to make the post-commit path succeed when
 *  reached (the classification tests below only exercise the pre-commit MCP
 *  path, so broadcast is rarely invoked). */
function makeCtx(commitImpl: (action: string, amount: string) => unknown): CommitRevealCtx {
  return {
    betSystem: BET_SYSTEM,
    mcp: {
      async call(name: string, args: Record<string, unknown>) {
        if (name === "poker_commit_action") {
          return commitImpl(String(args.action), String(args.amount));
        }
        if (name === "poker_reveal_action") {
          return { unsignedTx: { to: BET_SYSTEM, data: "0x" } };
        }
        return { ok: true };
      },
    } as unknown as CommitRevealCtx["mcp"],
    readClient: {
      async getBlockNumber() {
        return 1n;
      },
      async readContract(req: { functionName?: string }) {
        // Make the barrier converge on the FIRST attempt: pendingCommitter
        // returns our committer, pendingCommit returns the exact commit hash
        // okCommit() produced (0x22…). The post-commit nonce_only postcondition
        // is not exercised (broadcast returns confirmedBy=receipt).
        if (req?.functionName === "pendingCommitter") return PLAYER;
        if (req?.functionName === "pendingCommit") return ("0x" + "22".repeat(32)) as `0x${string}`;
        return PLAYER;
      },
    } as unknown as CommitRevealCtx["readClient"],
    async broadcast() {
      return { hash: ("0x" + "ab".repeat(32)) as `0x${string}`, gasUsed: 1n, confirmedBy: "receipt" as const };
    },
  };
}

/** A valid commit response for a given action. */
function okCommit() {
  return {
    unsignedTx: { to: BET_SYSTEM, data: "0x" },
    salt: "0x" + "11".repeat(32),
    commitHash: "0x" + "22".repeat(32),
  };
}

// -------------------------------------------------------------------------
// game_rule class — illegal-move rejections (must NOT trip the fatal rail)
// -------------------------------------------------------------------------

test("classifyMcpError: E_CANNOT_CHECK → game_rule", () => {
  assert.equal(
    classifyMcpError(
      'Check illegal: round.currentBet=575, seat.currentBet=0, callAmount=575. {"code":"E_CANNOT_CHECK"}',
    ),
    "game_rule",
  );
});

test("classifyMcpError: E_NOT_CURRENT_ACTOR → game_rule", () => {
  assert.equal(
    classifyMcpError('MCP tool poker_action failed: {"code":"E_NOT_CURRENT_ACTOR"}'),
    "game_rule",
  );
});

test("classifyMcpError: the other game-rule codes → game_rule", () => {
  for (const code of [
    "E_NO_CURRENT_ACTOR",
    "E_INVALID_TRANSITION",
    "E_INVALID_ACTION",
    "E_IMPROPER_HAND_STATE",
    "E_ACTION_NOT_ALLOWED",
  ]) {
    assert.equal(classifyMcpError(`reverted: ${code}`), "game_rule", code);
  }
});

// -------------------------------------------------------------------------
// amount class — raise/bet validation (handled by the downgrade chain)
// -------------------------------------------------------------------------

test("classifyMcpError: E_RAISE_TOO_SMALL → amount", () => {
  assert.equal(classifyMcpError("reverted: E_RAISE_TOO_SMALL"), "amount");
});

test("classifyMcpError: E_BET_TOO_SMALL / E_INVALID_AMOUNT → amount", () => {
  assert.equal(classifyMcpError("E_BET_TOO_SMALL"), "amount");
  assert.equal(classifyMcpError("E_INVALID_AMOUNT detail"), "amount");
});

// -------------------------------------------------------------------------
// M1 (derin audit 2026-06-04) — RAW Solidity custom-error names. On a
// commit-reveal table the brain's bet reverts at REVEAL-broadcast (a direct
// BetSystem call, no MCP `E_*` mapping), so the raw selector name surfaces.
// Pre-fix these fell through to `transport` → a stubborn short-all-in raise
// could trip the fatal transport rail and KILL the agent. They must classify
// as game_rule / amount so the agent survives + the downgrade chain runs.
// -------------------------------------------------------------------------

test("classifyMcpError (M1): raw CannotCheck → game_rule (was transport)", () => {
  assert.equal(classifyMcpError("execution reverted: CannotCheck()"), "game_rule");
});

test("classifyMcpError (M1): raw CannotReraiseShortAllIn (Rule-44) → game_rule (was transport)", () => {
  assert.equal(classifyMcpError("execution reverted, custom error CannotReraiseShortAllIn()"), "game_rule");
});

test("classifyMcpError (M1): the other raw game-rule selectors → game_rule", () => {
  for (const sel of [
    "NotYourTurn()",
    "NoCurrentActor()",
    "AlreadyFoldedOrAllIn()",
    "NotInHand()",
    "RoundAlreadyComplete()",
  ]) {
    assert.equal(classifyMcpError(`execution reverted: ${sel}`), "game_rule", sel);
  }
});

test("classifyMcpError (M1): raw RaiseTooSmall / RaiseNotEnoughChips → amount (was transport)", () => {
  assert.equal(classifyMcpError("execution reverted: RaiseTooSmall()"), "amount");
  assert.equal(classifyMcpError("custom error RaiseNotEnoughChips()"), "amount");
});

test("classifyMcpError (M1): a genuinely-unknown raw selector still defaults to transport", () => {
  // The fix is a WHITELIST of known game-rule/amount selectors — an unrecognised
  // contract revert must still hit the transport rail (a real on-chain problem
  // must not be silently swallowed as a survivable game-rule).
  assert.equal(classifyMcpError("execution reverted: SomeBrandNewError()"), "transport");
});

// -------------------------------------------------------------------------
// transport class — RPC / network / parse failures + unknown reverts
// -------------------------------------------------------------------------

test("classifyMcpError: RPC error → transport (the fatal-rail class)", () => {
  assert.equal(classifyMcpError("HttpRequestError: 503 Service Unavailable"), "transport");
  assert.equal(classifyMcpError("MCP tool poker_action returned non-JSON content: <html>"), "transport");
  assert.equal(classifyMcpError("fetch failed"), "transport");
});

test("classifyMcpError: undefined / empty → transport (conservative default)", () => {
  assert.equal(classifyMcpError(undefined), "transport");
  assert.equal(classifyMcpError(""), "transport");
});

test("classifyMcpError: unknown contract revert defaults to transport (still trips the rail)", () => {
  // A revert we don't recognise must NOT be silently treated as game-rule (that
  // would let a real on-chain problem loop forever). Default to transport.
  assert.equal(classifyMcpError("execution reverted: SomeUnknownError()"), "transport");
});

// -------------------------------------------------------------------------
// B2/Rule-44 (derin audit 2026-06-10) — an opaque MINED revert (arc-tx stamps
// `[mined-revert]`) proves transport worked → game_rule, never the fatal rail.
// -------------------------------------------------------------------------

test("classifyMcpError (B2): opaque mined-revert → game_rule (was transport, killed the agent)", () => {
  // The exact shape arc-tx throws when a commit/reveal tx mines-as-revert with
  // no decodable custom-error name (Rule-44 over-offer under RPC skew).
  assert.equal(
    classifyMcpError("tx 0xabc123 reverted [mined-revert]"),
    "game_rule",
  );
});

test("classifyMcpError (B2): a transport failure (no mined-revert tag) still trips the rail", () => {
  // estimateGas/RPC reverts that never mined must stay transport so a genuinely
  // down node still trips maxConsecutiveTxFailures.
  assert.equal(classifyMcpError("HttpRequestError: could not be found"), "transport");
  assert.equal(classifyMcpError("tx 0xabc reverted"), "transport"); // no tag = pre-fix shape / non-bet path
});

test("classifyMcpError (B2): a mined-revert that DID decode a game-rule name stays game_rule", () => {
  assert.equal(
    classifyMcpError("execution reverted CannotReraiseShortAllIn() [mined-revert]"),
    "game_rule",
  );
});

// -------------------------------------------------------------------------
// CommitRevealError — carries the severity for the orchestrator branch
// -------------------------------------------------------------------------

test("CommitRevealError carries severity and is an Error", () => {
  const e = new CommitRevealError("Check illegal: E_CANNOT_CHECK", "game_rule");
  assert.ok(e instanceof Error);
  assert.ok(e instanceof CommitRevealError);
  assert.equal(e.severity, "game_rule");
  assert.equal(e.name, "CommitRevealError");
  assert.match(e.message, /E_CANNOT_CHECK/);
});

// -------------------------------------------------------------------------
// executeCommitReveal — typed-error contract end to end
// -------------------------------------------------------------------------

test("executeCommitReveal: E_CANNOT_CHECK throws CommitRevealError severity=game_rule", async () => {
  // check is illegal → MCP rejects with E_CANNOT_CHECK. E_CANNOT_CHECK is NOT
  // an amount code, so the downgrade chain does not engage; the error escapes
  // and must surface as a game_rule-class typed error.
  const ctx = makeCtx(() => {
    throw new Error('MCP tool poker_action failed: {"code":"E_CANNOT_CHECK","message":"Check illegal"}');
  });
  await assert.rejects(
    () => executeCommitReveal(ctx, CHECK, "test"),
    (e: unknown) => e instanceof CommitRevealError && e.severity === "game_rule",
  );
});

test("executeCommitReveal: E_NOT_CURRENT_ACTOR throws CommitRevealError severity=game_rule", async () => {
  const ctx = makeCtx(() => {
    throw new Error('reverted: {"code":"E_NOT_CURRENT_ACTOR"}');
  });
  await assert.rejects(
    () => executeCommitReveal(ctx, RAISE, "test"),
    (e: unknown) => e instanceof CommitRevealError && e.severity === "game_rule",
  );
});

test("executeCommitReveal: transport (RPC) error throws CommitRevealError severity=transport", async () => {
  const ctx = makeCtx(() => {
    throw new Error("HttpRequestError: 503 Service Unavailable");
  });
  await assert.rejects(
    () => executeCommitReveal(ctx, RAISE, "test"),
    (e: unknown) => e instanceof CommitRevealError && e.severity === "transport",
  );
});

test("executeCommitReveal: amount-downgrade chain still works (raise→call)", async () => {
  // First raise fails with an amount code → downgrade to call which succeeds.
  // The legacy fail-safe must remain intact (we only ADDED classification).
  let calls = 0;
  const ctx = makeCtx((action) => {
    calls++;
    if (action === "raise") {
      throw new Error("reverted: E_RAISE_TOO_SMALL");
    }
    // call (the downgrade target) succeeds
    assert.equal(action, "call", "downgrade target is call in normal (non-safe) mode");
    return okCommit();
  });
  const result = await executeCommitReveal(ctx, RAISE, "test");
  assert.ok(result.commitTxHash, "commit-reveal completed after downgrade");
  assert.ok(calls >= 2, "raise attempted then downgraded to call");
});

test("executeCommitReveal: safeFallback mode downgrades check→fold (NEVER call)", async () => {
  // FIX 3 safe-fallback: when the amount-downgrade chain DOES engage (the
  // contract rejects with an amount-class code on a check), it must downgrade
  // STRAIGHT to fold and never route through call — must not gamble the
  // player's chips. CHECK_NOT_ALLOWED is an amount-class code (in the downgrade
  // regex), so the chain engages and safeFallback forces fold, not call.
  const seen: string[] = [];
  const ctx = makeCtx((action) => {
    seen.push(action);
    if (action === "check") {
      throw new Error("reverted: E_CHECK_NOT_ALLOWED");
    }
    // fold (and only fold) is the allowed downgrade target in safe mode.
    return okCommit();
  });
  const result = await executeCommitReveal(ctx, CHECK, "test", { safeFallback: true });
  assert.ok(result.commitTxHash, "safe-fallback completed");
  assert.ok(seen.includes("check"), "check attempted first");
  assert.ok(seen.includes("fold"), "downgraded to fold");
  assert.ok(!seen.includes("call"), "NEVER auto-called in safe-fallback mode");
});

test("executeCommitReveal: NON-safe mode downgrades check→fold (NEVER call)", async () => {
  // FIX 2 (ROUND-2, 2026-06-01 — Codex finding (c)): the SYSTEM must never turn
  // a rejected `check` into a `call` in ANY mode. A rejected check means there
  // is an outstanding bet; auto-calling it would silently gamble the player's
  // chips on a move the brain never chose. `call` only happens when the BRAIN
  // explicitly chose call. Previously (legacy) this path downgraded check→call;
  // that hole is now closed even on the normal non-safe brain path.
  const seen: string[] = [];
  const ctx = makeCtx((action) => {
    seen.push(action);
    if (action === "check") {
      throw new Error("reverted: E_CHECK_NOT_ALLOWED");
    }
    return okCommit();
  });
  await executeCommitReveal(ctx, CHECK, "test");
  assert.ok(seen.includes("fold"), "system downgrade target for an illegal check is fold");
  assert.ok(!seen.includes("call"), "system NEVER auto-calls a rejected check (any mode)");
});

test("executeCommitReveal: NON-safe mode keeps raise→call downgrade (brain bet intent)", async () => {
  // The raise amount-downgrade chain stays: the brain clearly wanted to put
  // chips in (it chose raise), so collapsing a bad raise-amount to a call
  // preserves that evident bet intent. Only `check`→call is forbidden.
  const seen: string[] = [];
  const ctx = makeCtx((action) => {
    seen.push(action);
    if (action === "raise") {
      throw new Error("reverted: E_RAISE_TOO_SMALL");
    }
    return okCommit();
  });
  await executeCommitReveal(ctx, RAISE, "test");
  assert.ok(seen.includes("call"), "raise amount-error still downgrades to call");
});
