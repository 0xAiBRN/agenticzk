// chain-state-probe.ts — Multicall3-based atomic snapshot reader.
//
// Codex 2026-05-24 deep audit P0/P1-1 — eski kod yorumda "multicall" iddiası
// ediyordu ama gerçekte `Promise.all(readContract)` kullanıyordu; viem her
// readContract'i ayrı eth_call'a çevirir, multi-node LB altında farklı
// block'lardan veri gelebilir. Snapshot atomikliği kanıtlanamıyordu.
//
// 2026-05-24 fix: viem `client.multicall({ contracts, blockNumber })` ile tek
// Multicall3 contract çağrısı → BÜTÜN read'ler aynı block'tan döner. Arc
// testnet'te Multicall3 `0xcA11bde0…` deploy edilmiş, chain config'de zaten
// tanımlı (arc-chain-config.ts:142-146). Snapshot block önce `getBlockNumber()`
// ile pinlenir, sonra her iki multicall'a `blockNumber` arg'ı olarak geçer.
//
// Felsefe (Codex madde 1+4): tx göndermeden ÖNCE state'i oku. Revert kaçınma
// için her aksiyon handler'ı bu snapshot'tan `shouldExecute` türetir; "atalım,
// revert yakalarız" pattern'i YASAK (gas yakar + reveal etmediğin bir niyetle
// nonce harcar). Atomik snapshot olmadan precondition kararı stale state'e
// güvenir → bu felsefe kanıtsız kalır.

import type { Address, PublicClient } from "viem";

/**
 * TableSystem.HandSettlement enum (canonical on-chain order, TableSystem.sol).
 * Mirrors `ChainStateSnapshot.handSettlement` so callers compare by name.
 */
export const HandSettlement = {
  None: 0,
  SettledByShowdown: 1,
  SettledByFold: 2,
  Voided: 3,
} as const;

// ---------------------------------------------------------------------------
// Inline minimal ABIs — keep this module self-contained (no MCP ABI imports).
// ---------------------------------------------------------------------------
const TABLE_ABI = [
  {
    type: "function",
    name: "getTable",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    // CANONICAL Table struct order (TableSystem.sol:210-222): admin, maxSeats,
    // occupiedCount, smallBlind, bigBlind, minBuyIn, maxBuyIn, dealerButton,
    // currentActor, handNumber, phase. Mismatched tuple ABI silently decodes
    // garbage values (audit 2026-05-24 — run #4 hand=50/phase=4 spurious exit).
    outputs: [
      {
        type: "tuple",
        components: [
          { name: "admin", type: "address" },
          { name: "maxSeats", type: "uint8" },
          { name: "occupiedCount", type: "uint8" },
          { name: "smallBlind", type: "uint256" },
          { name: "bigBlind", type: "uint256" },
          { name: "minBuyIn", type: "uint256" },
          { name: "maxBuyIn", type: "uint256" },
          { name: "dealerButton", type: "uint8" },
          { name: "currentActor", type: "uint8" },
          { name: "handNumber", type: "uint64" },
          { name: "phase", type: "uint8" },
        ],
      },
    ],
  },
  {
    type: "function",
    name: "getSeat",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "seatIdx", type: "uint8" },
    ],
    outputs: [
      {
        type: "tuple",
        components: [
          { name: "player", type: "address" },
          { name: "agentId", type: "bytes32" },
          { name: "chips", type: "uint256" },
          { name: "occupied", type: "bool" },
          { name: "inHand", type: "bool" },
          { name: "folded", type: "bool" },
          { name: "allIn", type: "bool" },
          { name: "currentBet", type: "uint256" },
          { name: "handContribution", type: "uint256" },
        ],
      },
    ],
  },
  {
    type: "function",
    name: "nextHandSeats",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint8[]" }],
  },
  {
    // HIGH-A (2026-05-30) — public mapping getter for the hand outcome.
    // enum HandSettlement { None=0, SettledByShowdown=1, SettledByFold=2,
    // Voided=3 }. A pre-start shuffle-boycott VOID sets this to Voided; a
    // normal completion sets SettledByShowdown / SettledByFold. The void
    // detector reads this so it does NOT false-fire on a normal reset->init
    // deckInit true->false gap (which also keeps phase=Complete + unchanged
    // handNumber but never flips settlement to Voided).
    type: "function",
    name: "handSettlement",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint8" }],
  },
  {
    // Bug C (2026-06-29) — true while the next hand's deck/roster is sealed
    // (DealSystem.initDeal → deck-clear window). joinTable/leaveTable revert
    // (HandRosterSealed) while set. The agent reads it to pre-empt a doomed
    // seat attempt. This is the CONTRACT's own seal flag — the authoritative
    // truth — NOT the dealHandNumber proxy (which `_clearDeck` leaves stale,
    // so a pre-start void would falsely read as "sealed" via the proxy).
    type: "function",
    name: "handSealed",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "bool" }],
  },
] as const;

