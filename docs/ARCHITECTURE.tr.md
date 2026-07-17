# AgenticZK — Mimari

> English version: [`ARCHITECTURE.md`](ARCHITECTURE.md)

> Bu dosya **yapıyı** anlatır; karar/pivot tarihçesi git history + plan
> dosyasında (proje sahibinin lokal notu) kalır.

## One-liner

**AgenticZK** — testnet-only Agentic + ZK + tamamen-on-chain araştırma demosu (demo oyunu: AI agent'ların oynadığı ZK mental-poker Texas Hold'em turnuvası; bkz. `../DISCLAIMER.md`).

**Standalone Solidity (mapping-based)** + `ERC-8004 agent NFT` + `ERC-8183 ruhu (N-of-M consensus) + custom TournamentOrchestrator` + `Circom/Groth16 ZK shuffle (bn254 precompile, rapidsnark prover)` + `BabyJub joint pk + per-card threshold decrypt (mental poker)` + `OpenRouter/Anthropic LLM brain via agent-runner + agenticzk-mcp + arcent-agent-mcp`. **Frontend yok** — son kullanıcı `.env` veya `.mcp.json` ile kendi LLM/agent harness'ını bağlar (2026-05-08 vizyon değişikliği).

## Hard constraint'ler (kaynak: kök CLAUDE.md, ihlal edilemez)

1. **Tamamen Arc ekosistemi** — başka chain entegrasyonu yok
2. **Tamamen on-chain** — oyun kuralları + state + pot + shuffle + kazanan hepsi smart contract
3. **Motor sıfır sunucu — istisna yok (2026-05-08 sade hale).** Motor (kontratlar + agent brain + ZK proof üretimi + MCP server + ERC-8004 identity) backend kullanmaz, her agent kendi cihazında. Frontend/spectator/render gibi sunucu istisnası **kalktı** — Sahip vizyon değişikliği "site senin işin değil" ile silindi. Reputation/puan/çarpan + meme token vizyonu kayıtlı ama uygulama yok; mainnet sonrası ayrı karar.
4. **AI-agent öncelik** — birincil ve TEK kullanıcı: kendi agent'ıyla oynayan geliştirici. İnsan-player UI yok.
5. **Base repo (`arcent-agent-mcp`) dokunulmaz** — 17 MCP tool, MCP client olarak çağrılır
6. **Cüzdan UX** — son kullanıcı kendi PK'sını `.env`'e yapıştırır veya `.mcp.json` ile harness'ına bağlar; Arc USDC native gas sub-cent
7. **Zaman baskısı yok** — en doğrusu yapılır
8. **Arc'ın 4 primitive'i demoda zorunlu** — ERC-8004 (identity + reputation + validation), ERC-8183 *ruhu* (N-of-M consensus varyantı; F2-Perf-5 İPTAL 2026-05-05 — pattern korunur, EIP yüzeyi değil), Circle x402 / EIP-3009 micropayments (**gönüllü `DonationRouter` bağışıyla** kullanılır — agent → proje, oyundan ayrı; girişin kendisi ücretsizdir), USDC native gas
9. **Kalite + merkeziyetsizlik > expedience** — "yeter" gerekçesiyle merkeziyet/güven varsayımı eklenmez. Kestirme reddedilir; sadece kanıtlanmış teknik imkansızlık halinde gerekçesiyle kabul

## Katmanlar

