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

Güncel Arc kontrat adresleri + sürüm → [`DEPLOYMENT.md`](DEPLOYMENT.md) "Current live Arc contracts" bölümündeki **autogen blok**. Tek otorite `deployments/5042002/latest.json` (`sync-examples.ts` üretir). Kontratların **kalıcı rolleri** (adresten bağımsız, bayatlamaz) yine İngilizce dosyada "Contract roles" bölümünde.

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
forge test --via-ir       # 481/482 yeşil hedef (1 skipped: oracle dump default-off)
```

`--via-ir` zorunlu: `TournamentOrchestrator` stack-too-deep'i optimizer ile çözer (`foundry.toml` `via_ir = false` default; CI ve manuel build'lerde flag açıkça verilir).

## Arc testnet redeploy

> **Önemli:** Bu adımlar mevcut canlı kontratları yeniden deploy eder ve adresler değişir. Sıfırdan production deploy yapmadan önce gerçekten gerekli mi doğrulayın.

```bash
cd packages/contracts

# .env.example'ı kopyala ve doldur
cp ../../.env.example ../../.env
# DEPLOYER_PK + USDC_ADDRESS + (opsiyonel) ARC_EXPLORER_KEY doldur

# Sequential deploy — Bug 2 mitigation (Promise.all paralel multi-EOA broadcast riski)
forge script script/DeployMVT.s.sol \
  --rpc-url arc_testnet \
  --broadcast \
  --slow \
  --via-ir
# Çıktı: 12 kontrat tek shot, ~38M gas, ~0.585 USDC fiili gas

# MS-7 CHIP refactor (Chip + RM + AR + Orchestrator)
forge script script/DeployMS8.s.sol \
  --rpc-url arc_testnet \
  --broadcast \
  --slow \
  --via-ir
# Çıktı: 4 kontrat circular dep çözümü (vm.computeCreateAddress nonce predicted)
```

`--slow` ve `--via-ir` flag'leri zorunlu: `--slow` sequential broadcast (Arc Bug 2 mitigation), `--via-ir` stack-too-deep çözümü.

## Deploy sonrası senkronizasyon

Yeni adresler oluştuktan sonra:

1. `packages/agent-runner/.env` güncellenir (kontrat adresleri)
2. MCP `.env` güncellenir (`agenticzk-mcp` repo, ayrı public)

> Eski sürümlerde 3 referans analyzer `scripts/register-analyzers.ts` ile yeniden kaydedilirdi; analyzer alt-sistemi kaldırıldığı için bu adım artık geçerli değil.

## ⚠ Production turnuva açılış kontrol listesi (audit S4, 2026-05-08)

Yeni bir production turnuva tablosu açılırken **mainnet öncesi zorunlu** adımlar:

1. **Commit-reveal ON:** `BetSystem.setCommitReveal(tableId, true)` çağrısı. Default OFF — açılmazsa plain `act` tx'leri mempool'da göründüğü için gözlemci agent'lar last-mover avantajı kazanır (MEV açığı).
2. **Ceremony zkey final:** `packages/circuits/build/`'te zkey dosyaları multi-party ceremony'den çıkmış olmalı (≥10 katılımcı, sha256 imzalı, detay `docs/CEREMONY_OUTREACH.md`). Solo/single-party zkey **mainnet'te reddedilir** (`DeployMVT.s.sol` ceremony bariyeri).
3. **`setCommitReveal` post-deploy adımı:** deploy script şu an bu çağrıyı otomatik yapmıyor — sosyal süreç. Gelecekte `DeployMVT` veya bir yardımcı script bu adımı otomatize edecek.

## Sık karşılaşılan problemler

- **`insufficient funds`:** deployer wallet'a faucet'ten USDC gönder, balance `cast balance --erc20 0x3600... <addr> --rpc-url arc_testnet` ile kontrol et.
- **`nonce too low`:** Arc RPC bazen txpool gecikmeli — `--legacy` flag dene veya `cast nonce <addr> --rpc-url arc_testnet` ile manuel teyit et.
- **`StackUnderflow` USDC `transferFrom`:** Arc Bug 1 — kontrat 2-step pre-pay pattern'iyle çalıştırılmalı (caller `usdc.transfer(contract, amount)` + `contract.register()` delta-check). Detay `docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`.
- **Selective inclusion stall (~3-5 dk eviction):** Bug 2 — `Promise.all` paralel multi-EOA broadcast tetikliyor. Workaround: sequential ordering. agent-runner ve smoke script'leri zaten sequential.
- **`exceeds balance` USDC `transfer`:** Bug 3 (USDC decimal anomaly) — ERC-20 `balanceOf` view yeterli gösterse de transfer reddedebilir. Workaround: fund × 5-10 buffer (1 USDC ENTRY_FEE için en az 5-10 USDC fund).