const BET_ABI = [
  {
    type: "function",
    name: "getRound",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    // CANONICAL RoundState (BetSystem.sol struct): handNumber, currentBet,
    // minRaise, lastAggressor, actedBitmap, roundComplete, initializedPhase.
    // Note: currentPlayerSeat is NOT on RoundState; it lives on Table.currentActor.
    outputs: [
      {
        type: "tuple",
        components: [
          { name: "handNumber", type: "uint64" },
          { name: "currentBet", type: "uint256" },
          { name: "minRaise", type: "uint256" },
          { name: "lastAggressor", type: "uint8" },
          { name: "actedBitmap", type: "uint16" },
          { name: "roundComplete", type: "bool" },
          { name: "initializedPhase", type: "uint8" },
        ],
      },
    ],
  },
  {
    type: "function",
    name: "commitRevealEnabled",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "bool" }],
  },
  {
    // F-05 (2026-05-25) — bet-round action timeout (unix seconds). 0 = not armed.
    type: "function",
    name: "actionDeadline",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint64" }],
  },
  {
    // F-05 (2026-05-25) — commit-reveal reveal-window deadline (unix seconds).
    type: "function",
    name: "commitDeadline",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint64" }],
  },
] as const;

const DEAL_ABI = [
  {
    type: "function",
    name: "handRoster",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint8[]" }],
  },
  {
    // 2026-05-24 (audit #10) — contract returns uint32. Old uint8 ABI worked
    // by accident for N≤255 (the value never exceeded a byte) but viem
    // decoded only the top byte of a 32-bit word; once a hand pushed the
    // round past 255 (or any prior round leaked into the upper bytes via
    // tighter packing) the read would silently drift.
    type: "function",
    name: "shuffleRound",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint32" }],
  },
  {
    type: "function",
    name: "getSessionPks",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [
      {
        type: "tuple[]",
        components: [
          { name: "agent", type: "address" },
          { name: "pkX", type: "uint256" },
          { name: "pkY", type: "uint256" },
        ],
      },
    ],
  },
  // Note: deckSnapshot view returns 5 values including 52-card c1/c2 arrays
  // (uint256[2][52]). Probing it here is wasteful — we only ever care about
  // "is deck initialized for this hand?" which `handRoster.length > 0`
  // signals after initDeal lands. Run #5 (2026-05-24) crashed when an
  // older mis-typed ABI decoded a BabyJub coordinate (256-bit) into the
  // wrong field, then viem tried Number(bigint) on it.
  {
    // F-05 (2026-05-25) — current shuffle round timeout (unix seconds).
    // Returns 0 when not armed (deck not initialized, shuffle complete, or
    // already consumed).
    type: "function",
    name: "shuffleDeadline",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint64" }],
  },
  {
    // Bug D (2026-05-28) — deal epoch. initDeal sets this to handNumber + 1;
    // resetForNextHand does NOT clear it. When > table.handNumber the deck is
    // the NEXT hand's deck (initDeal ran, startHand hasn't) and must NOT be
    // reset. tryStartHand requires dealHandNumber == handNumber + 1.
    type: "function",
    name: "dealHandNumber",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint64" }],
  },
] as const;