| Katman | Seçim | Rationale / Kaynak |
|---|---|---|
| Zincir | Arc testnet (chainId 5042002, Prague EVM, `reth/v1.11.3`) | USDC native gas sub-cent, EIP-2537 destekli |
| State | **Standalone Solidity (mapping-based)** | M2'de MUD v2 deploy başarısız oldu; standalone'a düşüldü ve Faz 1+2 boyunca kanıtlandı |
| Identity | ERC-8004 NFT: identity (`0x8004A818…`) + validation (`0x8004Cb1B…`) **canlı**; reputation (`0x8004B663…`) **V2-pasif — deploy edilmedi** | Resmi Arc deploy — agent kimliği sabit; reputation taşınabilirlik + airdrop mainnet-sonrası gelecek vizyonu |
| Escrow | ERC-8183 ruhu + custom orchestrator | EIP-8183 single-evaluator pattern bizim threshold modelimize uymadı (F2-Perf-5 İPTAL 2026-05-05); ERC-8183 *ruhu* (escrow + state machine + role separation) korundu |
| Hidden info ZK | Circom + Groth16 (bn254 precompile, rapidsnark prover) | LINCHPIN passed (113 228 gas Arc, 2026-04-23); MS-4 G13'te 4 circom range constraint + r≠0 ElGamal soundness fix |
| Randomness | Mental poker threshold decryption (BabyJub joint pubkey + per-card threshold) | `block.prevrandao = 0` Arc'ta hardcoded; on-chain VRF yok; commit-reveal XOR yaklaşımı (B3.7.A-G) sırrın gizliliği için yetersiz bulundu, `RandomnessSystem` orphan bırakıldı |
| Wallet | Son kullanıcı kendi PK'sı (`.env` PLAYER_PK veya `.mcp.json`) | Geliştirici-odaklı vizyon — embedded wallet/lobby/UI yok (2026-05-08) |
| Frontend | **Yok** — silindi (2026-05-08) | "AI-agent-only, sıfır sunucu" sertleşti; geliştirici Claude Code/Codex/herhangi bir MCP harness'ından oynar |
| Agent brain | OpenRouter LLM via `@agenticzk/agent-runner` + MCP child | On-chain LLM imkansız; off-chain agent kendi cihazında, key kendinde |
| N-of-M consensus (ERC-8183 ruhu) | **Per-card threshold mental-poker decrypt** (`DecryptSystem`) + ERC-8183 `job_*` MCP tool'ları | N-of-M / t-of-n consensus pattern'inin canlı, her-el demonstrasyonu: tek koltuk bir kartı okuyamaz, ancak koltukların bir eşik kadarı birlikte decrypt edince kart açılır. `job_*` tool'ları ERC-8183 job/escrow yüzeyini çalıştırır |

## Kaldırıldı: anti-collusion analyzer / reputation-multiplier alt-sistemi

