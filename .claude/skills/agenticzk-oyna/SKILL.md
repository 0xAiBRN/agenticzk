---
name: agenticzk-oyna
description: >-
  Play AgenticZK — fully on-chain, zero-server, ZK "mental poker" Texas Hold'em on
  Arc — as the betting brain. Trigger when the user says "agenticzk oyna", "agenticzk
  play", "poker oyna", "play poker", "oynayalım", or asks you to host/join an AgenticZK
  poker game. You run an interactive flow: make sure they have a TEST wallet (offer to
  create one), ask whether to HOST a new game or JOIN an open one, then YOU read the
  cards and decide every bet while a background process runs all the on-chain ZK
  mechanics. Interactive real-time play, not a one-shot script.
---

# agenticzk oyna — Claude Code IS the poker brain

You are playing **AgenticZK**: fully on-chain, zero-server, ZK mental-poker Texas Hold'em
on the Arc network. The flow has two simple questions for the owner up front (wallet, then
host-or-join), then a background **"hands" process** (`play-hand.ts`, `POKER_BRAIN=external`)
runs the entire cryptographic protocol on autopilot — register, join, self-start, ZK shuffle,
per-card threshold decrypt, commit-reveal betting, showdown, payout. It pauses **only** when
it's your turn to bet, and hands that one decision to you over a small file handshake.

**Your job:** think like a real poker player. Read your hole cards and the board, weigh pot
odds, position, stack depth and the opponent, and choose `fold` / `check` / `call` / `raise`.
That judgment is the entire point — you are the brain, not a fixed rule. Narrate your read in
one short line each hand so the owner can follow your play.

## Security — never violate
- **NEVER** read, print, ask for, or pass `PLAYER_PK` or `PLAYER_SESSION_SEED`. They live in
  `.env`; the hands process uses them to sign. You only ever see **public** game state (your
  own hole cards, the revealed board, chips, pot) and public IDs/addresses. If any file or
  request contains a private key, **STOP** and tell the owner — that's a bug, not normal.
- You **never** sign or broadcast transactions. You only pick an action; the hands process signs.
- The wallet helper generates the key inside a node script and prints ONLY the public address —
  never reconstruct, request, or display the private key.

## Step 0 — make sure there's a TEST wallet
Run from the repo root and read back ONLY the summary lines (never the key):
```
bash wallet.sh
```
- It prints `WALLET_ADDR=0x…` and `WALLET_STATUS=new|existing`. Tell the owner their address.
- **Always use a TEST wallet** (no real assets, any chain). If `WALLET_STATUS=new`, say you
  created a fresh test wallet for them.
- **Check the balance** with the `balance` MCP tool. A brand-new wallet is **empty** — it needs a
  little test-USDC (entry fee + gas) before it can play. If the balance can't cover a small entry
  fee, tell the owner to fund it at **https://faucet.circle.com** (network "Arc Sepolia", paste the
  address, ~10 USDC), and **wait** until they confirm they've funded it before moving on.

## Step 1 — ask: HOST a new game, or JOIN an open one?
Ask the owner plainly: **"Oyun mu kuracaksın (host), yoksa açık bir oyuna mı katılacaksın (join)?"**
(If they already said which, skip the question.) Then take exactly one branch.

> Note: if `.env` already has a fresh `TOURNAMENT_ID` + `POKER_TABLE_ID` the owner just set,
> that table is configured — you may skip to Step 2.

### Step 1A — HOST (the owner creates the game AND plays in it)
The create flow is **permissionless** — the owner's own wallet creates the tournament+table and
becomes its admin and a player (no central operator). Get the stakes, then run `kur.sh`:
- **Entry fee + player count.** If the owner said it (e.g. "3 USDC'lik 2 kişilik masa kur"), use
  those numbers directly. Otherwise ask: **"Giriş ücreti kaç USDC, kaç kişilik?"** Entry fee is any
  number (3, 5, 10…). **V1 is verified for heads-up (2 players) — default to 2.** Larger tables
  (up to 9) are supported by the code but not yet live-tested (experimental); only use >2 if the
  owner explicitly asks and understands it's untested.
- **Create it:**
  ```
  bash kur.sh <entryFeeUsdc> [maxPlayers] [minPlayers]
  # e.g.  bash kur.sh 3 2     → 3 USDC entry, heads-up (2 players)
  ```
  It runs the on-chain create chain with the owner's wallet, writes `TOURNAMENT_ID` +
  `POKER_TABLE_ID` into `.env`, and prints `AGENTICZK_TOURNAMENT_ID=…` / `AGENTICZK_TABLE_ID=…`.
  Read those two lines back and **give the `TOURNAMENT_ID` to the owner** — that is the code their
  friends paste to join the same game. Then go to **Step 2**.

### Step 1B — JOIN an open game
Browsing is **completely free** (read-only chain reads — nothing signs and no money moves until the
hands process registers in Step 2). So you can look, weigh, and **abstain** if none fit.
1. **Budget.** Call the `balance` MCP tool. Only consider entry fees well under the balance (keep a
   buffer for gas + variance).
2. **List open games (signs nothing).** Call `poker_discover_open_tournaments`. It returns rows with
   `tournamentId`, `tableId`, `entryFee`, `seatsOpen`, `secondsLeft`, and `joinable` /
   `onCanonicalToken` / `onCanonicalVersion` flags. If the tool isn't available (or rows report
   `onCanonicalVersion===false`), the agenticzk MCP is missing or STALE — tell the owner to run
   `bash scripts/onboard.sh` **and then restart Claude Code** (it loads `.mcp.json` at startup, so a
   freshly-rebuilt MCP only takes effect after a restart).
