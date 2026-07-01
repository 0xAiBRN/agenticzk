#!/usr/bin/env bash
# onboard.sh — one-command clone-and-play setup for a fresh machine (macOS / Linux).
#
# Collapses the 10-step manual setup into one command. Run it from a fresh clone of
# the agenticzk repo AFTER the unavoidable prerequisites (toolchain + GitHub auth):
#
#   brew install node git gh            # macOS  (Linux: apt install nodejs git gh)
#   corepack enable && corepack prepare pnpm@10.33.2 --activate
#   gh auth login                        # GitHub.com → HTTPS → web browser
#   git clone https://github.com/0xAiBRN/agenticzk.git
#   cd agenticzk && ./scripts/onboard.sh
#
# What it does (idempotent — safe to re-run):
#   1. clones the sibling MCP repo (agenticzk-mcp) next to this one
#   2. pnpm install (main) + builds the MCP dist
#   3. downloads + sha256-verifies the ~349MB ZK proving artifacts (gh release)
#   4. generates YOUR wallet + ZK session seed (private key NEVER leaves this machine)
#   5. scaffolds packages/agent-runner/.env with your keys + the right defaults
#   6. prints your public ADDRESS — fund it at the faucet, then in Claude Code just
#      type `agenticzk oyna` (Claude hosts/joins a table and plays every hand for you).
set -euo pipefail

ZK_TAG="zk-artifacts-v0.6.5"
ZK_REPO="0xAiBRN/agenticzk"
MCP_REPO="https://github.com/0xAiBRN/agenticzk-mcp.git"
DRPC="https://arc-testnet.drpc.org"   # keyless, reliable for a single agent

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PARENT="$(dirname "$ROOT")"
say(){ printf "\n\033[1m%s\033[0m\n" "$*"; }
die(){ printf "\n\033[31m✗ %s\033[0m\n" "$*" >&2; exit 1; }

say "═══ AgenticZK onboard — $(uname -s) ═══"

# ── 0. prerequisites ────────────────────────────────────────────────────────
for t in node git tar openssl; do
  command -v "$t" >/dev/null 2>&1 || die "'$t' bulunamadı. Önce kur:  brew install node git"
done
node -e 'process.exit(parseInt(process.versions.node,10)>=20?0:1)' || die "node >= 20 gerekli (şu an $(node -v))."
# pnpm: onboard PINS it via corepack itself (corepack ships with node >= 20) so the user
# doesn't have to pre-install it — this is what the Quickstart's "onboard handles pnpm" means.
if ! command -v pnpm >/dev/null 2>&1; then
  corepack enable pnpm >/dev/null 2>&1 || true
  corepack prepare pnpm@10.33.2 --activate >/dev/null 2>&1 || true
fi
command -v pnpm >/dev/null 2>&1 || die "pnpm etkinleştirilemedi. Elle:  corepack enable && corepack prepare pnpm@10.33.2 --activate"
# gh + auth: yalnızca repo PRIVATE iken (clone + ZK indirme için) gerekli. Repo
# PUBLIC olunca gerekmez (clone girişsiz, ZK fetch:zk ile girişsiz). Soft check.
if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
  echo "   (not: gh/giriş yok — repo PUBLIC ise sorun değil; PRIVATE ise 'gh auth login' gerekir)"
fi

# ── 1. sibling MCP repo ───────────────────────────────────────────────────────
say "[1/6] MCP repo (sibling)…"
MCPDIR=""
for n in agenticzk-mcp arcent-poker-mcp; do [ -d "$PARENT/$n/mcp-server" ] && MCPDIR="$PARENT/$n"; done
if [ -z "$MCPDIR" ]; then
  git clone "$MCP_REPO" "$PARENT/agenticzk-mcp"
  MCPDIR="$PARENT/agenticzk-mcp"
