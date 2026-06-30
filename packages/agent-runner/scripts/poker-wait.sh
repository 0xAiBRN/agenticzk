#!/usr/bin/env bash
# poker-wait.sh — block until the hands process needs a betting decision, then print it.
#
# Part of the `poker oyna` skill handshake. The brain (Claude Code) calls this once per
# turn. It blocks (polling the handshake dir) until EITHER:
#   • a pending decision exists — a req-<seq>.json with no matching resp-<seq>.json →
#     prints that request JSON (hole cards, board, pot, legalActions). The brain reasons
#     about it and writes resp-<seq>.json, then calls this script again.
#   • the game ended — done.json exists → prints "GAME OVER" + outcome, exit 0.
# On its own timeout it prints "WAIT TIMEOUT" + the tail of hands.log (so the brain can
# see whether the hands process is still making progress) and exits 2.
#
# Usage:  bash scripts/poker-wait.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
DIR="${POKER_HANDSHAKE_DIR:-$ROOT/.poker-handshake}"
# Brain-speed (2026-06-29 resume audit): default 90s — comfortably UNDER Claude Code's
# Bash-tool default kill (~120s). At 600s the tool SIGKILLed this helper before it could
# return, so the brain stayed "one decision behind" (the live 7/7 auto-fold). A clean
# 90s "WAIT TIMEOUT" + an immediate re-poll (see SKILL.md) shrinks the OFF-gap to a couple
# seconds, so the brain catches every req well inside the 5-min auto-fold window.
TIMEOUT="${POKER_WAIT_TIMEOUT:-90}"   # seconds the brain waits for the next move

deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
  # A LIVE pending decision ALWAYS wins over done.json (scanned FIRST). play-hand.ts
  # clears a previous game's stale done.json only AFTER it takes its PID lock, so on a
  # fresh game's first poll a stale "GAME OVER" could otherwise mask the new req (Codex
  # resume audit). At a TRUE game end there is no pending req (the last decision already
  # got its resp), so the GAME OVER check below still fires correctly.
  #
  # pending decision = a req-N.json whose resp-N.json does not yet exist. Pick the
  # NUMERICALLY-HIGHEST such seq: the hands process awaits its latest request, and on a
  # rare transient-failure retry it writes a fresh higher seq (the older one is an
  # orphan to ignore). Glob order is lexical (req-10 < req-2), so compare numerically.
  best=""; bestn=-1
  for f in "$DIR"/req-*.json; do
    [ -e "$f" ] || continue
    n="${f##*/req-}"; n="${n%.json}"
    case "$n" in ''|*[!0-9]*) continue ;; esac
    if [ ! -e "$DIR/resp-$n.json" ] && [ "$n" -gt "$bestn" ]; then bestn="$n"; best="$f"; fi
  done
  if [ -n "$best" ]; then
    cat "$best"
    exit 0
  fi
  # no pending decision — now honor game over (done.json is written only after the final decision).
  if [ -e "$DIR/done.json" ]; then
    echo "GAME OVER"
    cat "$DIR/done.json"
    exit 0
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "WAIT TIMEOUT (${TIMEOUT}s) — hands process may still be in a non-betting phase."
    # #106-7 — surface a non-terminal STUCK signal (e.g. a long lobby wait) so the brain
    # can RELAY it to the owner instead of silently re-polling forever.
    if [ -e "$DIR/stuck.json" ]; then
      echo "---- ⚠ STUCK SIGNAL (relay this to the owner) ----"
      cat "$DIR/stuck.json"
    fi
    echo "---- tail hands.log ----"
    tail -n 15 "$DIR/hands.log" 2>/dev/null || echo "(no hands.log yet)"
    exit 2
  fi
  sleep 2
done