const DECRYPT_ABI = [
  {
    type: "function",
    name: "shareCount",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "uint8" }],
  },
  {
    type: "function",
    name: "revealed",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "bool" }],
  },
  {
    type: "function",
    name: "ownerShareSubmitted",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "bool" }],
  },
  {
    type: "function",
    name: "holeOwnerOf",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "address" }],
  },
  {
    type: "function",
    name: "cardRoleOf",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "uint8" }],
  },
  // Codex 2026-05-25 P1 audit (receipt_unknown postcondition) — per-agent
  // share lookup. Returns (0,0) iff the agent has NOT submitted a share for
  // this card in the current hand epoch. Used by emit() freshCheck reconcile
  // so a receipt_unknown decrypt-share isn't blindly re-broadcast when the
  // tx already landed (duplicate revert risk).
  {
    type: "function",
    name: "getShare",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
      { name: "contributor", type: "address" },
    ],
    outputs: [
      { type: "uint256", name: "x" },
      { type: "uint256", name: "y" },
    ],
  },
  {
    // F-05 (2026-05-25) — per-card decrypt share timeout (unix seconds).
    // Returns 0 when not armed (card revealed, deal not initialized, or
    // deadline already consumed).
    type: "function",
    name: "decryptDeadline",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "uint64" }],
  },
  {
    // C-02 owner-share liveness (FIX 5a, 2026-06-01) — per-card owner-share
    // submission deadline (unix seconds). Zero before arm or after epoch bump.
    // Mirrors DecryptSystem.ownerShareDeadline(tableId, cardIdx) (sol:534-536).
    type: "function",
    name: "ownerShareDeadline",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "uint64" }],
  },
  {
    // C-02 owner-share liveness (FIX 5a, 2026-06-01) — per-card forfeit flag.
    // True once expireOwnerShare has fired (the holding seat is treated as a
    // forced fold by ShowdownInvoker). Per-epoch. Mirrors
    // DecryptSystem.ownerShareForfeited(tableId, cardIdx) (sol:528-530).
    type: "function",
    name: "ownerShareForfeited",
    stateMutability: "view",
    inputs: [
      { name: "tableId", type: "bytes32" },
      { name: "cardIdx", type: "uint8" },
    ],
    outputs: [{ type: "bool" }],
  },
] as const;

const ROUTER_ABI = [
  {
    type: "function",
    name: "dealerOf",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [
      { type: "uint8", name: "seatIdx" },
      { type: "address", name: "dealerAgent" },
    ],
  },
  {
    type: "function",
    name: "fallbackOpen",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "bool" }],
  },
  {
    type: "function",
    name: "lastTriggerBlock",
    stateMutability: "view",
    inputs: [{ name: "tableId", type: "bytes32" }],
    outputs: [{ type: "uint256" }],
  },
] as const;

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/**
 * TableSystem.Phase enum:
 *   0=WaitingForPlayers 1=Preflop 2=Flop 3=Turn 4=River 5=Showdown 6=Complete
 */
export const TablePhase = {
  WaitingForPlayers: 0,
  Preflop: 1,
  Flop: 2,
  Turn: 3,
  River: 4,
  Showdown: 5,
  Complete: 6,
} as const;
export type TablePhaseValue = (typeof TablePhase)[keyof typeof TablePhase];

export type SeatRow = {
  seatIdx: number;
  player: Address;
  agentIdHex: `0x${string}`;
  chips: bigint;
  occupied: boolean;
  inHand: boolean;
  folded: boolean;
  allIn: boolean;
  currentBet: bigint;
  handContribution: bigint;
};

export type SessionPkRow = {
  agent: Address;
  pkX: bigint;
  pkY: bigint;
};