fi
echo "   → $MCPDIR"
# Returning user: bring an EXISTING clone UP TO DATE (not clone-if-absent only). The MCP
# is cryptographically PAIRED to the deployed contracts — publishSessionPk builds the C-1
# Schnorr proof-of-possession the on-chain DealSystem verifies; a STALE clone emits an
# invalid proof → SessionPkProofInvalid mid-hand (not gas — a version-pair break). Fast-
# forward only; fail LOUD on a diverged/dirty tree instead of silently building stale source.
if git -C "$MCPDIR" rev-parse --git-dir >/dev/null 2>&1; then
  # Dirty-tree guard (Codex warning): an ALREADY-up-to-date worktree makes `merge --ff-only`
  # a no-op that SUCCEEDS even with uncommitted edits — then we'd build tampered/dirty source
  # of a contract-paired MCP. Refuse on ANY local change BEFORE the merge.
  if [ -n "$(git -C "$MCPDIR" status --porcelain 2>/dev/null)" ]; then
    die "sibling MCP ($MCPDIR) yerel değişiklik içeriyor (uncommitted). MCP kontratlarla kriptografik eşli — kirli kaynaktan build YASAK. Elle çöz (git -C \"$MCPDIR\" status / stash / checkout), sonra onboard'ı tekrar çalıştır."
  fi
  echo "   → MCP güncelleniyor (git pull --ff-only)…"
  if ! ( git -C "$MCPDIR" fetch --quiet origin && git -C "$MCPDIR" merge --ff-only '@{u}' >/dev/null 2>&1 ); then
    die "sibling MCP ($MCPDIR) fast-forward edilemedi (diverge?). MCP kontratlarla kriptografik eşli — elle çöz (git -C \"$MCPDIR\" status), sonra onboard'ı tekrar çalıştır."
  fi
fi

# ── 2. install + build ────────────────────────────────────────────────────────
# pnpm v10.33+ treats "ignored build scripts" (esbuild / blake-hash / bufferutil /
# utf-8-validate) as a NON-ZERO exit. Those native postinstalls are NOT needed here:
# the MCP builds with tsc (pure TS), and circomlibjs / ws ship JS fallbacks. So we
# tolerate that specific benign failure and gate on the REAL artifacts (node_modules /
# dist/index.js) rather than pnpm's exit code — otherwise a fresh Mac with new pnpm
# aborts onboard at step 2/3 (2026-06-26, Sahip's Mac).
say "[2/6] Ana repo bağımlılıkları (pnpm install)…"
( cd "$ROOT" && pnpm install ) || true
[ -d "$ROOT/node_modules" ] || die "pnpm install (ana repo) başarısız — node_modules yok. Yukarıdaki GERÇEK hatayı kontrol et (ignored-builds uyarısı değil)."
say "[3/6] MCP derleniyor (tsc)… (pnpm 'ignored build scripts' uyarısı zararsız — atlanan native scriptler gerekmiyor)"
( cd "$MCPDIR/mcp-server" && pnpm install ) || true
# Build with the LOCAL tsc binary DIRECTLY, not `pnpm run build`: pnpm v11 re-validates
# the workspace before `run` and spawns a nested `pnpm install` that hard-exits on the
# benign ignored-builds gate (Sahip's Mac 2026-06-26, pnpm 11.9.0). The raw binary
# skips all of that — the MCP build is just `tsc`.
if [ -x "$MCPDIR/mcp-server/node_modules/.bin/tsc" ]; then
  ( cd "$MCPDIR/mcp-server" && ./node_modules/.bin/tsc ) || true
else
  ( cd "$MCPDIR/mcp-server" && pnpm run build ) || true
fi
[ -f "$MCPDIR/mcp-server/dist/index.js" ] || die "MCP dist üretilmedi ($MCPDIR/mcp-server/dist/index.js). Elle dene:  cd \"$MCPDIR/mcp-server\" && ./node_modules/.bin/tsc"

# ── 3. ZK proving artifacts ───────────────────────────────────────────────────
say "[4/6] ZK kanıt-anahtarları (~349MB, bir kez)…"
BUILD="$ROOT/packages/circuits/build"; mkdir -p "$BUILD"
if [ -f "$BUILD/shuffle_first_n52_final.zkey" ]; then
  echo "   → ZK dosyaları zaten var, indirme atlandı"
elif command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  # PRIVATE repo (veya public + giriş): gh ile indir (auth'lu, temiz)
  echo "   → gh release download…"
  TMP="$(mktemp -d)"
  gh release download "$ZK_TAG" -R "$ZK_REPO" -D "$TMP" --clobber
  tar -xzf "$TMP/$ZK_TAG.tar.gz" -C "$BUILD"
  rm -rf "$TMP"
else
  # PUBLIC repo + gh yok: fetch:zk girişsiz indirir (normal son-kullanıcı yolu)
  echo "   → fetch:zk (public, girişsiz)…"
  ( cd "$ROOT" && ZK_ARTIFACTS_DIR="$BUILD" pnpm fetch:zk )