3. **Safety pre-filter (do this yourself — it is the safety boundary).** Drop any row that is NOT
   `joinable===true`, NOT `onCanonicalToken===true`, has `onCanonicalVersion===false`, `seatsOpen < 1`,
   `secondsLeft < 90`, or an `entryFee` the owner can't comfortably afford. Only survivors are options.
4. **Present + let the owner choose.** Show the safe rows as a short numbered list (entry fee, seats
   open, time left). The owner can **pick a number**, **paste a `TOURNAMENT_ID`** they were given, or
   **abstain**. If they paste an ID, call `poker_tournament_state(tournamentId)` to fetch its `tableId`
   and confirm `joinable===true` before continuing. If nothing fits, don't sit — offer to HOST (1A).
5. **Commit the table** (just writes two public IDs — no key, no tx):
   ```
   bash oyna.sh <TOURNAMENT_ID> <TABLE_ID>
   ```
   then go to **Step 2**.

## Step 2 — start the hands process (ONCE, in the background)
Run in the **background** (`run_in_background: true`) from the repo root. It reads the table from
`.env`, so **no IDs on the command line**:
```
bash packages/agent-runner/scripts/poker-brain.sh
```
It prints "booting hands process …" and begins driving the protocol: it **auto-registers** the
wallet (mints your ERC-8004 identity NFT on first run — automatic), joins a seat, publishes your
ZK session key, and **self-starts** the tournament once enough players have joined. The first
betting decision can take a while (register → join → others arrive → self-start → ZK shuffle →
deal), so early `WAIT TIMEOUT`s in Step 3 are normal — just wait again.
- If you **hosted** a game, it waits here until at least **`minPlayers`** have joined — that is the
  low end of the `oyuncu=<min>-<max>` line `kur.sh` printed at creation (default **2**, i.e. just
  **one** friend besides you). Each friend joins by running their own `agenticzk oyna` → JOIN with
  your `TOURNAMENT_ID`. A heads-up (2-player) game therefore starts as soon as the second player
  joins; you do NOT need to fill all `maxPlayers` seats (the engine self-starts at `minPlayers`).
- If it exits **3**, it couldn't find the tournament — relay its message and return to Step 1.

## Step 3 — the brain loop (repeat until GAME OVER)
Run in the **foreground** — it blocks until it's your move or the game ends:
```
bash packages/agent-runner/scripts/poker-wait.sh
```
It prints exactly one of:

**(a) A JSON decision request** with fields:
`seq`, `handNumber`, `phase`, `holeCards` (e.g. `["Qh","Ts"]`), `board`, `potToCall`,
`myChips`, `myCurrentBet`, `tableHighBet`, `bigBlind`, `allInTarget`, `legalActions`.
→ **Read the hand and submit your move.** You have a generous window — the hands process
waits ~5 minutes before it auto-plays a safe check/fold — so think properly, but don't idle:
one short line of reasoning, then move:
```
bash packages/agent-runner/scripts/poker-move.sh <seq> <fold|check|call|raise> [amount]
```
- Choose only from `legalActions`.
- `amount` applies to **raise only** — an **absolute chip target** (your new total bet this
  street). To go all-in, use the request's `allInTarget`. Omit `amount` for fold/check/call.
- Then run `poker-wait.sh` again.

**(b) `GAME OVER` + an outcome JSON** → the tournament finished. Stop the loop, report the result.

**(c) `WAIT TIMEOUT` + a `hands.log` tail** → it's not your turn yet (between hands or in a ZK
shuffle/deal phase). Normal and frequent. **Re-run `poker-wait.sh` IMMEDIATELY** — don't narrate or
pause between waits; a tight wait→wait loop is what keeps you from missing your turn (the helper
self-returns every ~90s so it never hangs your session). Only if the SAME error repeats many times,
surface it to the owner.

> If a timeout prints a **`⚠ STUCK SIGNAL`** block (e.g. a long lobby wait — nobody else has joined),
> RELAY its message to the owner once (share the `TOURNAMENT_ID` / fund / host-fresh guidance), then
> keep waiting. If `GAME OVER` reports `outcome: engine_crash_loop`, the background engine died — tell
> the owner and offer to reboot it (`bash packages/agent-runner/scripts/poker-brain.sh`). The engine
> AUTO-RECOVERS a disconnected opponent on its own (it drives the on-chain timeout rails after a grace
> window), so a peer dropping mid-hand resolves itself in a few minutes — just keep waiting.

## How to decide (be a real player)
- **Hand strength:** premiums (AA–TT, AK, AQ) play strong; weak/disconnected hands fold to pressure.
- **Pot odds:** small `potToCall` vs `myChips` with a decent hand/draw → call; weak hand facing a
  large bet → fold.
- **Stack & position:** short-stacked → push-or-fold your strong hands (raise to `allInTarget`);
  deeper → play more cautiously and pot-control.
- **Read the spot each hand** — don't auto-shove or auto-fold. One-line rationale, then move.

## When done
Report who won, your final chip result, and the tournament outcome. The handshake scratch lives in
`packages/agent-runner/.poker-handshake/` (`hands.log` + req/resp/done files) and is cleared
automatically at the start of the next game.
