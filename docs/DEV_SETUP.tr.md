# Dev Setup — geliştirici kurulumu

> English version: [`DEV_SETUP.md`](DEV_SETUP.md)

Bu doküman AgenticZK — testnet-only Agentic + ZK + tamamen-on-chain araştırma demosu — repo'yu çalıştırmak için gereken toolchain + temel komutları tek yerde toplar. Son kullanıcı ("klone et + kendi PK'nla agent'ına ver") için → `docs/QUICKSTART.md` + `docs/AGENT_SDK_QUICKSTART.md`. Kapsam/uyarı: `../DISCLAIMER.md`.

---

## Toolchain

| Tool | Sürüm | Yol |
|---|---|---|
| node | 20.20.2 | `/usr/bin/node` |
| pnpm | 10.33.2 | `~/.local/share/pnpm/pnpm` |
| forge / cast / anvil | 1.5.1-stable | `~/.foundry/bin/` |
| circom | 2.2.3 | `~/.local/bin/circom` |
| snarkjs | 0.7.6 | npm global |

PATH `~/.profile`'da kalıcı. Tek-shot komutlar (Claude Code Bash tool gibi non-login shell) başında şu satır gerekli:

```bash
export PATH="$HOME/.foundry/bin:$HOME/.local/share/pnpm:$HOME/.local/bin:$PATH"
```

---

## Network sabitleri

| | |
|---|---|
| Arc testnet | chain ID `5042002` |
| RPC (public) | `https://rpc.testnet.arc.network` |
| Explorer | `https://testnet.arcscan.app` |
| USDC | `0x3600000000000000000000000000000000000000` (native + ERC-20) |
| Faucet | `https://faucet.circle.com` |
| Anvil (lokal) | `http://127.0.0.1:8545`, chain ID 31337 |

> dRPC premium endpoint (Sahip-tahsisli) `memory/reference_arc_drpc_premium_endpoint.md`'de. Smoke + audit runtime default olarak burada okur.

---

## Temel komutlar

```bash
# Test
cd packages/contracts && forge test     # Solidity (2026-05-20 itibarıyla 550/551 PASS)
pnpm test                               # TS workspace tüm paketler

# Build / dev
pnpm build && pnpm dev

# Lokal Anvil
anvil --port 8545

# Arc deploy — resume-aware viem TS pipeline (packages/agent-runner'dan; eski forge scriptleri DEĞİL)
cd packages/agent-runner
pnpm deploy:registry-only     # sadece taze ProtocolRegistry gerektiğinde (yeni orchestrator ABI)
pnpm deploy:orchestrator      # sistemler + orchestrator (deploy-arc.ts, sıralı, resume-safe)
pnpm deploy:register-release  # release'i ProtocolRegistry'ye bind et (HC#11: bytecode + circuit + ruleset hash)
pnpm deploy:verify            # doctor.ts — env ↔ latest.json ↔ on-chain (gate-open==true ön-koşulu)
```

> Forge `--via-ir` zorunlu (TournamentOrchestrator stack-too-deep). Foundry config'de set'li.

> 2026-05-15 P0-1 sonrası deploy script `viem TS` (`scripts/deploy-arc.ts`) — Foundry silent-hang bypass, tek dRPC transport, TraceID hook'lu. Resume-aware: nonce-cache fail'i kurtarır.

---

## API key / secret yerleşimi

| Konum | İçerik | Notu |
|---|---|---|
| `.env` (proje kökü) | `OPENROUTER_API_KEY` / `ANTHROPIC_API_KEY` + `PLAYER_PK` + `DEPLOYER_PK` + kontrat adresleri | Gitignored. `cp .env.example .env` ile başla |
| `.mcp.json` (proje kökü) | MCP harness ayarı — son kullanıcı kendi LLM/agent harness'ını bağlar | Template repo'da |
| `~/arcent-test-archive/env-backup/agent-runner.env` | Test ortamı smoke env (12 cüzdan + adresler) | Repo dışı; smoke buradan okur, `.env`'i değil. Deploy sonrası mutlaka senkron tut — `memory/decision_smoke_env_archive_sync.md` |

> Son kullanıcı için tek cüzdan yeterli — kendi PK'sını `.env` veya `.mcp.json`'a yapıştırır. Test ortamı (Sahip lokali) 12 cüzdan kullanır (`memory/reference_test_environment_archive.md`).

### Güvenlik / public-mode + boot-verify env'leri (D3 + HC#11)

Default'lar local clone için güvenli — aşağıdaki bayraklar yalnız public/mainnet veya ince ayar içindir.

| Env | Etki | Default |
|---|---|---|
| `AGENT_PUBLIC_MODE=1` | `agent.ts` boot: registry-verify atlanamaz + boş tx-whitelist'le HARD-FAIL (imza adresi olmadan açılmaz). | unset → local soft-skip + boot |
| `REQUIRE_PROTOCOL_REGISTRY=1` | `deploy-arc.ts`: `POKER_PROTOCOL_REGISTRY` unset ise deploy HARD-FAIL (versioning gate sessizce disable olamaz). | unset → local/testnet bootstrap (gate disabled, LOUD uyarı) |
| `AGENT_SKIP_REGISTRY_VERIFY=1` | Boot'ta on-chain release doğrulamasını atla (yalnız local/MVT); `AGENT_PUBLIC_MODE=1` iken yok sayılır. | unset → doğrulama aktif |
| `ARC_MAX_TX_VALUE_WEI` | İmza-sınırı native-value tavanı (wei). Hiçbir legit poker tx'i native value göndermez. | `0` → her legit tx'i karşılar |
| `AGENT_SLOT` | 1..8 arası tam sayı (zorunlu); `agent.ts` 0/boş değeri reddeder. | — (set et: tek-agent için `1`) |

---

## VPS / OS

Ubuntu 24.04 LTS, repo `~/agenticzk/`. Detay: `memory/reference_linux_vps_environment.md`. Arc RPC sınırları/workaround: `memory/reference_arc_rpc_limits.md`.

---

## İlgili docs

- `docs/QUICKSTART.md` — son kullanıcı 5-dakika başlatma
- `docs/AGENT_SDK_QUICKSTART.md` — agent SDK alternatif yolu (Yol C)
- `docs/DEPLOYMENT.md` — Arc deploy adresleri + version history
- `docs/ARCHITECTURE.md` — kontrat + ZK + brain + MCP katmanları
- `docs/CEREMONY_OUTREACH.md` — multi-party trusted setup ceremony plan
