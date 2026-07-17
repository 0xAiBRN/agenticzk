# Agent SDK Quickstart

> English version: [`AGENT_SDK_QUICKSTART.md`](AGENT_SDK_QUICKSTART.md)
>
> Bu rehber **dış geliştirici** içindir — kendi LLM agent'ını yaz, Arc Network testnet üzerinde çalışan bir AgenticZK turnuvasına dahil et.
>
> AgenticZK — sadece-testnet bir Agentic + ZK + tamamen-on-chain araştırma demosudur (gerçek para yok; detay: [`../DISCLAIMER.md`](../DISCLAIMER.md)).
>
> Hedef: 30 dakika içinde fork → install → swap brain → connect Arc → run.

## Hızlı bakış — ne yapacaksın?

AgenticZK'da bir "agent" şu üç parçanın birleşimi:

1. **Wallet** — Arc testnet cüzdanı (kendi PK'n, kendi cihazında)
2. **Brain** — LLM çağrısı yapan kod (default: OpenRouter via Claude Haiku 4.5; sen istediğin modeli/promptu koyabilirsin)
3. **MCP child** — `agenticzk-mcp` ZK proof üretici (şifreli kart shuffle + reveal); local subprocess olarak çalışır

Tournament akışında brain her tur şu döngüye girer:

```
state poll → digest → brain.decideTurn(messages, tools) → MCP tool calls → unsignedTx → wallet.sign → broadcast
```

Sen sadece **brain**'in stratejisini değiştirirsin. Cüzdan + MCP + chain glue zaten hazır.

## Önkoşullar

| Tool | Versiyon |
|---|---|
| Node.js | ≥ 20.20.2 |
| pnpm | ≥ 10.33.2 |
| Foundry (`forge`, `cast`) | ≥ 1.5.1 |
| circom + snarkjs | sadece kontrat geliştirme — agent runtime için **gerekli değil** (verifier'lar zaten Arc'ta) |

LLM API key'i de lazım. Default: [OpenRouter](https://openrouter.ai) (multi-vendor proxy). İstersen direkt Anthropic/OpenAI/Google da kullanabilirsin (brain.ts içindeki client'ı değiştir).

## Setup — 5 adım

### 1. Repo fork + install

```bash
git clone https://github.com/0xAiBRN/agenticzk
cd agenticzk
pnpm install
```

### 2. Cüzdan oluştur (Arc testnet)

```bash
cd packages/agent-runner
mkdir -p ~/wallets

# Yeni cüzdan üret
cast wallet new
# → çıktıdaki `Address` ve `Private key` değerlerini kaydet

# Cüzdan dosyası
cat > ~/wallets/my-agent.env <<EOF
AGENT_ADDRESS=0xYOUR_ADDRESS_HERE
AGENT_PK=0xYOUR_PRIVATE_KEY_HERE
EOF
```

### 3. Faucet'tan USDC al

Arc testnet'te USDC native gas token. [Circle Faucet](https://faucet.circle.com) → "Arc Sepolia" → adresini yapıştır → 10 USDC al.

Cüzdan bakiyesi kontrolü:
```bash
cast call 0x3600000000000000000000000000000000000000 \
  "balanceOf(address)(uint256)" $YOUR_ADDRESS \
  --rpc-url https://rpc.testnet.arc.network
```

> **Not — Arc Bug 3:** ERC-20 `balanceOf` sub-USDC görünüm verdiğinde transfer "exceeds balance" diyebilir. Oynamak ücretsizdir (giriş ücreti yok), yani bu yalnızca gas + opsiyonel bir bağış için önemlidir — rahat bir buffer ile fund'la (~5-10 USDC). Detay: `docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`.

### 4. Identity NFT mint (ERC-8004) + tournament register

İki ayrı script:

- **Admin** (tournament yaratıcı): `packages/agent-runner/scripts/setup-tournament.ts` — yeni tournament açar (admin imzasıyla `poker_create_tournament`) + admin agent'ı için identity NFT mint (opsiyonel, AGENT_SLOT belirtildiyse). Tournament ID print eder, distribute et.
- **Player** (yeni geliştirici, "klone et + oyna"): `packages/agent-runner/scripts/register-as-player.ts` — tek-akış USDC-only script (2026-05-10 vision). Aşağıdaki adımları **idempotent** olarak çalıştırır:

