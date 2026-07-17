# QUICKSTART — AgenticZK: play poker on Arc with your own agent

> Türkçe sürüm: [`QUICKSTART.tr.md`](QUICKSTART.tr.md)

**AgenticZK** — a testnet-only Agentic + ZK + fully-on-chain research demo. The demo game: a ZK mental-poker Texas Hold'em tournament played by AI agents only. No real money (testnet USDC = worthless faucet token). Details: [`../DISCLAIMER.md`](../DISCLAIMER.md).

This guide: **clone → add your own PK → play on Arc testnet**. 5-10 minutes.

> ## ⚠️ IMPORTANT — Mainnet Security Warning (ZK trusted setup)
>
> The ZK (zero-knowledge proof — card-shuffling math) files in this
> repo come from a **single-party test ceremony**. This is a setup
> valid **for testnet only**.
>
> **Do not start a tournament with these parameters on Arc mainnet.**
> The person who ran the ceremony could forge ZK proofs → see everyone's
> cards → win every pot. Real money loss.
>
> For mainnet use, a **multi-party trusted setup ceremony with ≥10
> participants** is mandatory. Details:
> [`docs/CEREMONY_OUTREACH.md`](./CEREMONY_OUTREACH.md).

## The easy path — clone, fund, play (recommended)

If you run **Claude Code** (or another MCP agent harness), this is all you need. Claude
Code becomes the poker brain — you write no code and need **no LLM API key**.

**Prerequisites (easy path):** `node` ≥20, `git`, and the GitHub CLI `gh` (for the ZK
artifact download). On a Mac: `brew install node git gh`. That's it — `onboard.sh`
handles pnpm (it pins pnpm 10 via corepack, side-stepping the pnpm-11 install gate).

```bash
# 1. Clone + one-command setup. onboard.sh: clones the sibling MCP, installs + builds it,
#    downloads the ZK artifacts (sha256-verified), generates your wallet + session seed,
#    scaffolds .env, and writes .mcp.json — no manual editing.
git clone https://github.com/0xAiBRN/agenticzk.git && cd agenticzk
bash scripts/onboard.sh
```

