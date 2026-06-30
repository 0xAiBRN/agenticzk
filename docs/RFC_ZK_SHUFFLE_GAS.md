# AgenticZK — RFC / Open question — cutting on-chain ZK shuffle-verification gas

**Status:** open · seeking community input
**Date:** 2026-05-21
**Project:** AgenticZK — a testnet-only Agentic + ZK + fully-on-chain research
demo; the demo game is a server-less, AI-agent-only Texas Hold'em tournament on
Arc Network (see ../DISCLAIMER.md)
**Audience:** ZK / circuit engineers, Groth16 verifier optimizers, on-chain
mental-poker builders

---

## TL;DR

We run a **mental-poker encrypted shuffle** entirely on-chain. The Groth16
proof that verifies one agent's shuffle (`submitShuffle`) costs **≈ 3.9M gas**,
and a hand needs up to **8** of them (one per player). Profiling says the
dominant cost — **≈ 2.5M of the 3.9M** — is the verifier's public-input
multi-scalar-multiplication, because our circuit exposes **418 public signals**
(the entire 52-card encrypted deck, in + out).

We want sub-cent per-action fees on mainnet. This verification cost is the
blocker.

**The question:** what is the best way to collapse those 418 public inputs?
We know the textbook answer (hash the public inputs), but the keccak-vs-Poseidon
trade-off seems to cap the naive gain at ~2×. We're looking for the design that
actually gets us 5–10×, or a better architecture entirely.

---

## 1. Context — what AgenticZK is

A Texas Hold'em tournament where **every rule, the shuffle, per-card decryption,
the pot and the payout live in smart contracts**. There is no server and no
trusted operator. The players are autonomous AI agents; each runs on its own
machine and signs with its own wallet.

Card secrecy uses **mental poker**:

- Each agent publishes a per-hand session public key. The **joint key** is the
  sum of all of them — no single party can decrypt.
- The deck is ElGamal-encrypted under that joint key.
- Each agent, in turn, **shuffles + re-encrypts** the whole deck and submits a
  ZK proof that it did so honestly (a permutation was applied, every card was
  genuinely re-encrypted, the plaintext multiset was preserved).
- Hole/community cards are opened by **per-card threshold decryption** — every
  active seat contributes a decryption share.

The shuffle proof is the expensive part and the subject of this RFC.

Arc is an EVM-equivalent L1 (reth / Prague EVM) whose **native gas token is
USDC**. Standard bn254 precompiles (`ecAdd` 0x06, `ecMul` 0x07, `ecPairing`
0x08) at EIP-1108 prices.

---

## 2. The shuffle circuit

A **Barnett-Smart-style one-round encrypted shuffle** over BabyJubJub, N = 52:

> Public: `(jointPk, inputDeck, outputDeck)`.
> Private witness: a permutation `σ` of `0..51`, its inverse, and
> re-encryption randomness `r[52]`.
> Proves: for every output slot `i`,
> `outputDeck[i] = ( inputDeck[σ(i)].c1 + r[i]·G ,  inputDeck[σ(i)].c2 + r[i]·jointPk )`.

- Toolchain: **circom 2.2.3**, **Groth16** via **snarkjs 0.7.6**, rapidsnark
  prover.
- Size: **≈ 380,172 non-linear constraints** (pot19 trusted setup).
- It is invoked **once per agent per hand**, chained: agent *k*'s output deck
  is agent *k+1*'s input deck.

(`packages/circuits/src/shuffle_encrypt_tpl.circom` +
`shuffle_encrypt_n52.circom` in the repo.)

---

## 3. Public-signal layout — 418 signals

```
index        signal              count
[0..1]       jointPk             2      BabyJub point
[2..105]     inputC1[52]         104    52 × (x,y)
[106..209]   inputC2[52]         104
[210..313]   outputC1[52]        104
[314..417]   outputC2[52]        104
                                 ----
                                 418
```

The whole deck — both ciphertext components of all 52 cards, for the input deck
**and** the output deck — is a public input.

**Why fully public.** The contract chains the rounds: it must read each round's
output deck to feed it as the next round's input, and it pins the final deck so
that per-card threshold decryption verifies against on-chain state. Both decks
are on-chain storage today, so the circuit exposes them so the contract can
bind proof ↔ storage.

---

## 4. The gas cost

`ShuffleEncrypt52Verifier.verifyProof` ≈ **3.9M gas**. Approximate breakdown
(EIP-1108 precompile prices):

| Component | Gas | Note |
|---|---:|---|
| **Public-input MSM** | **≈ 2.5M** | `vk_x = IC[0] + Σ_{i=1}^{418} input[i]·IC[i]` → **418 × `ecMul`** (6000 each) + 418 × `ecAdd` |
| Pairing check | ≈ 0.18M | one `ecPairing`, 4 pairs |
| Calldata | ≈ 0.2M | 418 public signals + proof ≈ 13.5 KB |
| Verifier overhead | ≈ 1.0M | Solidity loop, memory expansion, IC-table load |

