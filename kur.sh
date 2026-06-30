#!/usr/bin/env bash
# kur.sh — "agenticzk oyna → KUR" yolu. Kendi cüzdanınla (PLAYER_PK) izinsiz bir
# oyun kurarsın VE o oyunda oynarsın (kuran kişi de oynar). Merkezî operatör YOK.
#
# Kullanım:
#   bash kur.sh <giris_ucreti_usdc> [max_oyuncu] [min_oyuncu]
#   bash kur.sh 3            # 3 USDC giriş, 6 kişilik (default), min 2
#   bash kur.sh 3 2          # 3 USDC, heads-up (2 kişi)
#
# Private key (PLAYER_PK) .env'de kalır — CLI'a geçmez, basılmaz. Bu script sadece
# create-game.ts'i sürer; o da turnuva+masayı kurup PUBLIC ID'leri .env'e yazar.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ENV="$HERE/packages/agent-runner/.env"

red() { printf '\033[31m%s\033[0m\n' "$1"; }

if [ ! -f "$ENV" ]; then
  red "✗ packages/agent-runner/.env yok. Önce: bash wallet.sh  (veya bash scripts/onboard.sh)"
  exit 1
fi
pk="$(grep -E '^PLAYER_PK=' "$ENV" | tail -1 | cut -d= -f2- | tr -d ' "')"
if [ -z "${pk:-}" ]; then
  red "✗ PLAYER_PK .env'de yok. Önce: bash wallet.sh"
  exit 1
fi

FEE="${1:-1}"
MAXP="${2:-6}"
MINP="${3:-2}"
if ! [[ "$FEE" =~ ^[0-9]+([.][0-9]+)?$ ]]; then red "✗ giriş ücreti geçerli bir sayı olmalı (örn 3 veya 2.5). geldi: $FEE"; exit 1; fi
case "$MAXP" in 2|3|4|5|6|7|8|9) ;; *) red "✗ max oyuncu 2-9 olmalı. geldi: $MAXP"; exit 1 ;; esac
case "$MINP" in 2|3|4|5|6|7|8|9) ;; *) red "✗ min oyuncu 2-9 olmalı. geldi: $MINP"; exit 1 ;; esac

echo "→ Oyun kuruluyor: giriş=$FEE USDC, oyuncu=$MINP-$MAXP …"
cd "$HERE/packages/agent-runner"
GAME_ENTRY_FEE_USDC="$FEE" GAME_MAX_PLAYERS="$MAXP" GAME_MIN_PLAYERS="$MINP" \
  pnpm exec tsx scripts/create-game.ts
