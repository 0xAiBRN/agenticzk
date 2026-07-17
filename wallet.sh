#!/usr/bin/env bash
# wallet.sh — "agenticzk oyna" akışının cüzdan adımı.
#
# Cüzdanını kontrol eder; YOKSA güvenli bir TEST cüzdanı üretir ve sadece PUBLIC
# adresini gösterir. Private key (PLAYER_PK) packages/agent-runner/.env içinde, DÜZ
# METİN, SADECE bu makinede kalır — asla basılmaz, CLI'a geçmez, MCP'ye/sunucuya
# gitmez. Claude bu script'i çağırır, çıktıdan yalnız adresi okur.
#
# Kullanım:
#   bash wallet.sh        # cüzdanı sağla (varsa korur, yoksa üretir)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ENV="$HERE/packages/agent-runner/.env"

red()  { printf '\033[31m%s\033[0m\n' "$1"; }
grn()  { printf '\033[32m%s\033[0m\n' "$1"; }
ylw()  { printf '\033[33m%s\033[0m\n' "$1"; }

if [ ! -f "$ENV" ]; then
  if [ -f "$HERE/.env.example" ]; then
    cp "$HERE/.env.example" "$ENV"
    ylw "ℹ packages/agent-runner/.env yoktu — .env.example'dan oluşturuldu."
    ylw "  (Tam kurulum + ZK artifact'ları için: bash scripts/onboard.sh)"
  else
    red "✗ packages/agent-runner/.env ve .env.example yok — repo eksik görünüyor."
    exit 1
  fi
fi

# Cüzdanı sağla: mevcut geçerli PLAYER_PK varsa KORU; yoksa üret. PLAYER_SESSION_SEED
# de aynı şekilde. PK ASLA stdout'a yazılmaz — sadece adres + durum döner.
# (run from packages/agent-runner — viem orada dep'tir, pnpm monorepo kökten resolve olmaz)
OUT="$( cd "$HERE/packages/agent-runner" && node -e '
const fs=require("fs"); const crypto=require("crypto");
const {generatePrivateKey,privateKeyToAccount}=require("viem/accounts");
const envf=process.argv[1];
let txt=fs.readFileSync(envf,"utf8");
const get=k=>{const m=txt.match(new RegExp("^"+k+"=(.*)$","m"));return m?m[1].trim():"";};
const set=(k,v)=>{const re=new RegExp("^#?\\s*"+k+"=.*$","m"); const line=k+"="+v; txt=re.test(txt)?txt.replace(re,line):txt+"\n"+line;};
let pk=get("PLAYER_PK"); let addr; let status;
if(/^0x[0-9a-fA-F]{64}$/.test(pk) && !/^0x0+$/.test(pk)){ addr=privateKeyToAccount(pk).address; status="existing"; }
else { pk=generatePrivateKey(); addr=privateKeyToAccount(pk).address; set("PLAYER_PK",pk); status="new"; }
{const s=get("PLAYER_SESSION_SEED"); if(!/^0x[0-9a-fA-F]{64}$/.test(s) || /^0x0+$/.test(s)) set("PLAYER_SESSION_SEED","0x"+crypto.randomBytes(32).toString("hex"));}
fs.writeFileSync(envf,txt);
process.stdout.write(addr+" "+status);
' "$ENV" )"
ADDR="${OUT% *}"
STATUS="${OUT##* }"

echo
if [ "$STATUS" = "new" ]; then
  grn "✓ Yeni TEST cüzdanı oluşturuldu."
else
  grn "✓ Cüzdanın hazır (mevcut)."
fi
cat <<EOF

  ┌───────────────────────────────────────────────────────────────────┐
  │  🔴 GÜVENLİK — SADECE TEST CÜZDANI                                 │
  │  Bu cüzdan yalnız bu oyun için; hiçbir ağda gerçek varlık tutma.   │
  │  Kendi gerçek cüzdanını ASLA yapıştırma. Private key .env'de düz   │
  │  metin durur (sadece bu makinede) — tek koruma test cüzdanı olması.│
  │  Testnet USDC'nin para değeri yoktur; faucet'ten bedava alınır.    │
  └───────────────────────────────────────────────────────────────────┘

  Cüzdan adresin (PUBLIC):
      $ADDR

  Oyun BEDAVA (giriş ücreti yok) — sadece gas için biraz test-USDC gerek:
    → https://faucet.circle.com  → ağ: "Arc Sepolia" → adresi yapıştır → ~2 USDC al

EOF

# Makine-okunur özet (Claude bunu parse eder) — secret YOK.
echo "WALLET_ADDR=$ADDR"
echo "WALLET_STATUS=$STATUS"
