#!/usr/bin/env bash
# Milestone 2 Stage 1 — permutation shuffle circuit build pipeline.
#
# Produces:
#   build/shuffle_permutation.r1cs / .sym / _js/*.wasm
#   build/shuffle_permutation_final.zkey   (Groth16 proving key)
#   ../contracts/src/verifiers/ShuffleVerifier.sol
#   build/shuffle_proof.json / shuffle_public.json
#
# Ceremony: SOLO contribute (user karari 2026-04-24).
# Multi-party ceremony Mainnet oncesi upgrade planinda.
#
# Prereqs: circom >= 2.2, snarkjs >= 0.7
# Entropy: pass via $PTAU_ENTROPY env var, else random.

set -euo pipefail

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"

mkdir -p build
ENTROPY="${PTAU_ENTROPY:-$(openssl rand -hex 32)}"
CIRCUIT="shuffle_permutation"

echo "[1/6] Compile circuit: $CIRCUIT"
circom "src/${CIRCUIT}.circom" --r1cs --wasm --sym -o build/ -l node_modules

echo "[2/6] Powers of Tau phase 1 (shared pot14 across circuits; N=52 needs >2^13 constraints)"
if [ ! -f build/pot14_final.ptau ]; then
  snarkjs powersoftau new bn128 14 build/pot14_0000.ptau -v
  snarkjs powersoftau contribute build/pot14_0000.ptau build/pot14_0001.ptau \
    --name="agenticzk-solo-ceremony" -v -e="$ENTROPY"
  snarkjs powersoftau prepare phase2 build/pot14_0001.ptau build/pot14_final.ptau -v
else
  echo "  build/pot14_final.ptau already present — reusing."
fi

echo "[3/6] Groth16 setup ($CIRCUIT)"
snarkjs groth16 setup "build/${CIRCUIT}.r1cs" build/pot14_final.ptau "build/${CIRCUIT}_0000.zkey"

echo "[4/6] zkey contribute (solo)"
snarkjs zkey contribute "build/${CIRCUIT}_0000.zkey" "build/${CIRCUIT}_final.zkey" \
  --name="shuffle-perm-solo" -v -e="$ENTROPY"

echo "[5/6] Export Solidity verifier"
mkdir -p ../contracts/src/verifiers
VERIFIER_OUT="../contracts/src/verifiers/ShuffleVerifier.sol"
snarkjs zkey export solidityverifier "build/${CIRCUIT}_final.zkey" "$VERIFIER_OUT"
# snarkjs default contract name is "Groth16Verifier" — rename so we can deploy
# multiple verifiers (shuffle, decrypt, future circuits) without a clash.
sed -i 's/contract Groth16Verifier {/contract ShuffleVerifier {/' "$VERIFIER_OUT"
echo "  -> $VERIFIER_OUT (contract renamed to ShuffleVerifier)"

echo "[6/6] Witness + proof + calldata (valid permutation of 0..N-1)"
# Generate input for N cards. Uses a deterministic Fisher-Yates shuffle with
# a fixed seed so proof calldata is reproducible on re-runs.
# Fallback to identity permutation for N=8 (MVT).
node -e "
const N = 52;
const values = [...Array(N).keys()];
// Deterministic Fisher-Yates: seed-based LCG (repeatable)
let seed = 0x41524350;  // 'ARCP'
function rand() { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed; }
for (let i = N - 1; i > 0; i--) {
  const j = rand() % (i + 1);
  [values[i], values[j]] = [values[j], values[i]];
}
const positions = new Array(N);
for (let i = 0; i < N; i++) positions[values[i]] = i;
require('fs').writeFileSync('build/shuffle_input.json',
  JSON.stringify({ values, positions }));
console.log('  values[0..4] =', values.slice(0,5).join(','), '... (seed ARCP)');
"
snarkjs groth16 fullprove build/shuffle_input.json \
  "build/${CIRCUIT}_js/${CIRCUIT}.wasm" "build/${CIRCUIT}_final.zkey" \
  build/shuffle_proof.json build/shuffle_public.json

echo ""
echo "=== soliditycalldata (Foundry test icin) ==="
snarkjs zkey export soliditycalldata build/shuffle_public.json build/shuffle_proof.json | tee build/shuffle_calldata.txt
echo ""
echo "Done."