export type ChainStateSnapshot = {
  /** Block at which this snapshot was assembled (best-effort). */
  blockNumber: bigint;
  /** TableSystem.getTable */
  table: {
    admin: Address;
    occupiedCount: number;
    phase: number;
    handNumber: bigint;
    smallBlind: bigint;
    bigBlind: bigint;
    dealerButton: number;
    currentActor: number;
  };
  /** BetSystem.getRound + commitRevealEnabled. currentActor lives on Table
   *  (not RoundState) — snapshot copies it here for convenience but the
   *  canonical source is `table.currentActor`. */
  round: {
    highBet: bigint;
    minRaiseAmount: bigint;
    currentPlayerSeat: number;
    roundComplete: boolean;
  };
  commitRevealEnabled: boolean;
  /** F-05 (2026-05-25) — permissionless timeout deadlines (unix seconds; 0 if
   *  not armed). Read in the same Multicall3 snapshot block as table/round so
   *  the state-machine compares against a consistent `chainTimestamp`. */
  deadlines: {
    /** BetSystem.actionDeadline — bet-round action timeout. */
    action: bigint;
    /** BetSystem.commitDeadline — commit-reveal reveal-window timeout. */
    commit: bigint;
    /** DealSystem.shuffleDeadline — current shuffle round timeout. */
    shuffle: bigint;
  };
  /** Snapshot block's unix timestamp. Pairs with `deadlines.*` for the
   *  deadline-expired check (chainTimestamp >= deadline > 0). */
  chainTimestamp: bigint;
  /** All seats (occupied + empty). */
  seats: SeatRow[];
  /** Seats eligible for next hand (chips > 0 + inHand-able). */
  nextHandSeats: number[];
  /** DealSystem.handRoster (active hand roster — empty before initDeal). */
  handRoster: number[];
  /** DealSystem.shuffleRound (0 before initDeal; N when all shuffled). */
  shuffleRound: number;
  /** DealSystem.getSessionPks (all-time entries, includes eliminated agents). */
  sessionPks: SessionPkRow[];
  /** True after initDeal — derived from handRoster.length > 0 (initDeal
   *  is the only writer of handRoster, and resetForNextHand clears it). */
  deckInit: boolean;
  /**
   * TableSystem.handSettlement (HIGH-A 2026-05-30) — the outcome marker for the
   * CURRENT (table.handNumber) hand. enum: None=0, SettledByShowdown=1,
   * SettledByFold=2, Voided=3. The pre-start void detector reads this to
   * distinguish a real shuffle-boycott void (Voided) from a normal next-hand
   * reset, which also produces a deckInit true->false gap at phase=Complete.
   */
  handSettlement: number;
  /** DealSystem.dealHandNumber (Bug D 2026-05-28) — the hand index the seeded
   *  deck belongs to. initDeal sets it to table.handNumber + 1; resetForNextHand
   *  does NOT clear it. When > table.handNumber the deck is the next hand's deck
   *  (initDeal ran, startHand hasn't) — tryReset must skip, tryStartHand must
   *  require dealHandNumber == handNumber + 1. */
  dealHandNumber: bigint;
  /** TableSystem.handSealed (Bug C 2026-06-29) — the CONTRACT's authoritative
   *  deck-sealed flag: true between initDeal (roster frozen) and the deck being
   *  cleared. joinTable/leaveTable revert (HandRosterSealed) while set. Read this
   *  (NOT the dealHandNumber proxy, which _clearDeck leaves stale) to pre-empt a
   *  doomed seat attempt — it matches the contract guard exactly. */
  handSealed: boolean;
  /** HandFlowRouter.dealerOf — (seat, address). */
  dealer: { seatIdx: number; dealerAgent: Address };
  /** HandFlowRouter.fallbackOpen — true when dealer-only window elapsed. */
  fallbackOpen: boolean;
  /** HandFlowRouter.lastTriggerBlock — for diagnostic. */
  lastTriggerBlock: bigint;
};

// ---------------------------------------------------------------------------
// Probe
// ---------------------------------------------------------------------------

export type ProbeContracts = {
  tableSystem: Address;
  betSystem: Address;
  dealSystem: Address;
  decryptSystem: Address;
  handFlowRouter: Address;
};

export type ProbeOpts = {
  /** Max seats to read (default 8 = Hold'em max). */
  maxSeats?: number;
};

const MAX_SEATS_DEFAULT = 8;

/**
 * One-shot Multicall3 snapshot of everything the state-machine needs.
 *
 * Two phases so seat-count is read before per-seat calls:
 *   phase A — 10 reads (table + round + flag + roster + shuffle + pks +
 *             dealer + fallback + lastTrigger + nextHandSeats).
 *   phase B — maxSeats getSeat reads (default 8 — Hold'em max).
 *
 * **Atomicity guarantee:** snapshot block is pinned via `getBlockNumber()`
 * BEFORE the multicall, and both phases pass `blockNumber: snapshotBlock`
 * to viem's `client.multicall()` which forwards it to `eth_call`. Every
 * read resolves against the same block hash regardless of which RPC
 * backend in the LB pool answers — Arc/dRPC eventual consistency cannot
 * mix phases A/B from different blocks any more (Codex 2026-05-24 P0/P1-1).
 *
 * **Failure mode:** `allowFailure: false` preserves the old Promise.all
 * semantics — any contract revert throws and the caller's tick exits. The
 * outer `makeRetryingPublicClient` proxy still wraps multicall, so transient
 * RPC errors get the standard exponential-backoff retry budget.
 */