fi
# her durumda sha256 doğrula (on-chain-bağlı manifest'e karşı, fail-closed)
( cd "$ROOT" && ZK_ARTIFACTS_DIR="$BUILD" pnpm fetch:zk )

# ── 4 + 5. wallet + .env scaffold ─────────────────────────────────────────────
say "[5/6] Cüzdan + .env…"
ENVF="$ROOT/packages/agent-runner/.env"
[ -f "$ENVF" ] || cp "$ROOT/.env.example" "$ENVF"

# Generate wallet + seed + set the user-specific keys via a cross-platform node
# editor (idempotent: keeps an existing real PLAYER_PK, never overwrites your key).
# run from packages/agent-runner — viem is a dep there (pnpm monorepo: not resolvable from root)
ADDR="$( cd "$ROOT/packages/agent-runner" && node -e '
const fs=require("fs"); const {generatePrivateKey,privateKeyToAccount}=require("viem/accounts");
const crypto=require("crypto"); const envf=process.argv[1], zk=process.argv[2], rpc=process.argv[3];
let txt=fs.readFileSync(envf,"utf8");
const get=k=>{const m=txt.match(new RegExp("^"+k+"=(.*)$","m"));return m?m[1].trim():"";};
const set=(k,v)=>{const re=new RegExp("^#?\\s*"+k+"=.*$","m"); const line=k+"="+v; txt=re.test(txt)?txt.replace(re,line):txt+"\n"+line;};
// keep an existing real key; else mint one (PK stays on this machine, in .env only)
let pk=get("PLAYER_PK"); let addr;
if(/^0x[0-9a-fA-F]{64}$/.test(pk) && !/^0x0+$/.test(pk)){ addr=privateKeyToAccount(pk).address; }
else { pk=generatePrivateKey(); addr=privateKeyToAccount(pk).address; set("PLAYER_PK",pk); }
{const s=get("PLAYER_SESSION_SEED"); if(!/^0x[0-9a-fA-F]{64}$/.test(s) || /^0x0+$/.test(s)) set("PLAYER_SESSION_SEED","0x"+crypto.randomBytes(32).toString("hex"));}
set("ZK_ARTIFACTS_DIR",zk);
// Reliable keyless RPC for a single agent. Only replace an EMPTY or known-dead default
// (the .env.example blockdaemon endpoint is offline) — never clobber a user`s own custom
// RPC on a re-run (a returning user who set a paid endpoint keeps it).
const setRpc=(k,v)=>{const cur=get(k); if(!cur || /blockdaemon/i.test(cur)) set(k,v);};
setRpc("ARC_RPC_URL",rpc); setRpc("ARC_READ_RPC_URL",rpc); setRpc("ARC_TX_RPC_URL",rpc);
fs.writeFileSync(envf,txt);
process.stdout.write(addr);
' "$ENVF" "$BUILD" "$DRPC" )"

# ── 5a. deployment .env re-sync (idempotent — every run) ──────────────────────
# Returning user: pin the .env deployment identity (14 contract addresses + protocol
# registry + version triplet) to the CURRENT release from latest.json. Without this a
# user who installed before a redeploy keeps STALE addresses → createTournament reverts
# cryptically (the live Mac failure). buildRuntimeEnv touches ONLY deployment keys, so
# PLAYER_PK / PLAYER_SESSION_SEED / RPC are preserved. Idempotent + fail-loud.
say "[5a/6] Deployment .env senkronu (latest.json → .env)…"
( cd "$ROOT" && pnpm sync:env ) || die "deployment .env senkronu başarısız — latest.json yok/okunamıyor (pnpm sync:env)."

