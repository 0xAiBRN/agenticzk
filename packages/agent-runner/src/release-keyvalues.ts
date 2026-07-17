// release-keyvalues.ts — PURE (no side-effect imports) deployment-identity
// KEY=value derivation from latest.json. Shared by sync-examples.ts (hand-curated
// templates) and sync-runtime-env.ts (machine-owned runtime .env) so both draw
// the SAME single source of truth. Kept free of `load-env` / dotenv side effects
// on purpose: sync-runtime-env runs during register-release BEFORE the runtime
// env is fresh, and the load-env split-brain guard reads these very files —
// importing load-env here would recurse.
//
// rank3 (deploy-hygiene audit 2026-06-13).

/**
 * Contract-address keys (+ POKER_PROTOCOL_REGISTRY) from latest.json.contracts.
 * Both example files and the runtime env use these EXACT key names, so one map
 * drives all of them.
 */
export function buildKeyValues(latest: any): Record<string, string> {
    const c = latest.contracts ?? {};
    const pick = (k: string): string | undefined => {
        const e = c[k];
        const addr = typeof e === "string" ? e : e?.address;
        return addr && /^0x[a-fA-F0-9]{40}$/.test(addr) ? addr : undefined;
    };
    const kv: Record<string, string> = {};
    for (const k of Object.keys(c)) {
        const v = pick(k);
        if (v) kv[k] = v;
    }
    // protocolRegistry is present only after registry-only / register-release.
    if (latest.protocolRegistry && /^0x[a-fA-F0-9]{40}$/.test(latest.protocolRegistry)) {
        kv.POKER_PROTOCOL_REGISTRY = latest.protocolRegistry;
    }
    // B5 (Codex gpt-5.6-sol 2026-07-16) — the DonationRouter's ON-CHAIN runtime
    // code-hash (bytes32, published in latest.config by deploy-arc). poker_donate
    // authenticates the router's deployed bytecode against this before signing a
    // donation, so a config-poisoned rogue router (different code) is rejected. It is
    // a 64-hex bytes32 (NOT a 40-hex address), so it is emitted explicitly here rather
    // than by the address pick() loop. Emitting it from buildKeyValues (not only
    // buildRuntimeEnv) is what lets it reach the MCP env via .mcp.json.example —
    // without it, poker_donate fails CLOSED for every onboarded user (B5 / rpc-1).
    const drCodeHash = latest?.config?.donationRouterCodeHash;
    if (typeof drCodeHash === "string" && /^0x[a-fA-F0-9]{64}$/.test(drCodeHash)) {
        kv.POKER_DONATION_ROUTER_CODEHASH = drCodeHash;
    }
    return kv;
}

/**
 * The FULL deployment-identity set for the canonical runtime env: contract
 * addresses + POKER_PROTOCOL_REGISTRY (buildKeyValues) + the version triplet
 * derived from latest.json.protocolRelease. This is the single place the runtime
 * env's identity is sourced from — no more manual 15-address + triplet copy
 * after a redeploy (the v6 doctor-12-fail root cause).
 */
export function buildRuntimeEnv(latest: any): Record<string, string> {
    const kv = buildKeyValues(latest);
    const rel = latest?.protocolRelease;
    // POKER_PROTOCOL_VERSION_UINT = the version the deployed orchestrator is bound
    // to (immutable on-chain) — a true POST-deploy runtime identity, safe to
    // auto-sync + doctor-check.
    //
    // EXPECTED_PROTOCOL_VERSION_UINT is DELIBERATELY NOT written here. It is a
    // PRE-deploy handoff input the operator sets to registry.latestVersion()+1 for
    // the NEXT register-release; auto-writing it as the JUST-registered version
    // would make it stale-by-one and trip the register-release
    // `EXPECTED == latestVersion()+1` assertion on the next deploy cycle — exactly
    // the manual-edit footgun rank3 set out to kill (H1/R2, deploy-hygiene verify
    // 2026-06-13). It stays operator-supplied per deploy (documented empty in
    // .env.example).
    if (rel && Number.isInteger(rel.version) && rel.version > 0) {
        kv.POKER_PROTOCOL_VERSION_UINT = String(rel.version);
    }
    const semver = rel?.semver ?? latest?.protocolVersion;
    if (semver) kv.PROTOCOL_VERSION_SEMVER = String(semver);
    // POKER_DONATION_ROUTER_CODEHASH is emitted by buildKeyValues (B5, 2026-07-16) so
    // it reaches BOTH the runtime env and the MCP example — see buildKeyValues above.
    return kv;
}

/**
 * Idempotent KEY=value upsert for a dotenv-style file.
 *  - existing key  → value replaced in place (only if it actually differs)
 *  - missing key   → APPENDED iff opts.append (machine-owned runtime .env); left
 *                    untouched otherwise (the hand-curated .env.example, whose
 *                    layout is maintained by humans)
 * Returns [newContent, changedKeys] so callers can report drift / write only on
 * change.
 */
export function upsertEnvContent(
    content: string,
    kv: Record<string, string>,
    opts: { append: boolean },
): [string, string[]] {
    let out = content;
    const changed: string[] = [];
    for (const [key, val] of Object.entries(kv)) {
        // B2 (Codex round-3, 2026-06-13) — match EVERY occurrence, not just the
        // first. dotenv keeps the LAST duplicate, so a first-only replace would
        // leave a stale trailing duplicate that silently wins at load AND makes
        // the --check drift gate false-pass (the first line looks updated →
        // changed=[], while the loaded value is the stale last one). Replacing
        // all occurrences keeps every line == desired, so the loaded value and
        // the drift check always agree.
        const reAll = new RegExp(`^${key}=.*$`, "mg");
        const matches = out.match(reAll);
        if (matches && matches.length > 0) {
            const desired = `${key}=${val}`;
            if (matches.some((m) => m !== desired)) {
                // Function replacer so a `$` in an address/version value is never
                // interpreted as a String.replace special pattern ($&, $1, …).
                out = out.replace(reAll, () => desired);
                changed.push(key);
            }
        } else if (opts.append) {
            if (out.length > 0 && !out.endsWith("\n")) out += "\n";
            out += `${key}=${val}\n`;
            changed.push(key);
        }
    }
    return [out, changed];
}