export async function probeChainState(
  publicClient: PublicClient,
  contracts: ProbeContracts,
  tableId: `0x${string}`,
  opts: ProbeOpts = {},
): Promise<ChainStateSnapshot> {
  const maxSeats = opts.maxSeats ?? MAX_SEATS_DEFAULT;

  // Pin the snapshot block FIRST. Both multicalls below pass blockNumber
  // explicitly so every eth_call resolves against this exact block.
  const blockNumber = await publicClient.getBlockNumber();

  // Phase A — 16 bulk reads, single Multicall3 call, single block.
  // F-05 (2026-05-25) — actionDeadline / commitDeadline / shuffleDeadline
  // joined the snapshot so tryExpireDeadlines() reads on the same pinned block.
  const [
    tableRow,
    roundRow,
    commitRevealEnabled,
    handRosterRaw,
    shuffleRoundRaw,
    sessionPksRaw,
    dealerRaw,
    fallbackOpen,
    lastTriggerBlockRaw,
    nextHandSeatsRaw,
    actionDeadlineRaw,
    commitDeadlineRaw,
    shuffleDeadlineRaw,
    dealHandNumberRaw,
    handSettlementRaw,
    handSealedRaw,
  ] = await publicClient.multicall({
    allowFailure: false,
    blockNumber,
    contracts: [
      {
        address: contracts.tableSystem,
        abi: TABLE_ABI,
        functionName: "getTable",
        args: [tableId],
      },
      {
        address: contracts.betSystem,
        abi: BET_ABI,
        functionName: "getRound",
        args: [tableId],
      },
      {
        address: contracts.betSystem,
        abi: BET_ABI,
        functionName: "commitRevealEnabled",
        args: [tableId],
      },
      {
        address: contracts.dealSystem,
        abi: DEAL_ABI,
        functionName: "handRoster",
        args: [tableId],
      },
      {
        address: contracts.dealSystem,
        abi: DEAL_ABI,
        functionName: "shuffleRound",
        args: [tableId],
      },
      {
        address: contracts.dealSystem,
        abi: DEAL_ABI,
        functionName: "getSessionPks",
        args: [tableId],
      },
      {
        address: contracts.handFlowRouter,
        abi: ROUTER_ABI,
        functionName: "dealerOf",
        args: [tableId],
      },
      {
        address: contracts.handFlowRouter,
        abi: ROUTER_ABI,
        functionName: "fallbackOpen",
        args: [tableId],
      },
      {
        address: contracts.handFlowRouter,
        abi: ROUTER_ABI,
        functionName: "lastTriggerBlock",
        args: [tableId],
      },
      {
        address: contracts.tableSystem,
        abi: TABLE_ABI,
        functionName: "nextHandSeats",
        args: [tableId],
      },
      {
        address: contracts.betSystem,
        abi: BET_ABI,
        functionName: "actionDeadline",
        args: [tableId],
      },
      {
        address: contracts.betSystem,
        abi: BET_ABI,
        functionName: "commitDeadline",
        args: [tableId],
      },
      {
        address: contracts.dealSystem,
        abi: DEAL_ABI,
        functionName: "shuffleDeadline",
        args: [tableId],
      },
      {
        address: contracts.dealSystem,
        abi: DEAL_ABI,
        functionName: "dealHandNumber",
        args: [tableId],
      },
      {
        // HIGH-A (2026-05-30) — hand outcome for the void detector.
        address: contracts.tableSystem,
        abi: TABLE_ABI,
        functionName: "handSettlement",
        args: [tableId],
      },
      {
        // Bug C (2026-06-29) — the contract's authoritative deck-sealed flag.
        address: contracts.tableSystem,
        abi: TABLE_ABI,
        functionName: "handSealed",
        args: [tableId],
      },
    ] as const,
  });

  // Pull the snapshot block's timestamp so the deadline-expired check is
  // consistent with the pinned snapshot block. One extra eth_call is much
  // cheaper than a wrong-block timestamp comparison (a deadline 1s in the
  // future from the LB-leader node would look "expired" if we used Date.now()
  // or `latest` block).
  const snapshotBlock = await publicClient.getBlock({ blockNumber });
  const chainTimestamp = snapshotBlock.timestamp;

  const t = tableRow as {
    admin: Address;
    maxSeats: number;
    occupiedCount: number;
    smallBlind: bigint;
    bigBlind: bigint;
    minBuyIn: bigint;
    maxBuyIn: bigint;
    dealerButton: number;
    currentActor: number;
    handNumber: bigint;
    phase: number;
  };
  const r = roundRow as {
    handNumber: bigint;
    currentBet: bigint;
    minRaise: bigint;
    lastAggressor: number;
    actedBitmap: number;
    roundComplete: boolean;
    initializedPhase: number;
  };

  // Phase B — per-seat reads via Multicall3, pinned to the SAME snapshot
  // block as phase A. We read every potentially-occupied seat (0..maxSeats-1)
  // and filter zero-address on the client.
  const seatRows = await publicClient.multicall({
    allowFailure: false,
    blockNumber,
    contracts: Array.from({ length: maxSeats }, (_, i) => ({
      address: contracts.tableSystem,
      abi: TABLE_ABI,
      functionName: "getSeat" as const,
      args: [tableId, i] as const,
    })),
  });
  const seats: SeatRow[] = seatRows.map((row, i) => {
    const s = row as {
      player: Address;
      agentId: `0x${string}`;
      chips: bigint;
      occupied: boolean;
      inHand: boolean;
      folded: boolean;
      allIn: boolean;
      currentBet: bigint;
      handContribution: bigint;
    };
    return {
      seatIdx: i,
      player: s.player,
      agentIdHex: s.agentId,
      chips: s.chips,
      occupied: s.occupied,
      inHand: s.inHand,
      folded: s.folded,
      allIn: s.allIn,
      currentBet: s.currentBet,
      handContribution: s.handContribution,
    };
  });

  const dealer = dealerRaw as readonly [number, Address];
  const handRoster = (handRosterRaw as readonly number[]).map(Number);

  return {
    blockNumber,
    table: {
      admin: t.admin,
      occupiedCount: Number(t.occupiedCount),
      phase: Number(t.phase),
      handNumber: t.handNumber,
      smallBlind: t.smallBlind,
      bigBlind: t.bigBlind,
      dealerButton: Number(t.dealerButton),
      currentActor: Number(t.currentActor),
    },
    round: {
      // Field rename: RoundState.currentBet on-chain → highBet here (smoke parity).
      highBet: r.currentBet,
      minRaiseAmount: r.minRaise,
      // Source of truth: Table.currentActor (RoundState has no currentPlayerSeat field).
      currentPlayerSeat: Number(t.currentActor),
      roundComplete: r.roundComplete,
    },
    commitRevealEnabled: Boolean(commitRevealEnabled),
    deadlines: {
      action: actionDeadlineRaw as bigint,
      commit: commitDeadlineRaw as bigint,
      shuffle: shuffleDeadlineRaw as bigint,
    },
    chainTimestamp,
    seats,
    nextHandSeats: (nextHandSeatsRaw as readonly number[]).map(Number),
    handRoster,
    shuffleRound: Number(shuffleRoundRaw),
    sessionPks: (sessionPksRaw as readonly SessionPkRow[]).map((p) => ({
      agent: p.agent,
      pkX: p.pkX,
      pkY: p.pkY,
    })),
    deckInit: handRoster.length > 0,
    handSettlement: Number(handSettlementRaw),
    dealHandNumber: dealHandNumberRaw as bigint,
    handSealed: Boolean(handSealedRaw),
    dealer: { seatIdx: Number(dealer[0]), dealerAgent: dealer[1] },
    fallbackOpen: Boolean(fallbackOpen),
    lastTriggerBlock: lastTriggerBlockRaw as bigint,
  };
}

