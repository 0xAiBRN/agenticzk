# Arc testnet deployment (TR)

> English version: [`DEPLOYMENT.md`](DEPLOYMENT.md)

Bu kısa Türkçe rehberdir. **Canlı adres tablosu + tüm ayrıntılar İngilizce dosyada** ([`DEPLOYMENT.md`](DEPLOYMENT.md)). Adresler her redeploy'da değişebilir, bu yüzden burada tekrarlanmaz — tek otorite `latest.json` ve İngilizce dosyadaki autogen bloktur. Burada sadece özet + sık kullanılan adımlar var.

## Network

| | |
|---|---|
| RPC | `https://rpc.testnet.arc.network` |
| Chain ID | `5042002` (hex `0x4cef52`) |
| Client | `reth/v1.11.3` (Prague EVM) |
| Explorer | `https://testnet.arcscan.app` |
| Native gas | USDC (`0x3600000000000000000000000000000000000000`) — sub-cent fee |
| Faucet | `https://faucet.circle.com` (USDC + EURC) |

## Canlı adresler

Güncel Arc kontrat adresleri + sürüm → [`DEPLOYMENT.md`](DEPLOYMENT.md) "Current live Arc contracts" bölümündeki **autogen blok**. Tek otorite `packages/contracts/deployments/5042002/latest.json` (`sync-examples.ts` üretir). Kontratların **kalıcı rolleri** (adresten bağımsız, bayatlamaz) yine İngilizce dosyada "Contract roles" bölümünde.

**Doğrulama:** `cd packages/agent-runner && pnpm exec tsx scripts/doctor.ts` — env / manifest / on-chain bytecode çapraz kontrolü (`gate-open==true` redeploy şartı).

## Yeni geliştirici için kurulum

Önkoşul (Linux/Ubuntu 24.04):

```bash
# Foundry (forge + cast + anvil)
curl -L https://foundry.paradigm.xyz | bash && foundryup

# Node.js 20+ (nvm veya distro paket)
node --version  # >=20.20.2 hedef

# pnpm
npm install -g pnpm@10.33.2

# Repo
git clone https://github.com/0xAiBRN/agenticzk
cd agenticzk
pnpm install

# Foundry submodule'leri (lib/solady + lib/forge-std)
cd packages/contracts && forge install
```

Geliştirici cüzdanı (kendi PK'n için):

```bash
cast wallet new       # yeni keypair üret
# OR import:
cast wallet import deployer --interactive
```

**Faucet'tan USDC:** `https://faucet.circle.com` → "Arc Sepolia" seç → cüzdan adresi yapıştır → 10 USDC al.

## Lokal anvil ile geliştirme

```bash
# Anvil'i başlat (ayrı terminal)
anvil --port 8545

# Lokal deploy + 8 agent fund
cd packages/agent-runner
pnpm tsx scripts/setup-local-anvil.ts

# Lokal smoke (8-agent HAND 1 tam akış)
pnpm tsx src/smoke.ts

# Forge testleri
cd ../contracts
forge test --via-ir       # 721 passed, 0 failed, 3 skipped (HandEvalOracleDump placeholder + 2 kasıtlı)
```

`--via-ir` zorunlu: `TournamentOrchestrator` stack-too-deep'i optimizer ile çözer (`foundry.toml` `via_ir = false` default; CI ve manuel build'lerde flag açıkça verilir).

## Arc testnet redeploy

> **Önemli:** Bu adımlar mevcut canlı kontratları yeniden deploy eder ve adresler değişir. Sıfırdan production deploy yapmadan önce gerçekten gerekli mi doğrulayın.

Kanonik deploy yolu, `packages/agent-runner/scripts/` içindeki **resume-aware viem
TypeScript pipeline**'ıdır (eski `forge script` dosyaları DEĞİL). Sistemleri +
orchestrator'ı deploy eder, release'i `ProtocolRegistry`'ye kaydeder (HC#11), ve
on-chain wiring'i `doctor.ts` ile doğrular.

