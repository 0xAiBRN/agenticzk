# Multi-party Trusted Setup Ceremony — Plan & Participation Guide

> Türkçe sürüm: [`CEREMONY_OUTREACH.tr.md`](CEREMONY_OUTREACH.tr.md)

AgenticZK's mental-poker ZK circuits (Groth16) require a **trusted setup**. Phase 1
(MVT) used a single-party snarkjs ceremony — acceptable for testnet, **not safe for
mainnet** by design. Before any mainnet deployment, the circuits must be re-keyed by a
**multi-party** ceremony so that the trust assumption becomes "at least one of N
participants was honest" rather than "the single deployer was honest." For demo / license
scope, see [`../DISCLAIMER.md`](../DISCLAIMER.md).

## Why multi-party

In a multi-party ceremony, N participants contribute randomness in sequence. The security
guarantee is that **even if N−1 of the N participants are malicious, the setup stays
sound** — only one honest contributor is needed. A solo ceremony, by contrast, is only as
trustworthy as that single contributor: if their "toxic waste" (the secret randomness) is
recovered, the mental-poker integrity collapses (forged shuffles / leaked hole cards).

**Target:** ≥10 independent participants. For reference, Tornado Cash had 1114, Aztec 176,
Zcash launched with 6 — a minimum of ~10 provides a sufficient trust increase. Below ~5 is
insufficient. There is no time pressure (HC#7); a typical ceremony stays open 1–4 weeks.

**Circuits that need contribution:**
- `shuffle_encrypt_n52.circom` — Barnett-Smart re-encryption shuffle (N=52)
- `elgamal_decrypt.circom` — Chaum-Pedersen DLEQ partial decryption
- `shuffle_permutation.circom` — auxiliary permutation proof

## Participation guide

### Prerequisites

- node 20+, snarkjs ≥ 0.7
- a way to download the previous participant's `.zkey` file
- ~50 MB disk (each `.zkey` ~13 MB × 3 circuits + interim files)
- ~10 minutes

### Step by step

**1. Install snarkjs (if not present):**

```bash
npm install -g snarkjs
```

**2. Wait for your turn** — the ceremony coordinator announces the participant order. When
it is your turn you receive the **`prev_circuit.zkey`** file (the previous participant's
output).

**3. Contribute (separately for each circuit):**

```bash
# Example: shuffle_encrypt_n52
snarkjs zkey contribute \
  shuffle_encrypt_n52_prev.zkey \
  shuffle_encrypt_n52_my_contribution.zkey \
  --name="<unique participant name>" \
  -e="<random entropy — ~32 arbitrary characters typed from the keyboard>"
```

The command mixes your entropy with the OS RNG. After contributing, **delete / forget**
your entropy — it is the "toxic waste"; the "one honest participant is enough" guarantee
holds as long as at least one contributor does this.

**4. Share the output:**

```bash
sha256sum shuffle_encrypt_n52_my_contribution.zkey
# Send the hash + the .zkey file to the coordinator
```

**5. Verify (on your own):**

```bash
snarkjs zkey verify_from_init \
  pot19_final.ptau \
  shuffle_encrypt_n52_initial.zkey \
  shuffle_encrypt_n52_my_contribution.zkey
# Expect: "[INFO] snarkJS: ZKey OK"
```

### After the ceremony completes

The coordinator publishes the final `.zkey` files + the full contribution-hash chain (and
its sha256) so that **anyone** can reproduce and audit the chain:

```bash
snarkjs zkey verify_from_init \
  pot19_final.ptau \
  shuffle_encrypt_n52_initial.zkey \
  shuffle_encrypt_n52_FINAL.zkey
```

The verified multi-party `.zkey` set, with its signed transcript, is what binds a mainnet
release (see [`../SECURITY.md`](../SECURITY.md) and `DEPLOYMENT.md`); a solo/single-party
zkey is rejected at deploy time by design.
