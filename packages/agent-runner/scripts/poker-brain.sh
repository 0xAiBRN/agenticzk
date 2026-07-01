#!/usr/bin/env bash
# poker-brain.sh — boots the AgenticZK "hands" process for the `poker oyna` skill.
#
# The hands process (play-hand.ts, POKER_BRAIN=external) runs the full on-chain ZK
# protocol on autopilot — register, join, self-start, shuffle, decrypt, commit-reveal,
# showdown — and pauses ONLY at a betting decision, where it hands off to an external
# brain (Claude Code) over a file handshake:
#
#     req-<seq>.json   (hands → brain)   the decision context: hole cards, board, pot
#     resp-<seq>.json  (brain → hands)   {"seq":N,"action":"fold|check|call|raise","amount":"..."}
#     done.json        (hands → brain)   game over + outcome
#
# It is a CONTINUOUS process (never exits between decisions) so there is no mid-hand
# restart and no #91 stale-snapshot shuffle loop. The skill starts this once in the
# background, then drives the handshake with poker-wait.sh + the Write tool.
#
# Usage (run in the background from the skill):
#   CLI_TID=0x… CLI_TABLE=0x… bash scripts/poker-brain.sh
# Secrets (PLAYER_PK, PLAYER_SESSION_SEED) come from .env — NEVER passed on the CLI
# and NEVER seen by the brain; this script only ever surfaces public game state.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"          # packages/agent-runner
cd "$ROOT"

HS_DIR="$ROOT/.poker-handshake"
mkdir -p "$HS_DIR"
# NOTE: do NOT clear req/resp/done here — play-hand.ts acquires its PID lock first,
# then clears stale files. Clearing in the wrapper races with a concurrent run owning
# the dir and could delete its live handshake files (Codex round-3 item-4). The hands.log
# is also no longer pre-truncated by the wrapper; play-hand.ts's tee replaces it cleanly.

