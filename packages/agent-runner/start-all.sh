#!/usr/bin/env bash
# Launch 8 agents in parallel. Each agent gets:
#   - its own AGENT_SLOT (1..8) → wallets/agent{N}.env (PK + address)
#   - its own MCP child (stdio, no shared port)
#   - logs streamed to logs/agent{N}.log
#
# REQUIRED env (export before invoking):
#   TOURNAMENT_ID=0x…       32-byte tournament id
#   OPENROUTER_API_KEY=…    LLM access (per-agent in subprocess)
#
# REQUIRED for state-machine (Codex 2026-05-24 P1-6 — eski script bu env'leri
# atlıyordu; state-machine olmadan agent eski single-tx davranışa düşerdi,
# mainnet commit-reveal tablosunda revert → boycott → elenme):
#   POKER_TABLE_SYSTEM, POKER_BET_SYSTEM, POKER_DEAL_SYSTEM,
#   POKER_DECRYPT_SYSTEM, POKER_SHOWDOWN_INVOKER, POKER_HAND_FLOW_ROUTER,
#   POKER_ORCHESTRATOR, USDC_ADDRESS, IDENTITY_REGISTRY,
#   AGENT_ENTRY_FEE_USDC, ARC_CHAIN_ID
#
# OPTIONAL:
#   TABLE_ID, BRAIN_MODEL, POLL_MS, MAX_TURNS, AGENT_LEDGER_DIR,
#   ARC_TX_RPC_URL, ARC_READ_RPC_URL, ARC_READ_RPC_URLS

set -euo pipefail

cd "$(dirname "$0")"

# HC#11 + hygiene gate (2026-06-06): MANDATORY doctor preflight. Validates THIS
# run's env ↔ latest.json ↔ on-chain Active release + RPC liveness + the 4
# integrity hashes, exits non-zero on any mismatch (stale .env / wrong-or-dead RPC
# / unregistered version) — the exact class that wasted a stress run when a stale
# arcent-secrets/*.env was sourced over the canonical packages/agent-runner/.env.
# SKIP_PREFLIGHT=1 bypasses for an intentional local/unregistered deploy.
if [ "${SKIP_PREFLIGHT:-0}" != "1" ]; then
  echo "[start-all] preflight: scripts/doctor.ts (env <-> manifest <-> on-chain + RPC + hashes)..."
  if ! npx tsx scripts/doctor.ts; then
    echo "[start-all] PREFLIGHT FAILED -- fix the X items above (stale .env? wrong RPC? unregistered version?) or set SKIP_PREFLIGHT=1" >&2
    exit 1
  fi
  echo "[start-all] preflight OK -- env/manifest/on-chain consistent"
fi
# The doctor gate ran once above (or was intentionally bypassed); each spawned
# agent.ts now skips its OWN B5/clone-user preflight so the gate runs ONCE, not
# once-per-agent. (Codex pre-mainnet 2026-06-08.)
export SKIP_PREFLIGHT=1

# ---------------------------------------------------------------------------
# Preflight checks — fail fast if anything required is missing.
# ---------------------------------------------------------------------------

require_env() {
  local var="$1"
  if [[ -z "${!var:-}" ]]; then
    echo "FATAL: env '${var}' is required" >&2
    return 1
  fi
}

MISSING=0
require_env TOURNAMENT_ID    || MISSING=1
require_env OPENROUTER_API_KEY || MISSING=1

# State-machine contract envs (Codex 2026-05-24 P1-6) — without these,
# orchestrator silently drops to legacy bet-only mode. Mainnet commit-reveal
# tables would revert; protect operators with a hard fail.
#
# Codex 2026-05-24 audit P2-7 — POKER_SHOWDOWN_SYSTEM eklendi. Eski liste
# state-machine'in agent-runner tarafını kontrol ediyordu ama MCP child
# import-time'da `env("POKER_SHOWDOWN_SYSTEM")` çağırıyor (config.ts:82) —
# eksikse MCP "Missing env var" ile düşer ama preflight yeşil görünür.
STATE_MACHINE_ENVS=(
  POKER_TABLE_SYSTEM
  POKER_BET_SYSTEM
  POKER_DEAL_SYSTEM
  POKER_DECRYPT_SYSTEM
  POKER_SHOWDOWN_SYSTEM
  POKER_SHOWDOWN_INVOKER
  POKER_HAND_FLOW_ROUTER
  POKER_ORCHESTRATOR
  USDC_ADDRESS
  IDENTITY_REGISTRY
  AGENT_ENTRY_FEE_USDC
  ARC_CHAIN_ID
)
SM_MISSING=()
for v in "${STATE_MACHINE_ENVS[@]}"; do
  if [[ -z "${!v:-}" ]]; then
    SM_MISSING+=("$v")
  fi
