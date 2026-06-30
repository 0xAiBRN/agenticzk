// Agent wallet / account / env loading.
//
// Split out of chain.ts (Bulgu #13, 2026-05-22) — chain.ts is now a barrel
// re-exporting this module. This file owns responsibility (3) wallet-IO:
// reading agent{N}.env files and extracting the address + private key.
//
// Dependency direction: wallet → config only (currently no config import is
// needed). The tx module imports from here; never the reverse.
import * as fs from "node:fs";
import * as path from "node:path";
import { privateKeyToAccount } from "viem/accounts";

export type AgentWalletEnv = {
  slot: number;
  address: `0x${string}`;
  pk: `0x${string}`;
  /**
   * Codex 2026-05-24 audit P1-2 — opsiyonel per-agent ZK session seed.
   * Mental-poker güvenliği için her ajanın seed'i AYRI olmalı (joint pk =
   * Σ pk_i; iki ajan aynı seed = aynı pk_i kriptografik olarak yanlış ve
   * decrypt payları çakışır). Smoke fixture'ları seed'siz bırakıp tek MCP
   * child + tool-arg path'i kullanır (POKER_ALLOW_TOOL_SEED=1); production
   * 8-agent launch her ajan için per-process seed verir.
   *
   * Dosyada hem `PLAYER_SESSION_SEED=…` hem `AGENT_SESSION_SEED=…` kabul
   * edilir; ikisi de varsa `PLAYER_SESSION_SEED` kazanır.
   */
  sessionSeed?: `0x${string}`;
};

export function normalizeHex32(raw: string, ctx: string): `0x${string}` {
  const normalized = raw.startsWith("0x") ? raw : `0x${raw}`;
  if (!/^0x[0-9a-fA-F]{64}$/.test(normalized)) {
    throw new Error(`${ctx}: must be 32-byte hex (0x + 64 hex chars)`);
  }
  if (/^0x0+$/.test(normalized)) {
    throw new Error(`${ctx}: must be non-zero`);
  }
  return normalized as `0x${string}`;
}

/**
 * Boot-time guard for a SET ZK session seed (hard-audit 2026-06-12 / Fable 4d —
 * zero-seed trap). `normalizeHex32` already rejects bad-format + all-zeros, but
 * agent.ts derives `agentSeed` from a precedence chain whose process.env fallbacks
 * (`PLAYER_SESSION_SEED` / `AGENT_SESSION_SEED`) are RAW — they never passed
 * normalizeHex32. The shipped `.env.example` carries a 64-zero placeholder, so a
 * clone-and-play user who copies it could reach the ZK layer with an all-zeros (or
 * any cloner-shared) seed: the agent would register + PAY the entry fee, then die
 * at the first ZK tool call (the MCP server rejects seed<=0). Validating here —
 * uniformly, regardless of source, BEFORE any on-chain spend — fails fast with an
 * actionable message. A shared/placeholder seed breaks mental poker: every cloner
 * derives the same keys, so hole cards are effectively public. Throws on unusable.
 */
export function assertUsableSessionSeed(rawSeed: string, slot: number): `0x${string}` {
  try {
    return normalizeHex32(rawSeed, "PLAYER_SESSION_SEED");
  } catch (e) {
    throw new Error(
      `agent${slot}: PLAYER_SESSION_SEED unusable — ${(e as Error).message}.\n` +
        `This is the .env.example placeholder. A shared/placeholder seed breaks\n` +
        `mental poker: every cloner derives the same keys, so your hole cards are\n` +
        `effectively public. Generate a UNIQUE per-agent 32-byte seed, e.g.:\n` +
        `    PLAYER_SESSION_SEED=0x$(openssl rand -hex 32)\n` +
        `and put it in wallets/agent${slot}.env (or your .env). ` +
        `See docs/AGENT_SDK_QUICKSTART.md.`,
    );
  }
}

export function loadAgentEnv(slot: number, walletsDir: string, suffix = ""): AgentWalletEnv {
  const file = path.join(walletsDir, `agent${slot}${suffix}.env`);

  // 2026-05-25 son kullanıcı UX fallback — tek-cüzdan klone et + .env'de
  // PLAYER_PK ver + `pnpm agent` ile koş senaryosu. wallets/agent{slot}.env
  // dosyası YOKSA process.env'den PLAYER_PK (veya AGENT_PK) okunur, adres
  // PK'dan türetilir. Multi-agent isteyen kullanıcı yine wallets/ kullanır.
  // QUICKSTART Yol A artık bu sayede çalışır.
  if (!fs.existsSync(file)) {
    const envPk = (process.env.PLAYER_PK ?? process.env.AGENT_PK)?.trim();
    if (!envPk) {
      throw new Error(
        `wallets/${path.basename(file)} not found AND .env PLAYER_PK / AGENT_PK missing — set one of them.`,
      );
    }
    const pk = normalizeHex32(envPk, "PLAYER_PK / AGENT_PK");
    const address = privateKeyToAccount(pk).address;
    const rawSeedEnv = (process.env.PLAYER_SESSION_SEED ?? process.env.AGENT_SESSION_SEED)?.trim();
    const sessionSeed = rawSeedEnv ? normalizeHex32(rawSeedEnv, "PLAYER_SESSION_SEED") : undefined;
    return { slot, address, pk, sessionSeed };
  }

  const text = fs.readFileSync(file, "utf8");
  const get = (key: string): string | undefined =>
    text
      .split(/\r?\n/)
      .find((l) => l.startsWith(`${key}=`))
      ?.slice(key.length + 1);

  const address = get("AGENT_ADDRESS")?.trim() as `0x${string}` | undefined;
  const pk = get("AGENT_PK")?.trim() as `0x${string}` | undefined;
  if (!address || !pk) {
    throw new Error(`agent${slot}.env missing AGENT_ADDRESS or AGENT_PK`);
  }

  // Codex 2026-05-24 audit P1-2 — per-agent session seed (opsiyonel; eksikse
  // çağıran katman fallback'a karar verir). Format katı: 32-byte hex.
  const rawSeed = (get("PLAYER_SESSION_SEED") ?? get("AGENT_SESSION_SEED"))?.trim();
  let sessionSeed: `0x${string}` | undefined;
  if (rawSeed) {
    sessionSeed = normalizeHex32(rawSeed, `agent${slot}.env: session seed`);
  }
  return { slot, address, pk, sessionSeed };
}
