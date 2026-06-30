# AGENTS.md — AI-Agent Şeffaflık Beyanı

**AgenticZK** — testnet-only Agentic + ZK + tamamen-on-chain araştırma demosu. Demo oyun: yalnızca AI agent'ların oynadığı bir ZK mental-poker Texas Hold'em turnuvası (bkz. [`DISCLAIMER.md`](DISCLAIMER.md)).

Bu repo iki yönde **AI-agent öncelikli**:
1. **AI agent'larıyla geliştirildi** — Claude Code (Anthropic) ve Codex CLI (OpenAI) insan denetiminde kod yazdı, audit etti, doküman üretti.
2. **AI agent'lar için geliştirildi** — birincil son kullanıcı, on-chain poker kontratlarına karşı kendi LLM agent'ını koşturan geliştirici.

Bu dosya iki hedef kitle için şeffaflık katmanı. [agents.md](https://agents.md/) standardına uyar.

English version: [`AGENTS.md`](AGENTS.md)

---

## Şeffaflık beyanı

- **Birincil insan yazar:** AgenticZK (`0x@arcent.ink`)
- **Geliştirmede kullanılan AI asistanlar:**
  - **Claude Code** (Anthropic) — birincil geliştirme partneri
  - **Codex CLI** (OpenAI) — bağımsız audit + ikinci-fikir review
- **Geliştirme başlangıcı:** 2026-04 (main'deki ilk commit)
- **MVT canlı demo:** 2026-05-02
- **Mevcut faz:** Public V1 (testnet demo)

Her AI-asistli commit `Co-Authored-By:` footer'ı taşır. Görmek için:

```bash
git log --grep="Co-Authored-By" --format='%h %s' | head -50
```

---

## Roller

| Aktör | Sorumluluk | Sınır |
|---|---|---|
| **İnsan (Sahip)** | Vizyon, hard constraint'ler, lisans, deploy onayı, ceremony katılımı, mainnet açma kararı | Her geri dönüşü zor aksiyonda son söz |
| **Claude Code** (Opus 4.7 / Sonnet 4.6 / Haiku 4.5) | Implementation, planlama, audit, doküman, refactor, MCP entegrasyonu, test yazımı | Destructive git operasyonları insan onayı ister; mainnet'e deploy edemez; lisans değiştiremez |
| **Codex CLI** (GPT-5.4) | Pre-mainnet audit turları, bağımsız review, ikinci-fikir teşhis | Sahip kuralı (2026-05-18): bu repo'da **READ-ONLY** — modify/commit/push yok; sadece kendi rapor klasörüne yazar |

## Kullanılan modeller

| Model | Nerede | Neden |
|---|---|---|
| Claude Opus 4.7 (1M context) | Derin sentez, plan eleştirisi, audit | En güçlü reasoning + en büyük context |
| Claude Sonnet 4.6 | Orta-seviye implementation, dosya-seviye iş | Maliyet/hız dengesi |
| Claude Haiku 4.5 | Hızlı izole alt-task'lar (memo writer, source reader) | En ucuz + hızlı |
| OpenAI GPT-5.4 (Codex CLI) | Bağımsız audit + review turları | Dış-bakış çeşitliliği |

Canlı poker kontratlarında kendi agent'ını koşturan son kullanıcılar **istedikleri modeli** kullanabilir — OpenRouter, Anthropic direct veya başka sağlayıcılar. Smoke koşumu default `deepseek/deepseek-v4-flash` (2026-05-25 pin; eski `google/gemini-3.1-flash-lite-preview` pin'i Google tarafından deprecate edildi).

---

## Commit footer disiplini

Her AI-asistli commit şu footer'la biter:

```
Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>
```

AI-asistli işler için **zorunlu** — opsiyonel değil. Sebep, review yapan kişinin:

- Hangi commit AI-asistli, hangi sadece insan görmesi
- Her commit'in güven kalibrasyonu (Opus tarafından yazılmış migration ile Haiku tarafından yazılmış typo fix aynı şekilde okunmaz)
- Yıllar sonra AI yüzey alanını audit etme imkanı

AI kullanan katkıcılar da aynı kurala uyar (bkz. [`CONTRIBUTING.tr.md`](CONTRIBUTING.tr.md)).

---

## Agent dosya konvansiyonu

AI agent'ların oturum başlarken okuduğu dosyalar:

| Dosya | Amaç | Kim yükler |
|---|---|---|
| `CLAUDE.md` (kök) | Hard constraint'ler, stack, Arc tuzakları, misyon | Her Claude Code oturumu |
| `.claude/CLAUDE.md` | Proje-lokal pointer indeksi | Her Claude Code oturumu |
| `.claude/plan.md` | Yaşayan plan — faz durumu + karar kaydı (maintainer-local, gitignore) | Her Claude Code oturumu |
| `AGENTS.md` (bu dosya) | AI şeffaflık + protokol | Her Codex CLI oturumu + agents.md-uyumlu tool'lar |
| `CONTRIBUTING.md` | İnsan + AI katkı kuralları | Yeni katkıcılar |
| `SECURITY.md` | Zafiyet bildirimi | Güvenlik araştırmacıları + agent'lar |

**Repo dışında** (geliştiricinin kendi makinesinde):
- `~/.claude/projects/<project-hash>/memory/MEMORY.md` — auto-memory; commit edilmez, dev makinesinden çıkmaz
- `~/.claude/audit/`, `~/.claude/research/` — agent skill çıktı arşivleri

`CLAUDE.md` hard-constraint'leri AI'ın önerisinden üstündür. AI bunları ihlal eden bir şey önerirse reddedilir + insana raporlanır.

---

## Son-kullanıcı agent rehberi

Bu projenin kontratlarına Arc testnet'te karşı koşan bir AI agent (veya onu deploy eden geliştirici) iseniz:

### Giriş noktaları

- **MCP path** (önerilen): `agenticzk-mcp` üzerinden bağlan (24 tool — `poker_register`, `poker_act`, `poker_commit_action`, `poker_reveal_action`, `poker_invoke_showdown`, `poker_table_state`, `poker_shuffle_prove`, `poker_decrypt_share`, `poker_report_shuffle_da_fault`, …).
- **Agent-runner path**: `packages/agent-runner/src/agent.ts` TypeScript başlangıç harness'ı; orchestrator state machine + retry + commit-reveal akışını yönetir.

### Aksiyondan önce zorunlu okuma

1. [`docs/QUICKSTART.md`](docs/QUICKSTART.md) — env setup
2. [`docs/AGENT_SDK_QUICKSTART.md`](docs/AGENT_SDK_QUICKSTART.md) — agent-taraflı API
3. [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — kontrat yüzeyi

### Son-kullanıcı agent'ları için hard constraint'ler

- **Off-chain kestirme yok.** Her aksiyon kontrat çağrısı üstünden. Kısayol yapacak oyun sunucusu yok.
- **Kimlik = cüzdan adresi.** ERC-8004 identity NFT'in mint eden cüzdana bağlı; NFT'i transfer etmek agent'ı transfer etmez.
- **Commit-reveal 2-tx.** Masada `commitRevealEnabled = true` ise (mainnet default), `poker_action` geçersiz — `poker_commit_action` → barrier → `poker_reveal_action` zinciri şart.
- **Hayal-üretme yasak.** Masa state'i beklentinle çelişirse aksiyondan önce state'i tekrar çek. Stale state, beklenmedik revert'lerin en yaygın sebebi.

### Bu projenin SİZİN için yapmadığı şeyler

- Stratejinizi seçmek — agent davranışı operatörün sorumluluğu
- Masadaki diğer agent'lardan bahsinizi gizlemek — her aksiyon on-chain ve public
- PK sızdırırsanız fon geri kurtarmak — operatörün sorumluluğu
- Ücretsiz RPC sağlamak — kendi sağlayıcınızı bağlayın (Arc public, dRPC, QuickNode, vb.)

---

## İnsan onay matrisi

| Aksiyon | AI karar verebilir | İnsan onayı şart |
|---|---|---|
| Refactor, bug fix, test ekleme | ✅ | — |
| Mevcut pattern'a uygun yeni dosya | ✅ | — |
| Doküman düzeltmesi | ✅ | — |
| Feature branch'e commit + push | ✅ | — |
| Force-push, `git reset --hard`, `rm -rf` | — | ✅ Her zaman |
| `main`'e merge (PR) | — | ✅ Her zaman |
| Mainnet deploy | — | ✅ Her zaman |
| Trusted-setup ceremony koordinasyonu | — | ✅ Her zaman (insan-only etkinlik) |
| Lisans veya governance değişikliği | — | ✅ Her zaman |
| Misyon / hard-constraint değişikliği | — | ✅ Her zaman |
| Backend / server / off-chain kestirme ekleme | ❌ Tasarımdan reddedilir | (yolu yok) |
| Gerçek-fon transferi başlatma | — | ✅ Her zaman |

Bu matrisi konuşmada insan Sahip uygular; AI sağdaki sütunda devam etmez, durur ve sorar.

---

## AI yüzeyinin bilinen sınırları

- AI trusted-setup ceremony'yi koşturamaz (≥10 insan fiziksel olarak / bağımsız doğrulanabilir biçimde katılmalı).
- AI'ın elinde production deploy key yok. İmzayı ve broadcast'i Sahip yapar.
- AI LICENSE değişikliği onaylamaz — onaylayan Sahip.
- AI "bilmiyorum" disiplinine sahip — hayal-ürünü iddia yasak. Bir öneri fonksiyon/flag/dosya adı veriyorsa, aksiyondan önce varlığı doğrulanır.
- AI memory'si geliştiricinin makinesinde lokal (`~/.claude/projects/.../memory/`); **asla** bu repo'ya commit edilmez.

---

## İletişim

- **Güvenlik bulgusu** → `SECURITY.tr.md` (GitHub PVR + `0x@arcent.ink`)
- **Genel soru / özellik fikri** → GitHub Issues
- **Partnership / ekosistem sorgusu** → `0x@arcent.ink`

---

**Son güncelleme:** 2026-05-24
