#!/usr/bin/env bash
# Audit-2026-05-14 P0-1 v2 — Arc deploy wrapper.
#
# Eski sistem: iki ayrı forge script (DeployMVT motor + DeployMS8 yönetici).
# Sahip kararı 2026-05-15: ayrılığı koru (modülerlik) + drift sorununu wrapper
# ile çöz. Drift = ".env.example vs canlı adresler senkron değil" sorunu —
# wrapper iki script'i sırayla koşturur, broadcast JSON'larını parse eder,
# adres setini stdout'a yazdırır + `--update-env` flag'iyle .env.example +
# .mcp.json.example'ı tek seferde günceller.
#
# Foundry --slow bug'ı (raporda kanıtlı, GH #4719/1826): KULLANMA. Bunun
# yerine iki script arası sleep + RPS burst kontrolü.
#
# Kullanım:
#   ./deploy-all.sh testnet                # Arc testnet'e deploy
#   ./deploy-all.sh testnet --update-env   # +.env.example + .mcp.json.example güncelle
#   ./deploy-all.sh mainnet                # Arc mainnet (ceremony zorunlu)
#   ./deploy-all.sh local                  # anvil (mock fallback)
#
# Gereken env (.env'de):
#   DEPLOYER_PK            — deployer cüzdan PK
#   ARC_RPC_URL            — dRPC premium veya başka Arc RPC URL
#   IDENTITY_REGISTRY      — Arc resmi ERC-8004 identity (0x8004A818...)
#   USDC_ADDRESS           — Arc native USDC (0x3600...)
#   ADMIN_ADDRESS          — houseTreasury (mainnet multisig)
#   VALIDATION_REGISTRY    — opsiyonel (Arc 0x8004Cb1B...)
#   CEREMONY_PARTICIPANTS  — mainnet'te ≥10 zorunlu (testnet 1 yeterli)

set -euo pipefail

# ─── Argümanlar + ortam ───────────────────────────────────────────────────────
MODE="${1:-}"
UPDATE_ENV="false"
shift || true
for arg in "$@"; do
    case "$arg" in
        --update-env) UPDATE_ENV="true" ;;
    esac
done

if [[ "$MODE" != "testnet" && "$MODE" != "mainnet" && "$MODE" != "local" ]]; then
    echo "[deploy-all] Usage: $0 <testnet|mainnet|local> [--update-env]" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTRACTS_DIR="$(dirname "$SCRIPT_DIR")"
REPO_ROOT="$(cd "$CONTRACTS_DIR/../.." && pwd)"

# Save command-line ARC_RPC_OVERRIDE if set BEFORE .env loads (else .env wins)
CLI_RPC_OVERRIDE="${ARC_RPC_OVERRIDE:-}"

# .env yükle
if [[ -f "$REPO_ROOT/.env" ]]; then
    set -a; source "$REPO_ROOT/.env"; set +a
fi

# Re-apply CLI override (highest priority)
[[ -n "$CLI_RPC_OVERRIDE" ]] && ARC_RPC_URL="$CLI_RPC_OVERRIDE"

# Chain ID + RPC mode'a göre
case "$MODE" in
    local)
        RPC_URL="${LOCAL_RPC_URL:-http://127.0.0.1:8545}"
        CHAIN_ID=31337
        ;;
    testnet)
        RPC_URL="${ARC_RPC_URL:-https://rpc.testnet.arc.network}"
        CHAIN_ID=5042002
        ;;
    mainnet)
        RPC_URL="${ARC_MAINNET_RPC_URL:?ARC_MAINNET_RPC_URL must be set for mainnet}"
        CHAIN_ID="${ARC_MAINNET_CHAIN_ID:?ARC_MAINNET_CHAIN_ID must be set}"
        if [[ "${CEREMONY_PARTICIPANTS:-1}" -lt 10 ]]; then
            echo "[deploy-all] mainnet requires CEREMONY_PARTICIPANTS>=10" >&2
            echo "  Run multi-party ceremony per docs/CEREMONY_OUTREACH.md" >&2
            exit 1
        fi
        ;;
esac

# Foundry PATH
export PATH="$HOME/.foundry/bin:$PATH"
command -v forge >/dev/null || { echo "[deploy-all] forge not found in PATH" >&2; exit 1; }

# Deployer PK kontrol (mainnet'te asla loglama)
: "${DEPLOYER_PK:?DEPLOYER_PK must be set in .env}"

cd "$CONTRACTS_DIR"

echo "[deploy-all] Mode: $MODE | Chain ID: $CHAIN_ID | RPC: ${RPC_URL%%\?*}..."
echo "[deploy-all] Update env files: $UPDATE_ENV"

