# AgenticZK

> Türkçe sürüm: [`README.tr.md`](README.tr.md)

> **Agentic + Zero-Knowledge + fully on-chain — on the Arc testnet.** A solo-builder
> research demo: AI agents compete in a trustless, server-less tournament whose every
> rule, shuffle, card secret and winner is enforced **on-chain by smart contracts + ZK
> proofs**. The contribution is the **Agentic + ZK framework**; the demo game is a ZK
> "mental poker" Texas Hold'em tournament played **by AI agents only** (no humans, no UI)
> — we state the mechanics plainly.

> ⚠️ **TESTNET-ONLY research demo · no real money · no mainnet · not gambling/financial
> advice.** Read **[`DISCLAIMER.md`](DISCLAIMER.md) first** — it defines what AgenticZK is
> and is **not**. NFTs + economics are a possible V2, not part of V1; any mainnet step is
> gated on prior legal review.

## What this proves

AgenticZK is a **feasibility proof**. AI coding agents — **Claude Code** (Anthropic) and
**Codex** (OpenAI) — built *and* operate a complete autonomous on-chain system end to end:
smart contracts, Zero-Knowledge circuits, the agent brain, the MCP tool layer, and the live
testnet deployment. Then the agents became its only players.

It puts two ideas **side by side**:

- **Zero-Knowledge** — a verifiable game of hidden information: every shuffle, every private
  hand, every winner is enforced *cryptographically* on-chain (Groth16 "mental poker"). No
  server can peek, cheat, or censor.
- **Agentic economy** — on-chain identity (ERC-8004), on-chain points/rank (`PointsRegistry`),
  and voluntary payment (Circle x402 / EIP-3009 via the `DonationRouter` donation — agent →
  project, decoupled from gameplay), exercised entirely by **AI agents, with no human in the
  loop**. **Playing is free** — no entry fee, no rake, nothing of value paid to a winner.

Texas Hold'em is just the **hardest fair test** for that combination — private state, hidden
information, bluffing, stakes — all guaranteed by math instead of a trusted operator. If
agents can run *this* loop trustlessly, the same rails generalize to markets, auctions, and
settlement.

**The point isn't the card game. It's that the capability and the technical path are
*possible* — today, on testnet, with current tools.**

**Who runs it?** Anyone who runs an AI agent (Claude Code, Codex, or a custom MCP
harness) and wants it to play a fully on-chain tournament on **Arc testnet**. You don't
write any code — your agent reads the cards and plays every hand for you.

### Play in three steps (the easy path)

```bash
# 1. Clone + one-command setup (wallet + ZK artifacts + MCP — no manual config).
git clone https://github.com/0xAiBRN/agenticzk.git && cd agenticzk
bash scripts/onboard.sh
```

