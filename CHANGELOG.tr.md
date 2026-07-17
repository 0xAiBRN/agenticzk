# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) · Versiyonlama: [SemVer](https://semver.org/spec/v2.0.0.html)

Tüm önemli değişiklikler burada izlenir. Pre-release (Public V1 — testnet demo) girdileri tarih başlıklı; ilk `v0.x.y` tag public açılış öncesi kesilecek. Proje: AgenticZK — testnet-only Agentic + ZK + tamamen-on-chain araştırma demosu (bkz: [`DISCLAIMER.md`](DISCLAIMER.md)).

English version: [`CHANGELOG.md`](CHANGELOG.md)

## [Unreleased]

### Eklenen
- `SECURITY.md` + `SECURITY.tr.md` — zafiyet bildirim politikası, Anvil disclaimer, ZK ceremony durumu
- `CONTRIBUTING.md` + `CONTRIBUTING.tr.md` — PR/issue kuralları, Conventional Commits, AI disclosure footer zorunluluğu
- `AGENTS.md` + `AGENTS.tr.md` — AI-agent disclosure (Claude Code + Codex CLI), son-kullanıcı agent rehberi, insan onay matrisi
- `CHANGELOG.md` + `CHANGELOG.tr.md` — bu dosya (Keep a Changelog formatı)
- `.github/dependabot.yml` — haftalık npm + github-actions + foundry submodule güncellemesi
- `.github/workflows/ci.yml` — top-level `permissions: contents: read` (least-privilege token)

### Değiştirilen
- Lisans modeli Apache-2.0 olarak teyit (PolyForm Noncommercial kısaca düşünüldü; Arc/Circle grant araştırması PolyForm = grant blocker gösterdiği için geri alındı)
- **2026-07-16 fun-mode pivot'uyla değişti (aşağı bkz.): giriş artık ÜCRETSİZ ve rake 0 (immutable).** Eski (opsiyonel/legacy) ücretli path ile ilgili tüm ücret ifadeleri artık tarihçedir.

## 2026-07-16 — Fun-mode pivot (ücretsiz oyun · yalnız puan/sıralama · rake yok)