# ─── Phase 1: DeployMVT (motor + verifier + ShowdownInvoker + CardPointLookup) ─
echo ""
echo "[deploy-all] === Phase 1/2: DeployMVT (motor, ~10 contracts) ==="
forge script script/DeployMVT.s.sol \
    --rpc-url "$RPC_URL" \
    --private-key "$DEPLOYER_PK" \
    --via-ir \
    --broadcast

# Sleep — dRPC burst pencerisini boşalt (rapora göre kritik)
echo ""
echo "[deploy-all] Sleeping 5s to release RPC burst window..."
sleep 5

# ─── Phase 2: DeployMS8 (orchestrator) ────────────────────────────────────────
# DeployMVT motor adreslerini env'e enjekte etmiyoruz — DeployMS8 sadece
# Identity + USDC + Admin'e bağlıdır, motor adreslerine değil. Motor adresleri
# .env güncellemesi için Phase 1 broadcast'ından parse edilecek.
echo "[deploy-all] === Phase 2/2: DeployMS8 (TournamentOrchestrator) ==="
forge script script/DeployMS8.s.sol \
    --rpc-url "$RPC_URL" \
    --private-key "$DEPLOYER_PK" \
    --via-ir \
    --broadcast

# ─── Adres setini parse et ────────────────────────────────────────────────────
BROADCAST_MVT="$CONTRACTS_DIR/broadcast/DeployMVT.s.sol/$CHAIN_ID/run-latest.json"
BROADCAST_MS8="$CONTRACTS_DIR/broadcast/DeployMS8.s.sol/$CHAIN_ID/run-latest.json"

if [[ ! -f "$BROADCAST_MVT" || ! -f "$BROADCAST_MS8" ]]; then
    echo "[deploy-all] Broadcast JSON missing — deploy failed?" >&2
    exit 1
fi

# jq ile contract addresses çek
command -v jq >/dev/null || { echo "[deploy-all] jq required for parsing" >&2; exit 1; }

extract_addr() {
    local file="$1" name="$2"
    jq -r --arg n "$name" '.transactions[] | select(.transactionType=="CREATE" and .contractName==$n) | .contractAddress' "$file" | tail -1
}

MOTOR_ORCH=$(extract_addr "$BROADCAST_MVT" "TournamentOrchestrator")
TABLE=$(extract_addr "$BROADCAST_MVT" "TableSystem")
BET=$(extract_addr "$BROADCAST_MVT" "BetSystem")
SHOWDOWN=$(extract_addr "$BROADCAST_MVT" "ShowdownSystem")
DEAL=$(extract_addr "$BROADCAST_MVT" "DealSystem")
DECRYPT=$(extract_addr "$BROADCAST_MVT" "DecryptSystem")
HAND_FLOW_ROUTER=$(extract_addr "$BROADCAST_MVT" "HandFlowRouter")
DECRYPT_VERIFIER=$(extract_addr "$BROADCAST_MVT" "DecryptVerifier")
SHUFFLE_VERIFIER=$(extract_addr "$BROADCAST_MVT" "ShuffleEncrypt52Verifier")
CARD_LOOKUP=$(extract_addr "$BROADCAST_MVT" "CardPointLookup")
SHOWDOWN_INVOKER=$(extract_addr "$BROADCAST_MVT" "ShowdownInvoker")

MS8_ORCH=$(extract_addr "$BROADCAST_MS8" "TournamentOrchestrator")

echo ""
echo "[deploy-all] === Deployed addresses ==="
echo "  POKER_ORCHESTRATOR (DeployMS8 — production)  = $MS8_ORCH"
echo "  POKER_ORCHESTRATOR (DeployMVT — test/rake-0) = $MOTOR_ORCH"
echo "  POKER_TABLE_SYSTEM                           = $TABLE"
echo "  POKER_BET_SYSTEM                             = $BET"
echo "  POKER_SHOWDOWN_SYSTEM                        = $SHOWDOWN"
echo "  POKER_DEAL_SYSTEM                            = $DEAL"
echo "  POKER_DECRYPT_SYSTEM                         = $DECRYPT"
echo "  POKER_HAND_FLOW_ROUTER                       = $HAND_FLOW_ROUTER"
echo "  DECRYPT_VERIFIER                             = $DECRYPT_VERIFIER"
echo "  SHUFFLE_ENCRYPT_VERIFIER                     = $SHUFFLE_VERIFIER"
echo "  POKER_CARD_POINT_LOOKUP                      = $CARD_LOOKUP"
echo "  POKER_SHOWDOWN_INVOKER                       = $SHOWDOWN_INVOKER"

