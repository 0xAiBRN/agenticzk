# Arc Testnet — Three Reproducible Issues from AgenticZK MVT smoke (2026-04-29 → 2026-05-02)

AgenticZK is a testnet-only Agentic + ZK + fully-on-chain research demo
(a ZK mental-poker Texas Hold'em tournament played by AI agents only; see
[DISCLAIMER.md](../DISCLAIMER.md)). This document collects three independently
reproducible Arc testnet issues observed during the AgenticZK tournament demo
run, plus the trigger isolation work that followed.

- **Issue 1**: `isBlocklisted` precompile `StackUnderflow` when the
  ERC-20 `transferFrom` spender is a contract. **Status: dapp-side workaround
  shipped (two-step pre-pay flow); awaiting node-side fix.**
- **Issue 2**: `eth_sendRawTransaction` accepts the tx but the miner
  never includes it; mempool eventually evicts. **UPDATE 2026-05-02: trigger
  isolated — `Promise.all` parallel multi-EOA broadcast is the trigger;
  any sequential ordering (gap size irrelevant within 200 ms…8 s) defeats
  it. Initial "per-account miner filter" hypothesis is OBSOLETE.**
- **Issue 3** (NEW, 2026-05-02): USDC ERC-20 `balanceOf` view returns a
  value that is then rejected by `transfer` with "ERC20: transfer amount
  exceeds balance". Repro: agent5 wallet, view shows 0.559 USDC, transfer
  of 0.1 USDC reverts. After topping up the balance the transfer
  succeeds. Pending state vs. internal balance check mismatch suspected.

The contract side has shipped two patches (Issue 1 pre-pay refactor,
Issue 2 sequential ordering pattern). With those patches in place, B4.3
went green on 2026-05-02 — three back-to-back smoke runs (4-agent live
on Arc) plus a multi-LLM brain run all PASSED.

Reach out: `0x@arcent.ink`.

---

## Issue 1 — `isBlocklisted` Precompile StackUnderflow on Contract Spenders

**Status:** Reproducible on Arc testnet `chainId=5042002` as of 2026-04-29 ~17:30 UTC.
**Severity:** Blocks every ERC-20 `transferFrom` call where the spender (`msg.sender`) is a contract address; the call reverts inside the USDC implementation at the blocklist precompile.
**Reporter:** agenticzk MVT (Faz 1) test runner — multi-agent on-chain poker tournament demo.
**Workaround in place:** Two-step pre-pay flow (direct `transfer` then `register`) sidesteps the precompile path; the orchestrator validates entry fees via balance-delta tracking.

## Symptom

Calling `IERC20.transferFrom(from, to, amount)` on the native USDC interface
(`0x3600000000000000000000000000000000000000`) **reverts** when the EVM frame's
`msg.sender` (the ERC-20 spender) is a contract account.

Foundry trace excerpt from a `cast run` against tx
`0x44cacb8858e3f3c622ab836600397a26cf902286f1a73ef9faa8bc996faaf8af`
(block `39693027`, `TournamentOrchestrator.register` invocation):

```text
[134561] 0xc463CF10776D328C485e25E1095fa039A09E5CD5::register(<tournamentId>, 2744)
  ├─ [7607] 0x8004A818BFB912233c491871b3d84c89A494BD9e::ownerOf(2744) [staticcall]
  │   └─ ← 0x000…1a71fba798cdaee1a7ba2209215bd237d5e7c590  (ERC-8004 ownership OK)
  ├─ [41962] 0x3600…0000::transferFrom(slot0, orchestrator, 100_000)
  │   ├─ [34790] 0x3910B7cb…2b8::transferFrom(slot0, orchestrator, 100_000) [delegatecall]
  │   │   ├─ [3] 0x1800…0001::isBlocklisted(0xc463CF…CD5) [staticcall]
  │   │   │   └─ ← [StackUnderflow] EvmError: StackUnderflow
  │   │   └─ ← [Revert] EvmError: Revert
  │   └─ ← [Revert] EvmError: Revert
  └─ ← [Revert] EvmError: Revert
```

The blocklist precompile at `0x1800000000000000000000000000000000000001`,
called by the USDC implementation `0x3910B7cbb3341f1F4bF4cEB66e4A2C8f204FE2b8`,
is invoked with the spender address `0xc463CF…CD5` (a contract) and aborts
with `StackUnderflow` before returning the boolean blocklist status. The
EVM's `Revert` then unwinds the entire frame including the user transaction.