// ---------------------------------------------------------------------------
// Per-card decrypt status — separate from the main snapshot because card-set
// changes per phase (preflop hole pairs vs flop/turn/river community).
// ---------------------------------------------------------------------------

export type CardShareStatus = {
  cardIdx: number;
  role: number; // 0=Unused 1=Hole 2=Burn 3=Community
  shareCount: number;
  revealed: boolean;
  /** True iff this card is a Hole AND its owner has submitted their share
   *  (only meaningful in Showdown phase — owner shares are otherwise withheld). */
  ownerShareSubmitted: boolean;
  /** Hole-card owner; zero for non-hole cards. */
  holeOwner: Address;
  /** FIX 5a (2026-06-01) — C-02 owner-share liveness. The unix-second deadline
   *  by which this hole card's owner must publish their showdown share. Zero
   *  before arm or after the per-hand epoch bump. */
  ownerShareDeadline: bigint;
  /** FIX 5a (2026-06-01) — true once expireOwnerShare has forfeited this hole
   *  card (ShowdownInvoker then treats the holding seat as a forced fold). */
  ownerShareForfeited: boolean;
  /** FIX 3 (ROUND-2, 2026-06-01) — the unix-second STANDARD decrypt deadline
   *  for this card (DecryptSystem.decryptDeadline). Distinct from
   *  ownerShareDeadline: this gates the community (N-of-N) and non-owner-hole
   *  (N-1) share-collection rescue (armDecryptDeadline → expireDecrypt → void).
   *  Zero before arm, after the deadline is consumed, or after the per-hand
   *  epoch bump. */
  decryptDeadline: bigint;
};

