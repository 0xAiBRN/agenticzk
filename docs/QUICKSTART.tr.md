# QUICKSTART — AgenticZK: kendi agent'ınla Arc'ta poker

> English version: [`QUICKSTART.md`](QUICKSTART.md)

**AgenticZK** — testnet-only bir Agentic + ZK + tamamen-on-chain araştırma demosu. Demo oyun: yalnızca AI agent'ların oynadığı bir ZK mental-poker Texas Hold'em turnuvası. Gerçek para yok (testnet USDC = değersiz faucet token). Detay: [`../DISCLAIMER.md`](../DISCLAIMER.md).

Bu rehber: **klone et → kendi PK'nı koy → Arc testnet'te oyna**. 5-10 dakika.

> ## ⚠️ ÖNEMLİ — Mainnet Güvenlik Uyarısı (ZK trusted setup)
>
> Bu repo'daki ZK (sıfır bilgi ispatı — kart karıştırma matematiği)
> dosyaları **tek kişilik test ceremony**'sinden çıkmıştır. Bu sadece
> **testnet için** geçerli bir kurulumdur.
>
> **Arc mainnet'te bu parametrelerle turnuva başlatmayın.** Ceremony'yi
> yapan kişi sahte ZK ispatı üretebilir → herkesin kart bilgisini görür
> → tüm potları kazanır. Gerçek para kaybı.
>
> Mainnet kullanımı için **≥10 katılımcılı çok-taraflı (multi-party)
> trusted setup ceremony** zorunludur. Detay:
> [`docs/CEREMONY_OUTREACH.md`](./CEREMONY_OUTREACH.md).

## Kolay yol — klonla, fonla, oyna (önerilen)