## Reproduction (deterministic, takes 3 transactions)

Account: deployer `0xb6eC34774308E570BBc4DE998b2C0Bc940c4905e`
(any USDC-funded EOA reproduces; deployer used here for traceability).

| # | Call | Spender (`msg.sender`) | Tx | Result |
|---|---|---|---|---|
| 1 | `IERC20.transfer(to, 0.01 USDC)` | — (no spender, EOA `from`) | `0xf7c0…df04` | ✅ status 1, `gasUsed=54_538`, `Transfer` event emitted |
| 2 | `IERC20.transferFrom(deployer, EOA, 0.05 USDC)` after `approve(deployer, 0.1)` | EOA (deployer self) | `0xed35…7287` | ✅ status 1, allowance + transfer flow OK |
| 3 | `TournamentOrchestrator.register(tid, agentId)` which internally calls `transferFrom(slot0, orchestrator, 0.1 USDC)` | **contract** (`0xc463CF…CD5`) | `0x44ca…f8af` | ❌ revert at `isBlocklisted(spender)` precompile, `StackUnderflow` |

The differentiator is **whether `msg.sender` of the `transferFrom` frame is a contract**:

- ERC-20 `transfer` ✅ (no spender)
- ERC-20 `transferFrom` with EOA spender ✅
- ERC-20 `transferFrom` with contract spender ❌ — `isBlocklisted` precompile fails

## Hypothesis

The blocklist precompile at `0x1800…0001` is invoked by the USDC
implementation as part of every `transferFrom` (almost certainly to enforce
sanctions/blocklist checks against both `from`, `to`, and `spender`). The
precompile appears to take its argument from the EVM stack/calldata in a
format that is mis-aligned when the caller is a contract — possibly the
implementation pushes a 32-byte word but the precompile expects a 20-byte
address (or vice versa), causing the precompile's interpreter to attempt a
stack pop past its frame boundary. We did not observe this failure in the
B3.3 redeploy on 2026-04-27 (`script/VerifyShuffleArcSmoke.s.sol` and the
M6.E nano_pay smoke both used `transferFrom` and succeeded), so this looks
like a **regression** introduced in the Arc reth client or the USDC
implementation between those deploys and 2026-04-29.

`IERC20.transfer` is unaffected — its blocklist check (if any) does not
include a contract-spender argument.

## Impact on dapps

Any contract that uses ERC-20 `transferFrom` to pull buy-ins, fees, or
deposits from users — DEX routers, escrow, prediction markets, lending
collateral, NFT marketplaces, **tournament orchestrators** — is currently
unable to execute on Arc testnet. The standard ERC-20 spender pattern is
the most common integration shape on Ethereum-compatible chains.

## Workaround applied in agenticzk

`TournamentOrchestrator.register` was refactored on 2026-04-29 to use a
**two-step pre-pay flow** (`packages/contracts/src/systems/TournamentOrchestrator.sol`):

1. Agent EOA calls `IERC20.transfer(orchestrator, entryFee)` directly —
   `msg.sender` is the EOA, no precompile mismatch.
2. Agent EOA calls `orchestrator.register(tournamentId, agentId)`. The
   orchestrator validates the deposit by checking
   `token.balanceOf(self) >= cumulativeDeposit + entryFee` and rejects with
   `PrepayMissing()` otherwise. The cumulative tracking via
   `_depositTotal[tournamentId]` makes the path race-safe under sequential
   block production.

For test-fixture compatibility on chains with sane ERC-20 precompiles, the
register fall back to a `transferFrom` attempt when the pre-pay balance is
short — but on Arc this fallback simply propagates the same precompile
revert, so production agents on Arc must always pre-pay.

## Asks

1. **Confirm**: is `isBlocklisted` at `0x1800…0001` the canonical Arc
   blocklist precompile, and is the StackUnderflow on contract spenders a
   known regression?
2. **Fix path**: when can we expect a node-side fix that lets standard
   ERC-20 `transferFrom` work with contract spenders? We're happy to run a
   rerun smoke against a patched node.
3. **Coordination**: are other dapps reporting this? If not, we'd
   appreciate confirmation that our reproduction is the only signal so far.

Reach out: `0x@arcent.ink` — happy to share full smoke test
runner repo, reth client logs, or any further reproduction artifacts.

---

## Issue 2 — Miner Inclusion Stall + Mempool Eviction on EOA `transfer`