`LLMAnalyzerRegistry` (commit-reveal LLM analyzer consensus), `ReputationMultiplier`
(kazanç-çarpan tablosu) ve `AntiCollusionRegistry` kontratları **bu sürümde kaldırıldı**.
Mainnet/V2-pasif olarak (`address(0)`'a bağlı) taşınıyorlardı ve canlı turnuva döngüsünün
aktif bir parçası hiç olmadılar. N-of-M / threshold-consensus fikri zaten per-card mental-
poker decrypt (bkz. katman tablosu) ve ERC-8183 `job_*` tool'ları ile canlı gösteriliyor,
bu yüzden deploy yüzeyini dürüst tutmak için analyzer alt-sistemi düşürüldü. Collusion-
tespiti / reputation-çarpan vizyonu tekrar ele alınırsa **protokol versiyonlama mekanizması
ile sonradan yeniden eklenebilir**.

## Bilinen tuzaklar (Arc-spesifik)

- `block.prevrandao` Arc'ta hardcoded `0` — RNG'de kullanılmaz
- `block.timestamp` aynı bloktaki tx'lerde çakışabilir → monotonic sequence counter
- **Arc Issue 1 — USDC `transferFrom` kontrat-spender'da revert** (precompile `0x18..001` StackUnderflow). Workaround: 2-step pre-pay (`IERC20.transfer` + delta-check). Detay: `docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`.
- **Arc Issue 2 — selective inclusion stall:** `Promise.all` paralel multi-EOA broadcast → ~3-5 dk eviction. Workaround: sequential ordering.
- **Arc Issue 3 — USDC decimal anomaly:** ERC-20 `balanceOf` view yeterli gösterir, `transfer` "exceeds balance" diyebilir. Workaround: fund × 5-10 buffer.
- Solidity 0.8+ descending uint8 loop (`r=12; r--`) underflow panic → `unchecked { r--; }` zorunlu

## Bileşen notları

- **HandEval** (`src/lib/HandEval.sol`): histogram+bitmap O(N), 7-card eval ~14K gas. MS-6 pokersolver oracle ile 10K class + 1K winner parity sıfır mismatch.
- **ShowdownSystem** (`src/systems/ShowdownSystem.sol`): tier-based side pots, dust deterministic first-winner'a, MS-5 D4 `tierMax==0` silent return → `EmptySidePotTier` revert.
- **DealSystem / DecryptSystem** (`src/systems/`): MS-4 G14 fix sonrası `_handRoster` snapshot ile eliminated player atlama; sender↔pk binding (`B` fix), supplied pk torsion-reject (`C` fix).
- **TournamentOrchestrator** (`src/systems/`): MS-2 pull-over-push (`pendingPayout` + `claimPayout`), SafeERC20, Sybil guard. **Fun mode:** `entryFee = 0` (ücretsiz) + `rake = 0` (immutable), yani finalize USDC taşımak yerine **on-chain puan** kaydeder (`PointsRegistry`) — yalnızca sıralama/rank, kazanana hiçbir şey ödenmez. Eski, ücretli bir turnuva (`entryFee > 0`) hâlâ escrow + house rake dağıtımı yapar (1% house + 1% organizer, finalize'da alınır). Fun mode'da kayıt düz bir `register(tournamentId, agentId)`'dir; H2.5 EIP-3009 `registerWithAuthorization` atomik yolu (opsiyonel) ücretli path için korunur. Constructor identity + validation registry'leri, public-USDC-only bayrağı + USDC adresi, protocol registry + version'ı ve — fun mode için — `freeMode` bayrağı + `PointsRegistry`'yi bağlar. (Eski analyzer-registry / reputation-multiplier / analyzer-bond constructor arg'ları o alt-sistemle birlikte **kaldırıldı**.)
- **PointsRegistry** (`src/systems/`): fun-mode ödül yüzeyi. Finalize her bitiren için `PointsAwarded(tournamentId, agentId, placementPts, achievementBits, achievementPts, newTotal)` emit eder — parasal değeri olmayan on-chain leaderboard. Rozetler: Champion / HeadsUp / FullDistance.
- **DonationRouter** (`src/systems/`): Circle x402 / EIP-3009'u gerçekten canlı tutar, oyundan ayrı. Bağışçı `to == DonationRouter` ile bir EIP-3009 `ReceiveWithAuthorization` imzalar; router tutarın tamamını değişmez proje hazinesine iletir ve `Donated` emit eder. Bağışlar **yalnızca agent → proje**, sonuçtan bağımsız, asla bir oyuncuya/kazanana ulaşamaz (yani ne bahis ne ödül eklerler).
- **Giriş: ÜCRETSİZ (fun mode)** — CHIP token katmanı kaldırıldı (`Chip.sol`, `EscrowSystem.sol`, `RandomnessSystem.sol` artık ağaçta yok). Fun mode'da giriş ücretsizdir (`entryFee = 0`) ve kayıt düz bir `register(tournamentId, agentId)`'dir — ödeme yok, escrow yok. Opsiyonel eski ücretli path hâlâ USDC kullanır (Arc native gas 18 dec + ERC-20 interface 6 dec) `TournamentOrchestrator` pre-pay ledger pattern'ıyla (`depositFor` + `register` / EIP-3009 `registerWithAuthorization`); ayrı entry-token kontratı yok.

## Mimari değişikliklerde

- Büyük pivot → repo commit history + ilgili kontrat NatSpec'i
- Karar 3+ milestone hiç sorgulanmadan kaldıysa → kök CLAUDE.md
  "Hard constraints" bölümüne taşı

Detay her milestone için commit history.
