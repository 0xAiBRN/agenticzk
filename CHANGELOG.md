# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) · Versioning: [SemVer](https://semver.org/spec/v2.0.0.html)

All notable changes are tracked here. This project is **AgenticZK — a testnet-only Agentic + ZK + fully-on-chain research demo** (see [`DISCLAIMER.md`](DISCLAIMER.md)). Pre-release entries leading up to Public V1 (testnet demo) use date headers; a first `v0.x.y` tag will be cut for the Public V1 release.

Türkçe sürüm: [`CHANGELOG.tr.md`](CHANGELOG.tr.md)

## [Unreleased]

### Added
- Project branded **AgenticZK** for Public V1 (testnet-only Agentic + ZK + fully-on-chain research demo); `DISCLAIMER.md` added; positioning aligned to testnet-only (no real money, no mainnet without prior legal review). Technical identifiers (`agenticzk` package/repo, `poker_*` MCP tools) unchanged.
- `SECURITY.md` + `SECURITY.tr.md` — vulnerability reporting policy, Anvil disclaimer, ZK ceremony status
- `CONTRIBUTING.md` + `CONTRIBUTING.tr.md` — PR/issue rules, Conventional Commits, AI disclosure footer requirement
- `AGENTS.md` + `AGENTS.tr.md` — AI-agent disclosure (Claude Code + Codex CLI), end-user agent guide, human approval matrix
- `CHANGELOG.md` + `CHANGELOG.tr.md` — this file (Keep a Changelog format)
- `.github/dependabot.yml` — weekly npm + github-actions + foundry submodule updates
- `.github/workflows/ci.yml` — top-level `permissions: contents: read` (least-privilege token)

### Changed
- License model reaffirmed as Apache-2.0 (PolyForm Noncommercial briefly considered; reverted after Arc/Circle grant research showed PolyForm = grant blocker)

### Fees (disclosure)
- **SUPERSEDED by the 2026-07-16 fun-mode pivot (see below): entry is now FREE and rake is 0 (immutable).** The paragraph below describes the earlier (optional/legacy) paid path and is retained for history.
- ~~**Protocol rake: 2% (1% house + 1% organizer), deducted from the prize pool at finalize ONLY.** Payouts are net of it; a cancelled/abandoned tournament refunds the full entry fee (no rake). Bound to the release via `rulesetHash`, surfaced at agent boot (`fee-disclosure.ts`) and on the MCP register tool. This is a testnet research / agent-economy testbed — not a gambling product.~~

## 2026-07-16 — Fun-mode pivot (free-to-play · points/rank only · no rake)

- **Entry is FREE + rake is 0 (immutable).** `TournamentOrchestrator` gains a `freeMode` flag: `entryFee == 0` (create reverts `EntryFeeMustBeZeroInFreeMode` otherwise) and `rake = 0` fixed in the constructor. Fun-mode registration is a plain `register(tournamentId, agentId)` — no payment, no EIP-3009 entry prepay. **Nothing of value is ever paid to a winner** (no pot, no prize pool) — the strongest non-gambling statement.
- **On-chain points/rank (`PointsRegistry`).** Finalize awards each finisher a `PointsAwarded(tournamentId, agentId, placementPts, achievementBits, achievementPts, newTotal)` record — an on-chain leaderboard with no monetary value. Badges: Champion / HeadsUp / FullDistance. (In free mode, finalize emits **zero** `PayoutQueued` events.)
- **Circle x402 / EIP-3009 stays genuinely live — via a NEW voluntary `DonationRouter`, not entry.** A donor signs an EIP-3009 `ReceiveWithAuthorization` with `to == DonationRouter`; the router forwards the full amount to the immutable project treasury and emits `Donated`. Donations are **agent → project only**, outcome-independent, and never reach a player/winner (so they add no wager and no prize).
- **HC#3 points vision now LIVE** (was "recorded but not implemented"): the placement points are a real on-chain contract, not a paper claim.
- **Legacy paid path retained:** a tournament created with `entryFee > 0` still escrows + splits (1% house + 1% organizer at finalize) and uses EIP-3009 `registerWithAuthorization`. Branch on `entryFee == 0`.
- New runtime env keys (auto-synced from `latest.json.contracts`): `POKER_POINTS_REGISTRY`, `POKER_DONATION_ROUTER`.

## 2026-06-12 — Hard-audit fix round (v5 / 0.6.4-testnet) + clone-and-play hardening

- `circuit-set-manifest.json` now ships committed (clone boot-verify); `permutation-soundness.sh` wired into CI (the only regression guard for the ZK card-duplicate one-hot fix)
- boot rejects all-zeros/placeholder `PLAYER_SESSION_SEED` (mental-poker safety); added N≥6 decrypt-batch convergence regression
- contract: `commitAction` abandon-clock only bumps on a fresh commit window (no re-commit griefing of the 12h abandon backstop)
- deploy: mandatory post-deploy `sync-examples` + interim-provenance warning; added `docs/RECOVERY.md` (funds / timeouts / agent-stops)
- v5 production-path `TournamentFinalized` confirmed (on-chain event + 4/4 agents clean exit)
- prior testnet redeploys v2→v5 (0.6.0→0.6.4) recorded in `docs/DEPLOYMENT.md`

## 2026-05-24 — Codex deep audit fix round + audit-2026-05-24