export POKER_BRAIN="external"
export POKER_HANDSHAKE_DIR="$HS_DIR"
# Single-source config: prefer shell env / CLI_*; else read the IDs straight from .env
# so `oyna.sh` (which writes .env) is all the user needs — no manual `export`. play-hand
# also loads .env via load-env, but this guard runs first, so resolve here too.
envval() { grep -E "^$1=" "$ROOT/.env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d ' "'; }
export TOURNAMENT_ID="${TOURNAMENT_ID:-${CLI_TID:-$(envval TOURNAMENT_ID)}}"
export POKER_TABLE_ID="${POKER_TABLE_ID:-${CLI_TABLE:-$(envval POKER_TABLE_ID)}}"
export SEAT_IDX="${SEAT_IDX:-0}"
# MAX_SEATS is now only a LAST-RESORT fallback — play-hand.ts reads the table's real
# maxSeats from chain and seats up to that. Left here purely for the (never-hit) case
# where the on-chain struct read returns 0. Do not rely on this for table sizing.
export MAX_SEATS="${MAX_SEATS:-9}"
export PLAY_MAX_TURNS="${PLAY_MAX_TURNS:-4000}"
# Brain-speed (2026-06-29 resume audit) — pin the auto-fold window in ONE place next to
# the other run knobs so the "window ≫ poll cycle" relationship is explicit and can't
# drift from a buried code default. 5 min ≫ poker-wait.sh's 90s return, so the brain
# always catches a req inside the window even on a slow Mac/RPC. HC#7 (zaman baskısı yok).
export POKER_DECISION_TIMEOUT_MS="${POKER_DECISION_TIMEOUT_MS:-300000}"
# Real poker — the BRAIN decides every bet. Push-fold auto-shove is a TEST-only
# convergence hack; it must stay OFF here or the brain never actually plays.
unset PLAY_PUSH_FOLD

if [ -z "${TOURNAMENT_ID:-}" ] || [ -z "${POKER_TABLE_ID:-}" ]; then
  echo "[poker-brain] ✗ no tournament configured." >&2
  echo "  Set TOURNAMENT_ID + POKER_TABLE_ID (join a friend's table), or create one:" >&2
  echo "    DEPLOYER_PK=0x… ADMIN_ADDRESS=0x… AGENT_SLOT=1 pnpm exec tsx scripts/setup-tournament.ts" >&2
  echo "  then re-run with CLI_TID / CLI_TABLE from its output." >&2
  exit 3
fi

echo "[poker-brain] tournament=${TOURNAMENT_ID:0:12}… table=${POKER_TABLE_ID:0:12}… seat=$SEAT_IDX"
echo "[poker-brain] handshake dir: $HS_DIR"
echo "[poker-brain] booting hands process (POKER_BRAIN=external) — brain decides every bet."

# Direct tsx binary bypasses `pnpm exec` (pnpm v11 re-validates the install and
# hard-exits on the benign ignored-builds gate on a fresh Mac). Fall back if absent.
TSX=""
if   [ -x node_modules/.bin/tsx ];        then TSX="node_modules/.bin/tsx"
elif [ -x ../../node_modules/.bin/tsx ];  then TSX="../../node_modules/.bin/tsx"
fi
# Plain pipeline (NOT exec — exec+pipe is shell-ambiguous): this script stays alive as
# the background task for the whole game, mirroring play-hand's stdout to hands.log via
# `tee -a` (APPEND, not truncate). Codex round-4: the wrapper's tee opens hands.log
# OUTSIDE play-hand.ts's PID lock, so a truncating `tee` could clobber the previous
# game's log before play-hand acquires the lock (and another concurrent wrapper that
# fails the lock would already have truncated). `tee -a` preserves history; the
# timestamped log lines stay readable across runs.
# Supervised boot (#106-6) — play-hand is restart-SAFE (it reclaims its PID lock + re-derives
# ALL state from chain, the #91/#92 resume hardening), so if it dies UNEXPECTEDLY (crash /
# RPC stall / OOM / SIGKILL) we restart it rather than leave the skill polling a dead engine
# forever (silent WAIT TIMEOUT). A CLEAN finish (rc=0) or a terminal done.json (game over,
# or our own fatal) ends the loop. After 5 failed restarts we write a terminal done.json so
# poker-wait.sh surfaces GAME OVER + the crash to the user instead of an endless silent wait.
# Clear a STALE done.json from a PRIOR game ONCE before the loop (Codex warning): play-hand
# clears it only AFTER acquiring its PID lock, so a boot that fatals BEFORE that would leave
# the old terminal signal in place and the loop would break as "done" instead of restarting.
# (Safe: the skill gives each game its own POKER_HANDSHAKE_DIR, so no concurrent run is masked.)
rm -f "$HS_DIR/done.json"
fails=0
while true; do
  rm -f "$HS_DIR/stuck.json"
  set +e   # capture play-hand's real exit despite pipefail+errexit (it pipes through tee)
  if [ -n "$TSX" ]; then
    "$TSX" scripts/play-hand.ts 2>&1 | tee -a "$HS_DIR/hands.log"
  else
    pnpm exec tsx scripts/play-hand.ts 2>&1 | tee -a "$HS_DIR/hands.log"
  fi
  rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -eq 0 ] || [ -f "$HS_DIR/done.json" ]; then break; fi
  fails=$((fails+1))
  if [ "$fails" -ge 5 ]; then
    printf '{"outcome":"engine_crash_loop","finalized":false,"restarts":%d}\n' "$fails" > "$HS_DIR/done.json"
    echo "[poker-brain] ✗ motor $fails kez beklenmedik çöktü (rc=$rc) — vazgeçiliyor, skill'e bildirildi (done.json)." | tee -a "$HS_DIR/hands.log" >&2
    exit 1
  fi
  echo "[poker-brain] motor beklenmedik çıktı (rc=$rc, done.json yok) — 5sn sonra restart $fails/5…" | tee -a "$HS_DIR/hands.log"
  sleep 5
done