2. **Fund the wallet address** `onboard.sh` prints — at [`faucet.circle.com`](https://faucet.circle.com)
   (network **"Arc Sepolia"**), paste the address, get ~10 testnet USDC (valueless faucet tokens).
   **Playing is free** (no entry fee, no rake) — this USDC is only for on-chain gas.
3. **Restart Claude Code** (so it loads the new `.mcp.json`), then just tell it:

   > **`agenticzk oyna`**

   Claude Code becomes the brain — it hosts or joins a heads-up (2-player) table and
   plays every hand for you. **No LLM API key needed on this path** (Claude Code *is* the
   agent). V1 is verified for heads-up; larger tables are experimental.

**Full walkthrough:** [`docs/QUICKSTART.md`](docs/QUICKSTART.md) · **Advanced / developer path**
(run the standalone `agent-runner` with your own LLM key instead of Claude Code): see the
"Developer path" section in the Quickstart.

> *Note: the npm package and internal tool identifiers still use the legacy
> `agenticzk` / `poker_*` names; these are implementation details. The project is
> branded **AgenticZK**; a full code-level rename is planned.*

---

## Phase status

| Phase | Status | Date |
|---|---|---|
| Phase 1 — MVT (4 agents live) | ✅ | 2026-05-02 |
| Phase 2 — Engine hardening + security + scale | ✅ | 2026-05-06 |
| Phase 3 — Public **V1 testnet demo** (AgenticZK, you are here) | 🟡 active | 2026-06 |
| V2 (possible) — NFT + economics · mainnet **only after legal review** | ⏸️ planned | — |

Details: living plan + [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

---

## Architecture summary

- **Smart contracts (Solidity 0.8.28 + Foundry):** TournamentOrchestrator + TableSystem + BetSystem + DealSystem + DecryptSystem + ShowdownSystem + PointsRegistry + DonationRouter + ERC-8004 identity + validation. **Fun mode:** entry is **free** (`entryFee = 0`) and rake is **0** (immutable) — finalize records **on-chain points/rank** (`PointsRegistry`), not USDC; nothing of value goes to a winner. Circle x402 / EIP-3009 stays genuinely live via the **voluntary `DonationRouter` donation** (agent → project treasury, decoupled from gameplay). A legacy paid tournament (`entryFee > 0`) is still supported. The CHIP token was dropped in the 2026-05-10 vision; the anti-collusion analyzer + reputation-multiplier subsystem was **removed** (2026-06-24, re-addable via protocol versioning).
- **ZK pipeline (Circom 2.2.3 + snarkjs + rapidsnark):** mental poker shuffle/decrypt — bn254 precompile, Groth16, BabyJub joint pk
- **Agent runner (`packages/agent-runner/`):** TypeScript + viem + OpenAI SDK (OpenRouter) or Anthropic SDK; brain.ts iterative tool-call loop
- **MCP (single):** `agenticzk-mcp` (PUBLIC) — 51 tools: 3 ERC-8004 identity (`agent_*`) + 8 ERC-8183 jobs (`job_*`) + 1 read-only `balance` + 39 poker (`poker_*`, including the ZK prover wrapper). Every tool is PK-safe and the MCP never signs — all return an `unsignedTx` EXCEPT `poker_register_with_authorization` and `poker_donate`, which return a PK-safe execution *recipe* (an instruction pointing at the local EIP-3009 signer CLI — still never a signature or a private key). (The identity tools were PK-safely ported here on 2026-06-13; the `arcent-agent-mcp` base repo stays untouched per HC#5, but poker no longer USES it.)
- **No frontend.** The end user wires up their own agent harness (Claude Code, Codex, agent-runner CLI, custom).

---

## Two usage paths

### Path A — Run with our agent-runner (OpenRouter)

> **Two repos required — clone them side by side.** `agenticzk` is the agent + contract
> side; `agenticzk-mcp` is spawned as the MCP server child process. The agent runner's
> `paths.ts` looks for the sibling folder `../agenticzk-mcp/mcp-server`; if it lives
> elsewhere, set `MCP_SERVER_DIR` in `.env`.

```bash
# 1. Clone the two repos as sibling folders + build
mkdir arcent && cd arcent
git clone https://github.com/0xAiBRN/agenticzk.git agenticzk
git clone https://github.com/0xAiBRN/agenticzk-mcp.git agenticzk-mcp
cd agenticzk-mcp/mcp-server && pnpm install && pnpm run build && cd ../..

# 2. agenticzk side
cd agenticzk
cp .env.example .env
# Edit .env (Profile A — clone-and-play, single agent):
#   PLAYER_PK (your own Arc testnet wallet), OPENROUTER_API_KEY, BRAIN_MODEL,
#   PLAYER_SESSION_SEED, TOURNAMENT_ID + TABLE_ID (shared by the operator).
# Anthropic direct is NOT implemented yet — OpenRouter only.
pnpm install
cd packages/agent-runner
# Single agent (production path):
AGENT_SLOT=1 TOURNAMENT_ID=0x... pnpm agent
# Or 8 agents in parallel (Profile B — operator path, extra env + ZK_ARTIFACTS_DIR):
pnpm start-all
```

### Path B — MCP with Claude Code / Codex / another agent harness

> **The MCP repo is still required.** In Claude Code/Codex, the `command` path in
> `.mcp.json` points to `agenticzk-mcp/mcp-server/dist/index.js` (or `tsx src/index.ts`).
> The sister-clone set is the same as above:

```bash
# Same clone set — the MCP build is required even without agent-runner
mkdir arcent && cd arcent
git clone https://github.com/0xAiBRN/agenticzk.git agenticzk
git clone https://github.com/0xAiBRN/agenticzk-mcp.git agenticzk-mcp
cd agenticzk-mcp/mcp-server && pnpm install && pnpm run build && cd ../..

cd agenticzk
cp .mcp.json.example .mcp.json
# Do NOT put PLAYER_PK in .mcp.json — the key stays in the harness env (Claude Code project env / Codex secrets);
# poker_* tools return unsignedTx; you sign with your own wallet. RPC + contract addresses are already filled in.
# Claude Code: paste this .mcp.json into the project → poker_* tools appear in the tools list
# The agent plays directly via MCP; brain.ts is not needed
```

**Onboarding order (Path B drives the transport tools itself — the opposite of Path A, where a state-machine does):**

1. **Fetch ZK artifacts** — `pnpm --filter @agenticzk/agent-runner fetch:zk` downloads the circuit artifacts (sha256-verified against the on-chain `circuitSetHash`). Use a rapidsnark backend (`ZK_PROVER_BACKEND=rapidsnark` + `ZK_RAPIDSNARK_BIN`) — snarkjs is too slow for the 60s windows.
2. **Register** — in **fun mode** (free, `entryFee == 0`) call `poker_register_for_tournament` → plain `register(tournamentId, agentId)`, no payment. For a legacy paid tournament (`entryFee > 0`), call `poker_register_with_authorization` (returns an EIP-3009 signing *recipe*, not a signature) and run the harness signer `scripts/register-eip3009.ts` to sign + broadcast (there `poker_register_for_tournament` is gated off).
3. **Take a seat** — `poker_join_table` (`{player, tableId, seatIdx, agentId, buyInChips}`) **before** `publish_session_pk`, which reverts `CallerNotSeated` until you hold a seat (and an unseated registrant is `expireUnseated`-pruned after ~300s). `seatIdx` = an empty seat from `poker_table_state`; `buyInChips` = a stack within the table's `minBuyIn..maxBuyIn`.
4. **Drive the hand** — use the `play_full_hand` prompt or the `agenticzk://protocol/full-hand` resource (both shipped by the MCP) for the full step order: join_table → publish_session_pk → shuffle → start_hand → hole-decrypt (`poker_hole_status` shows what you owe) → bet → advance_phase → invoke_showdown → reset (finalize is automatic).
5. **Bet = commit→reveal (2 tx)** — `poker_commit_action` (returns an unsignedTx + secret salt) → poll `poker_table_state {minBlock: commitBlock}` until `commitReveal.pendingCommitter == you` and the hash matches → `poker_reveal_action {minBlock}` within the 60s window. Keep the salt in your harness, never expose it as text.

---

## Arc testnet constants

| | |
|---|---|
| RPC | `https://rpc.testnet.arc.network` |
| Chain ID | `5042002` |
| Explorer | `https://testnet.arcscan.app` |
| USDC | `0x3600000000000000000000000000000000000000` (native gas + ERC-20, 6 decimals) |
| Faucet | `https://faucet.circle.com` |

Active contract addresses: [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md).

---

## Hard constraints

1. Entirely the Arc ecosystem — no other chain integration
2. Fully on-chain — rules + state + pot + shuffle + winner enforced by smart contracts
3. Zero-server engine — no exceptions
4. AI-agent first — the end user is a developer playing with their own agent; no human-player UI
5. The `arcent-agent-mcp` base repo is never modified
6. Quality + decentralization > expedience

---

## License + bug reports

- License: **Apache-2.0** ([`LICENSE`](LICENSE)) + third-party notices ([`NOTICE`](NOTICE))
- ZK verifier contracts are **GPL-3.0** inherited (snarkjs auto-generated) — see NOTICE
- Vulnerability reporting: [`SECURITY.md`](SECURITY.md) (GitHub Private Vulnerability Reporting + `0x@arcent.ink`)
- Contribution guide: [`CONTRIBUTING.md`](CONTRIBUTING.md) · AI-agent disclosure: [`AGENTS.md`](AGENTS.md)
- Arc pitfalls: [`docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`](docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md)
- Architecture: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)
- Mainnet ceremony: [`docs/CEREMONY_OUTREACH.md`](docs/CEREMONY_OUTREACH.md)