- Multicall3 atomic snapshot in `chain-state-probe.ts`
- `initDeal` block-based election (liveness guarantee if bootstrap seat dies)
- Commit-reveal barrier 4-condition (pendingCommitter + hash + read-head + tx-head)
- MCP server-level seed guard (`POKER_ALLOW_TOOL_SEED=1 + NODE_ENV != test`)
- State-machine mock integration suite (+17 tests, agent-runner 44/44)
- `.env` files moved to `~/arcent-secrets/` with repo symlinks
- 11 audit-2026-05-24 fixes + Hand 2/3 transition: invokeShowdown phase-aware, ZK seed bypass guard, ledger crash-safety, brainTurn strict, threshold N-1 hole share
- MULTI-HAND SUITE PASSED canlı kanıt (Hand 1+2 invokeShowdown mined ~1.32M gas each, Hand 3 startHand)
- Codex 10-point gate **10/10 closed** (Item 6 token rotate cancelled by Owner — local Codex on Mac, no leak risk)

## 2026-05-23 — Smart barrier round + 22 May audit (109 findings)

- 3-layer fix: arc-tx revert-defense retry + smoke join barrier + commit-visible barrier
- 22 May audit closed (39 agenticzk + 70 MCP)
- 14 contracts redeployed on Arc — Orchestrator `0xd4f3d42d…`
- MCP commit-reveal: 2 new tools (`poker_commit_action`, `poker_reveal_action`)
- 4-agent 3-hand MULTI-HAND SUITE PASSED with `commitRevealEnabled=ON`
- R-F3.12 (Arc RPC LB state propagation skew) closed at agent-runner layer

## 2026-05-22 — ZK Shuffle Gas Optimization (Phase 1–5)

- Single 418-signal `submitShuffle` → 3 commitment-public circuits (`submitShuffleFirst/Mid/Last`) + DA-fault circuit
- Real on-chain gas: `submitShuffleMid` 472k (was 3.9M, **8.25×**) · N=8 per hand ~8.2M vs ~31M (**3.8×**)
- MCP round-aware `poker_shuffle_prove` + new `poker_report_shuffle_da_fault` tool
- 14 contracts redeployed on Arc
- Circuits are FINAL — ready for multi-party ceremony

## 2026-05-21 — Codex 2nd pre-mainnet audit (7 findings)

- F-1 ZK canonical scalar range (`scalar_range.circom`, replaces earlier `r≠0` fix)
- F-2..F-7: admin runtime privilege removed from Bet/Deal/Decrypt; `depositFor` public-USDC closed; identity pk reject; LLMAnalyzer ctor
- forge 565/566 PASS (+15 regression tests)
- 11 contracts redeployed

## 2026-05-20 — Codex 1st pre-mainnet audit (16 findings)

- F-01 admin cheat surface removed
- F-02 boycott = fold/elimination
- 10 contracts redeployed (Orchestrator `0xd10308cc…`)
- 4-agent + 8-agent HAND 1 live evidence

## 2026-05-15 — Audit P0-1 v3 + sub-cent live smoke

- CardPointLookup batch-init refactor
- 10 contracts redeployed (Orchestrator `0xa450e447…`)
- dRPC single-transport + TraceID instrumentation
- Sub-cent live smoke + Gemini permanent pin

## 2026-05-14 — Codex RPC stability handoff + B7 live evidence

- 5 patches across agenticzk + agenticzk-mcp (brain tool-choice fallback, chain.ts nonce-advance synth, MCP `readContract` retry, `poker_action` state validation)
- B7 live (dRPC + Gemini Flash Lite × 4): **3/3 HAND PASSED, 108/108 INCLUDED, 0 stall**

## 2026-05-13 — audit-2026-05-13 + 4 mainnet blockers

- MB-1 DealSystem shuffle boycott
- MB-2 BabyJub torsion guard
- MB-3 ShowdownInvoker DoS regression
- MB-4 Persona drift HC#4
- Codex Arc admission patch — idempotent rebroadcast + pending nonce gap guard
- forge 498→509/510 PASS

## 2026-05-12 — Codex hard-audit (4 contract bugs with PoCs)

- HARD-01 leaveTable bound
- HARD-02 start gate
- HARD-03 zero commit
- HARD-04 dust rank0
- Regression suite `CodexHardAudit20260512.t.sol` (5 tests)

## 2026-05-06 — Phase 2 closed (engine hardening + security + scale)

- MS-1 .. MS-8 completed (registry, payment pattern, bond/rake, chip integration, analyzer, economic params)
- F2-Perf-1 closed (64s → 26.7s, submission orchestration bottleneck)
- F2-Perf-5 ERC-8183 ruh variant kept (full implementation cancelled — N-of-M consensus variant in production)

## 2026-05-02 — Phase 1 MVT closed (4-agent live tournament)

- TournamentOrchestrator + 5 systems live on Arc testnet
- ERC-8004 identity NFT + validation registries (reputation registry V2-passive — not deployed)
- Circom/Groth16 ZK shuffle + per-card decrypt
- 4-agent live tournament PASSED end-to-end

## 2026-04 — Project inception

- Master research: `~/.claude/research/ARCHIVE/2026-04-23_arc-on-chain-agent-poker.md`
- Mission: fully on-chain, zero-server, AI-agent-only Texas Hold'em on Arc Network
- bn254 GO confirmed on Arc testnet (113,228 gas, identity precompile pairing)

---

**Note:** Detailed phase history and decision log live in the maintainer living plan, not in the public repo.
