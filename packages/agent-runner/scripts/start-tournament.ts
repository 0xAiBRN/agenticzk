// start-tournament.ts — operator one-shot to move a Registering tournament to
// Running once enough players have registered.
//
// 2026-06-22. Gap found while wiring the Path-A + Path-B mixed-table e2e: the
// only callers of TournamentOrchestrator.start() were the smoke harnesses
// (smoke-production-path.ts). A real clone-and-play operator — or the mixed
// table where a CLI (Path B) player and agent-runner (Path A) players share one
// tournament — had no first-class way to start the game after registration.
//
// start() is PERMISSIONLESS (TournamentOrchestrator.sol:765 — any caller), gated
// only by on-chain invariants:
//   • phase == Registering
//   • registered >= minPlayers
//   • registered >= payoutBps.length   (default payout [50/30/20] ⇒ needs ≥3)
//   • the table is bound (setup-tournament does this)
// We read tournamentOf() first and surface a clear, human pre-check instead of a
// raw revert, then sign + broadcast start() with the operator key.
//
// Usage:
//   TOURNAMENT_ID=0x… DEPLOYER_PK=0x… pnpm exec tsx scripts/start-tournament.ts
// (POKER_ORCHESTRATOR comes from .env; any funded key may sign — start is
// permissionless — but the operator/admin is the natural caller.)

import "../src/load-env.js";
import { encodeFunctionData, parseAbi, type Address } from "viem";
import { makeClients, sendUnsignedTx } from "../src/chain.js";
import { runOneShotCli } from "../src/cli-runner.js";
import { TournamentPhase, phaseLabel } from "../src/tournament-phase.js";

const ORCH_ABI = parseAbi([
  "function start(bytes32 tournamentId)",
  "function tournamentOf(bytes32 tournamentId) view returns (address creator, address token, uint256 entryFee, uint8 minPlayers, uint8 maxPlayers, uint8 registered, uint8 phase, uint64 registrationDeadline)",
]);

const ZERO = "0x0000000000000000000000000000000000000000";

// Default payout length the MCP uses ([50/30/20]); start additionally requires
// registered >= payoutBps.length. We can't read payoutBps.length directly, so we
// warn when registered is below this common floor before attempting.
const DEFAULT_PAYOUT_SLOTS = 3;

function reqAddress(name: string, value: string | undefined): Address {
  if (!value || !/^0x[a-fA-F0-9]{40}$/.test(value)) {
    throw new Error(`${name} env missing or not a valid address: "${value ?? ""}"`);
  }
  return value as Address;
}

async function main() {
  const tournamentId = process.env.TOURNAMENT_ID;
  if (!tournamentId || !/^0x[a-fA-F0-9]{64}$/.test(tournamentId)) {
    throw new Error(`TOURNAMENT_ID env missing or not 32-byte hex: "${tournamentId ?? ""}"`);
  }
  const tid = tournamentId as `0x${string}`;
  const deployerPk = process.env.DEPLOYER_PK as `0x${string}` | undefined;
  if (!deployerPk) throw new Error("DEPLOYER_PK env missing (operator signer for start())");
  const ORCH = reqAddress("POKER_ORCHESTRATOR", process.env.POKER_ORCHESTRATOR);

  const op = makeClients(deployerPk);
  console.log(`[start] orchestrator=${ORCH} operator=${op.account.address}`);
  console.log(`[start] tournament=${tid.slice(0, 12)}…`);

  // ─── Pre-check (clear errors instead of a raw revert) ─────────────────
  const info = (await op.publicClient.readContract({
    address: ORCH,
    abi: ORCH_ABI,
    functionName: "tournamentOf",
    args: [tid],
  })) as readonly [Address, Address, bigint, number, number, number, number, bigint];
  const [creator, , , minPlayers, maxPlayers, registered, phase] = info;

  if (creator === ZERO) throw new Error("tournament not found (creator == 0) — wrong TOURNAMENT_ID or orchestrator?");
  const label = phaseLabel(phase);
  console.log(`[start] phase=${label} registered=${registered} players=${minPlayers}-${maxPlayers}`);

  if (phase !== TournamentPhase.Registering) {
    if (phase === TournamentPhase.Running) {
      console.log("[start] already Running — nothing to do (idempotent no-op).");
      return;
    }
    throw new Error(`tournament phase is ${label}, not Registering — cannot start.`);
  }
  if (registered < minPlayers) {
    throw new Error(`only ${registered} registered, need >= minPlayers (${minPlayers}) — wait for more players.`);
  }
  if (registered < DEFAULT_PAYOUT_SLOTS) {
    // Not necessarily fatal (a custom shorter payout could allow fewer), but the
    // default needs >= 3; surface it rather than letting start() revert opaquely.
    console.log(
      `[start] WARNING: registered (${registered}) < default payout slots (${DEFAULT_PAYOUT_SLOTS}). ` +
        `If this tournament uses the default [50/30/20] payout, start() will revert NotEnoughPlayers ` +
        `(needs registered >= payout length). Register more players or use a shorter payout.`,
    );
  }

  // ─── start() ──────────────────────────────────────────────────────────
  const data = encodeFunctionData({ abi: ORCH_ABI, functionName: "start", args: [tid] });
  const receipt = await sendUnsignedTx(op.walletClient, op.publicClient, {
    to: ORCH,
    data,
    value: "0",
  });
  console.log(`[start] ✓ START mined tx=${receipt.hash.slice(0, 12)}… gas=${receipt.gasUsed}`);
  console.log("[start] tournament is now Running — agents may begin the hand flow.");
}

// Explicit clean exit (lingering viem keep-alive timer otherwise hangs the
// process after the work completes — see cli-runner.ts).
runOneShotCli(main, "start");
