# AgenticZK'a Katkı

İlgin için teşekkürler. **AgenticZK** — testnet-only bir Agentic + ZK + tamamen-on-chain araştırma demosu. Bu repo **AI-agent öncelikli** — birincil kullanıcı, Arc Network üzerinde kendi LLM-tabanlı agent'ını çalıştıran geliştirici. Bu deneyimi iyileştiren katkılara açığım. Kapsam + sınırlar için: [`DISCLAIMER.md`](DISCLAIMER.md).

> **İlk önce şunu oku:** [`SECURITY.tr.md`](SECURITY.tr.md) — güvenlik açığı bildirimi için (public issue **değil**, GitHub Private Vulnerability Reporting kullan), ve [`LICENSE`](LICENSE) — bu proje **Apache-2.0** lisanslı. Katkılar da aynı lisans altında kabul edilir.

English version: [`CONTRIBUTING.md`](CONTRIBUTING.md)

## Neyi kabul ediyorum

| Tür | Kabul | Not |
|---|---|---|
| Bug raporu | ✅ | GitHub Issues. Tekrar üretme adımı + ortam bilgisi şart. |
| Güvenlik bulgusu | ✅ | Public issue açma — PVR kullan (bkz. `SECURITY.tr.md`). |
| Doküman düzeltmesi | ✅ | Typo, kırık link, daha net ifade — küçük PR'lar memnuniyetle. |
| Test eklemesi | ✅ | Özellikle: kontrat regression testleri, MCP integration testleri, ZK fixture'ları. |
| Bug fix | ✅ | Kapsam belirsizse önce issue aç. |
| Yeni özellik | ⚠️ | Önce issue aç. Özellikler `CLAUDE.md` hard constraint'lerine uymalı (tamamen on-chain, sıfır-sunucu, AI-agent öncelikli, sadece Arc-ekosistemi). Off-chain kestirme + insan-player UI tasarım gereği reddedilir. |
| Mimari değişikliği | ⚠️ | Kod yazmadan önce issue'da tartışılır. |
| Ticari fork | ✅ | Lisansça serbest. Topluluktan katkıların Arc'taki resmi deploy'a geri akmasını rica ederiz (zorunlu değil). |

## Geliştirme ortamı

Toolchain + komutlar: [`docs/DEV_SETUP.md`](docs/DEV_SETUP.md). Hızlı başlangıç:

```bash
pnpm install
cd packages/contracts && forge build --via-ir && forge test --via-ir -vv
cd ../agent-runner && pnpm exec tsx --test test/*.test.ts
```

`--via-ir` **zorunlu** — `TournamentOrchestrator` aksi halde stack-too-deep verir.

## Pull request kontrol listesi

PR açmadan önce lokalde çalıştır + sonuçları PR gövdesine yaz:

- [ ] `forge build --via-ir --sizes` — temiz
- [ ] `forge test --via-ir -vv` — yeni fail yok, skip count değişmedi (CI skip drift'inde sesli fail eder)
- [ ] `pnpm -r run lint` — TypeScript temiz
- [ ] `pnpm -r run test` — agent-runner + MCP unit testler geçti
- [ ] Kontrat değiştiyse: PR gövdesinde forge gas snapshot
- [ ] ZK devresi değiştiyse: PR gövdesinde gerekçe (devreler FİNAL — ceremony re-run gerektirir)
- [ ] Smoke'u etkiliyorsa: canlı Arc smoke transcript veya `.audit/runs/` artifact PR'a ekli
- [ ] `.env` / wallet dosyası staged değil (`packages/agent-runner/wallets` kişisel klasöre symlink)

## Commit stili

Conventional Commits — CHANGELOG otomasyonu için şart:

```
<type>(<scope>): <subject>

<body>

<footer>
```

- **type:** `feat` | `fix` | `docs` | `refactor` | `test` | `chore` | `perf` | `audit`
- **scope:** opsiyonel, kebab-case (örn. `state-machine`, `mcp`, `zk`, `audit-2026-05-24`)
- **body:** 72 karakterde wrap; *niye*'yi anlat, ne'yi değil
- **footer:** AI-asisstli commit ise `Co-Authored-By:` ekle (bkz. AI-agent disclosure)

Örnekler:

```
feat(state-machine): Hand 2+ transition allows phase=Complete
fix(showdown): hole threshold N-1 (non-owner count only)
audit(2026-05-24): 11 kritik bulgu — mainnet readiness
```

## Branch isimlendirme

```
<type>/<kisa-kebab-aciklama>
```

Örnekler: `feat/multicall3-snapshot` · `fix/showdown-gas-cap` · `audit/2026-05-24` · `docs/security-policy`

`main`'e doğrudan push yasak. Tek satırlık fix için bile PR kullan.

## AI-agent disclosure

Bu repo AI agent'larıyla işbirliği içinde geliştirildi (Claude Code, Codex CLI). Detay: [`AGENTS.md`](AGENTS.md).

Katkın için AI asistan kullandıysan, **commit mesajına `Co-Authored-By:` footer ekle**. Örnek:

```
Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>
```

Bu **opsiyonel değil** — `AGENTS.md`'de söz verilen şeffaflığı korur, review yapanın güven kalibrasyonu için gerekli.

## Kod stili

- **Solidity:** `forge fmt` zorunlu; public/external fonksiyonlarda OpenZeppelin-stil NatSpec
- **TypeScript:** strict mode açık; gerekçesiz `any` yok; commit'lenen kodda `console.log` yok (proje logger'ı kullan)
- **Circom:** mevcut template-stil include'lara uy; yeni constraint için soundness argümanını açıklayan yorum bloğu ekle
- **Yorumlar:** *niye*'yi açıkla, ne'yi değil. PR/task ID'leri kod yorumuna yazma — commit mesajına yazılır.

## Bug bildirimi

- **Fonksiyonel bug:** [Issue aç](https://github.com/0xAiBRN/agenticzk/issues/new):
  - Beklenen vs gerçekleşen davranış
  - Tekrar üretme adımı (komut, env, branch/commit hash)
  - Log'lar (secret'leri redact et)
- **Güvenlik zafiyeti:** public issue **AÇMA**. Bkz. [`SECURITY.tr.md`](SECURITY.tr.md).
- **Upstream `arcent-agent-mcp` sorunu:** [o repoda](https://github.com/0xAiBRN/arcent-agent-mcp) aç.

## Katkıların lisansı

Katkı gönderdiğinde, projenin ana lisansı olan **Apache-2.0** altında lisanslandığını kabul etmiş olursun. ZK verifier dosyaları üretilen **GPL-3.0** header'ını korur; o header'a dokunma.

CLA gerekmiyor — bu proje şu an tek-yazar. İlerde multi-maintainer governance gelirse, contributorler lisans değişikliği değerlendirilmeden önce bilgilendirilir.

---

**Son güncelleme:** 2026-05-24