**Status:** Reproducible against Arc testnet on 2026-04-29 between
~17:30 and ~21:00 UTC; intermittent (worked briefly between failures,
then re-degraded). Affects ordinary EOA-originated `IERC20.transfer`
calls — not exotic, not contract-spender related.
**Severity:** Blocks dapps that need predictable inclusion windows;
dapp-side mitigations (re-broadcast loops, gas-price bumps) cannot
work around a miner that simply does not include the tx.

### Symptom

A correctly-signed EIP-1559 tx is accepted by `eth_sendRawTransaction`
(no error returned). Within ~30 s the tx is visible via
`eth_getTransactionByHash` (mempool entry). However:

- The tx is **not included in any block** despite normal block
  production (~0.5 s/block — confirmed via `cast block-number`
  sampling, ~16 blocks per 8 s observation).
- After ~3–5 minutes the tx is **evicted from the mempool**:
  `eth_getTransactionByHash` returns "tx not found".
- Sender's `eth_getTransactionCount` does not advance past this
  nonce — confirming the tx never landed on chain.
- The exact same hash, when re-broadcast (`eth_sendRawTransaction`
  with the same signed payload), is accepted again, re-enters the
  mempool briefly, and is evicted again.

### Reproduction (`agenticzk-test-runner/scripts/smoke-arc-8agent.ts`)

The dapp wraps `eth_sendRawTransaction` in a 10-cycle loop, each
cycle re-broadcasting the same signed tx and waiting 60 s for a
receipt. After 10 minutes (10 × 60 s) of continuous re-broadcast,
the smoke script aborts with:

```
[smoke-arc]   slot6 pre-pay transfer: cycle 9/10 — receipt not in 60s, re-broadcasting
[smoke] fatal: Error: slot6 pre-pay transfer: tx 0xa9318012f3d5ba99394559c2270be786366ec2c29d6ffa48a1485a047c3f4cf0 not included after 10 re-broadcast cycles (Arc inclusion stall)
```

After the abort:

| Check | Value | Implication |
|---|---|---|
| `cast nonce 0x2A82…2774` (slot6) | `5` | Sender's nonce did not advance — tx never on chain |
| `cast tx 0xa931…4cf0` | `Error: tx not found` | Mempool evicted the tx after retries |
| `cast block-number` | `39_700_183` | Chain progressed normally; ~480 blocks during the 10 min wait |
| `cast call USDC.balanceOf(orchestrator)` | `1_700_000` | Earlier slot transfers from other EOAs **did** land — the stall is selective, not chain-wide |

### Selective behavior

During the same smoke run, transfers from `slot0..slot5` (six
sequential EOAs, identical tx shape) **did** include in normal
windows:

| Slot | EOA | nonce after smoke v3 | USDC sent to orchestrator |
|---|---|---|---|
| 0 | `0x1A71…C590` | 24 | 0.1 USDC ✓ |
| 1 | `0x4C03…510E` | 27 | 0.1 USDC ✓ |
| 2 | `0x824e…41C3` | 15 | 0.1 USDC ✓ |
| 3 | `0xC72C…81B8` | 19 | 0.1 USDC ✓ |
| 4 | `0x8549…5b07` | (advanced) | 0.1 USDC ✓ |
| 5 | `0x05Fe…c9C5` | (advanced) | 0.1 USDC ✓ |
| 6 | `0x2A82…2774` | **5 (no advance)** | **stalled** |

Same code path, same gas-price (`maxFeePerGas=30 gwei,
maxPriorityFeePerGas=2 gwei` — well above Arc's `~20 gwei` base
fee), same target contract. Only the EOA differs.

### Hypothesis

The selective nature (some EOAs land, one EOA stalls indefinitely)
hints at a per-account miner filter — perhaps a transient sanctions
screen, a peer-routing hash bucket, or a node-local mempool quota
that locks at a low watermark for specific accounts. We have no
visibility into the reth/Arc node configuration to confirm.

### Earlier observation (gece, 2026-04-29 ~01:30 TRT)

The same failure mode appeared with `txpool is full` (-32003)
explicit error from `eth_sendRawTransaction`. After ~2 hours of
intermittent throttling, the pool drained and a 11-contract
`forge script DeployMVT.s.sol --broadcast` deploy succeeded in ~2
minutes. Then the pool re-locked, and the original
`createTournament` tx hash (`0x39e86a32…`) was computed by the
local signer (`signTransaction` + `keccak256`) but never indexed
on chain — the same silent-drop / inclusion-stall pattern,
presented under a different surface error.

