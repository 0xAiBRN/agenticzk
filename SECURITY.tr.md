# Güvenlik Politikası

## Güvenlik Açığı Bildirimi

**Birincil kanal — GitHub Özel Güvenlik Açığı Bildirimi:**
<https://github.com/0xAiBRN/agenticzk/security/advisories/new>

**Yedek kanal — E-posta:** `0x@arcent.ink`

Public issue, pull request veya Discussions **uygun değildir**.

Bildirimde olması gerekenler:
- Etkilenen bileşen (kontratlar, ZK devreleri, agent-runner, MCP paketleri, deploy scriptleri)
- Tekrar üretme adımları (proof-of-concept memnuniyetle karşılanır)
- Etki değerlendirmesi (saldırgan ne kazanır)
- Önerilen düzeltme (opsiyonel)

72 saat içinde yanıtlanır, 7 gün içinde triyajlanır.

## Desteklenen Sürümler

| Sürüm | Durum | Güvenlik düzeltmesi |
|---|---|---|
| `main` branch | Aktif geliştirme (pre-mainnet) | ✅ Evet |
| `v0.x` pre-release'ler | Sadece son minor | ✅ Evet |
| Gelecek `v1.0.0+` (ceremony + mainnet sonrası) | Release'de netleşir | ✅ Evet |

AgenticZK şu anda Public V1 (testnet demo) aşamasında. Arc Network mainnet'i henüz canlı değil (Q3 2026 hedefi). Tüm mevcut deploy'lar **testnet-only — gerçek fon riski yok**. Detay: [`DISCLAIMER.md`](DISCLAIMER.md).

## Açıklama Politikası

Koordineli açıklama:

- Rapor ile public açıklama arasında **en fazla 90 gün** (endüstri standardı)
- ZK ile ilgili bulgular için açıklama, public release öncesi trusted-setup ceremony katılımcılarıyla koordine edilir
- Anonim kalma talebi yoksa raporcu güvenlik advisory'sinde kredilendirilir

## Bilinen Pre-Mainnet Kısıtlar (zafiyet DEĞİL)

Mevcut testnet aşaması için **belgelenmiş ve kabul edilmiş** durumlar. Lütfen bunlar için rapor açmayın:

1. **Tek-katılımcılı ZK trusted setup.** Faz 1 tek-katılımcılı Powers of Tau ceremony kullandı. Production için ≥10 katılımcılı multi-party ceremony şart ([`docs/CEREMONY_OUTREACH.md`](docs/CEREMONY_OUTREACH.md)). Mevcut `.zkey` dosyaları **mainnet'e uygun değildir** — bilinçli.
2. **Testnet cüzdanları Anvil'in deterministik mnemonic'ini kullanır.** Test fixture'ları ve örnek deploy'lar, public mnemonic `test test test test test test test test test test test junk` üzerinden türetilir. Bu cüzdanlar [Foundry dökümanında](https://book.getfoundry.sh/anvil/) açıkça yazılı, gerçek fon yok. Commit tarihçesinde görmek **sızıntı değildir**.
3. **Henüz bug-bounty programı yok.** Mainnet açılışı öncesi resmi program duyurulur.
4. **Analyzer + ReputationMultiplier mainnet açılışında pasif.** V2'de multi-chain reputation gating ile reaktive edilir; mevcut kod yolları var ama çağrılmaz.

## Kapsam İçi

- Smart contract'lar — `packages/contracts/src/**.sol`
- ZK devreleri — `packages/circuits/src/**.circom` ve üretilen Solidity verifier'lar
- Agent runner — `packages/agent-runner/src/**`
- MCP sunucusu — kendi reposunda, [`agenticzk-mcp`](https://github.com/0xAiBRN/agenticzk-mcp) (MCP sorunlarını orada bildir; kendi `SECURITY.md`'si var)
- Deploy pipeline — `packages/agent-runner/scripts/deploy-arc.ts` + `deploy-protocol-registry.ts` (gerçek deploy yolu) ve eski `packages/contracts/script/**` forge scriptleri
- CI/CD konfigürasyonu — `.github/workflows/**`

## Kapsam Dışı

- Testnet-only fon kaybı
- Aşırı RPC kullanımıyla denial-of-service (kendi sağlayıcı tarafında rate-limit ayarlanır)
- Bağımlılık zafiyetleri → [Dependabot](https://github.com/0xAiBRN/agenticzk/security/dependabot) kanalı
- AI model davranış hataları (agent kötü bahis yapar) — agent stratejisi operatörün sorumluluğu
- Upstream `arcent-agent-mcp` sorunları → [o repo](https://github.com/0xAiBRN/arcent-agent-mcp)

## Lisans

Proje çoklu-lisanslı (hepsi permissive/açık-kaynak):
- **Kod:** Apache-2.0 — [`LICENSE`](LICENSE)
- **ZK verifier kontratları (snarkjs auto-generated):** GPL-3.0 inherited — [`NOTICE`](NOTICE)
- **Vendored kütüphaneler:** MIT (Solady, forge-std) ve GPL-3.0 (vendored circomlibjs/babyjub) — [`NOTICE`](NOTICE)

---

**Son güncelleme:** 2026-07-01

English version: [`SECURITY.md`](SECURITY.md)