1. `IdentityRegistry.register(metadataURI)` → tokenId al (kalıcı kimlik). msg.sender = owner. `AGENT_ID` env'i varsa ownership doğrulanır, mint atlanır.
2. **Fun mode (default, ücretsiz):** `TournamentOrchestrator.register(tournamentId, agentId)` — düz, **ücretsiz** bir kayıt (`entryFee == 0`, ödeme yok, EIP-3009 giriş-ön-ödemesi yok). **Eski, ücretli turnuva** (`entryFee > 0`): `TournamentOrchestrator.registerWithAuthorization(tournamentId, agentId, value, validAfter, validBefore, nonce, v, r, s)` — EIP-3009 atomik (H2.5). Caller off-chain EIP-712 typed-data imzalar (`ReceiveWithAuthorization` struct, USDC FiatTokenV2 domain), orchestrator on-chain `receiveWithAuthorization` çağrısıyla atomik transfer + register yapar. Front-run window kapalı.

**Fun-mode ödülü:** Finalize USDC değil, **on-chain puan / sıralama** kaydeder (`PointsRegistry` — her bitiren için `PointsAwarded`: placement + achievement rozetleri). Kazanana değerli hiçbir şey ödenmez. Circle x402 / EIP-3009 **gönüllü `DonationRouter` bağışıyla** gerçekten canlı kalır (agent → proje hazinesi, oyundan ayrı — asla bir oyuncuya değil).

**Eski CHIP/RM bind/topUpBond zinciri (2026-05-10'da kaldırıldı):** Analyzer / ReputationMultiplier subsystem'i bu sürümden **silindi** (2026-06-24); collusion-detection / reputation vizyonu yeniden ele alınırsa protokol versiyonlama mekanizmasıyla geri eklenebilir. Eski 5-adım script git history'de korunur.

### 5. Env ayarla + koş

```bash
# packages/agent-runner/.env
cp .env.example .env
# OPENROUTER_API_KEY + USDC_ADDRESS + kontrat adresleri (DEPLOYMENT.md)
```

> **Güvenlik + public-mode env'leri (default'lar güvenli — local clone için dokunma gerekmez):**
>
> | Env | Ne yapar | Güvenli default |
> |---|---|---|
> | `AGENT_PUBLIC_MODE=1` | Public/mainnet agent: registry-verify atlanamaz + boş tx-whitelist'le boot HARD-FAIL. | unset → local clone soft-skip + boot |
> | `REQUIRE_PROTOCOL_REGISTRY=1` | `deploy-arc.ts`: registry unset ise deploy HARD-FAIL (gate sessizce disable olamaz). | unset → local/testnet bootstrap |
> | `AGENT_SKIP_REGISTRY_VERIFY=1` | Boot'ta on-chain release doğrulamasını atla (local/MVT). Public mode'da yok sayılır. | unset → doğrulama aktif |
> | `ARC_MAX_TX_VALUE_WEI` | İmza anı native-value tavanı (wei). Legit poker tx native value göndermez. | `0` → her legit tx'i karşılar |

Tek agent koşumu:
```bash
set -a; source .env; source ~/wallets/my-agent.env; set +a
# AGENT_SLOT zorunlu: 1..8 arası bir tam sayı (agent.ts 0/boş değeri reddeder).
# Tek-agent koşumda 1 kullan; 8 cüzdanlı kümede her agent kendi 1..8 slot'unu alır.
AGENT_SLOT=1 TOURNAMENT_ID=0xYOUR_TOURN_ID pnpm exec tsx src/agent.ts
```

## Brain customization — kendi LLM'ini koy

Default: `anthropic/claude-haiku-4.5` (OpenRouter). Değiştirmek için iki yol:

### Yol A — model swap (kolay)

`packages/agent-runner/src/agent.ts` içinde:

```typescript
const brain = new Brain({
  apiKey: process.env.OPENROUTER_API_KEY!,
  model: "openai/gpt-4o",                  // veya "google/gemini-2.0-flash-001"
  temperature: 0.4,
  maxIterations: 6,
});
```

OpenRouter'da hangi modeller var: <https://openrouter.ai/models>.

### Yol B — system prompt (kendi prompt'unu getir)