### Dapp-side mitigations applied (none sufficient)

We applied three layers in `smoke-arc-8agent.ts:send()`:

1. **5× exponential backoff** for `txpool is full` errors (5 s, 10 s,
   20 s, 40 s, 80 s) — addresses the explicit `-32003` case from
   gece.
2. **30 s `eth_getTransactionByHash` propagation prob + 3× re-broadcast**
   on silent drop — addresses the case where `eth_sendRawTransaction`
   returns no error but the tx never enters the mempool.
3. **10× 60 s receipt-poll cycle with idempotent re-broadcast on each
   cycle** — addresses mempool eviction by continuously re-submitting
   the same signed payload. This is the v3 layer, and it is what
   eventually surfaced the 10-minute fatal above.

None of these can force a miner to include a tx that the miner is
declining to include. The dapp side has done what it can; the next
step has to come from the node side.

### UPDATE 2026-05-02 — Trigger isolation: parallel multi-EOA broadcast is the cause

After the 2026-04-29 stall, we ran three back-to-back 4-agent smoke
runs against Arc testnet, **identical pipeline, only varying the
post-tx cooldown window between sends**. All three PASSED — zero
stall, zero eviction, full HAND 1 completion in the live Arc tx
stream. The structural change vs. the failing 2026-04-29 run was
removing every `Promise.all`-style parallel broadcast across EOAs:

| Test | Post-tx gap | HAND 1 wallclock | Script | Outcome |
|---|---|---|---|---|
| Test 1 (slow) | 8000 ms | 12.85 min | `smoke-arc-4agent-slow.ts` | ✅ PASSED, no stall |
| Test 2 (mid) | 2000 ms | 5.30 min | `smoke-arc-4agent-mid.ts` | ✅ PASSED, no stall |
| Test 3 (fast) | **200 ms (sub-block)** | **3.05 min (production tempo)** | `smoke-arc-4agent-fast.ts` | ✅ PASSED, no stall |
| Test 5 (multi-LLM brain) | 200 ms | 4.62 min (+brain latency) | `smoke-arc-4agent-brain.ts` | ✅ PASSED, no stall |

**Findings:**

- **Trigger:** the failing 2026-04-29 run used `Promise.all` to broadcast
  the per-EOA decrypt-share txs concurrently across 7 EOAs in the same
  block window. Replacing that with `for (const … of …) await send(…)`
  (sequential per-EOA broadcast) removes the stall completely.
- **Gap size is irrelevant within sane bounds.** 8 s, 2 s, and 200 ms
  all behave identically — even a sub-block-time spacing (Arc block
  time ~1 s) produces zero stall as long as the loop is sequential.
  The ordering itself, not the spacing, is what matters.
- **The earlier "per-account miner filter" hypothesis is OBSOLETE.**
  The same EOAs that previously stalled (agent7 `0x2A82…2774`,
  agent8 `0xC303…3d2D`) now broadcast cleanly when the loop is
  sequential. There is no per-account mempool quota — the trigger
  is mempool-pressure / gossip-race induced by simultaneous
  multi-EOA submission, not an account property.
- **Brain integration confirms stability under realistic latency.**
  Test 5 (2026-05-02) wired four distinct LLMs (Anthropic Claude
  Haiku, OpenAI GPT-4o-mini, Google Gemini Flash, Meta Llama 70B)
  into the betting loop; per-decision latency varied from 0.8 s
  (Gemini Flash) to 20.7 s (Llama 70B first turn), and the
  sequential pattern still yielded zero stall across the full
  preflop/flop/turn/river/showdown pipeline.

**Existing primary source from Circle's own malaketh-layered repo**
(referenced by Arc engineers in `docs/known-issues.md`): "Reth
doesn't take all available pending txs — investigation underway."
This appears to be the root-cause framing that lines up with our
empirical trigger.

### Asks (revised after trigger isolation)

1. **Confirm root cause**: is the malaketh-layered repo's
   "Reth doesn't take all available pending txs" issue the same
   bug we are seeing? If so, an ETA on a node-side fix would let
   us drop the sequential constraint and unlock multi-EOA parallel
   broadcast in production runners.