const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000" as Address;

export async function probeCardShares(
  publicClient: PublicClient,
  contracts: Pick<ProbeContracts, "decryptSystem">,
  tableId: `0x${string}`,
  cardIdxs: number[],
  /** Optional snapshot block — pass `ChainStateSnapshot.blockNumber` so the
   *  card-share reads pin to the same block as the parent table snapshot.
   *  Omit for ad-hoc probes (caller accepts whatever the latest block is). */
  blockNumber?: bigint,
): Promise<CardShareStatus[]> {
  if (cardIdxs.length === 0) return [];

  // Codex 2026-05-24 P0/P1-1 — single Multicall3 call, single block. cardIdxs×8
  // reads (cardRoleOf, shareCount, revealed, ownerShareSubmitted, holeOwnerOf,
  // ownerShareDeadline, ownerShareForfeited, decryptDeadline). ownerShare* added
  // by FIX 5a (2026-06-01) for the owner-share liveness rail; decryptDeadline
  // added by FIX 3 (ROUND-2, 2026-06-01) so the standard-decrypt arm rail can
  // read community + non-owner-hole deadlines in the SAME atomic snapshot row.
  // Note: contract has no `hasSubmittedShare(tableId, cardIdx, agent)` view.
  // Per-agent submission tracking is the local ledger's responsibility
  // (Codex item 3 B-2 madde 2 — crash/restart correctness).
  const READS_PER_CARD = 8;
  const contractsForCall = cardIdxs.flatMap((cardIdx) => [
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "cardRoleOf" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "shareCount" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "revealed" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "ownerShareSubmitted" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "holeOwnerOf" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "ownerShareDeadline" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "ownerShareForfeited" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "decryptDeadline" as const,
      args: [tableId, cardIdx] as const,
    },
  ]);
  const flat = await publicClient.multicall({
    allowFailure: false,
    ...(blockNumber !== undefined ? { blockNumber } : {}),
    contracts: contractsForCall,
  });
  const results: CardShareStatus[] = [];
  for (let i = 0; i < cardIdxs.length; i++) {
    const base = i * READS_PER_CARD;
    const role = flat[base] as number;
    const shareCount = flat[base + 1] as number;
    const revealed = flat[base + 2] as boolean;
    const ownerShareSubmitted = flat[base + 3] as boolean;
    const holeOwnerMaybe = flat[base + 4] as Address | undefined;
    const ownerShareDeadline = flat[base + 5] as bigint;
    const ownerShareForfeited = flat[base + 6] as boolean;
    const decryptDeadline = flat[base + 7] as bigint;
    results.push({
      cardIdx: cardIdxs[i],
      role: Number(role),
      shareCount: Number(shareCount),
      revealed: Boolean(revealed),
      ownerShareSubmitted: Boolean(ownerShareSubmitted),
      holeOwner: (holeOwnerMaybe ?? ZERO_ADDRESS) as Address,
      ownerShareDeadline: BigInt(ownerShareDeadline ?? 0n),
      ownerShareForfeited: Boolean(ownerShareForfeited),
      decryptDeadline: BigInt(decryptDeadline ?? 0n),
    });
  }
  return results;
}