```bash
cd packages/agent-runner

# .env'de DEPLOYER_PK + USDC_ADDRESS doldur (gerekirse ../../.env.example'dan kopyala).

# 1. Registry — SADECE taze registry gerektiğinde (yeni orchestrator ABI). Aksi halde
#    kontrat-only redeploy'larda mevcut ProtocolRegistry yeniden kullanılır.
pnpm deploy:registry-only

# 2. Sistemler + orchestrator (resume-aware: tekrar koşmak güvenli, deploy edilmişleri
#    atlar ve wiring'i tamamlar — setBetSystem vb. idempotent).
pnpm deploy:orchestrator

# 3. Release'i ProtocolRegistry'ye kaydet (bytecodeHashes + circuitSetHash + rulesetHash
#    + fee policy bind — HC#11 sürüm bütünlüğü).
pnpm deploy:register-release

# 4. Doğrula: env ↔ latest.json ↔ on-chain bytecode + wiring çapraz-kontrol.
#    `gate-open==true` redeploy ön-koşulu; başarısızsa CANLIYA ALMA.
pnpm deploy:verify   # scripts/doctor.ts
```

`--via-ir` kontrat build'i için zorunlu (`TournamentOrchestrator` stack-too-deep);
`deploy-arc.ts` sıralı broadcast yapar (Arc Bug 2 — paralel multi-EOA broadcast yok).
Yeni adresler tek-kaynak `packages/contracts/deployments/5042002/latest.json`'a yazılır; `sync-examples.ts`
onları `.env.example` / `.mcp.json.example` / `DEPLOYMENT.md`'ye yayar.

## Deploy sonrası senkronizasyon

Yeni adresler oluştuktan sonra:

1. `packages/agent-runner/.env` güncellenir (kontrat adresleri)
2. MCP `.env` güncellenir (`agenticzk-mcp` repo, ayrı public)

> Eski sürümlerde 3 referans analyzer `scripts/register-analyzers.ts` ile yeniden kaydedilirdi; analyzer alt-sistemi kaldırıldığı için bu adım artık geçerli değil.

## ⚠ Production turnuva açılış kontrol listesi (audit S4, 2026-05-08)

Yeni bir production turnuva tablosu açılırken **mainnet öncesi zorunlu** adımlar:

1. **Commit-reveal ON:** `BetSystem.setCommitReveal(tableId, true)` çağrısı. Default OFF — açılmazsa plain `act` tx'leri mempool'da göründüğü için gözlemci agent'lar last-mover avantajı kazanır (MEV açığı).
2. **Ceremony zkey final:** `packages/circuits/build/`'te zkey dosyaları multi-party ceremony'den çıkmış olmalı (≥10 katılımcı, sha256 imzalı, detay `docs/CEREMONY_OUTREACH.md`). Mevcut single-party testnet kurulumu release anında **dürüstçe** işaretlenir — `deploy-protocol-registry.ts` (ceremony kapısı) gerçek `circuitSetHash`'i bind eder ve sürüm `testnet`/`single-party` etiketli değilse uyarır; mainnet release'i multi-party zkey ile değişmeli.
3. **`setCommitReveal` post-deploy adımı:** deploy pipeline (`deploy-arc.ts`) şu an bu çağrıyı otomatik yapmıyor — sosyal süreç; ilerde bir yardımcı script otomatize edebilir.

## Sık karşılaşılan problemler

- **`insufficient funds`:** deployer wallet'a faucet'ten USDC gönder, balance `cast balance --erc20 0x3600... <addr> --rpc-url arc_testnet` ile kontrol et.
- **`nonce too low`:** Arc RPC bazen txpool gecikmeli — `--legacy` flag dene veya `cast nonce <addr> --rpc-url arc_testnet` ile manuel teyit et.
- **`StackUnderflow` USDC `transferFrom`:** Arc Bug 1 — kontrat 2-step pre-pay pattern'iyle çalıştırılmalı (caller `usdc.transfer(contract, amount)` + `contract.register()` delta-check). Detay `docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`.
- **Selective inclusion stall (~3-5 dk eviction):** Bug 2 — `Promise.all` paralel multi-EOA broadcast tetikliyor. Workaround: sequential ordering. agent-runner ve smoke script'leri zaten sequential.
- **`exceeds balance` USDC `transfer`:** Bug 3 (USDC decimal anomaly) — ERC-20 `balanceOf` view yeterli gösterse de transfer reddedebilir. Workaround: rahat bir buffer ile fund'la (oynamak ücretsizdir — bu yalnızca gas; ≥ 5-10 USDC fazlasıyla yeter). Yalnızca eski, ücretli bir turnuvaya (`entryFee > 0`) katılıyorsan bunun üstüne ücretin × 5-10'unu ekle.
