#!/usr/bin/env bash
# poker-move.sh — the brain submits ONE betting decision back to the hands process.
#
# Part of the `poker oyna` skill handshake. After poker-wait.sh prints a req-<seq>.json
# decision context, the brain reasons about the hand and calls:
#     bash scripts/poker-move.sh <seq> <fold|check|call|raise> [amount]
# where <seq> is the "seq" field from the request, and [amount] is the ABSOLUTE chip
# target for a raise (use the request's allInTarget to go all-in); omit / 0 otherwise.
# This writes resp-<seq>.json in the handshake dir, which the hands process consumes.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
DIR="${POKER_HANDSHAKE_DIR:-$ROOT/.poker-handshake}"

SEQ="${1:?usage: poker-move.sh <seq> <fold|check|call|raise> [amount]}"
ACTION="$(printf '%s' "${2:?action required (fold|check|call|raise)}" | tr '[:upper:]' '[:lower:]')"
AMOUNT="${3:-0}"

case "$ACTION" in
  fold|check|call|raise) ;;
  *) echo "[poker-move] ✗ invalid action '$ACTION' (expected fold|check|call|raise)" >&2; exit 1 ;;
esac
case "$SEQ" in
  ''|*[!0-9]*) echo "[poker-move] ✗ seq must be a number, got '$SEQ'" >&2; exit 1 ;;
esac

mkdir -p "$DIR"
RESP="$DIR/resp-$SEQ.json"
# Refuse to overwrite an existing resp (Codex round-3 hardening): if the hands process
# auto-stamped the default for this seq (timeout / illegal action), a late brain reply
# must NOT silently overwrite that file — the process has already played the default and
# the brain's late answer is moot. ATOMIC via `set -C` (POSIX noclobber): the shell uses
# O_CREAT|O_EXCL so the open fails on EEXIST without touching the existing file. Closes
# the check-then-mv TOCTOU where a peer could create RESP between `[ -e ]` and `mv`.
PAYLOAD=$(printf '{"seq":%s,"action":"%s","amount":"%s"}\n' "$SEQ" "$ACTION" "$AMOUNT")
if ! ( set -C; printf '%s' "$PAYLOAD" > "$RESP" ) 2>/dev/null; then
  echo "[poker-move] ✗ resp-$SEQ.json already exists — decision #$SEQ already resolved by the hands process (likely an auto-default after timeout). Your reply did NOT play." >&2
  echo "  Existing resp: $(cat "$RESP" 2>/dev/null)" >&2
  exit 2
fi
echo "[poker-move] decision #$SEQ = $ACTION$( [ "$ACTION" = raise ] && echo " to $AMOUNT" ) → resp-$SEQ.json"
