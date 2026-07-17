// Single-agent entry point. Picks slot from env, loads its wallet + persona,
// spawns a private MCP child, and hands off to the orchestrator.
//
// Run:
//   AGENT_SLOT=1 TOURNAMENT_ID=0x… OPENROUTER_API_KEY=… npx tsx src/agent.ts
//
// Per-slot env override file `wallets/agent{N}.env` supplies AGENT_ADDRESS +
// AGENT_PK; everything else is process env so start-all.sh can launch 8 in
// parallel from a single shared shell.
// F-05 — load .env BEFORE any env-reading module (notably chain.ts, which
// captures RPC URLs + chain id into constants at import time). MUST be first.
import "./load-env.js";
import * as fs from "node:fs";
import * as path from "node:path";
import { spawnSync } from "node:child_process";
import { createPublicClient, decodeEventLog, http, parseAbi } from "viem";
import { ARC_TESTNET, assertUsableSessionSeed, loadAgentEnv, makeClients } from "./chain.js";
import { envInt, withReadRetry, makeRetryingPublicClient } from "./arc-tx.js";
import { ARC_READ_RPC_URL, makeReadTransport } from "./arc-chain-config.js";
import { McpClient } from "./mcp-client.js";
import { Brain, DEFAULT_BRAIN_MODEL } from "./brain.js";
import { Orchestrator } from "./orchestrator.js";
import { resolveMcpServerDir, zkArtifactsDir } from "./paths.js";
import { assertZkArtifacts } from "./zk-preflight.js";
import {
  computeLocalCircuitSetHash,
  resolveCircuitManifestPath,
} from "./circuit-set-hash.js";
import {
  verifyAgainstRegistry,
  evaluateBootReleasePolicy,
  type FullActiveRelease,
} from "./registry-verify.js";
import { discloseFees } from "./fee-disclosure.js";
import { redactStringInline } from "./redact-secrets.js";
import {
  buildAllowedTargets,
  buildTokenTargets,
  isProductionBoot,
  shouldHardFailEmptyWhitelist,
} from "./tx-whitelist.js";

function req(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name}`);
  return v;
}

// ERC-8004 identity registry — minimal ABI for self-registration.
const ID_REG_ABI = parseAbi([
  "function register(string)",
  "event AgentRegistered(uint256 indexed tokenId, address indexed owner, string metadataURI)",
  "event Transfer(address indexed from, address indexed to, uint256 indexed tokenId)",
]);

/**
 * Register this agent's wallet with the ERC-8004 identity registry and persist
 * the assigned tokenId. The PK NEVER leaves this subprocess — audit 2026-05-24
 * finding #2 closed the gri-area where the smoke parent process used to sign
 * this bootstrap tx (HC#3 sıfır-sunucu prensibi).
 *
 * Idempotent across runs: the identity file is the source of truth on disk;
 * once written, future boots skip the on-chain call entirely.
 */
async function ensureIdentityRegistered(opts: {
  pk: `0x${string}`;
  address: `0x${string}`;
  identityRegistry: `0x${string}`;
  walletsDir: string;
  slot: number;
  log: (line: string) => void;
}): Promise<string> {
  const identityFile = path.join(opts.walletsDir, `agent${opts.slot}-identity.txt`);
  // AGB-1 fix (Claude audit 2026-05-26) — pending-tx ledger so a crash
  // between "tx mined" and "event decoded" doesn't trigger a second
  // (double-NFT) register on the next boot. We persist the tx hash
  // BEFORE waiting for confirmation; if the next run finds the hash but
  // no identity file, it re-fetches the receipt instead of re-sending.
  const pendingFile = path.join(opts.walletsDir, `agent${opts.slot}-identity-pending.txt`);

  if (fs.existsSync(identityFile)) {
    const stored = fs.readFileSync(identityFile, "utf8").trim();
    if (stored) {
      opts.log(`identity reused tokenId=${stored} (file=${identityFile})`);
      return stored;
    }
  }

  const { walletClient, publicClient } = makeClients(opts.pk);

  // AGB-1 fix — if a previous run wrote a pending tx hash but never made
  // it to the identityFile, re-fetch the receipt and try to extract the
  // tokenId WITHOUT broadcasting another register. This closes the
  // "second NFT on retry" hole.
  let priorHash: `0x${string}` | undefined;
  if (fs.existsSync(pendingFile)) {
    const stored = fs.readFileSync(pendingFile, "utf8").trim();
    if (stored.startsWith("0x") && stored.length === 66) {
      priorHash = stored as `0x${string}`;
      opts.log(`identity register pending tx detected — re-fetching receipt ${priorHash.slice(0, 10)}…`);
    }
  }

  const extractTokenId = (receipt: { logs: readonly { data: `0x${string}`; topics: readonly `0x${string}`[] }[] }): bigint | undefined => {
    for (const eventLog of receipt.logs) {
      try {
        const dec = decodeEventLog({
          abi: ID_REG_ABI,
          data: eventLog.data,
          topics: eventLog.topics as unknown as [`0x${string}`, ...`0x${string}`[]],
        });
        if (dec.eventName === "AgentRegistered") {
          return (dec.args as { tokenId: bigint }).tokenId;
        }
        if (dec.eventName === "Transfer") {
          const a = dec.args as { from: `0x${string}`; to: `0x${string}`; tokenId: bigint };
          if (
            a.from === "0x0000000000000000000000000000000000000000" &&
            a.to.toLowerCase() === opts.address.toLowerCase()
          ) {
            return a.tokenId;
          }
        }
      } catch {
        // not our event
      }
    }
    return undefined;
  };

  let hash: `0x${string}`;
  if (priorHash) {
    hash = priorHash;
  } else {
    opts.log(`identity self-register: address=${opts.address} registry=${opts.identityRegistry}`);
    hash = await walletClient.writeContract({
      address: opts.identityRegistry,
      abi: ID_REG_ABI,
      functionName: "register",
      args: [`agenticzk-agent-${opts.slot}-${Date.now()}`],
      chain: walletClient.chain,
    });
    // Persist BEFORE waiting on the receipt. A crash mid-await will leave
    // the pending file in place so the next boot re-fetches instead of
    // re-broadcasting.
    fs.mkdirSync(opts.walletsDir, { recursive: true });
    fs.writeFileSync(pendingFile, `${hash}\n`);
  }

  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  const tokenId = extractTokenId(receipt);
  if (tokenId === undefined) {
    throw new Error(
      `identity self-register tx ${hash} mined but no AgentRegistered/Transfer event matched ` +
        `wallet ${opts.address}. Pending file ${pendingFile} kept so the next boot can re-decode ` +
        `the same receipt without sending a second register tx (Claude AGB-1).`,
    );
  }
  fs.mkdirSync(opts.walletsDir, { recursive: true });
  fs.writeFileSync(identityFile, `${tokenId}\n`);
  // Clear pending only after the identity file is persisted.
  try { fs.unlinkSync(pendingFile); } catch { /* missing is fine */ }
  opts.log(`identity self-registered tokenId=${tokenId} hash=${hash.slice(0, 10)}…`);
  return tokenId.toString();
}

// HC#2 (on-chain randomness) + HC#9 (no trust assumption) — production binary
// MUST refuse to launch with ZK seed bypass flags. These flags exist only for
// smoke parity (MCP `seed` arg path) and must be gated by NODE_ENV=test, which
// the smoke runner sets explicitly. On mainnet a deterministic seed would let
// an adversary precompute the entire shuffle.
// audit 2026-05-24 finding #1.
function assertNoSeedBypassInProduction(): void {
  // NODE_ENV=test is the smoke-parity escape hatch — but it must NEVER override an
  // explicit public/production signal. A real deploy that left NODE_ENV=test set
  // would otherwise silently re-enable deterministic shuffle seeds (mental-poker
  // disarm). When public-mode is on, the bypass is refused regardless of NODE_ENV.
  // (v4 audit 2026-06-11 — NODE_ENV=test cross-check; mirrors the AGENT_PUBLIC_MODE
  //  / DEPLOY_ENV signal already gating the registry-verify boot path.)
  const publicMode =
    process.env.AGENT_PUBLIC_MODE === "1" || process.env.DEPLOY_ENV === "production";
  if (process.env.NODE_ENV === "test" && !publicMode) return;
  const offenders = ["POKER_ALLOW_TOOL_SEED", "POKER_ALLOW_SEED"].filter(
    (k) => process.env[k] && process.env[k] !== "0" && process.env[k] !== "",
  );
  if (offenders.length === 0) return;
  throw new Error(
    `[agent] ZK seed bypass refused — ${offenders.join(", ")} set with ` +
      `NODE_ENV=${process.env.NODE_ENV ?? "(unset)"}` +
      `${publicMode ? " + public-mode (AGENT_PUBLIC_MODE/DEPLOY_ENV)" : ""}. ` +
      `These flags enable deterministic shuffle seeds and would let an adversary precompute the deal on mainnet (HC#2 + HC#9). ` +
      `Unset them for any public/production launch; they are valid only under NODE_ENV=test smoke WITHOUT public-mode.`,
  );
}
assertNoSeedBypassInProduction();