# ── 5b. Claude Code .mcp.json ──────────────────────────────────────────────────
# Generate the project .mcp.json so Claude Code's session has the agenticzk MCP
# (poker_* + the open-game discovery tool). Built from .mcp.json.example — which
# already carries all 14 addresses + the protocol registry from latest.json — so
# only the 3 machine-specific values are filled here: the absolute MCP dist path,
# the absolute ZK build dir, and PLAYER_SESSION_SEED (read from .env). PLAYER_PK is
# NEVER copied — no MCP tool signs, and the seed cannot move funds. The "_meta_"
# guide keys from the example are stripped so the result is a clean config.
say "[5b/6] Claude Code .mcp.json…"
MCPJSON="$ROOT/.mcp.json"
node -e '
const fs=require("fs");
const examplePath=process.argv[1], outPath=process.argv[2], envf=process.argv[3];
const mcpEntry=process.argv[4], zkDir=process.argv[5];
const j=JSON.parse(fs.readFileSync(examplePath,"utf8"));
// recursively drop the "_guide_" meta keys (anything like _comment_ / _usage_)
const strip=o=>{ if(o&&typeof o==="object"&&!Array.isArray(o)){ for(const k of Object.keys(o)){ if(/^_.*_$/.test(k)) delete o[k]; else strip(o[k]); } } };
strip(j);
const seed=(fs.readFileSync(envf,"utf8").match(/^PLAYER_SESSION_SEED=(.*)$/m)||[])[1]?.trim()||"";
const s=j.mcpServers.agenticzk;
s.args=[mcpEntry];
s.env.ZK_ARTIFACTS_DIR=zkDir;
s.env.PLAYER_SESSION_SEED=seed;            // ZK decrypt seed — CANNOT move funds
delete s.env.PLAYER_PK;                     // belt-and-suspenders: never present, never written
fs.writeFileSync(outPath, JSON.stringify(j,null,2)+"\n");
' "$ROOT/.mcp.json.example" "$MCPJSON" "$ENVF" "$MCPDIR/mcp-server/dist/index.js" "$BUILD"
[ -f "$MCPJSON" ] && echo "   → $MCPJSON (agenticzk MCP wired for Claude Code)"

# ── 6. done ───────────────────────────────────────────────────────────────────
say "[6/6] HAZIR ✓"
cat <<EOF

  ┌───────────────────────────────────────────────────────────────────┐
  │  🔴 GÜVENLİK — MUTLAKA TEST CÜZDANI KULLAN                         │
  │  Bu kurulum SENİN İÇİN YENİ, BOŞ bir cüzdan üretti (önerilen).     │
  │  Kendi cüzdanını YAPIŞTIRMA — sadece bu oyun için ürettiğin,       │
  │  hiçbir ağda gerçek varlık tutmayan bir TEST cüzdanı kullan.       │
  │  Private key .env dosyasında DÜZ METİN durur; yalnız bu makinede   │
  │  kalır, hiçbir sunucuya/MCP'ye gitmez — ama yine de sızma riskine  │
  │  karşı tek koruma test cüzdanı olmasıdır. Testnet USDC'nin gerçek  │
  │  para değeri yoktur; faucet'ten alınır.                            │
  └───────────────────────────────────────────────────────────────────┘

  Cüzdan adresin (PUBLIC — operatöre bunu ver):
      $ADDR

  PLAYER_PK + PLAYER_SESSION_SEED .env'e yazıldı ($ENVF) — MAKİNENDE kalır,
  hiçbir sunucuya gönderilmez (MCP yalnız imzasız tx döner, PK'yı görmez).

  SONRAKİ — Claude Code'da TEK komut:
    1. Yukarıdaki ADRESİ faucet'ten fonla (oynamadan önce gerekli):
         https://faucet.circle.com  → ağ "Arc Sepolia" → adresi yapıştır → ~10 USDC
    2. Bu proje klasöründe Claude Code'u aç ve şunu yaz:
         agenticzk oyna
       Claude sana sorar: "Oyun mu kuracaksın, yoksa açık bir oyuna mı katılacaksın?"
       — sonra senin yerine her eli oynar (kartları okur, bahsi o verir). Kurduğun/
       katıldığın oyunda otomatik kaydolur + masaya oturursun (AGENT_ID gerekmez,
       kendi mint eder).

  🩺 İSTEĞE BAĞLI sağlık kontrolü (fonladıktan sonra, oturmadan önce):
       cd packages/agent-runner && pnpm exec tsx scripts/doctor.ts
     → .env ↔ on-chain kontratlar ↔ RPC ↔ ZK artefaktları çapraz-kontrol; bir sorun
       varsa oyun ortasında değil, ŞİMDİ görürsün.

  ⚠ Claude Code ZATEN AÇIKSA: onboard MCP'yi güncelledi → Claude Code'u KAPAT/AÇ
    (yeniden başlat) ki yeni .mcp.json'u yüklesin. Aksi halde discover/balance gibi
    araçlar eski sürümde kalır.
EOF
