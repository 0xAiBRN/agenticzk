#!/usr/bin/env bash
# R-04 audit 2026-05-09 + F-07 (Codex end-user mainnet audit 2026-05-25) —
# pre-bundle secret hygiene check.
#
# Repo'da gerçek (regular file) `.env` ya da `.env.bak*` varsa tar/zip almadan
# önce fail eder — secret leak korumasıdır. Symlink'ler kabul edilir (tar
# default symlink-as-symlink paketler → tarball alıcısı broken-symlink görür,
# secret içerik tar'a girmez).
#
# 2026-05-25 — release bundle için ASIL filtre artık `.gitattributes`
# `export-ignore` üzerinden. `git archive HEAD -o release.tar.gz` ile alınan
# bundle .env / wallets / .audit / circuits-build / vb. otomatik exclude eder.
# Bu script raw `tar -czf .` veya `rsync` gibi `.gitattributes`'i tanımayan
# tool'lar için backup defansı; ana yol git archive'dir.
#
# Kullanım:
#   ./scripts/check-no-real-env.sh         # exit 0 if clean, 1 if bad
#   ./scripts/check-no-real-env.sh --strict # symlink'leri de fail eder
#
# Tarball/audit-bundle almadan ÖNCE çalıştır:
#   ./scripts/check-no-real-env.sh && git archive HEAD -o release.tar.gz

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STRICT=0
[[ "${1:-}" == "--strict" ]] && STRICT=1

# Tüm .env, .env.bak*, .env.local vb. dosyaları bul (.env.example HARİÇ).
mapfile -t HITS < <(
  find "$ROOT" \
    -name "node_modules" -prune -o \
    -name ".git"         -prune -o \
    -name "out"          -prune -o \
    -name "broadcast"    -prune -o \
    -name "cache"        -prune -o \
    -type f \
    \( -name ".env" -o -name ".env.bak*" -o -name ".env.local" -o -name "*.env" -o -name "*.env.bak*" \) \
    ! -name ".env.example" \
    -print
)

mapfile -t SYMS < <(
  find "$ROOT" \
    -name "node_modules" -prune -o \
    -name ".git"         -prune -o \
    -type l \
    \( -name ".env" -o -name ".env.bak*" -o -name ".env.local" -o -name "*.env" \) \
    -print
)

FAIL=0
if [[ ${#HITS[@]} -gt 0 ]]; then
  echo "ERROR: Repo tree icinde gercek (regular file) secret .env tespit edildi:" >&2
  printf '  %s\n' "${HITS[@]}" >&2
  echo "Bunlari ~/arcent-test-archive/env-backup/ altina tasi ve symlink kur." >&2
  FAIL=1
fi

if [[ $STRICT -eq 1 && ${#SYMS[@]} -gt 0 ]]; then
  echo "STRICT: Repo tree icinde .env symlink tespit edildi (--strict mod):" >&2
  printf '  %s\n' "${SYMS[@]}" >&2
  echo "Tarball almadan once symlink'leri kaldir." >&2
  FAIL=1
fi

if [[ $FAIL -eq 1 ]]; then
  exit 1
fi

if [[ ${#SYMS[@]} -gt 0 ]]; then
  echo "OK (symlink-mode): repo tree'de gercek .env yok, sadece symlink'ler:"
  for s in "${SYMS[@]}"; do echo "  $s -> $(readlink "$s")"; done
else
  echo "OK: repo tree temiz, .env yok."
fi
exit 0