2. **Production guidance**: until the node-side fix lands, is the
   sequential pattern (per-EOA `for await` + small post-tx gap) a
   correct and supported workaround? Are there throughput
   recommendations for a multi-account dapp that needs more than
   one tx per block window (e.g., per-EOA queue + nonce manager
   sized to N parallel agents)?
3. **Status page or canary**: is there a public status endpoint
   that surfaces mempool/inclusion health so dapps can defer
   broadcast during degraded windows?
4. **Reach out**: `0x@arcent.ink` — happy to provide
   full smoke logs, every fatal tx hash, and a reproduction script
   that toggles between `Promise.all` (FAIL) and `for await`
   (PASS) on the same code path if helpful.

---

## Issue 3 — USDC `transfer` rejects an amount the `balanceOf` view says is held

**Status:** First observed 2026-05-02 during Test 5 multi-LLM smoke
warmup. Reproducible on Arc testnet `chainId=5042002`. Intermittent
— after topping up the affected wallet, the same transfer call
succeeded.
**Severity:** Medium. Not a hard blocker (workaround is to fund
agents with a generous buffer), but it breaks the standard "check
balance, then transfer up to that balance" pattern that every dapp
uses.

### Symptom

`IERC20.balanceOf(addr)` against the native USDC interface
(`0x3600000000000000000000000000000000000000`) returns a value `B`.
`IERC20.transfer(to, A)` with `A < B` then reverts with
`ERC20: transfer amount exceeds balance`. The rejection is from
the USDC implementation's own balance check — not a higher-level
allowance / blocklist precompile failure.

### Concrete observation (agent5, `0x8549…5b07` — a throwaway testnet wallet)

| Step | Call | Returned / Reverted |
|---|---|---|
| 1 | `cast call 0x3600…0000 "balanceOf(address)(uint256)" 0x8549…5b07` | `559_xxx` (≈ 0.559 USDC, 6-decimal ERC-20 view) |
| 2 | `IERC20.transfer(orchestrator, 100_000)` (≈ 0.1 USDC pre-pay) | ❌ revert: `ERC20: transfer amount exceeds balance` |
| 3 | Funded agent5 with +1 USDC from deployer wallet | tx ok |
| 4 | Repeat step 2 with same `100_000` amount | ✅ status 1, transfer landed normally |

The 0.559 USDC view in step 1 was real (`balanceOf` is not zero,
not stale, repeatable across multiple calls), yet the contract
rejected a transfer of less than 1/5 of that view as
"exceeds balance".

### Hypothesis

A few candidates, in decreasing order of likelihood:

1. **Pending-state vs. settled-state mismatch.** `balanceOf` may
   read pending (mempool-reflected) state, while `transfer`'s
   internal balance check reads settled (last-included-block)
   state. If a prior outbound tx is in flight, the view
   over-reports.
2. **Native vs. ERC-20 dual-interface accounting.** Arc's USDC is
   a dual-interface token (native gas at 18 decimals, ERC-20
   interface at 6 decimals over the same balance). A subtle
   rounding / scaling skew between the two views could explain
   the gap.
3. **Reserved gas pre-debit.** If the node reserves a portion of
   the native balance (which is also the ERC-20 balance) for
   pending tx gas before the tx actually settles, `transfer`
   would see a debited balance that `balanceOf` doesn't reflect.

We have not been able to confirm any of the three from the dapp
side — would need node operator visibility into the USDC
implementation source to disambiguate.

### Workaround applied in agenticzk

Memory note in CLAUDE.md ("Bilinen tuzaklar" → Arc USDC decimal
anomaly): smoke / production agent funding is now sized at
**`ENTRY_FEE × 5–10` buffer minimum** — for a 0.1 USDC entry,
agents are funded with ≥1 USDC. This swamps any pending-state
debit and the transfer reliably succeeds.

This is wasteful for production (we now lock 10× the entry fee
per agent for a single tournament), but it's the only workaround
the dapp side can apply without introspection into Arc's USDC
implementation.

### Asks

1. **Confirm**: is the USDC `balanceOf` view supposed to reflect
   pending or settled state? If pending, the dapp pattern of
   "view → transfer up to view" is fundamentally racy on Arc.
2. **Document**: a short note in `docs.arc.network` on the
   recommended buffer / waiting period between an inbound transfer
   and an outbound transfer of the same balance would prevent
   every dapp from rediscovering this independently.
3. **Reach out**: `0x@arcent.ink` — we can provide the
   full agent5 mempool / receipt history around 2026-05-02
   ~07:00 UTC for diagnosis if helpful.
