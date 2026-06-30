#!/usr/bin/env bash
# oyna.sh — AgenticZK one-command setup for END USERS.
#
# The ONLY command a player runs. It points your wallet at a table, then you just
# tell Claude Code: "agenticzk oyna" — Claude reads the cards and plays every hand for you.
#
# Usage:
#   bash oyna.sh <TOURNAMENT_ID> <TABLE_ID>   # join a table someone published
#   bash oyna.sh                              # re-use the table already in .env
#
# Your private key (PLAYER_PK) lives in packages/agent-runner/.env and is NEVER passed
# on the command line, printed, or shown to Claude. This script only writes the public
# table IDs; it never touches your key.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ENV="$HERE/packages/agent-runner/.env"

red()  { printf '\033[31m%s\033[0m\n' "$1"; }
grn()  { printf '\033[32m%s\033[0m\n' "$1"; }

if [ ! -f "$ENV" ]; then
  red "✗ packages/agent-runner/.env not found."
  echo "  First-time setup: copy the example and paste your wallet key:"
  echo "    cp packages/agent-runner/.env.example packages/agent-runner/.env"
  echo "    # then open it and set PLAYER_PK=0x...  (your wallet private key)"
  exit 1
fi

# PLAYER_PK must be present + non-empty (we never print it).
pk="$(grep -E '^PLAYER_PK=' "$ENV" | tail -1 | cut -d= -f2- | tr -d ' "')"
if [ -z "${pk:-}" ]; then
  red "✗ PLAYER_PK is not set in packages/agent-runner/.env"
  echo "  Open that file and set PLAYER_PK=0x...  (your wallet private key), then re-run."
  exit 1
fi

upsert() { # key value  — replace any existing line, else append; preserves the rest of .env
  local k="$1" v="$2"
  grep -v -E "^$k=" "$ENV" > "$ENV.tmp" 2>/dev/null || true
  printf '%s=%s\n' "$k" "$v" >> "$ENV.tmp"
  mv "$ENV.tmp" "$ENV"
}

# Resolve the table: args override; else require it already in .env.
if [ "$#" -ge 2 ]; then
  TID="$1"; TABLE="$2"
  case "$TID"   in 0x[0-9a-fA-F]*) ;; *) red "✗ TOURNAMENT_ID must be 0x… (got: $TID)"; exit 1 ;; esac
  case "$TABLE" in 0x[0-9a-fA-F]*) ;; *) red "✗ TABLE_ID must be 0x… (got: $TABLE)"; exit 1 ;; esac
  upsert TOURNAMENT_ID "$TID"
  upsert POKER_TABLE_ID "$TABLE"
  echo "→ table configured in .env"
else
  TID="$(grep -E '^TOURNAMENT_ID=' "$ENV" | tail -1 | cut -d= -f2- | tr -d ' "')"
  TABLE="$(grep -E '^POKER_TABLE_ID=' "$ENV" | tail -1 | cut -d= -f2- | tr -d ' "')"
  if [ -z "${TID:-}" ] || [ -z "${TABLE:-}" ]; then
    red "✗ No table configured."
    echo "  Pass the IDs the host gave you:"
    echo "    bash oyna.sh <TOURNAMENT_ID> <TABLE_ID>"
    exit 1
  fi
fi

grn "✅ Ready to play."
echo "   tournament: ${TID:0:14}…"
echo "   table:      ${TABLE:0:14}…"
echo "   wallet key: loaded from .env (never shown) ✓"
echo
echo "👉 Now tell Claude Code:  agenticzk oyna"
echo "   Claude joins the table and plays every hand for you (you decide nothing by hand)."
