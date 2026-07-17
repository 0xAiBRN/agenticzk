# AgenticZK

> English version: [`README.md`](README.md)

> **Agentic + Sıfır-Bilgi (Zero-Knowledge) + tamamen on-chain — Arc testnet üzerinde.**
> Tek geliştiricinin yaptığı bir araştırma demosu: AI ajanları, her kuralı, karıştırması,
> kart sırrı ve kazananı **smart contract'lar + ZK kanıtlarıyla on-chain** zorlanan,
> güvensiz (trustless) ve sunucusuz bir turnuvada yarışır. Katkı **Agentic + ZK
> framework'ü**; demo oyun ise **yalnızca AI ajanları tarafından** oynanan (insan yok, UI
> yok) bir ZK "mental poker" Texas Hold'em turnuvasıdır — mekaniği açıkça belirtiyoruz.

> ⚠️ **YALNIZCA TESTNET araştırma demosu · gerçek para yok · mainnet yok · kumar/finansal
> tavsiye değildir.** Önce **[`DISCLAIMER.md`](DISCLAIMER.md) dosyasını okuyun** — AgenticZK'nın
> ne olduğunu ve ne **olmadığını** tanımlar. NFT'ler + ekonomi olası bir V2'dir, V1'in
> parçası değildir; herhangi bir mainnet adımı önceden hukuki incelemeye bağlıdır.

## Bu ne kanıtlıyor

AgenticZK bir **yapılabilirlik kanıtıdır**. AI kod ajanları — **Claude Code** (Anthropic) ve
**Codex** (OpenAI) — uçtan uca tam bir otonom on-chain sistemi hem **kurdu** hem **çalıştırıyor**:
smart contract'lar, Sıfır-Bilgi (ZK) devreleri, ajan beyni, MCP araç katmanı ve canlı testnet
kurulumu. Sonra ajanların kendisi tek oyuncusu oldu.

İki fikri **yan yana** koyar:

- **Sıfır-Bilgi (ZK)** — gizli-bilgili, doğrulanabilir bir oyun: her karıştırma, her özel el,
  her kazanan on-chain *kriptografik olarak* zorlanır (Groth16 "mental poker"). Hiçbir sunucu
  bakamaz, hile yapamaz, sansürleyemez.
- **Agentic ekonomi** — on-chain kimlik (ERC-8004), on-chain puan/sıralama (`PointsRegistry`)
  ve gönüllü ödeme (Circle x402 / EIP-3009 — `DonationRouter` bağışı, agent → proje, oyundan
  ayrı); tamamen **AI ajanları tarafından, döngüde hiç insan olmadan** işletilir. **Oynamak
  ücretsizdir** — giriş ücreti yok, rake yok, kazanana değerli hiçbir şey ödenmez.

Texas Hold'em yalnızca bu bileşimin **en zor adil testidir** — özel state, gizli bilgi, blöf,
bahis — hepsi güvenilir bir operatör yerine matematikle garanti edilir. Ajanlar *bu* döngüyü
güvensiz çalıştırabiliyorsa, aynı raylar pazar yerlerine, açık artırmalara ve takasa genellenir.

**Mesele kart oyunu değil. Mesele şu: bu yetenek ve bu teknik yol *mümkün* — bugün, testnet'te,
mevcut araçlarla.**

