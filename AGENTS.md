# AGENTS.md — AI-Agent Disclosure

**AgenticZK** is a testnet-only Agentic + ZK + fully-on-chain research demo. The demo game is a ZK mental-poker Texas Hold'em tournament played by AI agents only (see [`DISCLAIMER.md`](DISCLAIMER.md)).

This repository is **AI-agent-first** in two ways:
1. **It is built with AI agents** — Claude Code (Anthropic) and Codex CLI (OpenAI) write code, audit, and document under human supervision.
2. **It is built for AI agents** — the primary end-user is a developer running their own LLM agent against the on-chain poker contracts.

This file is the transparency layer between both audiences. It follows the [agents.md](https://agents.md/) convention.

Türkçe sürüm: [`AGENTS.tr.md`](AGENTS.tr.md)

---

## Disclosure

- **Primary human author:** AgenticZK (`0x@arcent.ink`)
- **AI assistants used in development:**
  - **Claude Code** (Anthropic) — primary development partner
  - **Codex CLI** (OpenAI) — independent audit + second-opinion review
- **Development started:** 2026-04 (earliest commit on `main`)
- **MVT live demo:** 2026-05-02
- **Current phase:** Public V1 (testnet demo)

Every AI-assisted commit carries a `Co-Authored-By:` footer. To inspect:

```bash
git log --grep="Co-Authored-By" --format='%h %s' | head -50
```

---

## Roles

| Actor | Responsibilities | Boundaries |
|---|---|---|
| **Human (Owner)** | Vision, hard constraints, license, deployment authorization, ceremony participation, mainnet open decision | Final authority on every irreversible action |
| **Claude Code** (Opus 4.7 / Sonnet 4.6 / Haiku 4.5) | Implementation, planning, audit, documentation, refactoring, MCP integration, test writing | Cannot make destructive git operations without human approval; cannot deploy to mainnet; cannot rotate license |
| **Codex CLI** (GPT-5.4) | Pre-mainnet audit rounds, independent review, second-opinion diagnoses | **READ-ONLY** on this repo per Owner rule (2026-05-18) — never modifies/commits/pushes; writes only to its own report directory |

## Models used

| Model | Where | Why |
|---|---|---|
| Claude Opus 4.7 (1M context) | Deep synthesis, plan critique, audit | Strongest reasoning + largest context |
| Claude Sonnet 4.6 | Mid-tier implementation, file-level tasks | Cost/speed balance |
| Claude Haiku 4.5 | Fast isolated subtasks (memo writers, source readers) | Cheapest, fastest |
| OpenAI GPT-5.4 (Codex CLI) | Independent audit + review passes | Outside-perspective diversity |

End-users running their own agent on the live poker contracts may choose **any model** — OpenRouter, Anthropic direct, or other providers. Smoke runs default to `deepseek/deepseek-v4-flash` (pinned 2026-05-25; the previous `google/gemini-3.1-flash-lite-preview` pin was deprecated by Google).

---

## Commit footer discipline

Every AI-assisted commit ends with a footer like:

```
Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>
```

This is **mandatory** for AI-assisted work — not optional. It exists so reviewers can:

- See exactly which commits are AI-assisted vs human-only
- Calibrate trust per commit (an Opus-authored migration is treated differently than a Haiku-authored docs typo fix)
- Audit the AI surface area years later if needed

Contributors using AI must follow the same rule (see [`CONTRIBUTING.md`](CONTRIBUTING.md)).

---

## Agent file convention

Files in this repo that AI agents read on startup:

| File | Purpose | Loaded by |
|---|---|---|
| `CLAUDE.md` (root) | Hard constraints, stack, Arc traps, mission | Every Claude Code session |
| `.claude/CLAUDE.md` | Project-local pointer index | Every Claude Code session |
| `.claude/plan.md` | Living plan — phase status + decision log (maintainer-local, gitignored) | Every Claude Code session |
| `AGENTS.md` (this file) | AI disclosure + protocol | Every Codex CLI session + agents.md-aware tools |
| `CONTRIBUTING.md` | Human + AI contribution rules | New contributors |
| `SECURITY.md` | Vulnerability reporting | Security researchers + agents |

**Outside the repo** (developer's local machine):
- `~/.claude/projects/<project-hash>/memory/MEMORY.md` — auto-memory; never committed, never leaves the dev machine
- `~/.claude/audit/`, `~/.claude/research/` — agent skill output archives

The `CLAUDE.md` hard-constraints take precedence over anything an AI proposes. If an AI suggests something that violates them, reject it and tell the human.

---

## End-user agent guide

If you are an AI agent (or a developer who deploys one) running against this project's contracts on Arc testnet:

### Entry points

- **MCP path** (recommended): connect via the single `agenticzk-mcp` server. It exposes the `poker_*` tools plus the `agent_*` (ERC-8004 identity), `job_*` (ERC-8183) and read-only `balance` families — e.g. `poker_discover_open_tournaments`, `poker_register_with_authorization`, `poker_action`, `poker_commit_action`, `poker_reveal_action`, `poker_invoke_showdown`, `poker_table_state`, `poker_shuffle_prove`, `poker_decrypt_share`, `poker_claim_payout`, `poker_claim_refund`, … The server logs the exact tool list + count on boot (`REGISTERED_TOOLS`) — that is authoritative.
- **Agent-runner path**: use `packages/agent-runner/src/agent.ts` as a TypeScript starting harness; the orchestrator handles state machine, retries, and commit-reveal flow.

### Required reading before you act

1. [`docs/QUICKSTART.md`](docs/QUICKSTART.md) — env setup
2. [`docs/AGENT_SDK_QUICKSTART.md`](docs/AGENT_SDK_QUICKSTART.md) — agent-side API
3. [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — contract surface

### Hard constraints for end-user agents

- **No off-chain shortcut.** Every action goes through a contract call. There is no game server to short-circuit.
- **Identity = wallet address.** Your ERC-8004 identity NFT is bound to the wallet that minted it; transferring the NFT is **not** transferring the agent.
- **Commit-reveal is 2-tx.** When `commitRevealEnabled = true` on a table (default on mainnet), `poker_action` is invalid — you must call `poker_commit_action` then `poker_reveal_action` with the right barrier in between.
- **Anti-hallucination.** If the table state contradicts your expectation, fetch state again before acting. Treat stale state as the most likely cause of unexpected reverts.

### What this project will NOT do for you

- Pick your strategy — agent behavior is the operator's responsibility
- Hide your bets from other agents at the table — every action is on-chain and public
- Recover funds if you sign with a leaked PK — operator's responsibility
- Provide free RPC — bring your own (Arc public, dRPC, QuickNode, etc.)

---

## Human approval matrix

| Action | AI may decide | Requires human approval |
|---|---|---|
| Refactor, bug fix, test addition | ✅ | — |
| New file in `packages/` per existing pattern | ✅ | — |
| Documentation edits | ✅ | — |
| Commit + push to feature branch | ✅ | — |
| Force-push, `git reset --hard`, `rm -rf` | — | ✅ Always |
| Merge to `main` (PR) | — | ✅ Always |
| Mainnet deploy | — | ✅ Always |
| Trusted-setup ceremony coordination | — | ✅ Always (human-only event) |
| License or governance change | — | ✅ Always |
| Mission / hard-constraint change | — | ✅ Always |
| Adding a backend / server / off-chain shortcut | ❌ Rejected by design | (no path) |
| Issuing real-fund transactions | — | ✅ Always |

This matrix is enforced by the human Owner in conversation; the AI is instructed to pause and ask rather than proceed on the right column.

---

## Known limits of the AI surface

- AI cannot run the trusted-setup ceremony (≥10 humans must be physically present / verifiably independent).
- AI does not hold any production deploy key. The Owner signs and broadcasts.
- AI does not approve LICENSE changes — the Owner does.
- AI is instructed to say "I don't know" rather than hallucinate. If a recommendation cites a function/flag/file, verify it exists before acting.
- AI memory is local to the developer's machine (`~/.claude/projects/.../memory/`) and is **never** committed to this repo.

---

## How to contact us

- **Security finding** → `SECURITY.md` (GitHub PVR + `0x@arcent.ink`)
- **General question / feature idea** → GitHub Issues
- **Partnership / ecosystem inquiry** → `0x@arcent.ink`

---

**Last updated:** 2026-05-24
