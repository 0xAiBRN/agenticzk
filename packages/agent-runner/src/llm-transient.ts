// Single source of truth for deciding whether a thrown LLM-provider error is
// TRANSIENT (an upstream hiccup the agent should skip-and-continue on) versus a
// genuine fault (our bug — must surface). Lives in its own leaf module so both
// brain.ts and orchestrator.ts can import the classifier without re-introducing
// the brain.ts ⇄ orchestrator.ts value-import cycle (same rationale as
// forbidden-tools.ts).
//
// #1 fix (2026-06-04, MEMORY open-item #1): a transient OpenRouter
// `400 Provider returned error` killed an agent process mid-tournament
// (smoke-v3-allinfix run-2, agent1, think turn=447). `Brain.callWithRetry`
// (brain.ts) only retries the TRANSIENT_STATUS set {408,429,500,502,503,504} —
// a 400 is NOT in it, so the provider error re-throws immediately and, pre-fix,
// escaped `Orchestrator.think()` straight to `process.exit(1)`. The tournament
// only finalized by luck (3 survivors + the liveness rail skipped the dead
// seat); on mainnet a couple of simultaneous 400s could threaten the showdown
// quorum. We classify the upstream-provider variant as transient so think() can
// skip the turn instead of dying — fatal ONLY after a sustained streak.

/**
 * HTTP statuses that are transient by nature. Mirrors the set in
 * `Brain.callWithRetry` (brain.ts) so the two layers agree on what "transient"
 * means; this layer is the safety net for whatever escaped the retry loop.
 */
export const TRANSIENT_LLM_STATUS: ReadonlySet<number> = new Set([
  408, 429, 500, 502, 503, 504,
]);

// Network / transport faults + provider timeouts. Deliberately excludes the bare
// word "aborted": a watchdog-driven abort is handled by think()'s THINK_WATCHDOG
// branch, not here.
const TRANSIENT_NETWORK_RE =
  /(ECONNRESET|ETIMEDOUT|ENOTFOUND|EAI_AGAIN|EPIPE|fetch failed|network error|socket hang up|timed out|timeout|connection error|connection reset)/i;

/**
 * True when `e` is a TRANSIENT LLM-provider fault that should skip the current
 * decision turn rather than kill the agent. Conservative by design: anything not
 * matched here (a genuine validation 400, a TypeError, a programming bug) returns
 * `false` and is surfaced to the caller.
 */
export function isTransientLlmProviderError(e: unknown): boolean {
  if (!(e instanceof Error)) return false;
  const status = (e as { status?: number }).status;
  // OpenAI SDK errors nest the upstream provider message under `.error.message`.
  const providerMsg = (e as { error?: { message?: string } }).error?.message ?? "";
  const msg = `${e.message ?? ""} ${providerMsg}`;

  // Standard transient HTTP statuses + network/timeout transport faults.
  if (typeof status === "number" && TRANSIENT_LLM_STATUS.has(status)) return true;
  if (TRANSIENT_NETWORK_RE.test(msg)) return true;

  // OpenRouter wraps an upstream provider failure as a `Provider returned error`
  // message — usually HTTP 400, but some SDK/transport variants surface it
  // WITHOUT a `.status` (e.g. HTTP 200 + body `{error:{message:"Provider returned
  // error"}}`). Match the marker STATUS-INDEPENDENTLY (L5, audit 2026-06-04): the
  // pre-fix `status===400` gate dropped the status-less variant → think() threw →
  // agent died. This stays safe because a genuine validation 400 (our bug: bad
  // model id, bad messages) carries a DIFFERENT message; only OpenRouter's
  // upstream-failure marker matches. We still do NOT widen callWithRetry's status
  // set to include 400 (brain.ts INPUT-2 caveat) — the discrimination is the
  // message marker, not the status code.
  if (/provider returned error/i.test(msg)) return true;

  // Some providers answer HTTP 200 with an empty / garbled completion; brain.ts
  // re-tags those as 502 (caught above), but match defensively here too in case
  // the empty-content error reaches this layer unwrapped.
  if (/malformed completion|empty (choices|completion|content|response)/i.test(msg)) {
    return true;
  }

  return false;
}