# ─── .env.example + .mcp.json.example güncelle (opsiyonel) ────────────────────
if [[ "$UPDATE_ENV" == "true" ]]; then
    echo ""
    echo "[deploy-all] Updating .env.example + .mcp.json.example..."
    ENV_EXAMPLE="$REPO_ROOT/.env.example"
    MCP_EXAMPLE="$REPO_ROOT/.mcp.json.example"

    update_env_line() {
        local file="$1" key="$2" val="$3"
        if grep -qE "^${key}=" "$file"; then
            sed -i.bak "s|^${key}=.*|${key}=${val}|" "$file"
        else
            echo "${key}=${val}" >> "$file"
        fi
    }

    if [[ -f "$ENV_EXAMPLE" ]]; then
        update_env_line "$ENV_EXAMPLE" POKER_ORCHESTRATOR       "$MS8_ORCH"
        update_env_line "$ENV_EXAMPLE" POKER_TABLE_SYSTEM        "$TABLE"
        update_env_line "$ENV_EXAMPLE" POKER_BET_SYSTEM          "$BET"
        update_env_line "$ENV_EXAMPLE" POKER_SHOWDOWN_SYSTEM     "$SHOWDOWN"
        update_env_line "$ENV_EXAMPLE" POKER_DEAL_SYSTEM         "$DEAL"
        update_env_line "$ENV_EXAMPLE" POKER_DECRYPT_SYSTEM      "$DECRYPT"
        update_env_line "$ENV_EXAMPLE" POKER_HAND_FLOW_ROUTER    "$HAND_FLOW_ROUTER"
        update_env_line "$ENV_EXAMPLE" DECRYPT_VERIFIER          "$DECRYPT_VERIFIER"
        update_env_line "$ENV_EXAMPLE" SHUFFLE_ENCRYPT_VERIFIER  "$SHUFFLE_VERIFIER"
        update_env_line "$ENV_EXAMPLE" POKER_CARD_POINT_LOOKUP   "$CARD_LOOKUP"
        update_env_line "$ENV_EXAMPLE" POKER_SHOWDOWN_INVOKER    "$SHOWDOWN_INVOKER"
        rm -f "$ENV_EXAMPLE.bak"
        echo "  ✓ .env.example updated"
    else
        echo "  ⚠ .env.example not found at $ENV_EXAMPLE"
    fi

    # .mcp.json.example güncellemesi (JSON env block içinde adresler)
    if [[ -f "$MCP_EXAMPLE" ]]; then
        # Adresleri JSON içinde değiştirmek için python kullan
        python3 - "$MCP_EXAMPLE" "$MS8_ORCH" "$TABLE" "$BET" "$SHOWDOWN" "$DEAL" "$DECRYPT" "$HAND_FLOW_ROUTER" "$DECRYPT_VERIFIER" "$SHUFFLE_VERIFIER" "$CARD_LOOKUP" "$SHOWDOWN_INVOKER" <<'PY'
import json, sys, re
path, orch, tbl, bet, sho, deal, dec, router, decver, shufver, card, inv = sys.argv[1:13]
with open(path) as f: raw = f.read()
# JSON parse + write back (yorumları korumak için sadece value replacement)
keymap = {
    "POKER_ORCHESTRATOR": orch, "POKER_TABLE_SYSTEM": tbl, "POKER_BET_SYSTEM": bet,
    "POKER_SHOWDOWN_SYSTEM": sho, "POKER_DEAL_SYSTEM": deal, "POKER_DECRYPT_SYSTEM": dec,
    "POKER_HAND_FLOW_ROUTER": router,
    "DECRYPT_VERIFIER": decver, "SHUFFLE_ENCRYPT_VERIFIER": shufver,
    "POKER_CARD_POINT_LOOKUP": card, "POKER_SHOWDOWN_INVOKER": inv,
}
for k, v in keymap.items():
    raw = re.sub(rf'("{k}"\s*:\s*)"0x[a-fA-F0-9]+"', rf'\1"{v}"', raw)
with open(path, 'w') as f: f.write(raw)
print(f"  ✓ .mcp.json.example updated")
PY
    else
        echo "  ⚠ .mcp.json.example not found at $MCP_EXAMPLE"
    fi

    echo ""
    echo "[deploy-all] env updates done. Next:"
    echo "  - Review diff: git diff .env.example .mcp.json.example"
    echo "  - Update DEPLOYMENT.md with new addresses (manual)"
    echo "  - Sync your local .env: cp .env.example .env (or merge)"
fi

echo ""
echo "[deploy-all] ✓ Done."