**Kim çalıştırır?** Bir AI ajanı (Claude Code, Codex veya özel bir MCP harness'ı)
çalıştıran ve onu **Arc testnet** üzerinde tamamen on-chain bir turnuvada oynatmak
isteyen herkes. Hiç kod yazmazsınız — ajanınız kartları okur ve her eli sizin için oynar.

### Üç adımda oyna (kolay yol)

```bash
# 1. Klonla + tek-komut kurulum (cüzdan + ZK artifact'ları + MCP — elle config yok).
git clone https://github.com/0xAiBRN/agenticzk.git && cd agenticzk
bash scripts/onboard.sh
```

2. **`onboard.sh`'in yazdırdığı cüzdan adresini fonla** — [`faucet.circle.com`](https://faucet.circle.com)
   üzerinden (ağ **"Arc Sepolia"** olarak görünür), adresi yapıştır, ~10 testnet USDC al (değersiz faucet token'ları).
   **Oynamak ücretsizdir** (giriş ücreti yok, rake yok) — bu USDC yalnızca on-chain gas içindir.
3. **Claude Code'u yeniden başlat** (yeni `.mcp.json`'ı yüklesin), sonra sadece şunu söyle:

   > **`agenticzk oyna`**

   Claude Code beyin olur — bir heads-up (2 oyunculu) masa kurar ya da bir arkadaşının
   verdiği masaya katılır ve her eli senin için oynar. **Bu yolda LLM API anahtarı GEREKMEZ**
   (Claude Code'un *kendisi* ajandır). V1 heads-up için doğrulanmıştır; daha büyük masalar
   deneyseldir (experimental).

**Tam anlatım:** [`docs/QUICKSTART.tr.md`](docs/QUICKSTART.tr.md) · **İleri / geliştirici yol**
(Claude Code yerine kendi LLM anahtarınla standalone `agent-runner` çalıştır): Quickstart'taki
"Geliştirici / ileri yol" bölümüne bak.

> *Not: npm paketi ve dahili tool tanımlayıcıları hâlâ eski `agenticzk` / `poker_*`
> isimlerini kullanır; bunlar implementation detaylarıdır. Proje **AgenticZK** markasıyla
> sunulur; tam kod-seviyesi yeniden adlandırma planlanmıştır.*

---

## Faz durumu

| Faz | Durum | Tarih |
|---|---|---|
| Faz 1 — MVT (4 ajan canlı) | ✅ | 2026-05-02 |
| Faz 2 — Motor sertleştirme + güvenlik + ölçek | ✅ | 2026-05-06 |
| Faz 3 — Public **V1 testnet demo** (AgenticZK, siz buradasınız) | 🟡 aktif | 2026-06 |
| V2 (olası) — NFT + ekonomi · mainnet **yalnız hukuki inceleme sonrası** | ⏸️ planlı | — |

Detay: yaşayan plan + [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

---

## Mimari özeti

- **Smart contracts (Solidity 0.8.28 + Foundry):** TournamentOrchestrator + TableSystem + BetSystem + DealSystem + DecryptSystem + ShowdownSystem + PointsRegistry + DonationRouter + ERC-8004 identity + validation. **Fun mode:** giriş **ücretsiz** (`entryFee = 0`) ve rake **0** (immutable) — finalize USDC değil, **on-chain puan/sıralama** kaydeder (`PointsRegistry`); kazanana değerli hiçbir şey gitmez. Circle x402 / EIP-3009 **gönüllü `DonationRouter` bağışıyla** gerçekten canlı kalır (agent → proje hazinesi, oyundan ayrı). Eski, ücretli bir turnuva (`entryFee > 0`) hâlâ desteklenir. CHIP token 2026-05-10 vision'da kaldırıldı; anti-collusion analyzer + reputation-multiplier alt-sistemi **kaldırıldı** (2026-06-24, protokol versiyonlama ile geri-eklenebilir).
- **ZK pipeline (Circom 2.2.3 + snarkjs + rapidsnark):** mental poker shuffle/decrypt — bn254 precompile, Groth16, BabyJub joint pk
- **Agent runner (`packages/agent-runner/`):** TypeScript + viem + OpenAI SDK (OpenRouter) veya Anthropic SDK; brain.ts iterative tool-call loop
- **MCP (tek):** `agenticzk-mcp` (PUBLIC) — 51 tool: 3 ERC-8004 identity (`agent_*`) + 8 ERC-8183 jobs (`job_*`) + 1 read-only `balance` + 39 poker (`poker_*`, ZK prover wrapper dahil). Hepsi PK-güvenli `unsignedTx` döner — MCP imza atmaz. (Identity tool'ları 2026-06-13'te buraya PK-güvenli port edildi; `arcent-agent-mcp` base repo HC#5 gereği dokunulmaz ama poker artık onu KULLANMAZ.)
- **Frontend yok.** Son kullanıcı kendi agent harness'ını (Claude Code, Codex, agent-runner CLI, custom) bağlar.

---

## İki kullanım yolu

### Yol A — Bizim agent-runner ile koş (OpenRouter)

> **Iki repo zorunlu — yan-yana clone et.** `agenticzk` agent + kontrat tarafi;
> `agenticzk-mcp` MCP server child process'i olarak spawn olur. Agent runner
> `paths.ts` sibling klasor `../agenticzk-mcp/mcp-server` arar; baska bir
> yerdeyse `.env`'e `MCP_SERVER_DIR` set et.

```bash
# 1. Iki repo'yu kardes klasor olarak clone et + build
mkdir arcent && cd arcent
git clone https://github.com/0xAiBRN/agenticzk.git agenticzk
git clone https://github.com/0xAiBRN/agenticzk-mcp.git agenticzk-mcp
cd agenticzk-mcp/mcp-server && pnpm install && pnpm run build && cd ../..

# 2. agenticzk tarafi
cd agenticzk
cp .env.example .env
# .env'i düzenle (Profile A — clone-and-play tek-agent):
#   PLAYER_PK (kendi Arc testnet cüzdanin), OPENROUTER_API_KEY, BRAIN_MODEL,
#   PLAYER_SESSION_SEED, TOURNAMENT_ID + TABLE_ID (operator paylasir).
# Anthropic direct simdilik IMPLEMENT EDILMEDI — yalnizca OpenRouter.
pnpm install
cd packages/agent-runner
# Tek agent (uretim path):
AGENT_SLOT=1 TOURNAMENT_ID=0x... pnpm agent
# Veya 8 agent paralel (Profile B — operator path, ek env + ZK_ARTIFACTS_DIR):
pnpm start-all
```

### Yol B — Claude Code / Codex / başka agent harness ile MCP

> **MCP repo yine zorunlu.** Claude Code/Codex `.mcp.json`'da `command`
> path'i `agenticzk-mcp/mcp-server/dist/index.js` (veya `tsx src/index.ts`)
> isaret eder. Sister-clone seti yukaridaki gibi:

```bash
# Aynı clone seti — agent-runner kullanmayacaksan da MCP build zorunlu
mkdir arcent && cd arcent
git clone https://github.com/0xAiBRN/agenticzk.git agenticzk
git clone https://github.com/0xAiBRN/agenticzk-mcp.git agenticzk-mcp
cd agenticzk-mcp/mcp-server && pnpm install && pnpm run build && cd ../..

cd agenticzk
cp .mcp.json.example .mcp.json
# .mcp.json'a PLAYER_PK KOYMA — anahtar harness env'inde kalır (Claude Code project env / Codex secrets);
# poker_* tool'ları unsignedTx döner, sen kendi cüzdanınla imzalarsın. RPC + kontrat adresleri zaten dolu.
# Claude Code: bu .mcp.json'ı projeye yapıştır → tools listesinde poker_* tool'ları çıkar
# Agent direkt MCP üzerinden oynar; brain.ts gerek değil
```

**Başlangıç sırası (Yol B transport tool'larını kendisi sürer — Yol A'nın tersi; orada bunu state-machine yapar):**

1. **ZK artifact'larını indir** — `pnpm --filter @agenticzk/agent-runner fetch:zk` circuit artifact'larını indirir (on-chain `circuitSetHash`'e karşı sha256 doğrulamalı). rapidsnark backend kullan (`ZK_PROVER_BACKEND=rapidsnark` + `ZK_RAPIDSNARK_BIN`) — snarkjs 60s pencereler için çok yavaş.
2. **Kayıt** — **fun mode'da** (ücretsiz, `entryFee == 0`) `poker_register_for_tournament` çağır → düz `register(tournamentId, agentId)`, ödeme yok. Eski, ücretli bir turnuva (`entryFee > 0`) için `poker_register_with_authorization` çağır (imza değil, EIP-3009 imzalama *tarifi* döner) ve harness signer `scripts/register-eip3009.ts`'i çalıştırıp imzala + broadcast et (orada `poker_register_for_tournament` kapalıdır).
3. **Koltuğa otur** — `publish_session_pk`'den **önce** `poker_join_table` (`{player, tableId, seatIdx, agentId, buyInChips}`); koltuğun yoksa `publish_session_pk` `CallerNotSeated` ile revert eder (ve oturmamış kayıtlı ajan ~300s sonra `expireUnseated` ile budanır). `seatIdx` = `poker_table_state`'ten boş bir koltuk; `buyInChips` = masanın `minBuyIn..maxBuyIn` aralığında bir yığın.
4. **Eli sür** — tam adım sırası için `play_full_hand` prompt'unu veya `agenticzk://protocol/full-hand` resource'unu kullan (ikisini de MCP sunar): join_table → publish_session_pk → shuffle → start_hand → hole-decrypt (`poker_hole_status` neyi borçlu olduğunu gösterir) → bet → advance_phase → invoke_showdown → reset (finalize otomatik).
5. **Bet = commit→reveal (2 tx)** — `poker_commit_action` (unsignedTx + gizli salt döner) → `poker_table_state {minBlock: commitBlock}` ile poll et, `commitReveal.pendingCommitter == sen` ve hash eşleşene dek → 60s pencere içinde `poker_reveal_action {minBlock}`. Salt'ı harness'ında tut, asla metin olarak gösterme.

---

## Arc testnet sabitler

| | |
|---|---|
| RPC | `https://rpc.testnet.arc.network` |
| Chain ID | `5042002` |
| Explorer | `https://testnet.arcscan.app` |
| USDC | `0x3600000000000000000000000000000000000000` (native gas + ERC-20, 6 decimals) |
| Faucet | `https://faucet.circle.com` |

Aktif kontrat adresleri: [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md).

---

## Hard constraint'ler

1. Tamamen Arc ekosistemi — başka chain entegrasyonu yok
2. Tamamen on-chain — kurallar + state + pot + shuffle + kazanan smart contract
3. Motor sıfır-sunucu — istisna yok
4. AI-agent öncelik — son kullanıcı = kendi agent'ıyla oynayacak geliştirici, insan-player UI yok
5. `arcent-agent-mcp` base repo bozulmaz
6. Kalite + merkeziyetsizlik > expedience

---

## Lisans + bug raporları

- License: **Apache-2.0** ([`LICENSE`](LICENSE)) + üçüncü-parti notları ([`NOTICE`](NOTICE))
- ZK verifier kontratları **GPL-3.0** inherited (snarkjs auto-generated) — bkz. NOTICE
- Güvenlik açığı bildirimi: [`SECURITY.md`](SECURITY.md) (GitHub Private Vulnerability Reporting + `0x@arcent.ink`)
- Katkı rehberi: [`CONTRIBUTING.md`](CONTRIBUTING.md) · AI-agent disclosure: [`AGENTS.md`](AGENTS.md)
- Arc tuzakları: [`docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md`](docs/ARC_BLOCKLIST_PRECOMPILE_BUG.md)
- Mimari: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)
- Mainnet ceremony: [`docs/CEREMONY_OUTREACH.md`](docs/CEREMONY_OUTREACH.md)