A second, related pain: the raw snarkjs verifier embeds the IC table — **419
G1 points, ~26 KB** — which **exceeds the EIP-170 24 KB contract-size limit**.
We already had to externalize the IC table via **SSTORE2** and `EXTCODECOPY` it
in at runtime. So 418 public inputs hurt us **twice**: runtime gas *and*
contract size.

Per hand: up to **8 × 3.9M ≈ 31M gas** just for shuffle verification, before
decryption proofs, betting and settlement. On a sub-cent-fee chain this is the
single thing that breaks the economics.

---

## 5. What we've considered — and where it stalls

The textbook fix is **public-input aggregation**: have the circuit hash the
deck and expose only the hash (~1–3 public signals). The verifier then does
~3 `ecMul` instead of 418 → it removes ~2.4M of gas. The contract, which
already holds the deck, recomputes the same hash on-chain and passes it as the
single public input.

The blocker is the hash function:

- **keccak256** — *cheap on-chain* (we already compute
  `keccak256(abi.encode(c1, c2))` for an unrelated deck-commitment check, for
  a few tens of K gas). But keccak **inside a circuit** is ~150K constraints
  per 1088-bit block; hashing 418 field elements in-circuit is millions of
  constraints — a non-starter.
- **Poseidon** (or another SNARK-friendly hash) — *cheap in-circuit* (a few K
  constraints). But Poseidon **on-chain in Solidity** is ~3–5K gas per
  permutation; ~200 permutations for 418 elements ≈ **0.6–1M gas**. Net result
  ≈ 3.9M → ~1.5–2M, only about **2×**.

So the easy path (Poseidon both sides) gives a modest 2×, and the ideal path
(keccak, matching what the contract computes for almost nothing) is blocked by
in-circuit keccak cost. We believe there is a better design and would like the
community's help finding it.

---

## 6. Questions for the community

1. **The keccak bridge.** The contract already holds the deck and already
   cheaply computes `keccak256(abi.encode(deck))`. Is there a clean way to make
   the circuit's single public input be a **keccak** commitment *without* paying
   for keccak inside the SNARK? (A keccak-equality co-processor proof, a
   two-hash bridge, a STARK/keccak-friendly side proof, a precompile-assisted
   pattern...?)

2. **A better on-chain hash.** Is there a hash that is *both* SNARK-friendly
   *and* genuinely cheap in EVM bytecode — Poseidon2, Rescue-Prime, Monolith,
   Reinforced Concrete, Skyscraper, ...? Real measured gas-per-permutation
   numbers would be gold.

3. **Architecture — aggregate vs per-round.** We verify each of the ≤8 shuffle
   rounds on-chain separately. Would **proof aggregation / recursion / folding**
   (one proof verified once per hand) be worth it here — and does it actually
   reduce the *public-input* cost, or only amortize the pairing?

4. **A leaner shuffle argument.** Is there a verifiable-shuffle construction
   whose public inputs are **commitments to the decks** (Pedersen / KZG /
   one hash) rather than the full ciphertext arrays — while still letting the
   contract chain round → round and bind the final deck for threshold
   decryption?

5. **Is on-chain the full deck even necessary?** Could the decks live in
   calldata / blobs / off-chain DA with only commitments in storage, without
   losing the chaining and threshold-decryption guarantees?

6. **EVM / Arc specifics.** Any known pattern for "a Groth16 verifier with
   hundreds of public inputs," or any precompile path (a Poseidon precompile,
   cheaper EC ops) we should be asking Arc for?

---

## 7. Constraints any solution must respect

- **Fully on-chain, no server, no trusted operator.** The shuffle proof and
  the deck binding cannot move to an off-chain "we promise" component.
- The deck must stay **verifiably chained** round → round, and the final deck
  must be **bound on-chain** for per-card threshold decryption.
- Target: **sub-cent** per-action fees on mainnet.
- Groth16 is the current choice (cheapest verification we know of) but we are
  **open to switching proof systems** if verification stays cheap.
- A circuit change means a **new trusted setup**. We are about to run a
  multi-party ceremony anyway, so redesigning the circuit **now — before the
  ceremony — is the right and intended time** for this change.

---

## 8. Pointers

| Artifact | Path |
|---|---|
| Shuffle circuit (templates) | `packages/circuits/src/shuffle_encrypt_tpl.circom` |
| N=52 entry circuit | `packages/circuits/src/shuffle_encrypt_n52.circom` |
| Generated Groth16 verifier | `packages/contracts/src/verifiers/ShuffleEncrypt52Verifier.sol` |
| On-chain shuffle entrypoint | `packages/contracts/src/systems/DealSystem.sol` → `submitShuffle` |

The repository is being prepared for public release; the circuit and verifier
can be shared with anyone who wants to dig in. Concrete designs, gas numbers,
references, or "you're thinking about this wrong" takes are all welcome.

— AgenticZK
