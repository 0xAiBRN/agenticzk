# @agenticzk/circuits

Circom 2 + snarkjs ZK circuits.

## Circuits

| File | Purpose | Milestone |
|---|---|---|
| `src/linchpin.circom` | `x*x = y` — bn254 precompile sanity check | M1 Gün 1 |
| `src/shuffle.circom` | 52-card mental poker shuffle (Manta zkShuffle port) | M2 |
| `src/decrypt.circom` | Hole card reveal proof | M2 |

## Setup flow (Powers of Tau ceremony)

```bash
# 1. Compile circuit → r1cs + wasm + sym
circom src/linchpin.circom --r1cs --wasm --sym -o build/

# 2. Phase 1 (universal, reusable across circuits up to 2^12 constraints)
snarkjs powersoftau new bn128 12 build/pot12_0000.ptau -v
snarkjs powersoftau contribute build/pot12_0000.ptau build/pot12_0001.ptau \
  --name="first" -v -e="random entropy"
snarkjs powersoftau prepare phase2 build/pot12_0001.ptau build/pot12_final.ptau -v

# 3. Phase 2 (circuit-specific)
snarkjs groth16 setup build/linchpin.r1cs build/pot12_final.ptau build/linchpin_0000.zkey
snarkjs zkey contribute build/linchpin_0000.zkey build/linchpin_final.zkey \
  --name="first" -v -e="random entropy"
snarkjs zkey export verificationkey build/linchpin_final.zkey build/vk.json

# 4. Generate Solidity verifier (auto-exports to contracts/src/verifiers/)
snarkjs zkey export solidityverifier build/linchpin_final.zkey \
  ../contracts/src/verifiers/LinchpinVerifier.sol

# 5. Witness + proof + calldata (for deploy test)
echo '{"x": 3, "y": 9}' > build/input.json
snarkjs groth16 fullprove build/input.json \
  build/linchpin_js/linchpin.wasm build/linchpin_final.zkey \
  build/proof.json build/public.json
snarkjs zkey export soliditycalldata build/public.json build/proof.json
```

## Warning: trusted setup

MVP uses **single-party** ptau ceremony. Before mainnet, switch to **multi-party** ceremony (Hermez Network / community contributions).

## Adversarial fixtures (MS-6)

Pre-built witness inputs that exercise audit-flagged soundness corners.
Run them through `snarkjs wtns calculate` / `snarkjs groth16 prove` —
each one MUST be rejected by the circuit (or the soundness gap is
real and Faz 2 MS-4 must add the corresponding constraint).

| Script | Adversarial property | Expected outcome |
|---|---|---|
| `gen-fixture-r0.js` | One or more re-encryption blindings `r[i] = 0` | Circuit rejects (or audit P3 confirmed) |
| `gen-fixture-identity-perm.js` | Permutation σ = identity (no card moves) | Circuit (or N-agent composition) rejects |
| `gen-fixture-decrypt-boycott.js` | One agent publishes a forged decrypt share | DecryptVerifier rejects → on-chain `expireDecrypt` slashes the boycotter (already wired in BetSystem/DecryptSystem K5+G11) |

Run all three:

```bash
pnpm fixture:all
# or individually:
pnpm fixture:r0
pnpm fixture:identity-perm
pnpm fixture:decrypt-boycott
```

Each writes `build/fixture_*_input.json`. The actual prove/verify
loop is deferred to MS-4 (multi-party ceremony) — these fixtures are
the test vectors that pipeline will consume.
