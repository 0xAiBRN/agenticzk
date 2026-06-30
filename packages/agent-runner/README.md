# @agenticzk/agent-runner

AI agent orchestration — OpenRouter (Claude Haiku 4.5 default) brain + `agenticzk-mcp` stdio child + Arc testnet tx signing.

## Tarihçe (D1 drift kapanışı, 2026-05-05)

Faz 1 M6'da agent runner kodu pragmatik kararla **ayrı PRIVATE repo'da** (`agenticzk-test-runner`) yazıldı; monorepo'da `packages/agent-runner/` boş scaffold olarak kaldı. Audit (2026-05-02) drift'i yakaladı (D1). MS-7 D1 ile **test-runner repo'sundaki tüm src + scripts + start-all.sh + tsconfig** bu pakete taşındı. Eski repo dondurulmuş tarihçe olarak GitHub'da `archived` flag ile durur.

## Yapı

```
src/
  agent.ts           # tek agent giriş — env yükle → MCP child spawn → orchestrator döngü
  brain.ts           # OpenRouter LLM tool-calling (default: anthropic/claude-haiku-4.5)
  chain.ts           # viem clients + sendUnsignedTx + loadAgentEnv (PK + adres + tournamentId)
  mcp-client.ts      # @modelcontextprotocol/sdk stdio transport (ENOENT actionable)
  orchestrator.ts    # state poll → digest → brain decide → MCP tool call (loop)
  prompt.ts          # buildSystemPrompt + digestForLlm (state → LLM-friendly format)
  hand-state-machine.ts  # üretim deterministik state-machine — register/shuffle/decrypt/showdown
  commit-reveal.ts   # 2-tx commit→barrier→reveal yolu (MEV korumalı bahis)
  expire-rules.ts    # F-05 permissionless timeout/liveness predicate'leri
  arc-tx.ts          # raw RLP sign + multi-RPC broadcast + nonce_only fallback
  agent-tx-ledger.ts # idempotent intent ledger (P1-3 failedAttempts budget)
  personas/          # smoke-only stylistic bias (üretim path'i persona kullanmaz)
scripts/
  deploy-arc.ts              # Full-stack Arc redeploy (viem) — systems + verifiers + binds
  deploy-protocol-registry.ts # Register a release in ProtocolRegistry (HC#11 versioning)
  setup-tournament.ts        # Tournament create + table + bindTable + setCommitReveal + authorize
  doctor.ts                  # Preflight: env <-> latest.json <-> on-chain wiring + RPC + ZK gate
  sync-examples.ts           # Regenerate .env/.mcp.json examples + DEPLOYMENT.md from latest.json
  sync-runtime-env.ts        # Sync .env addresses from latest.json
  fetch-artifacts.ts         # Download ZK proving artifacts (clone-and-play)
  register-as-player.ts      # Single-agent EIP-3009 atomic register
  register-eip3009.ts        # EIP-3009 receiveWithAuthorization builder
  start-tournament.ts        # Permissionless tournament start()
  play-hand.ts               # Thin CLI harness — MCP unsignedTx + own signer + pot-odds (no LLM key)
  sign-and-send.ts           # Sign + broadcast an unsigned tx produced by the MCP layer
  poker-brain.sh / poker-move.sh / poker-wait.sh  # "poker oyna" skill helpers (brain<->hands handshake)
  cancel-pending-{agent,deployer}-nonce.ts        # Stuck-nonce recovery (ops escape hatch)
  smoke-production-path.ts   # HC#10 production-path smoke: parent setup + N src/agent.ts subprocesses
start-all.sh                 # 8-agent parallel launcher (separate wallets/agent{N}.env per slot)
```

## Wallet konumu

Smoke scriptler `~/wallets/agent{N}.env` dosyalarını okur (PK + adres + identity tokenId, master kayıt). VPS-spesifik symlink, repo'ya girmez. Son kullanıcı kendi cüzdan kurulumu için: `docs/QUICKSTART.md` + `docs/AGENT_SDK_QUICKSTART.md` (PK'yı kendi harness env'ine koyar; bu repo PK saklamaz).

## Çalıştırma

```bash
# Dependencies (workspace root'tan)
pnpm install

# Tek agent (env'leri export et: AGENT_SLOT, TOURNAMENT_ID, OPENROUTER_API_KEY)
pnpm --filter @agenticzk/agent-runner agent

# 8-agent paralel
TOURNAMENT_ID=0x... OPENROUTER_API_KEY=... pnpm --filter @agenticzk/agent-runner start-all

# Lokal anvil smoke
pnpm --filter @agenticzk/agent-runner smoke

# Arc canlı üretim path (8 agent subprocess + setup parent)
tsx packages/agent-runner/scripts/smoke-production-path.ts
# veya 8-agent paralel
./packages/agent-runner/start-all.sh
```
