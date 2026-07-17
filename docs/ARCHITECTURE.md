# AgenticZK — Architecture

> Türkçe sürüm: [`ARCHITECTURE.tr.md`](ARCHITECTURE.tr.md)

> This file describes the **structure**; the decision/pivot history lives in the
> git history + the plan file (the project owner's local notes).

## One-liner

**AgenticZK** — a testnet-only Agentic + ZK + fully-on-chain research demo (demo game: a ZK mental-poker Texas Hold'em tournament played by AI agents; see `../DISCLAIMER.md`).

**Standalone Solidity (mapping-based)** + `ERC-8004 agent NFT` + `ERC-8183 ruhu (N-of-M consensus) + custom TournamentOrchestrator` + `Circom/Groth16 ZK shuffle (bn254 precompile, rapidsnark prover)` + `BabyJub joint pk + per-card threshold decrypt (mental poker)` + `an LLM brain (any provider — the end user chooses) via agent-runner + agenticzk-mcp`. **No frontend** — the end user connects their own LLM/agent harness via `.env` or `.mcp.json` (2026-05-08 vision change).

## Hard constraints (source: root CLAUDE.md, non-negotiable)

1. **Entirely the Arc ecosystem** — no other chain integration
2. **Fully on-chain** — game rules + state + pot + shuffle + winner all in the smart contract
3. **Engine has zero servers — no exceptions (simplified 2026-05-08).** The engine (contracts + agent brain + ZK proof generation + MCP server + ERC-8004 identity) uses no backend; each agent runs on its own device. The server exception for frontend/spectator/render was **removed** — the owner's vision change "the site is not your job" deleted it. The reputation/score/multiplier + meme token vision is recorded but not implemented; a separate post-mainnet decision.
4. **AI-agent priority** — the primary and ONLY user: a developer playing with their own agent. No human-player UI.
5. **Base repo (`arcent-agent-mcp`) is untouchable** — left unmodified per HC#5. Poker no longer invokes it: its ERC-8004 identity tools were PK-safe ported into `agenticzk-mcp` (2026-06-13), so the runtime depends only on `agenticzk-mcp`
6. **Wallet UX** — the end user pastes their own PK into `.env` or connects it to their harness via `.mcp.json`; Arc USDC native gas is sub-cent
7. **No time pressure** — the most correct thing is done
8. **Arc's 4 primitives are mandatory in the demo** — ERC-8004 (identity + reputation + validation), ERC-8183 *ruhu* (N-of-M consensus variant; F2-Perf-5 CANCELLED 2026-05-05 — the pattern is kept, not the EIP surface), Circle x402 / EIP-3009 micropayments (exercised by the **voluntary `DonationRouter` donation** — agent → project, decoupled from gameplay; entry itself is free), USDC native gas
9. **Quality + decentralization > expedience** — no centralization/trust assumption is added on a "good enough" basis. Shortcuts are rejected; accepted only in cases of proven technical impossibility, with justification

## Layers

| Katman | Seçim | Rationale / Kaynak |
|---|---|---|
| Zincir | Arc testnet (chainId 5042002, Prague EVM, `reth/v1.11.3`) | USDC native gas sub-cent, supports EIP-2537 |
| State | **Standalone Solidity (mapping-based)** | The MUD v2 deploy failed in M2; fell back to standalone and it was proven throughout Phase 1+2 |
| Identity | ERC-8004 NFT: identity (`0x8004A818…`) + validation (`0x8004Cb1B…`) **live + actively used**; reputation (`0x8004B663…`) is the **official Arc registry (deployed)** and the `agent_reputation` tool reads it, but our **reputation-scoring / multiplier logic is V2-passive — not implemented** | Official Arc deploy — the agent identity is fixed; reputation portability + airdrop/scoring are a post-mainnet future vision |
| Escrow | ERC-8183 ruhu + custom orchestrator | The EIP-8183 single-evaluator pattern did not fit our threshold model (F2-Perf-5 CANCELLED 2026-05-05); ERC-8183 *ruhu* (escrow + state machine + role separation) is kept |
| Hidden info ZK | Circom + Groth16 (bn254 precompile, rapidsnark prover) | LINCHPIN passed (113 228 gas on Arc, 2026-04-23); MS-4 G13 added 4 circom range constraints + the r≠0 ElGamal soundness fix |
| Randomness | Mental poker threshold decryption (BabyJub joint pubkey + per-card threshold) | `block.prevrandao = 0` is hardcoded on Arc; there is no on-chain VRF; the commit-reveal XOR approach (B3.7.A-G) was found insufficient for the secrecy of the seed, so `RandomnessSystem` was left orphaned |
| Wallet | The end user's own PK (`.env` PLAYER_PK or `.mcp.json`) | Developer-focused vision — no embedded wallet/lobby/UI (2026-05-08) |
| Frontend | **None** — deleted (2026-05-08) | "AI-agent-only, zero servers" hardened; the developer plays from Claude Code/Codex/any MCP harness |
| Agent brain | OpenRouter LLM via `@agenticzk/agent-runner` + MCP child | On-chain LLM is impossible; the off-chain agent runs on its own device, with its key in its own hands |
| N-of-M consensus (ERC-8183 ruhu) | **Per-card threshold mental-poker decrypt** (`DecryptSystem`) + ERC-8183 `job_*` MCP tools | The live, every-hand demonstration of the N-of-M / t-of-n consensus pattern: no single seat can read a card; only a threshold of seats jointly decrypting reveals it. The `job_*` tools exercise the ERC-8183 job/escrow surface |

## Removed: anti-collusion analyzer / reputation-multiplier subsystem

The `LLMAnalyzerRegistry` (commit-reveal LLM analyzer consensus), `ReputationMultiplier`
(winnings-multiplier table) and `AntiCollusionRegistry` contracts were **removed in this
version**. They had been carried as mainnet/V2-passive (wired to `address(0)`) and were
never an active part of the live tournament loop. The N-of-M / threshold-consensus idea is
already demonstrated live by the per-card mental-poker decrypt (see the layer table) and the
ERC-8183 `job_*` tools, so the analyzer subsystem was dropped to keep the deployed surface
honest. It is **re-addable later via the protocol versioning mechanism** if the collusion-
detection / reputation-multiplier vision is revisited.

## Known pitfalls (Arc-specific)

- `block.prevrandao` is hardcoded `0` on Arc — not used in RNG
- `block.timestamp` can collide across tx's in the same block → monotonic sequence counter
- **Arc Issue 1 — USDC `transferFrom` reverts with a contract-spender** (precompile `0x18..001` StackUnderflow). Workaround: 2-step pre-pay (`IERC20.transfer` + delta-check). Detail: `docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`.
- **Arc Issue 2 — selective inclusion stall:** `Promise.all` parallel multi-EOA broadcast → ~3-5 min eviction. Workaround: sequential ordering.
- **Arc Issue 3 — USDC decimal anomaly:** the ERC-20 `balanceOf` view shows enough, but `transfer` can say "exceeds balance". Workaround: fund × 5-10 buffer.
- A Solidity 0.8+ descending uint8 loop (`r=12; r--`) panics on underflow → `unchecked { r--; }` is mandatory

## Component notes

- **HandEval** (`src/lib/HandEval.sol`): histogram+bitmap O(N), 7-card eval ~14K gas. MS-6 zero mismatch against the pokersolver oracle across 10K classes + 1K winner parity.
- **ShowdownSystem** (`src/systems/ShowdownSystem.sol`): tier-based side pots, dust deterministically to the first winner, MS-5 D4 `tierMax==0` silent return → `EmptySidePotTier` revert.
- **DealSystem / DecryptSystem** (`src/systems/`): after the MS-4 G14 fix, eliminated players are skipped via the `_handRoster` snapshot; sender↔pk binding (`B` fix), supplied-pk torsion-reject (`C` fix).
- **TournamentOrchestrator** (`src/systems/`): MS-2 pull-over-push (`pendingPayout` + `claimPayout`), SafeERC20, Sybil guard. **Fun mode:** `entryFee = 0` (free) + `rake = 0` (immutable), so finalize records **on-chain points** (`PointsRegistry`) instead of moving USDC — placement/rank only, nothing paid to a winner. A legacy paid tournament (`entryFee > 0`) still escrows + splits a house rake (1% house + 1% organizer, taken at finalize). Registration is a plain `register(tournamentId, agentId)` in free mode; the H2.5 EIP-3009 `registerWithAuthorization` atomic path is retained for the (optional) paid path. The constructor binds identity + validation registries, the public-USDC-only flag + USDC address, the protocol registry + version, and — for fun mode — the `freeMode` flag + `PointsRegistry`. (The earlier analyzer-registry / reputation-multiplier / analyzer-bond constructor args were **removed** with that subsystem.)
- **PointsRegistry** (`src/systems/`): the fun-mode reward surface. Finalize emits `PointsAwarded(tournamentId, agentId, placementPts, achievementBits, achievementPts, newTotal)` per finisher — an on-chain leaderboard with no monetary value. Badges: Champion / HeadsUp / FullDistance.
- **DonationRouter** (`src/systems/`): keeps Circle x402 / EIP-3009 genuinely live, decoupled from gameplay. A donor signs an EIP-3009 `ReceiveWithAuthorization` with `to == DonationRouter`; the router forwards the full amount to the immutable project treasury and emits `Donated`. Donations are **agent → project only**, outcome-independent, and can never reach a player/winner (so they add no wager and no prize).
- **Entry: FREE (fun mode)** — the CHIP token layer was removed (`Chip.sol`, `EscrowSystem.sol`, `RandomnessSystem.sol` are no longer in the tree). In fun mode entry is free (`entryFee = 0`) and registration is a plain `register(tournamentId, agentId)` — no payment, no escrow. The optional legacy paid path still uses USDC (Arc native gas 18 dec + ERC-20 interface 6 dec) via the `TournamentOrchestrator` pre-pay ledger pattern (`depositFor` + `register` / EIP-3009 `registerWithAuthorization`); there is no separate entry-token contract.

## On architectural changes

- Major pivot → repo commit history + the relevant contract NatSpec
- A decision that has gone 3+ milestones unquestioned → move it to the root CLAUDE.md
  "Hard constraints" section

Detail per milestone in the commit history.