done

if (( ${#SM_MISSING[@]} > 0 )); then
  echo "[start-all] STATE_MACHINE_ENABLED=false" >&2
  echo "  missing required env(s): ${SM_MISSING[*]}" >&2
  echo "  state-machine cannot initialize — orchestrator would fall back to" >&2
  echo "  legacy single-tx betting (no protocol handlers). Mainnet tables with" >&2
  echo "  commit-reveal enabled will revert every action. Refusing to launch." >&2
  echo "  Source your deployment .env or export these before retrying." >&2
  MISSING=1
else
  echo "[start-all] STATE_MACHINE_ENABLED=true (all 12 contract envs present)"
fi

# ---------------------------------------------------------------------------
# Codex 2026-05-24 audit P2-7 — MCP import-time ZK artifact preflight.
#
# mcp-server/src/config.ts'in zkArtifact() yardımcısı her ZK artifact için
# (zkey + wasm × 4 circuit + decrypt circuit) ya tek-tek `ZK_*` env override'ı
# ya `ZK_ARTIFACTS_DIR` (relpath'lere base) gerektiriyor. Hiçbiri yoksa MCP
# import-time atıyor; eski preflight bunu yakalamıyordu. Ayrıca rapidsnark
# backend seçildiyse `ZK_RAPIDSNARK_BIN` zorunlu.
#
# Yaklaşım: ZK_ARTIFACTS_DIR yeterli (8 path zaten bilinen relpath'ler) ya da
# 10 ZK_* env'in HEPSİ explicit set. Kombo eksikse fail. Dosyaların gerçekten
# var olduğunu da `test -f` ile doğrula.
# ---------------------------------------------------------------------------

ZK_BACKEND="${ZK_PROVER_BACKEND:-snarkjs}"

ZK_ARTIFACT_RELPATHS=(
  "ZK_SHUFFLE_FIRST_ZKEY:shuffle_first_n52_final.zkey"
  "ZK_SHUFFLE_FIRST_WASM:shuffle_first_n52_js/shuffle_first_n52.wasm"
  "ZK_SHUFFLE_MID_ZKEY:shuffle_mid_n52_final.zkey"
  "ZK_SHUFFLE_MID_WASM:shuffle_mid_n52_js/shuffle_mid_n52.wasm"
  "ZK_SHUFFLE_LAST_ZKEY:shuffle_last_n52_final.zkey"
  "ZK_SHUFFLE_LAST_WASM:shuffle_last_n52_js/shuffle_last_n52.wasm"
  "ZK_DECK_COMMIT_ZKEY:deck_commit_n52_final.zkey"
  "ZK_DECK_COMMIT_WASM:deck_commit_n52_js/deck_commit_n52.wasm"
  "ZK_DECRYPT_ZKEY:elgamal_decrypt_final.zkey"
  "ZK_DECRYPT_WASM:elgamal_decrypt_js/elgamal_decrypt.wasm"
)

ZK_MISSING=()
ZK_NOTFOUND=()
for entry in "${ZK_ARTIFACT_RELPATHS[@]}"; do
  envKey="${entry%%:*}"
  relpath="${entry#*:}"
  resolved="${!envKey:-}"
  if [[ -z "${resolved}" ]]; then
    if [[ -n "${ZK_ARTIFACTS_DIR:-}" ]]; then
      resolved="${ZK_ARTIFACTS_DIR%/}/${relpath}"
    else
      ZK_MISSING+=("${envKey}")
      continue
    fi
  fi
  if [[ ! -f "${resolved}" ]]; then
    ZK_NOTFOUND+=("${envKey}=${resolved}")
  fi
done

if (( ${#ZK_MISSING[@]} > 0 )); then
  echo "FATAL: ZK artifact env(s) unresolved (and no ZK_ARTIFACTS_DIR fallback): ${ZK_MISSING[*]}" >&2
  echo "  Set ZK_ARTIFACTS_DIR to the circuits build/ directory, or set each" >&2
  echo "  ZK_* env to an explicit file path. MCP would fail at import-time." >&2
  MISSING=1
fi
if (( ${#ZK_NOTFOUND[@]} > 0 )); then
  echo "FATAL: ZK artifact file(s) not on disk:" >&2
  for nf in "${ZK_NOTFOUND[@]}"; do
    echo "  $nf" >&2
  done
  MISSING=1
fi

if [[ "${ZK_BACKEND}" == "rapidsnark" ]]; then
  if [[ -z "${ZK_RAPIDSNARK_BIN:-}" ]]; then
    echo "FATAL: ZK_PROVER_BACKEND=rapidsnark requires ZK_RAPIDSNARK_BIN env" >&2
    MISSING=1
  elif [[ ! -x "${ZK_RAPIDSNARK_BIN}" ]]; then
    echo "FATAL: ZK_RAPIDSNARK_BIN='${ZK_RAPIDSNARK_BIN}' is not an executable" >&2
    MISSING=1
  fi
fi

if (( ${#ZK_MISSING[@]} == 0 && ${#ZK_NOTFOUND[@]} == 0 )); then
  echo "[start-all] ZK artifacts: 10/10 resolved + on-disk (backend=${ZK_BACKEND})"
fi

# Guardrail — production seed paths must NOT be open here. Mirrors the MCP
# server-level fail-fast (Codex P2-3); agent-runner subprocess inherits env.
if [[ "${POKER_ALLOW_TOOL_SEED:-}" == "1" || "${POKER_ALLOW_SEED:-}" == "1" ]]; then
  if [[ "${NODE_ENV:-}" != "test" ]]; then
    echo "FATAL: POKER_ALLOW_TOOL_SEED / POKER_ALLOW_SEED is set with NODE_ENV != 'test'." >&2
    echo "  These flags open test-only seed paths in MCP tools; cannot launch live." >&2
    MISSING=1
  fi
fi

# ---------------------------------------------------------------------------
# Codex 2026-05-24 audit P1-2 — Per-agent ZK session seed enforcement.
#
# Mental-poker güvenliği: her ajanın seed'i AYRI olmalı. İki ajan aynı seed
# kullanırsa joint pk = Σ pk_i kriptografik olarak yanlış oluşur ve decrypt
# payları çakışır (kart kurtarma fail). Operator panikleyip tek global
# PLAYER_SESSION_SEED set ederse 8 ajan aynı session key ile kalkar — bu
# senaryoyu burada hard-fail ile keseriz.
#
# Bekleme:
#   - wallets/agent{N}.env içinde PLAYER_SESSION_SEED=0x… (32-byte hex) satırı
#   - 8 satırın 8'i de farklı
# POKER_ALLOW_TOOL_SEED=1 (NODE_ENV=test) durumunda smoke fixture path'ine
# düşeriz; production preflight'i bu modda atlarız (zaten yukarıda mode'u
# reddediyoruz).
# ---------------------------------------------------------------------------

WALLETS_DIR="${WALLETS_DIR:-wallets}"
SEED_SUFFIX="${WALLETS_SUFFIX:-}"

if [[ "${POKER_ALLOW_TOOL_SEED:-}" != "1" ]]; then
  SEEDS=()
  SEED_MISSING=()
  SEED_BAD_FORMAT=()
  for SLOT in 1 2 3 4 5 6 7 8; do
    WALLET_FILE="${WALLETS_DIR}/agent${SLOT}${SEED_SUFFIX}.env"
    if [[ ! -f "${WALLET_FILE}" ]]; then
      echo "FATAL: ${WALLET_FILE} not found (preflight cannot verify per-agent seed)" >&2
      MISSING=1
      continue
    fi
    SEED=$(awk -F= '/^(PLAYER_SESSION_SEED|AGENT_SESSION_SEED)=/{print $2; exit}' "${WALLET_FILE}" | tr -d '"\r')
    if [[ -z "${SEED}" ]]; then
      SEED_MISSING+=("agent${SLOT}")
      continue
    fi
    if [[ "${SEED}" != 0x* ]]; then
      SEED="0x${SEED}"
    fi
    if ! [[ "${SEED}" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
      SEED_BAD_FORMAT+=("agent${SLOT}")
      continue
    fi
    if [[ "${SEED}" =~ ^0x0+$ ]]; then
      SEED_BAD_FORMAT+=("agent${SLOT} (all-zero)")
      continue
    fi
    SEEDS+=("${SEED}")
  done

  if (( ${#SEED_MISSING[@]} > 0 )); then
    echo "FATAL: per-agent ZK session seed missing in: ${SEED_MISSING[*]}" >&2
    echo "  Add PLAYER_SESSION_SEED=0x… (32-byte hex, unique) to each wallet .env" >&2
    MISSING=1
  fi
  if (( ${#SEED_BAD_FORMAT[@]} > 0 )); then
    echo "FATAL: per-agent ZK session seed bad format in: ${SEED_BAD_FORMAT[*]}" >&2
    echo "  Required: PLAYER_SESSION_SEED=0x<64 hex chars>, non-zero" >&2
    MISSING=1
  fi

  if (( ${#SEEDS[@]} == 8 )); then
    UNIQUE=$(printf "%s\n" "${SEEDS[@]}" | sort -u | wc -l | tr -d ' ')
    if [[ "${UNIQUE}" != "8" ]]; then
      echo "FATAL: per-agent ZK session seeds must be DISTINCT, found ${UNIQUE}/8 unique." >&2
      echo "  Mental-poker joint pk = Σ pk_i; duplicate seeds collapse decrypt shares" >&2
      echo "  and break hole-card recovery. Regenerate the duplicates." >&2
      MISSING=1
    else
      echo "[start-all] per-agent ZK session seeds: 8/8 present, all distinct"
    fi
  fi
fi

if (( MISSING != 0 )); then
  echo "[start-all] preflight failed — see messages above" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Launch — 8 agent subprocesses, each gets its OWN PLAYER_SESSION_SEED loaded
# from wallets/agent{N}.env (Codex P1-2). Other envs inherited from the
# parent shell (state-machine contract addresses checked above).
# ---------------------------------------------------------------------------

mkdir -p logs
PIDS=()

for SLOT in 1 2 3 4 5 6 7 8; do
  LOG="logs/agent${SLOT}.log"
  WALLET_FILE="${WALLETS_DIR}/agent${SLOT}${SEED_SUFFIX}.env"
  # Per-agent seed re-read at launch — keeps the run reproducible against the
  # exact .env contents preflight just validated (no race with a concurrent
  # edit between preflight and launch).
  AGENT_SEED=""
  if [[ -f "${WALLET_FILE}" ]]; then
    AGENT_SEED=$(awk -F= '/^(PLAYER_SESSION_SEED|AGENT_SESSION_SEED)=/{print $2; exit}' "${WALLET_FILE}" | tr -d '"\r')
    if [[ -n "${AGENT_SEED}" && "${AGENT_SEED}" != 0x* ]]; then
      AGENT_SEED="0x${AGENT_SEED}"
    fi
  fi
  echo "[start-all] launching agent ${SLOT} → ${LOG} (seed=${AGENT_SEED:0:10}…)"
  AGENT_SLOT="${SLOT}" \
  TOURNAMENT_ID="${TOURNAMENT_ID}" \
  OPENROUTER_API_KEY="${OPENROUTER_API_KEY}" \
  PLAYER_SESSION_SEED="${AGENT_SEED}" \
  AGENT_SESSION_SEED="${AGENT_SEED}" \
  TABLE_ID="${TABLE_ID:-}" \
  BRAIN_MODEL="${BRAIN_MODEL:-anthropic/claude-haiku-4.5}" \
  POLL_MS="${POLL_MS:-1500}" \
  MAX_TURNS="${MAX_TURNS:-200}" \
    npx tsx src/agent.ts >"${LOG}" 2>&1 &
  PIDS+=($!)
done

echo "[start-all] 8 agents launched, PIDs: ${PIDS[*]}"
echo "[start-all] tail logs with:  tail -f logs/agent*.log"
echo "[start-all] kill all with:   kill ${PIDS[*]}"
wait