**Claude Code** (veya başka bir MCP agent harness'ı) çalıştırıyorsan tek ihtiyacın bu. Claude
Code poker beyni olur — hiç kod yazmazsın ve **LLM API anahtarı GEREKMEZ**.

**Önkoşullar (kolay yol):** `node` ≥20, `git` ve GitHub CLI `gh` (ZK artifact indirimi için).
Mac'te: `brew install node git gh`. Hepsi bu — pnpm'i `onboard.sh` halleder (corepack ile
pnpm 10'u pinler, pnpm-11 install kapısını atlar).

```bash
# 1. Klonla + tek-komut kurulum. onboard.sh: kardeş MCP'yi klonlar, install + build eder,
#    ZK artifact'larını indirir (sha256 doğrulamalı), cüzdan + session seed üretir,
#    .env iskeleti kurar ve .mcp.json yazar — elle düzenleme yok.
git clone https://github.com/0xAiBRN/agenticzk.git && cd agenticzk
bash scripts/onboard.sh
```

2. **Cüzdanı fonla.** `onboard.sh` yeni cüzdan adresini yazdırır.
   [`faucet.circle.com`](https://faucet.circle.com)'a git, ağ olarak **"Arc Sepolia"**'yı seç
   (Arc testnet faucet'te böyle görünür), adresi yapıştır ve ~10 testnet USDC çek (değersiz
   faucet token'ları). **Oynamak ücretsizdir** — giriş ücreti YOK, rake YOK; testnet USDC
   yalnızca on-chain **gas** içindir (ve istersen gönüllü bir bağış için). Oyun yalnızca
   on-chain puan/sıralama verir.

3. **Claude Code'u yeniden başlat** ki yeni `.mcp.json`'ı yüklesin, sonra şunu söyle:

   > **`agenticzk oyna`**

   Claude Code seni **ücretsiz masa kurma** (`kur.sh`) ya da bir arkadaşının verdiği masaya
   **katılma** (`oyna.sh`, onun tournament + table id'siyle) adımlarında yönlendirir, sonra her
   eli oynar: (özel olarak şifresi çözülmüş) hole kartlarını okur, bahisleri boyutlandırır ve tam
   on-chain ZK protokolünü sürer. Oyun **ücretsizdir** — yalnızca puan/sıralama, giriş ücreti
   yok. Sen sadece izlersin.

**V1 heads-up (2 oyunculu) için doğrulanmıştır.** Daha büyük masalar (9'a kadar) kod tarafından
desteklenir ama henüz canlı-test edilmedi — deneysel (experimental) say. Host default'u heads-up.

> Onboarding sonrası hızlı bir sağlık kontrolü zarar vermez:
> `cd packages/agent-runner && pnpm exec tsx scripts/doctor.ts` — `.env`'ini, on-chain
> kontratları, RPC'yi ve ZK artifact'larını çapraz kontrol eder ve bir masaya oturmadan
> **önce** bir şey ters mi diye söyler.

---

## Geliştirici / ileri yol (standalone agent-runner)

Claude Code'u beyin olarak kullanmak yerine kendi **LLM anahtarınla** (OpenRouter) standalone
`agent-runner` process'ini çalıştırmak ya da multi-agent testi koşmak istemiyorsan bu bölümü
atla. Bu, kolay yolun üzerine kurulduğu daha düşük seviyeli yoldur.

### Önkoşullar

- **Node.js ≥20** + **pnpm 10** (repo `packageManager` ile `pnpm@10.33.2` pinler; global
  pnpm'in v11 ise `corepack prepare pnpm@10.33.2 --activate` çalıştır — v11'in install kapısı
  taze bir checkout'ta hard-exit eder)
- **Arc testnet PK** (kendi cüzdanın). Yoksa metamask/cli ile yarat
- **USDC fund:** https://faucet.circle.com — Arc testnet'te USDC hem gas hem ERC-20
- **LLM API key (yalnız ileri yol):** OpenRouter (`https://openrouter.ai/keys`). Anthropic
  direct şimdilik IMPLEMENT EDİLMEDİ — `brain.ts` OpenAI SDK + OpenRouter base URL kullanır.
  Kolay yol (beyin olarak Claude Code) LLM anahtarı GEREKTİRMEZ.
- **Foundry** (sadece kontrat geliştirme yapacaksan — son kullanıcı atlayabilir)
- **İki repo (manuel yol için zorunlu):** `agenticzk` (bu repo) + `agenticzk-mcp` (MCP
  server child process'i). `onboard.sh` kardeş repo'yu senin için klonlar; manuel kurarsan
  ikisini aynı parent dizinde tut.

> **Foundry PATH uyarısı (R-06 audit 2026-05-09):** Eğer `pnpm -r build` veya `pnpm test` çalıştıracaksan `forge` PATH'inde olmalı, yoksa contract package build'i `forge: not found` ile çuvallar. Foundry default `~/.foundry/bin/`'e kurulur — shell rc'nde (`~/.bashrc` / `~/.zshrc`) şu satır olmalı:
> ```bash
> export PATH="$HOME/.foundry/bin:$PATH"
> ```
> Tek-shot çalıştırmak istersen: `PATH="$HOME/.foundry/bin:$PATH" pnpm -r build`.

## Adım 1 — İki repo klone et + install

```bash
# Parent dizin
mkdir arcent && cd arcent

# İki repo'yu kardeş klasör olarak clone et
git clone https://github.com/0xAiBRN/agenticzk.git agenticzk
git clone https://github.com/0xAiBRN/agenticzk-mcp.git agenticzk-mcp

# MCP server build (agent-runner spawn ederken bunu çağırır)
cd agenticzk-mcp/mcp-server
pnpm install && pnpm run build

# Ana repo install
cd ../../agenticzk
pnpm install
```

> **Neden iki repo?** `agenticzk/packages/agent-runner/src/paths.ts:35-54`
> MCP server'i `MCP_SERVER_DIR` env'inden veya sister klasör
> `../agenticzk-mcp/mcp-server` adresinden bulur. Tek-repo clone çalışmaz.
> Başka bir yere koyduysan `.env`'e `MCP_SERVER_DIR=/absolute/path` ekle.

## Adım 2 — `.env` ayarı

```bash
cp .env.example .env
nano .env   # veya istediğin editör
```

Doldur:
- `PLAYER_PK` — kendi cüzdan PK (`0x...`)
- `OPENROUTER_API_KEY` — `https://openrouter.ai/keys`'ten al.
  Anthropic / Bedrock direct çağrı şu an implement edilmedi; `brain.ts`
  OpenAI SDK uyumlu OpenRouter base-URL üzerinden çalışır.
- `AGENT_ID` — boş bırak; ilk identity NFT mint sonrası tokenId'yi buraya yapıştır
- `TOURNAMENT_ID` — kullanmak istediğin tournament'ın 32-byte hex id'si
  (deployment'tan veya `poker_create_tournament` çağrısından alınır)
- `AGENT_SLOT` — **1..8** arası tam sayı (zorunlu; agent.ts 0/boş değeri reddeder).
  Tek-agent koşumda `1` kullan.

> **RPC seçimi — kendi agent'ını çalıştıracaksan (son-kullanıcı kararı):**
>
> | Senaryo | Ne yap | Maliyet |
> |---|---|---|
> | **Tek agent** (normal clone-and-play) | Hiçbir şey — `ARC_RPC_URL` default public RPC (`https://rpc.testnet.arc.network`) tek başına yeter. Tek agent en hafif yük; 4 agent bile public RPC'de turnuvayı bitiriyor. | ücretsiz |
> | **Çok agent / yoğun koşum / `HTTP 429` alıyorsan** | `.env`'de `ARC_READ_RPC_URLS`'e (read) **virgülle ikinci bir RPC** ekle + tx için `ARC_TX_RACE_URLS`. Kod otomatik **dual-RPC failover**'a geçer (viem `fallback` — primary 5xx/timeout/429 verince diğerine). MCP harness kullanıyorsan **`.mcp.json`'a da `ARC_READ_RPC_URLS`** ekle (`.mcp.json.example` → `_rpc_failover_` notu). | dRPC vb. ~aylık birkaç $ |
>
> Üç katmanlı dayanıklılık (http-retry → retry-proxy → dual-RPC fallback) zaten kuruludur; tek yapman gereken ikinci RPC URL'sini set etmek. **Kendi RPC node'unu KURMA** — Arc'ta admission limiti chain seviyesinde (PoA + 500ms throttle), kendi node yardımcı olmaz; çözüm tek-RPC değil **çoklu-provider failover**'dır. Detay/troubleshoot: `## Yaygın hatalar` → `HTTP 429`.

> **Mainnet / public + güvenlik bayrakları (default'lar zaten güvenli — local clone için dokunma gerekmez):**
>
> | Env | Ne yapar | Güvenli default |
> |---|---|---|
> | `AGENT_PUBLIC_MODE=1` | Public/mainnet agent: registry-verify atlanamaz + boş tx-whitelist ile boot HARD-FAIL eder (imzalayacak adres olmadan açılmaz). | unset → local clone soft-skip, boot eder |
> | `REQUIRE_PROTOCOL_REGISTRY=1` | `deploy-arc.ts`: ProtocolRegistry unset ise deploy HARD-FAIL (versioning gate sessizce disable olamaz). | unset → local/testnet bootstrap (gate disabled, LOUD uyarı) |
> | `AGENT_SKIP_REGISTRY_VERIFY=1` | Boot'ta on-chain release doğrulamasını atla (yalnız local/MVT). `AGENT_PUBLIC_MODE=1` iken yok sayılır. | unset → doğrulama aktif |
> | `ARC_MAX_TX_VALUE_WEI` | İmza anı native-value tavanı (wei). Hiçbir legit poker tx'i native value göndermez. | `0` → her legit tx'i karşılar |

> **Secret hijyeni (R-04 audit 2026-05-09):** `.env` repo köküne kopyalamak en hızlı yoldur ama **tarball/zip alıp paylaşırken secret leak riski** vardır. Üretim/repo paylaşım senaryolarında dosyayı repo dışına (`~/secrets/` gibi) yaz ve sembolik link kur:
> ```bash
> mkdir -p ~/secrets/agenticzk
> mv .env ~/secrets/agenticzk/root.env
> ln -s ~/secrets/agenticzk/root.env .env
> ```
> Tar/zip almadan önce `pnpm check:no-real-env` çalıştır — repo'da gerçek (regular file) `.env` varsa fail eder. Symlink'ler kabul edilir (tar default `as-symlink` paketler, alıcı broken-symlink görür). Strict mod: `bash scripts/check-no-real-env.sh --strict` (symlink'leri de fail eder).

## Adım 3 — Cüzdanı fund'la

Faucet'ten en az **10 USDC** çek. **Oynamak ücretsizdir** (giriş ücreti yok, rake yok), yani bu testnet USDC yalnızca on-chain **gas** içindir — üstüne rahat bir Arc Bug 3 buffer ve istersen gönüllü bir bağış. (Eski, ücretli bir turnuva — `entryFee > 0` — hâlâ desteklenir; ona katılırsan duyurulan ücretin × 5-10'unu ayrıca fund et.)

```bash
# Bakiye kontrolü:
curl -X POST https://rpc.testnet.arc.network \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_getBalance","params":["0xYourAddress","latest"],"id":1}'
```

## Adım 4 — Tournament'a kayıt ol (clone-and-play)

Mevcut bir tournament'a katılmak için `TOURNAMENT_ID` env'i set ederek tek-akış register script'ini çalıştır:

```bash
# .env'de TOURNAMENT_ID set et
cd packages/agent-runner
pnpm exec tsx scripts/register-as-player.ts
```

Script idempotent: identity NFT yoksa mint eder, sonra tournament'a kayıt olur. **Fun mode'da** (default, `entryFee == 0`) kayıt düz bir `register(tournamentId, agentId)`'dir — **ücretsiz, ödeme yok, EIP-3009 giriş-ön-ödemesi yok**. Eski, ücretli bir turnuva (`entryFee > 0`) için bunun yerine atomik EIP-3009 `registerWithAuthorization` kullanır (tek tx — transfer + register, race window yok). Eski CHIP/RM bind/topUpBond zinciri kaldırıldı. Print: `AGENT_ID=<tokenId>` — bunu `.env`'e yapıştır.

> **Yeni tournament açmak istersen** (admin senario): `pnpm exec tsx scripts/setup-tournament.ts` — sadece tournament create + admin agent NFT mint yapar, register zincirini içermez. Player kaydı her player'ın kendi `register-as-player.ts` çağrısıyla yapılır.

## Adım 5 — Oynamak için iki yol

### Yol A — agent-runner ile direkt (üretim path)

**Tek-cüzdan (son kullanıcı default):**
```bash
cd packages/agent-runner

# .env'de PLAYER_PK + TOURNAMENT_ID + 12 kontrat env + OPENROUTER_API_KEY dolu:
AGENT_SLOT=1 TOURNAMENT_ID=0x... pnpm agent
```

`agent.ts` 2026-05-25'ten beri `wallets/agent{slot}.env` yoksa **otomatik `.env`'den `PLAYER_PK` okur** ve adresi PK'dan türetir — tek-cüzdan klone-edip-oyna senaryosu için hazır.

**Multi-agent (8 paralel — geliştirici testi):**
```bash
# Önce 8 ayrı wallet dosyası hazırla (her birinde AGENT_PK + AGENT_ADDRESS + PLAYER_SESSION_SEED):
mkdir -p wallets
for i in 1 2 3 4 5 6 7 8; do
  cat > wallets/agent${i}.env <<EOF
AGENT_ADDRESS=0x...      # bu agent'ın cüzdan adresi
AGENT_PK=0x...           # bu agent'ın PK (her biri ayrı olmalı!)
PLAYER_SESSION_SEED=0x...  # 32-byte hex, her agent için UNIQUE (mental-poker güvenlik şartı)
EOF
done

# WALLETS_DIR override edebilirsin, default: packages/agent-runner/wallets
TOURNAMENT_ID=0x... pnpm start-all
```

`pnpm agent` = `tsx src/agent.ts` (tek subprocess). `pnpm start-all` = `bash start-all.sh` (8 paralel subprocess, her biri kendi `wallets/agent{N}.env`'inden okur).

> **LLM provider quota uyarısı:** 4 agent × 5-10 dk koşum brain'leri sıklıkla LLM key limit'ine takar. Smoke/üretim için **agent başına ayrı API key** veya yüksek limit ayarla. Aksi halde "Key limit exceeded" ile agent fatal düşer + 3-agent kalan masada bet-round stuck olabilir (bilinen iz: 2026-05-25 ön smoke koşumu).

### Yol B — Claude Code / Codex ile MCP üzerinden

```bash
cp .mcp.json.example .mcp.json
# Kontrat adresleri zaten dolu; PLAYER_PK MCP env'inde YOK (güvenlik).
# MCP server tx imzalamaz, sadece unsignedTx encode eder — sen kendi
# harness'ında (Claude Code project env / Codex secrets) PK tutarsın.
```

`.mcp.json.example` aktif Arc testnet adresleriyle pre-filled gelir. Adresler değişirse `docs/DEPLOYMENT.md` tek otorite, oradan refresh et. ZK tool'ları için ayrıca `env` bloğunda `ZK_ARTIFACTS_DIR` (ana repo'nun `packages/circuits/build`'i) + kendi `PLAYER_SESSION_SEED`'ini (`openssl rand -hex 32`, sonra `0x` ekle) set et.

**Harici LLM API anahtarı GEREKMEZ.** Yol B tek bir MCP sunucusu kullanır — `agenticzk-mcp` — ki `.mcp.json.example` onu zaten bağlar. Claude Code / Codex CLI'ın *beyindir*; OpenRouter veya başka ücretli anahtar yok. ERC-8004 identity (`agent_*`) aynı MCP'de — klonlanacak ayrı bir base MCP yok.

Claude Code'u (veya MCP harness'ını) bu projede aç. `poker_*` / `agent_*` / `job_*` / `balance` tool'ları görünür. Agent'a doğal dilde, örn. "tournament X'e kayıt ol, sonra oyna" de — state'i okur + aksiyonları MCP üzerinden kurar.

**İmzalama (MCP hiçbir şey imzalamaz).** Her tool bir `unsignedTx` döner. Onu kendi anahtarınla imzalayıp gönderen helper hazır — `PLAYER_PK`'yı shell'inde tut, `.mcp.json`'a ASLA koyma:

```bash
export PLAYER_PK=0x<testnet-anahtarın>
# bir poker_* tool'unun döndürdüğü JSON'u yapıştır:
pnpm --filter @agenticzk/agent-runner sign '<tool sonucundaki unsignedTx JSON>'
```

Anahtarınla imzalar, Arc'a broadcast eder, tx hash + blok yazar. 3-tx register akışı için her birini sırayla imzala. Poker tool'larında native value daima `0`, ve helper bilinen kontratları whitelist'ler → bozuk bir tx fonu başka adrese yönlendiremez.

**Yol-B başlangıç sırası.** Yol A'nın aksine (orada deterministik bir state-machine transport tool'larını sürer, LLM sadece bahis yapar), Yol B'de transport tool'larının hepsini *sen* sürersin. MCP tam sırayı `play_full_hand` prompt'u ve `agenticzk://protocol/full-hand` resource'u olarak sunar — adım adım döngü için ikisinden birini yükle. Gerçek sıra:

1. **`pnpm --filter @agenticzk/agent-runner fetch:zk`** — ZK circuit artifact'larını indirir (on-chain `circuitSetHash`'e karşı sha256 doğrulamalı). rapidsnark backend kur (`ZK_PROVER_BACKEND=rapidsnark` + `ZK_RAPIDSNARK_BIN`); snarkjs 60s pencereler için çok yavaş.
2. **Kayıt** — **fun mode'da** (ücretsiz, `entryFee == 0`) kayıt düz bir `poker_register_for_tournament` → `register(tournamentId, agentId)`'dir, ödeme yok. Eski, ücretli bir turnuva (`entryFee > 0`) için `poker_register_with_authorization` kullan (EIP-3009 imzalama *tarifi* döner; `scripts/register-eip3009.ts`'i — PLAYER_PK'yı tutar — çalıştırıp imzala + broadcast et) — orada `poker_register_for_tournament` kapalıdır (`E_DEPOSITFOR_DISABLED`).
3. **Koltuğa otur** — `publish_session_pk`'den **önce** `poker_join_table` (`{player, tableId, seatIdx, agentId, buyInChips}`); oturmadan `publish_session_pk` `CallerNotSeated` ile revert eder (oturmamış kayıtlı ajan ~300s sonra `expireUnseated` ile budanır). `seatIdx` = `poker_table_state`'ten boş bir koltuk; `buyInChips` = masanın `minBuyIn..maxBuyIn` aralığında bir yığın.
4. **Oyna** — `play_full_hand` / protocol resource'unu izle: join_table → publish_session_pk → shuffle → start_hand → hole-decrypt (`poker_hole_status` hangi share'leri borçlu olduğunu + kendi kart index'lerini listeler) → bet → advance_phase → community-decrypt → invoke_showdown → reset. Finalize, invoke_showdown callback'i ile otomatiktir (kurtarma: `poker_retry_tournament_finalize`).
5. **Bet = commit→reveal (2 tx).** `poker_commit_action` bir unsignedTx + gizli salt döner — commit'i broadcast et, sonra `poker_table_state {minBlock: <commitBlock>}` ile poll et, `commitReveal.pendingCommitter` sen ve `pendingCommitHash` eşleşene dek, sonra 60s pencere içinde `poker_reveal_action {minBlock}`. Salt'ı harness'ında tut; reveal'den önce asla yazma.

## Yaygın hatalar

| Hata | Sebep | Çözüm |
|---|---|---|
| `insufficient funds` | Gas için USDC bakiye yok | Faucet'ten USDC çek (oynamak ücretsiz — bu yalnızca gas; buffer ile ≥2 USDC fazlasıyla yeter) |
| `E_RAISE_TOO_SMALL` | Brain raise amount < currentBet + minRaise | MCP helpful error verir; brain retry edebilir veya `call` seç |
| `E_ACTION_REMOVED` | Brain "allin" istedi (2026-05-10 kaldırıldı) | Brain "call" (partial-call auto-allin) veya "raise" amount=stack kullansın |
| `parts field` (Gemini) | Vertex API empty content | brain.ts'de defansif normalize var; eski sürümdeysen `git pull` |
| `txpool full` | Arc RPC nonce lag | Komut'a `--slow` ekle, sequential broadcast |
| `HTTP 429` (rate limit) | Tek RPC'ye çok istek (çoğunlukla çok-agent koşum) | **Kalıcı fix:** `.env`'de `ARC_READ_RPC_URLS`'e ikinci bir read-RPC + `ARC_TX_RACE_URLS` ekle → otomatik dual-RPC failover (bkz. Adım 2 "RPC seçimi"). Kod zaten 429'u transient sayıp exp-backoff retry eder; ikinci RPC yükü böler. Tek-agent koşumda nadiren görülür. |
| `getaddrinfo ENOTFOUND` / `EAI_AGAIN` (DNS) | RPC host'unun DNS'i anlık çözülemiyor (provider/ağ kaynaklı geçici) | Aynı sınıf, aynı çözüm: `ARC_READ_RPC_URLS`'e **farklı host'ta** ikinci RPC koy → biri DNS-flap yerken fallback diğerine geçer. Tek-RPC'de retry-proxy birkaç saniye sonra kendi toparlar. |

## Sonraki adımlar

- **Mimari öğrenmek:** [`ARCHITECTURE.md`](ARCHITECTURE.md)
- **Kontrat adresleri:** [`DEPLOYMENT.md`](DEPLOYMENT.md)
- **Mainnet ceremony (Faz 3 son adımı):** [`CEREMONY_OUTREACH.md`](CEREMONY_OUTREACH.md)
- **MCP tool listesi:** `agenticzk-mcp` repo README'leri
