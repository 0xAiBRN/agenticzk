#!/usr/bin/env bash
# MS-6 cactus-kev oracle pipeline.
#
# Two stages:
#   1. forge test --match-contract HandEvalOracleDump
#      → writes scripts/handeval-oracle/fixtures/handeval-dump.csv (10K rows)
#   2. node scripts/handeval-oracle/check.mjs
#      → loads CSV, evaluates each hand with pokersolver, reports parity
#
# Exits 0 on full parity, non-zero on any mismatch (CI-friendly).
#
# Run from packages/contracts/ or via:
#     bash scripts/handeval-oracle/run.sh

set -euo pipefail

# Locate packages/contracts/ regardless of caller's cwd.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTRACTS_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$CONTRACTS_DIR"

# Foundry / pnpm PATH bootstrap (tek-shot shells, see CLAUDE.md VPS section).
export PATH="$HOME/.foundry/bin:$HOME/.local/share/pnpm:$HOME/.local/bin:$PATH"

echo "[oracle] stage 1/2 — forge dump (10K samples)"
HANDEVAL_ORACLE_DUMP=true forge test --match-contract HandEvalOracleDump 2>&1 | tail -3

echo ""
echo "[oracle] stage 2/2 — pokersolver cross-check"
cd scripts/handeval-oracle

# Install pokersolver locally if missing (idempotent).
if [ ! -d node_modules ]; then
    echo "[oracle] installing pokersolver…"
    npm install --silent
fi

node check.mjs