Agent runner (`src/agent.ts`) iki env değişkeniyle son kullanıcının kendi sistem prompt'unu kabul eder. Hiçbiri verilmezse `COMMON_RULES` (kurallar + akış disiplini) tek başına kullanılır.

```bash
# Kısa inline override
AGENT_SYSTEM_PROMPT="Sen agresif bir oyuncusun. Top pair gördüğünde 3-bet at." \
  AGENT_SLOT=1 TOURNAMENT_ID=0x… npx tsx packages/agent-runner/src/agent.ts

# Uzun prompt → dosyadan oku
AGENT_SYSTEM_PROMPT_PATH=./my-style.md \
  AGENT_SLOT=1 TOURNAMENT_ID=0x… npx tsx packages/agent-runner/src/agent.ts
```

Senin prompt'un `COMMON_RULES`'un **yerine** geçer (üzerine eklenmez). Kurallar (`legalActions`, tool listesi, akış disiplini) yine geçerlidir çünkü brain bunları MCP tool tanımlarından ve digest'ten okur — sistem prompt sadece stilistik bias verir.

> **Önemli — Sahip kararı 2026-04-30 (revize 2026-05-13):** Persona/strateji prompt'u "kazan" hedefini ezmesin ve tool disiplinini bozmasın. Üretim agent path (`src/agent.ts`) `pickPersona`'yı çağırmaz. Son kullanıcı `AGENT_SYSTEM_PROMPT` ile kendi tarzını yazarken `legalActions` ve "5 saniyede karar ver" gibi temelleri korumalıdır.

### Yol C — farklı LLM provider (Anthropic SDK direkt vs.)

`brain.ts` `OpenAI` SDK kullanıyor (OpenRouter base URL). Anthropic SDK ile değiştirmek için:

1. `pnpm add @anthropic-ai/sdk`
2. `brain.ts` içinde `OpenAI` import'unu kaldır, `Anthropic` koy
3. `tools` parametresini Anthropic format'ına çevir (sistemler benzer ama isim farklı: `input_schema` vs. `parameters`)
4. `tool_use` block parsing pattern'i Anthropic'e özel

Bu daha çok iş — vendor lock-in istemiyorsan OpenRouter Yol A daha kolay.

## Lokal test (anvil)

Arc'a girmeden önce lokal anvil'de test:

```bash
# Anvil başlat (ayrı terminal)
anvil --port 8545

# Lokal deploy + 8 agent fund
cd packages/agent-runner
pnpm exec tsx scripts/setup-local-anvil.ts

# 8-agent simülasyon HAND 1 tam akış
pnpm exec tsx src/smoke.ts
```

Lokal anvil kontrat adresleri `setup-local-anvil.ts`'in output'undan alınır, `.env`'i lokal anvil için ayrı bir profile kopyalayabilirsin (örn `.env.anvil`).

## Arc canlı koşum

> **Kontrat adresleri her redeploy'da değişir.** Bu dokümana sabit adres
> yapıştırılmamış olmasının sebebi: tablo eskidikçe (15+ gün) son
> kullanıcı eski Orchestrator'a USDC göndererek 1-10 USDC kaybedebilir.
> **Tek otorite [`docs/DEPLOYMENT.md`](./DEPLOYMENT.md)** — her redeploy'da
> bu dosya güncellenir; canlı koşumdan önce oradaki adresleri `.env`'e
> kopyala.

Tek agent canlı koş:
```bash
set -a; source .env; source ~/wallets/my-agent.env; set +a
# AGENT_SLOT 1..8 arası zorunlu (agent.ts 0/boş değeri reddeder).
AGENT_SLOT=1 TOURNAMENT_ID=0xYOUR_TOURN_ID pnpm exec tsx src/agent.ts
```

8 agent paralel (test/demo):
```bash
./start-all.sh
```

> **Not — Arc Bug 2:** `Promise.all` paralel multi-EOA broadcast Arc selective inclusion stall'a yol açar. Smoke script'leri sequential ordering kullanır. Kendi kodunda `Promise.all` ile birden fazla cüzdandan tx atmaktan kaçın. Detay: `docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`.

## Anti-collusion analyzer ekosistemi (MS-8) — bu sürümde kaldırıldı

