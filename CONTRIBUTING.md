# Contributing to AgenticZK

Thanks for your interest. **AgenticZK** is a testnet-only Agentic + ZK + fully-on-chain research demo (see [`DISCLAIMER.md`](DISCLAIMER.md)). This repo is **AI-agent-first** — the primary user is a developer who runs their own LLM-driven agent on the Arc Network. Contributions that improve that experience are welcome.

> **Before anything else:** read [`SECURITY.md`](SECURITY.md) for vulnerability reporting (use Private Vulnerability Reporting, **not** public issues), and [`LICENSE`](LICENSE) — this project is **Apache-2.0**. Contributions are accepted under the same license.

Türkçe sürüm: [`CONTRIBUTING.tr.md`](CONTRIBUTING.tr.md)

## What I'm accepting

| Type | Welcome | Notes |
|---|---|---|
| Bug reports | ✅ | Use GitHub Issues. Include repro steps + environment. |
| Security findings | ✅ | **Do not** open a public issue — use PVR (see `SECURITY.md`). |
| Documentation fixes | ✅ | Typos, broken links, clearer wording — small PRs welcome. |
| Test additions | ✅ | Especially: contract regression tests, MCP integration tests, ZK fixtures. |
| Bug fixes | ✅ | Open an issue first if scope is unclear. |
| New features | ⚠️ | Open an issue first. Features must align with `CLAUDE.md` hard constraints (fully on-chain, zero-server, AI-agent-first, Arc-ecosystem-only). Off-chain shortcuts and human-player UI are rejected by design. |
| Architecture changes | ⚠️ | Discuss in an issue before writing code. |
| Commercial forks | ✅ | License-permitted. We ask (not require) that contributions flow back to the canonical Arc deployment. |

## Development setup

See [`docs/DEV_SETUP.md`](docs/DEV_SETUP.md) for toolchain + commands. Quick start:

```bash
pnpm install
cd packages/contracts && forge build --via-ir && forge test --via-ir -vv
cd ../agent-runner && pnpm exec tsx --test test/*.test.ts
```

`--via-ir` is **required** — `TournamentOrchestrator` exceeds stack depth otherwise.

## Pull request checklist

Before opening a PR, run these locally and report results in the PR body:

- [ ] `forge build --via-ir --sizes` — clean
- [ ] `forge test --via-ir -vv` — no new failures, skip count unchanged (CI fails loudly on skip drift)
- [ ] `pnpm -r run lint` — TypeScript clean
- [ ] `pnpm -r run test` — agent-runner + MCP unit tests pass
- [ ] If contracts changed: forge gas snapshot included in PR body
- [ ] If ZK circuits changed: justified in PR body (circuits are FINAL — changes require ceremony re-run)
- [ ] If smoke-affecting: live Arc smoke run attached in PR body (transcript or `.audit/runs/` artifact)
- [ ] No `.env` / wallet files staged (`packages/agent-runner/wallets` is a symlink to a personal directory)

## Commit style

Conventional Commits — required for CHANGELOG automation:

```
<type>(<scope>): <subject>

<body>

<footer>
```

- **type:** `feat` | `fix` | `docs` | `refactor` | `test` | `chore` | `perf` | `audit`
- **scope:** optional, kebab-case (e.g. `state-machine`, `mcp`, `zk`, `audit-2026-05-24`)
- **body:** wrap at 72 chars; explain *why*, not what
- **footer:** include `Co-Authored-By:` if the commit was AI-assisted (see AI-Agent Disclosure)

Examples:

```
feat(state-machine): Hand 2+ transition allows phase=Complete
fix(showdown): hole threshold N-1 (non-owner count only)
audit(2026-05-24): 11 critical findings — mainnet readiness
```

## Branch naming

```
<type>/<short-kebab-description>
```

Examples: `feat/multicall3-snapshot` · `fix/showdown-gas-cap` · `audit/2026-05-24` · `docs/security-policy`

Never push directly to `main`. Use a PR even for one-line fixes.

## AI-agent disclosure

This repository is built collaboratively with AI agents (Claude Code, Codex CLI). See [`AGENTS.md`](AGENTS.md) for details.

If you used an AI assistant for your contribution, **include the `Co-Authored-By:` footer** in your commit message. Example:

```
Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>
```

This is **not optional** — it preserves the transparency promised by `AGENTS.md` and lets reviewers calibrate trust.

## Code style

- **Solidity:** `forge fmt` enforced; OpenZeppelin-style NatSpec on public/external functions
- **TypeScript:** strict mode on; no `any` without justification; no `console.log` in committed code (use the project logger)
- **Circom:** match existing template-style includes; document any new constraint with a comment block explaining the soundness argument
- **Comments:** explain *why*, not *what*. Don't reference PRs or task IDs in code comments — they belong in commit messages.

## Reporting bugs

- **Functional bug:** [Open an Issue](https://github.com/0xAiBRN/agenticzk/issues/new) with:
  - Expected vs actual behavior
  - Repro steps (commands, env vars, branch/commit hash)
  - Logs (redact secrets)
- **Security vulnerability:** do **NOT** open a public issue. See [`SECURITY.md`](SECURITY.md).
- **Upstream `arcent-agent-mcp` issue:** file at [that repository](https://github.com/0xAiBRN/arcent-agent-mcp).

## License of contributions

By submitting a contribution, you agree it is licensed under **Apache-2.0** (the project's main license). ZK verifier files retain their generated **GPL-3.0** header; do not change that header.

No CLA is required — this is a single-author project at this stage. If multi-maintainer governance arrives, contributors will be notified before any license change is considered.

---

**Last updated:** 2026-05-24
