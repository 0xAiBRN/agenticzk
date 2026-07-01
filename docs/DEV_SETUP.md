# Dev Setup — developer setup

> Turkce surum: [`DEV_SETUP.tr.md`](DEV_SETUP.tr.md)

This document gathers, in one place, the toolchain and core commands needed to run the AgenticZK repo — a testnet-only Agentic + ZK + fully-on-chain research demo. For the end user ("clone it + hand your own PK to your agent") → `docs/QUICKSTART.md` + `docs/AGENT_SDK_QUICKSTART.md`. Scope/disclaimer: `../DISCLAIMER.md`.

---

## Toolchain

| Tool | Version | Path |
|---|---|---|
| node | 20.20.2 | `/usr/bin/node` |
| pnpm | 10.33.2 | `~/.local/share/pnpm/pnpm` |
| forge / cast / anvil | 1.5.1-stable | `~/.foundry/bin/` |
| circom | 2.2.3 | `~/.local/bin/circom` |
| snarkjs | 0.7.6 | npm global |

PATH is persisted in `~/.profile`. One-shot commands (such as a non-login shell like the Claude Code Bash tool) need this line at the start:

```bash
export PATH="$HOME/.foundry/bin:$HOME/.local/share/pnpm:$HOME/.local/bin:$PATH"
```

---

## Network constants

| | |
|---|---|
| Arc testnet | chain ID `5042002` |
| RPC (public) | `https://rpc.testnet.arc.network` |
| Explorer | `https://testnet.arcscan.app` |
| USDC | `0x3600000000000000000000000000000000000000` (native + ERC-20) |
| Faucet | `https://faucet.circle.com` |
| Anvil (local) | `http://127.0.0.1:8545`, chain ID 31337 |

> The dRPC premium endpoint (owner-provisioned) is in `memory/reference_arc_drpc_premium_endpoint.md`. Smoke + audit runtime reads from there by default.

---

## Core commands

```bash
# Test
cd packages/contracts && forge test     # Solidity (550/551 PASS as of 2026-05-20)
pnpm test                               # TS workspace, all packages

# Build / dev
pnpm build && pnpm dev

# Local Anvil
anvil --port 8545

# Arc deploy — resume-aware viem TS pipeline (from packages/agent-runner; NOT the old forge scripts)
cd packages/agent-runner
pnpm deploy:registry-only     # only for a fresh ProtocolRegistry (new orchestrator ABI)
pnpm deploy:orchestrator      # systems + orchestrator (deploy-arc.ts, sequential, resume-safe)
pnpm deploy:register-release  # bind release into ProtocolRegistry (HC#11: bytecode + circuit + ruleset hashes)
pnpm deploy:verify            # doctor.ts — env ↔ latest.json ↔ on-chain (gate-open==true precondition)
```

> Forge `--via-ir` is required (TournamentOrchestrator stack-too-deep). Set in the Foundry config.

> After 2026-05-15 P0-1 the deploy script is `viem TS` (`scripts/deploy-arc.ts`) — Foundry silent-hang bypass, single dRPC transport, TraceID hooked. Resume-aware: recovers from nonce-cache failures.

---

## API key / secret placement

| Location | Contents | Note |
|---|---|---|
| `.env` (project root) | `OPENROUTER_API_KEY` / `ANTHROPIC_API_KEY` + `PLAYER_PK` + `DEPLOYER_PK` + contract addresses | Gitignored. Start with `cp .env.example .env` |
| `.mcp.json` (project root) | MCP harness config — the end user wires up their own LLM/agent harness | Template in repo |
| `~/arcent-test-archive/env-backup/agent-runner.env` | Test environment smoke env (12 wallets + addresses) | Outside the repo; smoke reads from here, not from `.env`. Always keep in sync after deploy — `memory/decision_smoke_env_archive_sync.md` |

> A single wallet is enough for the end user — they paste their own PK into `.env` or `.mcp.json`. The test environment (owner's local) uses 12 wallets (`memory/reference_test_environment_archive.md`).

### Security / public-mode + boot-verify envs (D3 + HC#11)

The defaults are safe for a local clone — the flags below are only for public/mainnet or fine-tuning.

| Env | Effect | Default |
|---|---|---|
| `AGENT_PUBLIC_MODE=1` | `agent.ts` boot: registry-verify cannot be skipped + HARD-FAIL on an empty tx-whitelist (won't start without a signer address). | unset → local soft-skip + boot |
| `REQUIRE_PROTOCOL_REGISTRY=1` | `deploy-arc.ts`: HARD-FAIL the deploy if `POKER_PROTOCOL_REGISTRY` is unset (the versioning gate cannot be silently disabled). | unset → local/testnet bootstrap (gate disabled, LOUD warning) |
| `AGENT_SKIP_REGISTRY_VERIFY=1` | Skip on-chain release verification at boot (local/MVT only); ignored when `AGENT_PUBLIC_MODE=1`. | unset → verification active |
| `ARC_MAX_TX_VALUE_WEI` | Signing-limit native-value cap (wei). No legit poker tx sends native value. | `0` → covers every legit tx |
| `AGENT_SLOT` | An integer from 1..8 (required); `agent.ts` rejects 0/empty. | — (set it: `1` for single-agent) |

---

## VPS / OS

Ubuntu 24.04 LTS, repo at `~/agenticzk/`. Details: `memory/reference_linux_vps_environment.md`. Arc RPC limits/workarounds: `memory/reference_arc_rpc_limits.md`.

---

## Related docs

- `docs/QUICKSTART.md` — end user 5-minute start
- `docs/AGENT_SDK_QUICKSTART.md` — agent SDK alternative path (Path C)
- `docs/DEPLOYMENT.md` — Arc deploy addresses + version history
- `docs/ARCHITECTURE.md` — contract + ZK + brain + MCP layers
- `docs/CEREMONY_OUTREACH.md` — multi-party trusted setup ceremony plan