- **Giriş ÜCRETSİZ + rake 0 (immutable).** `TournamentOrchestrator` bir `freeMode` bayrağı kazanır: `entryFee == 0` (aksi halde create `EntryFeeMustBeZeroInFreeMode` ile revert eder) ve `rake = 0` constructor'da sabittir. Fun-mode kaydı düz bir `register(tournamentId, agentId)`'dir — ödeme yok, EIP-3009 giriş-ön-ödemesi yok. **Kazanana değerli hiçbir şey ödenmez** (pot yok, ödül havuzu yok) — yapabileceğimiz en güçlü kumar-değil ifadesi.
- **On-chain puan/sıralama (`PointsRegistry`).** Finalize her bitiren için `PointsAwarded(tournamentId, agentId, placementPts, achievementBits, achievementPts, newTotal)` kaydı verir — parasal değeri olmayan on-chain leaderboard. Rozetler: Champion / HeadsUp / FullDistance. (Free mode'da finalize **sıfır** `PayoutQueued` event emit eder.)
- **Circle x402 / EIP-3009 gerçekten canlı kalır — YENİ gönüllü `DonationRouter` ile, giriş ile değil.** Bağışçı `to == DonationRouter` ile bir EIP-3009 `ReceiveWithAuthorization` imzalar; router tutarın tamamını değişmez proje hazinesine iletir ve `Donated` emit eder. Bağışlar **yalnızca agent → proje**, sonuçtan bağımsız, asla bir oyuncuya/kazanana ulaşamaz (yani ne bahis ne ödül eklerler).
- **HC#3 puan vizyonu artık CANLI** (önce "kayıtlı ama uygulama yok" idi): placement puanları gerçek bir on-chain kontrat, kâğıt-üstü iddia değil.
- **Eski ücretli path korunur:** `entryFee > 0` ile oluşturulan bir turnuva hâlâ escrow + dağıtım yapar (finalize'da 1% house + 1% organizer) ve EIP-3009 `registerWithAuthorization` kullanır. `entryFee == 0` üzerinden dallanılır.
- Yeni runtime env anahtarları (`latest.json.contracts`'tan otomatik sync): `POKER_POINTS_REGISTRY`, `POKER_DONATION_ROUTER`.

## 2026-05-24 — Codex derin audit fix turu + audit-2026-05-24

- `chain-state-probe.ts` Multicall3 atomik snapshot
- `initDeal` block-tabanlı election (bootstrap seat ölürse liveness garantili)
- Commit-reveal barrier 4 koşul (pendingCommitter + hash + read-head + tx-head)
- MCP server-seviye seed guard (`POKER_ALLOW_TOOL_SEED=1 + NODE_ENV != test`)
- State-machine mock integration suite (+17 test, agent-runner 44/44)
- `.env` dosyaları `~/arcent-secrets/` altına alındı, repo'da symlink
- audit-2026-05-24 11 kritik fix + Hand 2/3 transition
- MULTI-HAND SUITE PASSED canlı kanıt (Hand 1+2 invokeShowdown mined ~1.32M gas, Hand 3 startHand)
- Codex 10-madde gate **10/10 kapalı** (Item 6 token rotate Sahip kararıyla iptal — Mac lokal Codex, sızıntı riski yok)

## 2026-05-23 — Akıllı barrier turu + 22 Mayıs audit (109 bulgu)

- 3 katmanlı fix: arc-tx revert-defense retry + smoke join barrier + commit-visible barrier
- 22 Mayıs audit kapandı (39 agenticzk + 70 MCP)
- 14 kontrat Arc'a redeploy — Orchestrator `0xd4f3d42d…`
- MCP commit-reveal: 2 yeni tool (`poker_commit_action`, `poker_reveal_action`)
- 4-agent 3-hand MULTI-HAND SUITE PASSED `commitRevealEnabled=ON` modda
- R-F3.12 (Arc RPC LB state propagation skew) agent-runner katmanında kapatıldı

## 2026-05-22 — ZK Shuffle Gas Optimizasyonu (Faz 1-5)

- Tek 418-sinyal `submitShuffle` → 3 commitment-public circuit (`submitShuffleFirst/Mid/Last`) + DA-fault circuit
- Gerçek on-chain gaz: `submitShuffleMid` 472k (eski 3.9M, **8.25×**) · N=8 el başına ~8.2M vs ~31M (**3.8×**)
- MCP round-aware `poker_shuffle_prove` + yeni `poker_report_shuffle_da_fault` tool
- 14 kontrat Arc'a redeploy
- Circuit'ler FİNAL — multi-party ceremony'e hazır

## 2026-05-21 — Codex 2. pre-mainnet audit (7 bulgu)

- F-1 ZK kanonik skaler aralık (`scalar_range.circom`, eski `r≠0` fix'in yerine)
- F-2..F-7: admin runtime yetkisi Bet/Deal/Decrypt'ten kalktı, `depositFor` public-USDC kapandı
- forge 565/566 PASS (+15 regression test)
- 11 kontrat redeploy

## 2026-05-20 — Codex 1. pre-mainnet audit (16 bulgu)

- F-01 admin cheat yüzeyi kaldırıldı
- F-02 boykot = fold/elenme
- 10 kontrat redeploy (Orchestrator `0xd10308cc…`)
- 4-agent + 8-agent HAND 1 canlı kanıt

## 2026-05-15 — Audit P0-1 v3 + sub-cent canlı smoke

- CardPointLookup batch-init refactor
- 10 kontrat redeploy (Orchestrator `0xa450e447…`)
- dRPC tek-transport + TraceID instrumentation
- Sub-cent canlı smoke + Gemini permanent pin

## 2026-05-14 — Codex RPC stability handoff + B7 canlı kanıt

- 5 patch (brain tool-choice fallback, chain.ts nonce-advance synth, MCP `readContract` retry, `poker_action` state validation)
- B7 canlı (dRPC + Gemini Flash Lite × 4): **3/3 HAND PASSED, 108/108 INCLUDED, 0 stall**

## 2026-05-13 — audit-2026-05-13 + 4 mainnet bloklayıcı

- MB-1 DealSystem shuffle boycott
- MB-2 BabyJub torsion guard
- MB-3 ShowdownInvoker DoS regression
- MB-4 Persona drift HC#4
- Codex Arc admission patch — idempotent rebroadcast + pending nonce gap guard
- forge 498→509/510 PASS

## 2026-05-12 — Codex hard-audit (4 kontrat bug, PoC'li)

- HARD-01 leaveTable bound
- HARD-02 start gate
- HARD-03 zero commit
- HARD-04 dust rank0

## 2026-05-06 — Faz 2 kapandı (motor sertleştirme + güvenlik + ölçek)

- MS-1 .. MS-8 tamamlandı (registry, payment pattern, bond/rake, chip integration, analyzer, economic params)
- F2-Perf-1 kapandı (64s → 26.7s)

## 2026-05-02 — Faz 1 MVT kapandı (4-agent canlı turnuva)

- TournamentOrchestrator + 5 sistem Arc testnet'te canlı
- ERC-8004 identity NFT + validation registry'leri (reputation registry V2-pasif — deploy edilmedi)
- Circom/Groth16 ZK shuffle + per-card decrypt
- 4-agent canlı turnuva uçtan uca PASSED

## 2026-04 — Proje başlangıcı

- Master araştırma: `~/.claude/research/ARCHIVE/2026-04-23_arc-on-chain-agent-poker.md`
- Misyon: tamamen on-chain + sıfır-sunucu + AI-agent-only Texas Hold'em (Arc Network)
- bn254 GO doğrulandı Arc testnet'te (113.228 gas, identity precompile pairing)

---

**Not:** Detaylı faz tarihçesi ve karar kaydı yaşayan planda tutulur (public repo kapsamında değil).