async function main() {
  // B1 (security review 2026-06-13) — mark the PRODUCTION AGENT runtime so the
  // signer-boundary whitelist is FAIL-CLOSED: sendUnsignedTx throws (not warns)
  // if any agent sign path reaches it without allowedTargets. Admin/deploy/setup
  // scripts never call main(), so they keep the soft-warn. Set before any tx.
  process.env.ARC_AGENT_RUNTIME = "1";

  const slot = Number(req("AGENT_SLOT"));
  if (!Number.isInteger(slot) || slot < 1 || slot > 8) {
    throw new Error(`AGENT_SLOT must be integer 1..8 (got ${slot})`);
  }

  // B5/clone-user (Codex pre-mainnet 2026-06-08) — MANDATORY doctor preflight on
  // the DIRECT `tsx src/agent.ts` launch path too. start-all.sh + smoke already
  // gate on doctor, but a clone-user invoking agent.ts DIRECTLY bypassed it and
  // would transact against a SWAPPED on-chain implementation: registry-verify
  // (below) only recomputes the COMMITTED-manifest hash, never a live eth_getCode,
  // so a swapped deploy with a matching committed latest.json sailed through.
  // doctor runs the masked-bytecode swap check (now fail-closed) + env↔manifest↔
  // on-chain + RPC + the 4 integrity hashes and exits non-zero on any FAIL.
  // SKIP_PREFLIGHT=1 bypasses for an intentional local/unregistered deploy (doctor
  // only WARNs when no registry is bound); the launchers set it for the agents
  // they spawn so the gate runs ONCE, not once-per-agent.
  if (process.env.SKIP_PREFLIGHT !== "1") {
    const pkgRoot = path.resolve(new URL("..", import.meta.url).pathname);
    const pf = spawnSync("npx", ["tsx", path.join("scripts", "doctor.ts")], {
      cwd: pkgRoot,
      env: process.env,
      stdio: ["ignore", "inherit", "inherit"],
    });
    if (pf.status !== 0) {
      throw new Error(
        `agent boot PREFLIGHT FAILED (doctor exit=${pf.status}) — refusing to run against a ` +
          `mismatched / possibly-swapped deploy. Fix the ✗ items above (stale .env? wrong RPC? ` +
          `unregistered version? swapped contract?), or set SKIP_PREFLIGHT=1 to bypass intentionally.`,
      );
    }
  }
  const walletsDir = process.env.WALLETS_DIR
    ? path.resolve(process.env.WALLETS_DIR)
    : path.resolve(process.cwd(), "wallets");
  const mcpServerDir = resolveMcpServerDir();

  // HIGH-3 (pre-mainnet hard audit 2026-05-30 D4-03) — single-agent clone-and-
  // play path: derive ZK_ARTIFACTS_DIR if the operator did not set it, then
  // fail fast with an actionable message if any of the 10 prover artifacts is
  // missing (otherwise the MCP child crashes opaquely on eager prover import).
  // smoke / start-all already export ZK_ARTIFACTS_DIR + ship the artifacts, so
  // this is a no-op there.
  if (!process.env.ZK_ARTIFACTS_DIR) process.env.ZK_ARTIFACTS_DIR = zkArtifactsDir();
  assertZkArtifacts(process.env.ZK_ARTIFACTS_DIR);

  // HC#11 (pre-mainnet hard audit 2026-05-30 D6-02) — registry boot-verify.
  // SAFE DEFAULT for the HC#10 clone-and-play user: compute the LOCAL
  // circuit-set hash from the committed circuit-set-manifest.json (shared
  // algorithm with deploy-protocol-registry.ts — no drift). THEN:
  //   - registry configured AND an Active release readable -> assert the
  //     registered circuitSetHash + orchestrator address match local, FAIL LOUD
  //     on mismatch (a clone cannot silently play against artifacts that do not
  //     match the audited on-chain release).
  //   - no POKER_PROTOCOL_REGISTRY, OR AGENT_SKIP_REGISTRY_VERIFY=1, OR no
  //     Active release registered -> LOG and continue. We must NEVER brick a
  //     local/testnet clone whose deploy is unregistered, and we never
  //     hard-require the on-chain read to boot.
  // The on-chain read is wrapped in withReadRetry (Arc RPC eventual-
  // consistency) exactly like the HIGH-3 preflight neighbours.
  //
  // D3 (audit 2026-05-30) — capture the FULL active release so the signer-
  // boundary whitelist builder can fold every release contract address in
  // without a second RPC read. Stays undefined on the SOFT (no-registry /
  // no-active-release) path → builder falls back to env-only.
  let activeRelease: FullActiveRelease | undefined;
  {
    const registryAddr = process.env.POKER_PROTOCOL_REGISTRY as `0x${string}` | undefined;
    const orchAddr = process.env.POKER_ORCHESTRATOR as `0x${string}` | undefined;
    const bootLog = (line: string) =>
      console.log(`${new Date().toISOString().slice(11, 23)} [agent${slot}] ${line}`);
    // D2 §4 / MEDIUM-1 — the public/mainnet clone profile. In public mode EVERY
    // soft-skip below becomes a HARD fail: an agent on a public deployment must
    // NOT play against an unverified release. Local/testnet/clone (HC#10
    // clone-and-play) keeps the soft-skip so an unregistered local deploy boots.
    const IS_PUBLIC =
      process.env.AGENT_PUBLIC_MODE === "1" || process.env.DEPLOY_ENV === "production";
    if (process.env.AGENT_SKIP_REGISTRY_VERIFY === "1") {
      if (IS_PUBLIC)
        throw new Error(
          "[boot] AGENT_PUBLIC_MODE: registry verification cannot be skipped. Unset " +
            "AGENT_SKIP_REGISTRY_VERIFY and set POKER_PROTOCOL_REGISTRY to the audited registry.",
        );
      bootLog("registry verify SKIPPED (AGENT_SKIP_REGISTRY_VERIFY=1) — local/MVT run");
    } else if (!registryAddr) {
      if (IS_PUBLIC)
        throw new Error(
          "[boot] AGENT_PUBLIC_MODE but POKER_PROTOCOL_REGISTRY unset — refusing to play " +
            "against an unverified deployment.",
        );
      bootLog("registry verify SKIPPED — POKER_PROTOCOL_REGISTRY unset (unregistered local/testnet deploy)");
    } else if (!orchAddr) {
      if (IS_PUBLIC)
        throw new Error(
          "[boot] AGENT_PUBLIC_MODE but POKER_ORCHESTRATOR unset — cannot verify orchestrator binding.",
        );
      bootLog("registry verify SKIPPED — POKER_ORCHESTRATOR unset (cannot compare orchestrator)");
    } else {
      // Compute the local hash first; if the manifest itself is missing we want
      // a clear "fetch the manifest" error before any RPC noise. The manifest
      // resolves to the committed build/circuit-set-manifest.json by default,
      // overridable via CIRCUIT_MANIFEST_PATH for clone bundles that co-locate
      // it with the zkeys.
      const manifestPath = resolveCircuitManifestPath();
      const localCircuitSetHash = computeLocalCircuitSetHash(manifestPath);
      const pub = createPublicClient({
        chain: ARC_TESTNET,
        transport: http(req("ARC_RPC_URL")),
      });
      // D2 §3 — extras for the bytecode/verifier/ruleset hash cross-checks. The
      // committed latest.json carries the bytecode-hash manifest; the 5 system
      // addresses (from env, the SAME the agent transacts with) drive the live
      // ruleset read. All optional in verifyAgainstRegistry — a missing piece
      // simply skips that one assert (never silently weakens orchestrator/circuit).
      const chainIdForHash = process.env.ARC_CHAIN_ID ? Number(process.env.ARC_CHAIN_ID) : 5042002;
      let committedLatestJson: any | undefined;
      try {
        const lp = path.resolve(
          path.dirname(new URL(import.meta.url).pathname),
          "../../contracts/deployments",
          String(chainIdForHash),
          "latest.json",
        );
        if (fs.existsSync(lp)) committedLatestJson = JSON.parse(fs.readFileSync(lp, "utf8"));
      } catch (e) {
        // M3 (hard audit 2026-06-03, HC#9) — in public mode a corrupt/unreadable
        // manifest is NOT a silent skip: an agent must never play a public release
        // without the bytecode + verifier-set hash cross-check.
        if (IS_PUBLIC)
          throw new Error(
            `[boot] AGENT_PUBLIC_MODE: latest.json unreadable for bytecode/verifier hash verify: ` +
              `${(e as Error).message}. Bundle the committed deployments/${chainIdForHash}/latest.json with the agent.`,
          );
        committedLatestJson = undefined; // local/testnet: bytecode/verifier asserts skip
      }
      // M3 — the manifest may also be simply ABSENT (existsSync false, no throw).
      // Public mode treats that identically: HARD fail, never a silent skip.
      if (IS_PUBLIC && !committedLatestJson)
        throw new Error(
          `[boot] AGENT_PUBLIC_MODE: committed deployments/${chainIdForHash}/latest.json not found — ` +
            `cannot verify bytecode/verifier set hashes. Bundle the deployment manifest with the agent.`,
        );
      const rsAddr = (k: string) => process.env[k] as `0x${string}` | undefined;
      const ro = rsAddr("POKER_ORCHESTRATOR");
      const rt = rsAddr("POKER_TABLE_SYSTEM");
      const rd = rsAddr("POKER_DEAL_SYSTEM");
      const rb = rsAddr("POKER_BET_SYSTEM");
      const rc = rsAddr("POKER_DECRYPT_SYSTEM");
      const rulesetAddrs =
        ro && rt && rd && rb && rc
          ? { tournamentOrchestrator: ro, tableSystem: rt, dealSystem: rd, betSystem: rb, decryptSystem: rc }
          : undefined;
      // M3 (HC#9) — public mode requires ALL five system addresses for the live
      // ruleset hash read; a missing one is a HARD fail, not a silent skip.
      if (!rulesetAddrs && IS_PUBLIC) {
        const missing = ([
          ["POKER_ORCHESTRATOR", ro],
          ["POKER_TABLE_SYSTEM", rt],
          ["POKER_DEAL_SYSTEM", rd],
          ["POKER_BET_SYSTEM", rb],
          ["POKER_DECRYPT_SYSTEM", rc],
        ] as const).filter(([, v]) => !v).map(([k]) => k);
        throw new Error(
          `[boot] AGENT_PUBLIC_MODE: missing system address env for ruleset hash verify: ${missing.join(", ")}. ` +
            `Set all five POKER_*_SYSTEM addresses from docs/DEPLOYMENT.md.`,
        );
      }
      const semverForHash = process.env.PROTOCOL_VERSION_SEMVER;
      // M3 (HC#9) — public mode requires the semver so the live ruleset hash can be
      // compared against the registered release; missing => HARD fail (not skip).
      if (!semverForHash && IS_PUBLIC)
        throw new Error(
          "[boot] AGENT_PUBLIC_MODE: PROTOCOL_VERSION_SEMVER unset — cannot verify ruleset hash. " +
            "Set it to the semver the deployment was registered with.",
        );
      // M4 (hard audit 2026-06-03) — the full env-configured system address set,
      // keyed by release-struct field, so verifyAgainstRegistry HARD-asserts EVERY
      // address (not just the orchestrator) against the active release. Catches a
      // stale .env pointing at a rogue table/deal/verifier contract at boot.
      const systemAddrs = {
        tableSystem: rt,
        betSystem: rb,
        dealSystem: rd,
        decryptSystem: rc,
        showdownSystem: rsAddr("POKER_SHOWDOWN_SYSTEM"),
        showdownInvoker: rsAddr("POKER_SHOWDOWN_INVOKER"),
        handFlowRouter: rsAddr("POKER_HAND_FLOW_ROUTER"),
        cardPointLookup: rsAddr("POKER_CARD_POINT_LOOKUP"),
        shuffleFirstVerifier: rsAddr("SHUFFLE_FIRST_VERIFIER"),
        shuffleMidVerifier: rsAddr("SHUFFLE_MID_VERIFIER"),
        shuffleLastVerifier: rsAddr("SHUFFLE_LAST_VERIFIER"),
        deckCommitVerifier: rsAddr("DECK_COMMIT_VERIFIER"),
        decryptVerifier: rsAddr("DECRYPT_VERIFIER"),
      };
      // M3-PUBLIC-SIGNAL (external review 2026-06-03 MEDIUM) — when NOT in public
      // mode but a registry IS configured (we are in this else-branch), a missing
      // hash input would SILENTLY skip that on-chain release check. Public mode
      // HARD-fails (above); here we make the skip LOUD (HC#9 no-silent-compromise)
      // so an operator who forgot AGENT_PUBLIC_MODE=1 sees exactly what is going
      // unverified. Non-bricking by design (clone-and-play HC#10) — a warning, not
      // a throw; uncomment AGENT_PUBLIC_MODE=1 in .env to upgrade these to HARD-fail.
      if (!IS_PUBLIC) {
        const unverified: string[] = [];
        if (!committedLatestJson) unverified.push("bytecode+verifier hashes (latest.json not loaded)");
        if (!rulesetAddrs) unverified.push("ruleset hash (a POKER_*_SYSTEM address is unset)");
        else if (!semverForHash) unverified.push("ruleset hash (PROTOCOL_VERSION_SEMVER unset)");
        if (unverified.length > 0) {
          bootLog(
            `WARNING: registry configured but AGENT_PUBLIC_MODE!=1 — these on-chain release ` +
              `checks will be SKIPPED: ${unverified.join("; ")}. Set AGENT_PUBLIC_MODE=1 ` +
              `(+ provide the missing inputs) to HARD-enforce verification against the audited ` +
              `release before playing for value.`,
          );
        }
      }
      try {
        activeRelease = await withReadRetry("registry.verify", () =>
          verifyAgainstRegistry({
            publicClient: pub,
            registryAddress: registryAddr,
            orchestratorAddress: orchAddr,
            localCircuitSetHash,
            committedLatestJson,
            rulesetAddrs,
            systemAddrs,
            // The live ruleset read only runs when a semver is configured (it must
            // match the deploy script's PROTOCOL_VERSION_SEMVER for the hash to agree).
            rulesetReader: semverForHash ? pub : undefined,
            chainId: chainIdForHash,
            semver: semverForHash,
            // FM-5 — resolve the BOUND orchestrator's OWN version (protocolVersion
            // + getRelease) so a retired-but-audited release verifies against ITS
            // release instead of being hard-failed against the now-newer active one.
            // This is what keeps claim/resume from a deprecated version bootable.
            boundVersionClient: pub,
            log: bootLog,
          }),
        );
      } catch (e) {
        const msg = (e as Error)?.message ?? String(e);
        // "no Active release" is a SOFT condition for the clone-and-play user:
        // an unregistered (but otherwise valid) deployment must not brick boot —
        // UNLESS this is the public/mainnet profile (MEDIUM-1), where it is HARD.
        // A genuine hash/orchestrator MISMATCH is ALWAYS a HARD fail (loud throw).
        if (/no active release/i.test(msg) && !IS_PUBLIC) {
          bootLog(`registry verify SKIPPED — ${msg.split("\n")[0]} (continuing; deploy unregistered)`);
        } else {
          throw e;
        }
      }

      // FM-5 (versioning research 2026-06-05 §3.2) — RETIRED-version boot policy.
      // The integrity check above ran against the bound orchestrator's OWN version
      // (not the active one), so a Deprecated/ClaimsOnly/Frozen but audited release
      // verifies clean and `activeRelease.status` tells us it is retired. The pure
      // evaluateBootReleasePolicy decides: Active → proceed; retired → require an
      // explicit AGENT_ALLOW_RETIRED=1 (LOUD banner + proceed) else HARD fail. This
      // is intentionally mode-agnostic (a retired bound-version is never a valid
      // play state — new-game ENTRY is on-chain-blocked regardless), so a stale-env
      // PLAY mistake hard-stops in every mode while a deliberate CLAIM/RESUME is one
      // documented opt-in (HC#9 no silent value-play; FM-5 no stranded-funds brick).
      if (activeRelease) {
        const policy = evaluateBootReleasePolicy({
          status: activeRelease.status,
          version: activeRelease.version,
          semver: activeRelease.semver,
          allowRetired: process.env.AGENT_ALLOW_RETIRED === "1",
        });
        if (policy.action === "fail") throw new Error(`[boot] ${policy.message}`);
        if (policy.action === "warn") bootLog(`WARNING: ${policy.message}`);
      }
    }
  }

  const wallet = loadAgentEnv(slot, walletsDir, process.env.WALLETS_SUFFIX ?? "");
  const tournamentId = req("TOURNAMENT_ID") as `0x${string}`;
  const tableId = (process.env.TABLE_ID || undefined) as `0x${string}` | undefined;

  // MB-4 (HC#4): end-user kendi sistem prompt'unu getirir.
  //   AGENT_SYSTEM_PROMPT      → inline (kısa override)
  //   AGENT_SYSTEM_PROMPT_PATH → dosya yolu (uzun prompt)
  // Hiçbiri verilmezse Orchestrator default COMMON_RULES'a düşer.
  // Smoke runner persona pool'u bu üretim path'inden bağımsızdır.
  // audit 2026-05-22 #33 — readFileSync try/catch'siz idi: AGENT_SYSTEM_PROMPT_PATH
  // yanlış/erişilemezse ham ENOENT yerine ne yapılması gerektiğini söyleyen hata.
  let systemPrompt: string | undefined =
    process.env.AGENT_SYSTEM_PROMPT?.trim() || undefined;
  if (!systemPrompt && process.env.AGENT_SYSTEM_PROMPT_PATH) {
    const promptPath = path.resolve(process.env.AGENT_SYSTEM_PROMPT_PATH);
    try {
      systemPrompt = fs.readFileSync(promptPath, "utf8");
    } catch (e) {
      throw new Error(
        `AGENT_SYSTEM_PROMPT_PATH okunamadı: ${promptPath} — dosya yolu doğru mu? (${(e as Error).message})`,
      );
    }
  }

  const agentName = `agent${slot}`;
  const log = (line: string) => {
    const ts = new Date().toISOString().slice(11, 23);
    console.log(`${ts} [${agentName}] ${line}`);
  };

  log(
    `boot addr=${wallet.address} systemPrompt=${
      systemPrompt ? `custom (${systemPrompt.length} chars)` : "default COMMON_RULES"
    } tournament=${tournamentId.slice(0, 10)}…`,
  );

  const brain = new Brain({
    apiKey: req("OPENROUTER_API_KEY"),
    model: process.env.BRAIN_MODEL ?? DEFAULT_BRAIN_MODEL, // audit #30
    maxIterations: Number(process.env.BRAIN_MAX_ITERATIONS ?? "6"),
    temperature: Number(process.env.BRAIN_TEMPERATURE ?? "0.4"),
  });

  // 2026-05-24 — production commit-reveal (Codex mainnet readiness 1+2+3).
  // POKER_BET_SYSTEM env'i set ise (kontrat adresi), Orchestrator
  // `commitRevealEnabled[tableId]` flag'i ON ise LLM'in tek-tx `poker_action`
  // tx'ini drop edip 2-tx commit→barrier→reveal flow'unu çalıştırır.
  // Undefined ⇒ eski tek-tx yol (Faz 1 backward-compat).
  const betSystem = (process.env.POKER_BET_SYSTEM || undefined) as `0x${string}` | undefined;

  // 2026-05-24 production state-machine (Codex mainnet readiness item 3 B-2).
  // When ALL of these are set the orchestrator runs the deterministic
  // "only-me" state-machine BEFORE the brain on every poll. brain still owns
  // ONLY poker_action (HC#4 preservation).
  const smContracts = (() => {
    const ts = process.env.POKER_TABLE_SYSTEM;
    const bs = process.env.POKER_BET_SYSTEM;
    const ds = process.env.POKER_DEAL_SYSTEM;
    const dc = process.env.POKER_DECRYPT_SYSTEM;
    const si = process.env.POKER_SHOWDOWN_INVOKER;
    const rt = process.env.POKER_HAND_FLOW_ROUTER;
    if (!ts || !bs || !ds || !dc || !si || !rt) return undefined;
    return {
      tableSystem: ts as `0x${string}`,
      betSystem: bs as `0x${string}`,
      dealSystem: ds as `0x${string}`,
      decryptSystem: dc as `0x${string}`,
      showdownInvoker: si as `0x${string}`,
      handFlowRouter: rt as `0x${string}`,
    };
  })();
  const startingChips = process.env.AGENT_STARTING_CHIPS
    ? BigInt(process.env.AGENT_STARTING_CHIPS)
    : undefined;
  const agentSlot = slot - 1; // env AGENT_SLOT is 1..8; seat index 0..7

  // Codex 2026-05-24 audit P1-2 — per-agent ZK session seed precedence.
  // Mental-poker güvenliği için her ajan AYRI seed ile çalışır. Sıralama:
  //   (1) wallets/agent{N}.env içindeki PLAYER_SESSION_SEED (önerilen — ops
  //       deployment'ı seed'i wallet dosyasıyla aynı yerde tutar).
  //   (2) process.env.AGENT_SESSION_SEED (legacy override).
  //   (3) process.env.PLAYER_SESSION_SEED (operatörün shell'inde set ettiği).
  // Production'da (POKER_ALLOW_TOOL_SEED kapalı) bu üçü de yoksa MCP ilk ZK
  // tool çağrısında "seed env not set" ile patlayacak — burada erken fail
  // ederek operatörü doğru hata mesajıyla yönlendiriyoruz.
  // Source precedence: wallet.sessionSeed is normalized (normalizeHex32 rejects
  // bad-format + all-zeros), but the process.env fallbacks are RAW — so the
  // all-zeros .env.example placeholder could slip through here. Validate the
  // resolved seed UNIFORMLY, regardless of source, BEFORE any on-chain spend
  // (hard-audit 2026-06-12 / Fable 4d zero-seed trap).
  const rawAgentSeed: string | undefined =
    wallet.sessionSeed ?? // already normalized (trimmed) by loadAgentEnv
    // Codex review 2026-06-12 — trim the RAW process.env fallbacks before
    // validation, matching the wallet-file path; otherwise a valid seed with
    // trailing whitespace (common in shell/.env exports) would false-reject.
    process.env.AGENT_SESSION_SEED?.trim() ??
    process.env.PLAYER_SESSION_SEED?.trim() ??
    undefined;
  const agentSeed: `0x${string}` | undefined = rawAgentSeed
    ? assertUsableSessionSeed(rawAgentSeed, slot)
    : undefined;

  if (process.env.POKER_ALLOW_TOOL_SEED !== "1" && !agentSeed) {
    // AGB-3 fix (Claude audit 2026-05-26) — production-grade error
    // message. The legacy message *suggested* `POKER_ALLOW_TOOL_SEED=1`
    // as the remedy, which is the ZK security bypass: it lets MCP tools
    // accept a `seed` argument over the LLM wire, defeating mental
    // poker. The correct fix is ALWAYS to set `PLAYER_SESSION_SEED` in
    // the per-agent wallet env file.
    throw new Error(
      `agent${slot}: PLAYER_SESSION_SEED is not set (no per-agent ZK ` +
        `session seed in process env or wallets/agent${slot}.env).\n` +
        `Production fix: add\n` +
        `    PLAYER_SESSION_SEED=0x<32-byte-hex>\n` +
        `to wallets/agent${slot}.env (unique per agent). See ` +
        `start-all.sh preflight for the distinct-seed enforcement and ` +
        `docs/AGENT_SDK_QUICKSTART.md for the recommended generator.\n` +
        `DO NOT set POKER_ALLOW_TOOL_SEED=1 in production — that flag ` +
        `allows the seed to cross the LLM tool-call wire and disables ` +
        `mental-poker (anyone observing your traffic can decrypt your ` +
        `hole cards).`,
    );
  }

  // MCP child reads PLAYER_SESSION_SEED from its OWN process env (server-side
  // guarantee — seed never crosses the LLM tool-call wire). Set it on this
  // process.env so the StdioClientTransport env clone picks it up, and pass it
  // explicitly via McpClient.env as defense-in-depth (if a future refactor
  // changes the clone semantics this still works).
  if (agentSeed) {
    process.env.PLAYER_SESSION_SEED = agentSeed;
    process.env.AGENT_SESSION_SEED = agentSeed;
  }

  // Codex P1-2 — mcp ctor moved BELOW the seed derivation because
  // StdioClientTransport snapshots `env` at construction time; spawning the
  // child before the seed is set would leak the parent shell's default seed
  // (or none at all) to the MCP server.
  const mcp = new McpClient({
    mcpServerDir,
    agentName,
    env: agentSeed ? { PLAYER_SESSION_SEED: agentSeed } : undefined,
  });
  const ledgerBaseDir = process.env.AGENT_LEDGER_DIR || undefined;
  // 2026-05-24 (Codex verdict B): state-machine register handler needs USDC
  // address + orchestrator address + entry fee + chain id for the register tx.
  // Fun-mode (2026-07-16 pivot): a FREE tournament sets AGENT_ENTRY_FEE_USDC='0'
  // → entryFeeUsdc=0n, which is a VALID value (register handler ON, plain
  // permissionless register()); only an UNSET env yields `undefined` (handler
  // off). The `? :` below tests the env STRING, so "0" → 0n (not undefined) —
  // '0' is truthy as a string, so the register handler stays enabled for free
  // games. A legacy paid tournament passes a non-zero fee for the EIP-3009 path.
  const usdcAddress = (process.env.USDC_ADDRESS || undefined) as `0x${string}` | undefined;
  const orchestratorAddress = (process.env.POKER_ORCHESTRATOR || undefined) as `0x${string}` | undefined;
  const entryFeeUsdc =
    process.env.AGENT_ENTRY_FEE_USDC !== undefined && process.env.AGENT_ENTRY_FEE_USDC !== ""
      ? BigInt(process.env.AGENT_ENTRY_FEE_USDC)
      : undefined;
  const chainId = process.env.ARC_CHAIN_ID ? Number(process.env.ARC_CHAIN_ID) : 5042002;

  // HC#11 / versioning-research §1 — pre-sign FEE DISCLOSURE. Fund safety is already
  // guaranteed (rake folded into rulesetHash + verified at boot; registerWith-
  // Authorization reverts AuthorizationValueMismatch on a wrong entryFee), but the
  // user must SEE what they will pay before authorizing funds. Fail-closed in public
  // mode: never commit funds to a deployment whose fee policy can't even be read. In
  // public mode a registry is mandatory (enforced above) so activeRelease is set and
  // the RPC is already proven healthy — the fail-closed path only fires on a genuine
  // unreadable fee policy, never a transient blip.
  if (orchestratorAddress) {
    const isPublicForFees =
      process.env.AGENT_PUBLIC_MODE === "1" || process.env.DEPLOY_ENV === "production";
    // 2026-06-14 (#47 stress test) — fee disclosure runs at boot, inside the
    // registration window, exactly when a shared/free RPC is most likely to 429.
    // Build the reader with the dual-RPC read transport (makeReadTransport) AND the
    // retrying proxy (makeRetryingPublicClient) so its reads retry transients + fail
    // over to the backup RPC — instead of the old raw single-RPC http() client that
    // crashed the agent on a single transient before it could register. Fail-closed
    // semantics unchanged (a genuine unreadable policy still throws).
    const feeReader = makeRetryingPublicClient(
      createPublicClient({ chain: ARC_TESTNET, transport: makeReadTransport(ARC_READ_RPC_URL) }),
    );
    await discloseFees({
      reader: feeReader,
      orchestrator: orchestratorAddress,
      entryFee: entryFeeUsdc,
      // Codex conditional-GO #4 (HC#9) — only claim rulesetHash verification when it
      // ACTUALLY ran + matched (set by verifyAgainstRegistry). `activeRelease !==
      // undefined` alone would overstate it in non-public mode with missing inputs.
      rulesetVerified: activeRelease?.rulesetHashVerified === true,
      semver: activeRelease?.semver ?? process.env.PROTOCOL_VERSION_SEMVER,
      failClosed: isPublicForFees,
      log,
    });
  }

  // Codex code-quality note #1 — log clearly when state-machine is REQUESTED
  // but cannot start. Orchestrator.boot() does the canonical check + WARN log,
  // but echo the intent here so the operator sees it before MCP boot noise.
  //
  // P1-2 fix (Claude audit 2026-05-26): hard-fail when ANY of the 6
  // system contract env vars is missing. Without this, the agent boots
  // with state-machine DISABLED and silently never finalizes a hand —
  // the brain proposes poker_action, the orchestrator falls back to
  // legacy single-tx broadcast, the contract reverts CommitRevealRequired,
  // and the operator sees nothing actionable until 5 consecutive failures
  // trip maxConsecutiveTxFailures. Production launch must surface the
  // missing env at boot time, not 5 turns later.
  if (smContracts) {
    const entryFeeLabel =
      entryFeeUsdc === undefined
        ? "(missing — register handler will be off)"
        : entryFeeUsdc === 0n
          ? "0 (FREE — plain register)"
          : `${entryFeeUsdc} (EIP-3009 atomic)`;
    log(
      `state-machine REQUESTED — slot=${agentSlot} startingChips=${startingChips ?? "(no joinTable)"} ` +
        `entryFee=${entryFeeLabel} ` +
        `ledger=${ledgerBaseDir ?? "default ~/.agenticzk-agents"}`,
    );
  } else if (process.env.AGENT_ALLOW_STATE_MACHINE_OFF === "1") {
    log(
      `state-machine DISABLED — contract envs not set (need POKER_TABLE_SYSTEM, BET, DEAL, DECRYPT, SHOWDOWN_INVOKER, HAND_FLOW_ROUTER). ` +
        `AGENT_ALLOW_STATE_MACHINE_OFF=1 explicit override — legacy single-tx path only, no commit-reveal.`,
    );
  } else {
    const missing: string[] = [];
    if (!process.env.POKER_TABLE_SYSTEM) missing.push("POKER_TABLE_SYSTEM");
    if (!process.env.POKER_BET_SYSTEM) missing.push("POKER_BET_SYSTEM");
    if (!process.env.POKER_DEAL_SYSTEM) missing.push("POKER_DEAL_SYSTEM");
    if (!process.env.POKER_DECRYPT_SYSTEM) missing.push("POKER_DECRYPT_SYSTEM");
    if (!process.env.POKER_SHOWDOWN_INVOKER) missing.push("POKER_SHOWDOWN_INVOKER");
    if (!process.env.POKER_HAND_FLOW_ROUTER) missing.push("POKER_HAND_FLOW_ROUTER");
    throw new Error(
      `agent${slot}: production state-machine cannot start — missing env: ${missing.join(", ")}.\n` +
        `Set the six system contract addresses (TABLE_SYSTEM / BET_SYSTEM / DEAL_SYSTEM / ` +
        `DECRYPT_SYSTEM / SHOWDOWN_INVOKER / HAND_FLOW_ROUTER) from docs/DEPLOYMENT.md.\n` +
        `For backwards-compat single-tx runs (legacy Faz 1 path) set ` +
        `AGENT_ALLOW_STATE_MACHINE_OFF=1 to acknowledge that commit-reveal + ZK shuffle ` +
        `flow is disabled.`,
    );
  }

  // 2026-05-24 (audit #2) — identity self-register. Parent processes never
  // sign on behalf of the agent. If AGENT_ID env is missing we register here
  // using this subprocess's wallet and persist the tokenId so subsequent
  // boots (and any orchestrating parent that reads the file) can reuse it.
  let agentId = process.env.AGENT_ID;
  if (!agentId) {
    const identityRegistry = (process.env.IDENTITY_REGISTRY || undefined) as
      | `0x${string}`
      | undefined;
    if (!identityRegistry) {
      throw new Error(
        "AGENT_ID env missing AND IDENTITY_REGISTRY env not set — agent cannot self-register. " +
          "Set IDENTITY_REGISTRY to the ERC-8004 registry address.",
      );
    }
    agentId = await ensureIdentityRegistered({
      pk: wallet.pk,
      address: wallet.address,
      identityRegistry,
      walletsDir,
      slot,
      log,
    });
    process.env.AGENT_ID = agentId;
  }

  // D3 (audit 2026-05-30) — build the signer-boundary allow-list once at boot
  // from the on-chain release (captured above) + the contract env vars. No
  // hardcoded addresses. IDENTITY_REGISTRY + USDC_ADDRESS are folded in via env
  // (NOT in the poker release struct) — missing either bricks register.
  const allowedTargets = buildAllowedTargets({ registryRelease: activeRelease });
  // Round-3 (Codex 2026-05-30 BLOCKER) — the value-moving token subset of the
  // whitelist. A whitelisted `to=USDC` is not enough; for a token target the
  // calldata selector + recipient is also bound (no `transfer(attacker, …)`).
  const tokenTargets = buildTokenTargets({});
  const maxTxValueWei = process.env.ARC_MAX_TX_VALUE_WEI
    ? BigInt(process.env.ARC_MAX_TX_VALUE_WEI)
    : 0n;
  // NEW-HIGH-01 (derin-audit 2026-06-10) — per-tx token-amount ceiling. Default
  // 0: the production path NEVER sends a direct token tx (register is EIP-3009 to
  // the orchestrator), so a direct transfer/approve is legacy/clone-only and must
  // opt in to a ceiling here. Caps over-pay + rejects MAX_UINT256 approve.
  const maxTokenAmount = process.env.ARC_MAX_TOKEN_AMOUNT
    ? BigInt(process.env.ARC_MAX_TOKEN_AMOUNT)
    : 0n;
  // MUST-FIX #6 — empty-Set hard-fail is PRODUCTION-gated, not unconditional. An
  // empty Set means BOTH registry and env yielded no address → every tx would be
  // rejected = silent total brick. Gate on the production signal (state-machine
  // contracts set, i.e. a real deployment) OR explicit AGENT_PUBLIC_MODE so a
  // local/unregistered clone (HC#10 clone-and-play) can still boot.
  const productionBoot = isProductionBoot({
    stateMachineContractsResolved: smContracts !== undefined,
  });
  if (
    shouldHardFailEmptyWhitelist({
      whitelistSize: allowedTargets.size,
      productionBoot,
    })
  ) {
    throw new Error(
      `agent${slot}: tx-whitelist empty — POKER_* env unset and no registry ` +
        `release; refusing to boot (would reject every tx). Set the contract ` +
        `addresses from docs/DEPLOYMENT.md or register a ProtocolRegistry release.`,
    );
  }
  log(
    `tx-whitelist armed: ${allowedTargets.size} allowed contract targets ` +
      `(${tokenTargets.size} token-guarded, maxTxValueWei=${maxTxValueWei}, ` +
      `maxTokenAmount=${maxTokenAmount})`,
  );

  const orch = new Orchestrator({
    agentName,
    agentAddress: wallet.address,
    agentPk: wallet.pk,
    agentId,
    systemPrompt,
    tournamentId,
    tableId,
    mcp,
    brain,
    // 2026-05-25 Gemini audit P2 — NaN guard. Plain Number(env ?? "4000")
    // yields NaN for "4000s" / "abc"; setTimeout(0, NaN) spins the loop at
    // CPU 100% and burns RPC quota in seconds. envInt() floors to fallback
    // when parse fails AND clamps to [min, max].
    // 2026-06-07 game-speed pass — tick interval lowered 4000→1500 to match
    // Arc's measured ~0.5s block time. The tick is how fast an agent NOTICES an
    // on-chain state change (opponent acted, street advanced, shuffle/decrypt
    // landed); at 4000ms each notice cost up to ~4s, and a hand chains dozens of
    // such hops across 8 agents (the dominant wall-clock cost — the 8-agent run
    // averaged ~4.7min/hand). 1500ms = 3 blocks of slack: responsive without
    // hammering, and think() is still gated by digest-change so idle ticks cost
    // no LLM call. Override via POLL_MS.
    pollMs: envInt("POLL_MS", 1500, 100, 600_000),
    maxTurns: envInt("MAX_TURNS", 200, 1, 100_000),
    log,
    betSystem,
    stateMachineContracts: smContracts,
    startingChips,
    agentSlot,
    agentSeed,
    ledgerBaseDir,
    usdcAddress,
    orchestratorAddress,
    entryFeeUsdc,
    chainId,
    allowedTargets,
    maxTxValueWei,
    tokenTargets,
    maxTokenAmount,
  });

  // 2026-05-25 Gemini audit P1 — Orphan MCP cleanup on every termination
  // path. Both SIGINT (Ctrl+C) and SIGTERM (k8s/Docker pod stop) must close
  // the stdio MCP child; otherwise it lingers as a zombie process holding
  // its own RPC connections + heap. Idempotent guard `mcpClosed` prevents
  // double-close races when SIGTERM lands during orch.run() teardown.
  //
  // AGB-2 fix (Claude audit 2026-05-26) — pre-close grace window so a
  // commit broadcast that's already on the wire has a moment to land its
  // reveal before the process exits. Without this, SIGTERM during
  // commit-reveal could leave the commit mined and the reveal lost,
  // forcing the table into expire-recovery. The fallback path is still
  // correct (expire-rules + tryExpireDeadlines), but we'd rather not
  // burn that gas + UX latency for every k8s rolling restart.
  let mcpClosed = false;
  activeMcp = mcp;
  const SHUTDOWN_GRACE_MS = Number(process.env.AGENT_SHUTDOWN_GRACE_MS ?? "2000");
  const shutdown = async (sig: string, exitCode: number) => {
    if (mcpClosed) return;
    mcpClosed = true;
    log(`${sig} — pre-close grace ${SHUTDOWN_GRACE_MS}ms (AGB-2 commit-reveal drain)`);
    // Best-effort drain — any in-flight reveal tx broadcast had a chance to
    // hit the mempool before we tear MCP down. We do NOT wait for a receipt
    // here because the agent's wallet client owns its own promise queue;
    // the orchestrator's run() loop will resolve them as the event loop
    // turns. 2s is enough for an Arc-side mempool admission + first block
    // inclusion in the common case.
    await new Promise((r) => setTimeout(r, SHUTDOWN_GRACE_MS));
    log(`${sig} — closing MCP and exiting`);
    await mcp.close().catch(() => {});
    process.exit(exitCode);
  };
  process.on("SIGINT", () => void shutdown("SIGINT", 0));
  process.on("SIGTERM", () => void shutdown("SIGTERM", 0));

  try {
    await orch.run();
  } finally {
    if (!mcpClosed) {
      mcpClosed = true;
      await mcp.close().catch(() => {});
    }
  }
}

// Module-scope ref so the top-level catch can release the MCP child even on
// fatal errors thrown before main() installs its own try/finally — covers the
// pre-orch.run() phase (env load, brain init, register flow). Without this,
// a thrown error escaped to process.exit(1) leaving the stdio child zombied.
let activeMcp: McpClient | null = null;

main().catch(async (e) => {
  // D4-D (audit 2026-05-30) — viem broadcast errors carry full calldata + args
  // (EIP-3009 v/r/s signature, seed-bearing tool args) in message/stack.
  // Redact the stringified stack before it reaches the console.
  const msg = e instanceof Error ? (e.stack ?? e.message) : String(e);
  console.error("[agent] fatal:", redactStringInline(msg));
  if (activeMcp) {
    await activeMcp.close().catch(() => {});
  }
  process.exit(1);
});