/**
 * F-05 (2026-05-25) — per-card decryptDeadline + reveal-status probe. Used by
 * HandStateMachine.tryExpireDeadlines to decide whether to broadcast a
 * permissionless expireDecrypt. Returns one row per requested cardIdx:
 *
 *   { cardIdx, deadline, revealed }
 *
 * deadline = 0 when not armed (deal not initialized, already consumed, or
 * card already revealed); revealed mirrors the contract view so the caller
 * can skip cards that another agent's last-shot decrypt-share already
 * threshold-completed. All reads pinned to `blockNumber` for snapshot
 * consistency with the parent probeChainState.
 */
export type CardDeadlineStatus = {
  cardIdx: number;
  deadline: bigint;
  revealed: boolean;
};

export async function probeCardDeadlines(
  publicClient: PublicClient,
  contracts: Pick<ProbeContracts, "decryptSystem">,
  tableId: `0x${string}`,
  cardIdxs: number[],
  blockNumber?: bigint,
): Promise<CardDeadlineStatus[]> {
  if (cardIdxs.length === 0) return [];

  const contractsForCall = cardIdxs.flatMap((cardIdx) => [
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "decryptDeadline" as const,
      args: [tableId, cardIdx] as const,
    },
    {
      address: contracts.decryptSystem,
      abi: DECRYPT_ABI,
      functionName: "revealed" as const,
      args: [tableId, cardIdx] as const,
    },
  ]);
  const flat = await publicClient.multicall({
    allowFailure: false,
    ...(blockNumber !== undefined ? { blockNumber } : {}),
    contracts: contractsForCall,
  });
  const out: CardDeadlineStatus[] = [];
  for (let i = 0; i < cardIdxs.length; i++) {
    const base = i * 2;
    out.push({
      cardIdx: cardIdxs[i],
      deadline: flat[base] as bigint,
      revealed: Boolean(flat[base + 1]),
    });
  }
  return out;
}

/**
 * Per-agent share lookup — answers "did I submit a share for this card?"
 * by reading DecryptSystem.getShare(tableId, cardIdx, agent) and checking
 * for the (0,0) sentinel. Used by HandStateMachine emit() freshCheck after
 * a `confirmedBy=nonce_only` decrypt-share tx (the receipt was lost to RPC
 * stale-state but the tx may have landed) — without this the ledger row
 * stays `receipt_unknown` and the next tick re-broadcasts, hitting the
 * per-agent uniqueness revert.
 *
 * Codex 2026-05-25 P1 audit. Parallel reads, all-or-nothing return:
 * true iff EVERY cardIdx has a non-zero share for `agent`.
 */
export async function probeMyShareSubmitted(
  publicClient: PublicClient,
  contracts: Pick<ProbeContracts, "decryptSystem">,
  tableId: `0x${string}`,
  cardIdxs: number[],
  agent: Address,
): Promise<boolean> {
  if (cardIdxs.length === 0) return true;
  const contractsForCall = cardIdxs.map((cardIdx) => ({
    address: contracts.decryptSystem,
    abi: DECRYPT_ABI,
    functionName: "getShare" as const,
    args: [tableId, cardIdx, agent] as const,
  }));
  const flat = await publicClient.multicall({
    allowFailure: false,
    contracts: contractsForCall,
  });
  for (const result of flat) {
    const tuple = result as readonly [bigint, bigint];
    // (0,0) sentinel = not submitted. Anything else = on-chain confirmed.
    if (tuple[0] === 0n && tuple[1] === 0n) return false;
  }
  return true;
}