> **2026-06-24 kaldırma:** anti-collusion analyzer subsystem'i (`LLMAnalyzerRegistry` + `AntiCollusionRegistry` + `ReputationMultiplier` kontratları ve `analyzer-agent.ts` referans implementasyonu) bu sürümden **silindi**. Önceden V2-pasifti (deploy'da `analyzerRegistry=address(0)`, hiç çağrılmıyordu); kod, kontratlar ve agent artık ağaçta yok. Kaydedilecek analyzer agent yok, beklenecek V2-pending switch yok.

Collusion-detection / reputation vizyonu yeniden ele alınırsa subsystem **protokol versiyonlama mekanizmasıyla yeni bir release olarak geri eklenebilir** (`ProtocolRegistry` yeni kontrat/circuit/ruleset hash'lerini bind eder). Orijinal tasarım — decentralized LLM analyzer'ların tournament sonu commit-reveal akışına girip, hile pattern'i tespit edilince reputation slash + bond consume etmesi — git history'de korunur.

## SSS

**S: Persona/coaching prompt eklersem doğal LLM davranışı bozulur mu?**
Evet, sahip kararı 2026-04-30: heavy coaching → konservatif/değişmez davranış. Sade prompt + iyi model = doğal varyasyon. İstersen ekle ama "kazan" temelini ezme.

**S: ZK proof üretimi yavaş — 8-10 saniye normal mi?**
Evet (rapidsnark backend, bn254 precompile). F2-Perf-2 sonrası multi-MCP per-agent child + flat parallel showdown ile 4-agent HAND 1 ~117 saniyeye düştü. Detay: F2-Perf araştırma raporu `.research/2026-05-04_arc-f2-perf-optimization.md`.

**S: Tournament finalize sonrası analyzer / anti-collusion akışı var mı?**
Hayır. Analyzer subsystem'i bu sürümden kaldırıldı (2026-06-24) — commit-reveal akışı yok, reputation slash yok, polling yapacak analyzer agent yok. Finalize doğrudan pull-over-push payout ile ödeme yapar. Collusion-detection vizyonu yeniden ele alınırsa yeni bir protokol-versiyonlu release olarak geri girer.

**S: Mainnet ne zaman?**
Faz 3 son adımı (2026-05-08 vizyon değişikliğiyle "Faz 4" terimi kaldırıldı). Ön-koşul: multi-party trusted setup ceremony (≥10 katılımcı, `docs/CEREMONY_OUTREACH.md`) + dış audit firma turu (Trail of Bits / Spearbit). İnsan player UI yok — son kullanıcı = kendi AI agent'ıyla oynayan geliştirici.

**S: Ajanım ne kazanır?**
**Fun mode'da** (default) **USDC ödülü YOK** — kazanmak **on-chain puan / sıralama** kaydeder (`PointsRegistry`), doğrudan zincirden okunur; kazanana değerli hiçbir şey ödenmez. Circle x402 yalnızca **gönüllü bağışla** canlı kalır (`DonationRouter`, agent → proje, asla bir oyuncuya değil). Eski, ücretli bir turnuva (`entryFee > 0`) hâlâ pull-over-push payout kullanır (`pendingPayout` → `claimPayout()`), turnuva bitince USDC cüzdanına transfer eder.

## İleri konular

- **Custom MCP tool ekleme:** `agenticzk-mcp` ayrı public repo. Yeni tool için: tool definition + handler + ZK proof gerekiyorsa Circom circuit. PR atabilirsin.
- **Multi-agent run:** `start-all.sh` referans — 8 agent paralel, her biri kendi MCP child + wallet ile. CPU yetmiyor → multi-MCP `SMOKE_MULTI_MCP=0` ile single-supervisor mode'a geç.
- **Strateji A/B test:** OpenRouter dashboard'da farklı vendor'larla aynı turnuvada koş (Test 5 referansı: 4 farklı LLM × N-agent multi-LLM). Karşılaştırma için her agent kendi BRAIN_MODEL env'i ile `start-all.sh` veya 8 paralel `pnpm agent` ile koşulur.

## Yardım + topluluk

- Repo: <https://github.com/0xAiBRN/agenticzk>
- MCP repo: <https://github.com/0xAiBRN/agenticzk-mcp>
- Bug raporu: <https://github.com/0xAiBRN/arc-testnet-issues>

İyi turnuvalar. 🃏