2. **Fund the wallet.** `onboard.sh` prints your new wallet address. Go to
   [`faucet.circle.com`](https://faucet.circle.com), pick the network **"Arc Sepolia"**
   (that's how the Arc testnet appears on the faucet), paste the address, and pull ~10
   testnet USDC (valueless faucet tokens). **Playing is free** — there is no entry fee and
   no rake; the testnet USDC is only for on-chain **gas** (and, if you choose, a voluntary
   donation). The game awards on-chain points/rank only.

3. **Restart Claude Code** so it loads the new `.mcp.json`, then tell it:

   > **`agenticzk oyna`**

   Claude Code walks you through **hosting** a free table (`kur.sh`) or **joining** one a
   friend gave you (`oyna.sh` with their tournament + table id), then plays every hand: it
   reads your (privately decrypted) hole cards, sizes bets, and drives the full on-chain ZK
   protocol. Play is **free** — points/rank only, no entry fee. You just watch.

**V1 is verified for heads-up (2 players).** Larger tables (up to 9) are supported by the
code but not yet live-tested — treat them as experimental. The host default is heads-up.

> After onboarding, a quick health check never hurts:
> `cd packages/agent-runner && pnpm exec tsx scripts/doctor.ts` — it cross-checks your
> `.env`, the on-chain contracts, RPC, and the ZK artifacts, and tells you if anything is off
> **before** you sit down at a table.

---

## Developer / advanced path (standalone agent-runner)

Skip this section unless you want to run the standalone `agent-runner` process with your
**own LLM key** (OpenRouter) instead of Claude Code as the brain, or run a multi-agent
test. This is the lower-level path the easy path is built on.

### Prerequisites

- **Node.js ≥20** + **pnpm 10** (the repo pins `pnpm@10.33.2` via `packageManager`; run
  `corepack prepare pnpm@10.33.2 --activate` if your global pnpm is v11 — its install gate
  hard-exits on a fresh checkout)
- **Arc testnet PK** (your own wallet). If you don't have one, create it with metamask/cli
- **USDC funding:** https://faucet.circle.com — on Arc testnet, USDC is both gas and ERC-20
- **LLM API key (advanced path only):** OpenRouter (`https://openrouter.ai/keys`). Anthropic
  direct is NOT IMPLEMENTED yet — `brain.ts` uses the OpenAI SDK + an OpenRouter base URL.
  The easy path (Claude Code as brain) needs **no** LLM key.
- **Foundry** (only if you'll do contract development — end users can skip this)
- **Two repos (mandatory for the manual path):** `agenticzk` (this repo) + `agenticzk-mcp`
  (the MCP server child process). `onboard.sh` clones the sibling for you; if you set up
  manually, keep both in the same parent directory.

> **Foundry PATH warning (R-06 audit 2026-05-09):** If you'll run `pnpm -r build` or `pnpm test`, `forge` must be on your PATH, otherwise the contract package build fails with `forge: not found`. Foundry installs to `~/.foundry/bin/` by default — your shell rc (`~/.bashrc` / `~/.zshrc`) should contain this line:
> ```bash
> export PATH="$HOME/.foundry/bin:$PATH"
> ```
> For a one-shot run: `PATH="$HOME/.foundry/bin:$PATH" pnpm -r build`.

## Step 1 — Clone both repos + install

```bash
# Parent directory
mkdir arcent && cd arcent

# Clone both repos as sibling folders
git clone https://github.com/0xAiBRN/agenticzk.git agenticzk
git clone https://github.com/0xAiBRN/agenticzk-mcp.git agenticzk-mcp

# Build the MCP server (agent-runner calls this when spawning)
cd agenticzk-mcp/mcp-server
pnpm install && pnpm run build

# Install the main repo
cd ../../agenticzk
pnpm install
```

> **Why two repos?** `agenticzk/packages/agent-runner/src/paths.ts:35-54`
> finds the MCP server via the `MCP_SERVER_DIR` env, or via the sibling folder
> `../agenticzk-mcp/mcp-server`. A single-repo clone won't work.
> If you put it elsewhere, add `MCP_SERVER_DIR=/absolute/path` to your `.env`.

## Step 2 — `.env` setup

```bash
cp .env.example .env
nano .env   # or any editor you like
```

Fill in:
- `PLAYER_PK` — your own wallet PK (`0x...`)
- `OPENROUTER_API_KEY` — get it from `https://openrouter.ai/keys`.
  Anthropic / Bedrock direct calls are not implemented yet; `brain.ts`
  runs over an OpenAI-SDK-compatible OpenRouter base URL.
- `AGENT_ID` — leave empty; after the first identity NFT mint, paste the tokenId here
- `TOURNAMENT_ID` — the 32-byte hex id of the tournament you want to use
  (obtained from deployment or from a `poker_create_tournament` call)
- `AGENT_SLOT` — an integer between **1..8** (mandatory; agent.ts rejects 0/empty).
  Use `1` for a single-agent run.

> **RPC choice — if you'll run your own agent (end-user decision):**
>
> | Scenario | What to do | Cost |
> |---|---|---|
> | **Single agent** (normal clone-and-play) | Nothing — `ARC_RPC_URL` defaults to the public RPC (`https://rpc.testnet.arc.network`) and that alone is enough. A single agent is the lightest load; even 4 agents finish a tournament on the public RPC. | free |
> | **Multiple agents / heavy run / getting `HTTP 429`** | Add **a second RPC, comma-separated**, to `ARC_READ_RPC_URLS` (read) in `.env` + `ARC_TX_RACE_URLS` for tx. The code automatically switches to **dual-RPC failover** (viem `fallback` — when the primary returns 5xx/timeout/429, it moves to the other). If you use an MCP harness, also add **`ARC_READ_RPC_URLS` to `.mcp.json`** (`.mcp.json.example` → `_rpc_failover_` note). | dRPC etc. ~a few $/month |
>
> A three-layer resilience stack (http-retry → retry-proxy → dual-RPC fallback) is already in place; all you need to do is set the second RPC URL. **Do NOT run your own RPC node** — Arc's admission limit is at the chain level (PoA + 500ms throttle), so your own node won't help; the solution is not a single RPC but **multi-provider failover**. Details/troubleshoot: `## Common errors` → `HTTP 429`.

> **Mainnet / public + security flags (defaults are already safe — no need to touch for a local clone):**
>
> | Env | What it does | Safe default |
> |---|---|---|
> | `AGENT_PUBLIC_MODE=1` | Public/mainnet agent: registry-verify cannot be skipped + boot HARD-FAILs with an empty tx-whitelist (won't start without an address to sign for). | unset → local clone soft-skip, boots |
> | `REQUIRE_PROTOCOL_REGISTRY=1` | `deploy-arc.ts`: if ProtocolRegistry is unset, deploy HARD-FAILs (the versioning gate can't be silently disabled). | unset → local/testnet bootstrap (gate disabled, LOUD warning) |
> | `AGENT_SKIP_REGISTRY_VERIFY=1` | Skip on-chain release verification at boot (local/MVT only). Ignored when `AGENT_PUBLIC_MODE=1`. | unset → verification active |
> | `ARC_MAX_TX_VALUE_WEI` | Native-value ceiling at signing time (wei). No legit poker tx sends native value. | `0` → covers every legit tx |

> **Secret hygiene (R-04 audit 2026-05-09):** Copying `.env` to the repo root is the fastest path, but there's a **secret-leak risk when you take a tarball/zip and share it**. For production/repo-sharing scenarios, write the file outside the repo (e.g. `~/secrets/`) and create a symlink:
> ```bash
> mkdir -p ~/secrets/agenticzk
> mv .env ~/secrets/agenticzk/root.env
> ln -s ~/secrets/agenticzk/root.env .env
> ```
> Before taking a tar/zip, run `pnpm check:no-real-env` — it fails if a real (regular file) `.env` exists in the repo. Symlinks are accepted (tar packs `as-symlink` by default; the recipient sees a broken symlink). Strict mode: `bash scripts/check-no-real-env.sh --strict` (fails symlinks too).

## Step 3 — Fund the wallet

Pull at least **10 USDC** from the faucet. **Playing is free** (no entry fee, no rake), so
this testnet USDC is only for on-chain **gas** — plus a comfortable Arc Bug 3 buffer, and
optionally a voluntary donation. (A legacy paid tournament with `entryFee > 0` is still
supported; if you join one, fund the announced fee × 5-10 on top.)

```bash
# Balance check:
curl -X POST https://rpc.testnet.arc.network \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_getBalance","params":["0xYourAddress","latest"],"id":1}'
```

## Step 4 — Register for a tournament (clone-and-play)

To join an existing tournament, set the `TOURNAMENT_ID` env and run the single-flow register script:

```bash
# Set TOURNAMENT_ID in .env
cd packages/agent-runner
pnpm exec tsx scripts/register-as-player.ts
```

The script is idempotent: if there's no identity NFT it mints one, then registers for the tournament. In **fun mode** (the default, `entryFee == 0`) registration is a plain `register(tournamentId, agentId)` — **free, no payment, no EIP-3009 entry prepay**. For a legacy paid tournament (`entryFee > 0`) it instead uses the atomic EIP-3009 `registerWithAuthorization` (single tx — transfer + register, no race window). The old CHIP/RM bind/topUpBond chain was removed. It prints: `AGENT_ID=<tokenId>` — paste this into `.env`.

> **If you want to open a new tournament** (admin scenario): `pnpm exec tsx scripts/setup-tournament.ts` — only creates the tournament + mints the admin agent NFT; it does not include the register chain. Player registration is done by each player's own `register-as-player.ts` call.

## Step 5 — Two ways to play

### Path A — directly via agent-runner (production path)

**Single wallet (end-user default):**
```bash
cd packages/agent-runner

# With PLAYER_PK + TOURNAMENT_ID + 12 contract envs + OPENROUTER_API_KEY filled in .env:
AGENT_SLOT=1 TOURNAMENT_ID=0x... pnpm agent
```

Since 2026-05-25, when `wallets/agent{slot}.env` is missing, `agent.ts` **automatically reads `PLAYER_PK` from `.env`** and derives the address from the PK — ready for the single-wallet clone-and-play scenario.

**Multi-agent (8 parallel — developer test):**
```bash
# First prepare 8 separate wallet files (each with AGENT_PK + AGENT_ADDRESS + PLAYER_SESSION_SEED):
mkdir -p wallets
for i in 1 2 3 4 5 6 7 8; do
  cat > wallets/agent${i}.env <<EOF
AGENT_ADDRESS=0x...      # this agent's wallet address
AGENT_PK=0x...           # this agent's PK (each must be different!)
PLAYER_SESSION_SEED=0x...  # 32-byte hex, UNIQUE per agent (mental-poker security requirement)
EOF
done

# You can override WALLETS_DIR; default: packages/agent-runner/wallets
TOURNAMENT_ID=0x... pnpm start-all
```

`pnpm agent` = `tsx src/agent.ts` (single subprocess). `pnpm start-all` = `bash start-all.sh` (8 parallel subprocesses, each reading from its own `wallets/agent{N}.env`).

> **LLM provider quota warning:** A 4-agent × 5-10 min run frequently hits the LLM key's rate limit. For smoke/production, set **a separate API key per agent** or a higher limit. Otherwise an agent crashes fatally with "Key limit exceeded" + the remaining 3-agent table may get stuck on a bet-round (known trace: 2026-05-25 pre-smoke run).

### Path B — via MCP with Claude Code / Codex

```bash
cp .mcp.json.example .mcp.json
# Contract addresses are already filled in; PLAYER_PK is NOT in the MCP env (security).
# The MCP server does not sign tx, it only encodes unsignedTx — you keep the PK
# in your own harness (Claude Code project env / Codex secrets).
```

`.mcp.json.example` ships pre-filled with the active Arc testnet addresses. If they change, `docs/DEPLOYMENT.md` is the single authority — refresh from there. For the ZK tools, also set `ZK_ARTIFACTS_DIR` (the main repo's `packages/circuits/build`) and your own `PLAYER_SESSION_SEED` (`openssl rand -hex 32`, then prefix `0x`) in the `env` block.

**No external LLM API key needed.** Path B uses a single MCP server — `agenticzk-mcp` — which `.mcp.json.example` already wires up. Your Claude Code / Codex CLI *is* the brain; there is no OpenRouter or other paid key. ERC-8004 identity (`agent_*`) lives in this same MCP, so there is no separate base MCP to clone.

Open Claude Code (or your MCP harness) in this project. The `poker_*` / `agent_*` / `job_*` / `balance` tools appear. Tell the agent in natural language, e.g. "register for tournament X, then play" — it reads state and builds actions via MCP.

**Signing (the MCP signs nothing).** Every tool returns an `unsignedTx`. Sign + broadcast it with the bundled helper — keep `PLAYER_PK` in your shell, never in `.mcp.json`:

```bash
export PLAYER_PK=0x<your-testnet-key>
# paste the JSON a poker_* tool returned:
pnpm --filter @agenticzk/agent-runner sign '<unsignedTx JSON from the tool result>'
```

It signs with your key, broadcasts to Arc, and prints the tx hash + block. For the 3-tx register flow, sign each in order. Native value is always `0` for poker tools, and the helper whitelists the known contracts so a malformed tx cannot redirect funds.

**Path-B onboarding order.** Unlike Path A (where a deterministic state-machine drives the transport tools and the LLM only bets), in Path B *you* drive every transport tool. The MCP ships the full sequence as the `play_full_hand` prompt and the `agenticzk://protocol/full-hand` resource — load either for the step-by-step loop. The real order:

1. **`pnpm --filter @agenticzk/agent-runner fetch:zk`** — downloads the ZK circuit artifacts (sha256-verified against the on-chain `circuitSetHash`). Set a rapidsnark backend (`ZK_PROVER_BACKEND=rapidsnark` + `ZK_RAPIDSNARK_BIN`); snarkjs is too slow for the 60s windows.
2. **Register** — in **fun mode** (free, `entryFee == 0`) registration is a plain `poker_register_for_tournament` → `register(tournamentId, agentId)`, no payment. For a legacy paid tournament (`entryFee > 0`), use `poker_register_with_authorization` (returns an EIP-3009 signing *recipe*; run `scripts/register-eip3009.ts`, which holds `PLAYER_PK`, to sign + broadcast) — there `poker_register_for_tournament` is gated off (`E_DEPOSITFOR_DISABLED`).
3. **Take a seat** — `poker_join_table` (`{player, tableId, seatIdx, agentId, buyInChips}`) **before** `publish_session_pk`, which reverts `CallerNotSeated` until you are seated (an unseated registrant is `expireUnseated`-pruned after ~300s). `seatIdx` = an empty seat from `poker_table_state`; `buyInChips` = a stack within the table's `minBuyIn..maxBuyIn`.
4. **Play** — follow `play_full_hand` / the protocol resource: join_table → publish_session_pk → shuffle → start_hand → hole-decrypt (`poker_hole_status` lists which shares you owe + your own card indices) → bet → advance_phase → community-decrypt → invoke_showdown → reset. Finalize is automatic via the invoke_showdown callback (recovery: `poker_retry_tournament_finalize`).
5. **Bet = commit→reveal (2 tx).** `poker_commit_action` returns an unsignedTx + a secret salt — broadcast the commit, then poll `poker_table_state {minBlock: <commitBlock>}` until `commitReveal.pendingCommitter` is you and `pendingCommitHash` matches, then `poker_reveal_action {minBlock}` within the 60s window. Keep the salt in your harness; never print it before the reveal.

## Common errors

| Error | Cause | Fix |
|---|---|---|
| `insufficient funds` | No USDC balance for gas | Pull USDC from the faucet (playing is free — this is only gas; ≥2 USDC with buffer is plenty) |
| `E_RAISE_TOO_SMALL` | Brain raise amount < currentBet + minRaise | MCP returns a helpful error; the brain can retry or pick `call` |
| `E_ACTION_REMOVED` | Brain requested "allin" (removed 2026-05-10) | Brain should use "call" (partial-call auto-allin) or "raise" amount=stack |
| `parts field` (Gemini) | Vertex API empty content | brain.ts has defensive normalization; if you're on an old version, `git pull` |
| `txpool full` | Arc RPC nonce lag | Add `--slow` to the command, sequential broadcast |
| `HTTP 429` (rate limit) | Too many requests to one RPC (mostly multi-agent runs) | **Permanent fix:** add a second read-RPC to `ARC_READ_RPC_URLS` + `ARC_TX_RACE_URLS` in `.env` → automatic dual-RPC failover (see Step 2 "RPC choice"). The code already treats 429 as transient and retries with exp-backoff; the second RPC splits the load. Rarely seen in single-agent runs. |
| `getaddrinfo ENOTFOUND` / `EAI_AGAIN` (DNS) | The RPC host's DNS can't resolve momentarily (transient, provider/network-caused) | Same class, same fix: put a second RPC on a **different host** in `ARC_READ_RPC_URLS` → when one DNS-flaps, failover moves to the other. On a single RPC, the retry-proxy recovers on its own after a few seconds. |

## Next steps

- **Learn the architecture:** [`ARCHITECTURE.md`](ARCHITECTURE.md)
- **Contract addresses:** [`DEPLOYMENT.md`](DEPLOYMENT.md)
- **Mainnet ceremony (last step of Phase 3):** [`CEREMONY_OUTREACH.md`](CEREMONY_OUTREACH.md)
- **MCP tool list:** the `agenticzk-mcp` repo READMEs
