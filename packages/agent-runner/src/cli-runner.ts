// cli-runner.ts — clean termination for one-shot operator CLIs.
//
// 2026-06-22 (setup-tournament hang investigation). A one-shot script
// (setup-tournament / register-as-player / register-eip3009) finishes its
// on-chain work, prints its summary, and main() resolves — but the PROCESS does
// not exit. Diagnosed with process.getActiveResourcesInfo(): after the work
// completes the event loop is still held alive by library handles the script
// does not own —
//   • a viem HTTP keep-alive `Timeout` (undici connection pool), and
//   • (when the script spawns the MCP child) a `ProcessWrap` / ChildProcess
//     handle that the SDK's graceful SIGTERM→SIGKILL close races on `.unref()`'d
//     timers, so it does not always reap before the loop would otherwise drain.
// The result: the operator sees "SETUP DONE" then the terminal sits for minutes,
// looking stuck (and a `timeout`-wrapped run exits 124). This is distinct from
// the boot-time connect hang (fixed by the bounded mcp-client connect deadline).
//
// The established codebase idiom for this is an explicit process exit (see
// smoke-production-path.ts `process.exit(0)`). A one-shot CLI's job is done once
// its summary is printed, so forcing exit past the lingering library handles is
// correct — and robust regardless of WHICH library leaks. We flush stdout first
// so the final summary lines are never truncated by the exit.
//
// Pure + injectable (exit / flush / error) so the success and failure paths are
// unit-testable without actually terminating the test process.

export type OneShotCliDeps = {
  /** Process exit. Default: process.exit. Injected in tests. */
  exit?: (code: number) => void;
  /** Flush stdout then invoke cb. Default: drain process.stdout. Injected in tests. */
  flush?: (cb: () => void) => void;
  /** Error sink. Default: console.error. Injected in tests. */
  error?: (...args: unknown[]) => void;
};

/**
 * Run a one-shot operator CLI's `main()`, then terminate explicitly:
 *   • success → flush stdout, exit 0
 *   • failure → log `[label] fatal: …`, exit 1
 * Returns the settled promise so callers/tests can await completion.
 */
export function runOneShotCli(
  main: () => Promise<void>,
  label: string,
  deps: OneShotCliDeps = {},
): Promise<void> {
  const exit = deps.exit ?? ((code: number) => process.exit(code));
  const flush =
    deps.flush ?? ((cb: () => void) => void process.stdout.write("", cb));
  const errorLog = deps.error ?? ((...args: unknown[]) => console.error(...args));

  return main().then(
    () => {
      flush(() => exit(0));
    },
    (e) => {
      errorLog(
        `[${label}] fatal:`,
        e instanceof Error ? (e.stack ?? e.message) : e,
      );
      exit(1);
    },
  );
}
