#!/usr/bin/env bash
# Milestone 2 Stage 2 — encrypted shuffle circuit build pipeline.
#
# Produces:
#   build/${CIRCUIT}.r1cs / .sym / _js/*.wasm
#   build/${CIRCUIT}_final.zkey   (Groth16 proving key)
#   ../contracts/src/verifiers/${VERIFIER_NAME}.sol
#   build/${CIRCUIT}_proof.json / _public.json / _calldata.txt
#
# Env vars (all optional):
#   CIRCUIT         entry circom file name without extension
#                   (default: shuffle_encrypt — N=4 MVT)
#                   Stage 2c: CIRCUIT=shuffle_encrypt_n52
#   VERIFIER_NAME   Solidity contract + output filename
#                   (default: ShuffleEncryptVerifier)
#                   Stage 2c: VERIFIER_NAME=ShuffleEncrypt52Verifier
#   N               deck size used by input generator (default: 4)
#   POT             Powers-of-Tau phase-1 size; auto-selected from N if unset
#                   (N=4 -> 16, N>=52 or other -> 19)
#   PTAU_ENTROPY    solo-ceremony entropy (default: random 32 bytes)
#
# Prereqs: circom >= 2.2, snarkjs >= 0.7, Node for input generator.

set -euo pipefail

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"

mkdir -p build
ENTROPY="${PTAU_ENTROPY:-$(openssl rand -hex 32)}"
CIRCUIT="${CIRCUIT:-shuffle_encrypt}"
VERIFIER_NAME="${VERIFIER_NAME:-ShuffleEncryptVerifier}"
N="${N:-4}"
# N=4 (~26K constraints) -> pot16 ; N=52 (~350K) -> pot19
if [ -z "${POT:-}" ]; then
  if [ "$N" = "4" ]; then POT=16; else POT=19; fi
fi

echo "[1/7] Compile circuit: $CIRCUIT (N=$N, pot$POT)"
circom "src/${CIRCUIT}.circom" --r1cs --wasm --sym -o build/ -l node_modules

echo "[2/7] Powers of Tau phase 1 (pot${POT})"
PTAU_FINAL="build/pot${POT}_final.ptau"
if [ ! -f "$PTAU_FINAL" ]; then
  snarkjs powersoftau new bn128 $POT "build/pot${POT}_0000.ptau" -v
  snarkjs powersoftau contribute "build/pot${POT}_0000.ptau" "build/pot${POT}_0001.ptau" \
    --name="agenticzk-solo-ceremony" -v -e="$ENTROPY"
  snarkjs powersoftau prepare phase2 "build/pot${POT}_0001.ptau" "$PTAU_FINAL" -v
else
  echo "  $PTAU_FINAL already present — reusing."
fi

echo "[3/7] Groth16 setup ($CIRCUIT)"
snarkjs groth16 setup "build/${CIRCUIT}.r1cs" "$PTAU_FINAL" "build/${CIRCUIT}_0000.zkey"

echo "[4/7] zkey contribute (solo)"
snarkjs zkey contribute "build/${CIRCUIT}_0000.zkey" "build/${CIRCUIT}_final.zkey" \
  --name="shuffle-encrypt-solo" -v -e="$ENTROPY"

echo "[5/7] Export Solidity verifier ($VERIFIER_NAME)"
mkdir -p ../contracts/src/verifiers
VERIFIER_OUT="../contracts/src/verifiers/${VERIFIER_NAME}.sol"
snarkjs zkey export solidityverifier "build/${CIRCUIT}_final.zkey" "$VERIFIER_OUT"
sed -i "s/contract Groth16Verifier {/contract ${VERIFIER_NAME} {/" "$VERIFIER_OUT"
echo "  -> $VERIFIER_OUT (contract renamed)"

echo "[6/7] Input (deterministic test vector, N=$N)"
node scripts/gen-shuffle-encrypt-input.js "$N" "build/${CIRCUIT}_input.json"

echo "[7/7] Witness + proof + calldata"
snarkjs groth16 fullprove "build/${CIRCUIT}_input.json" \
  "build/${CIRCUIT}_js/${CIRCUIT}.wasm" "build/${CIRCUIT}_final.zkey" \
  "build/${CIRCUIT}_proof.json" "build/${CIRCUIT}_public.json"

echo ""
echo "=== soliditycalldata (Foundry test icin) ==="
snarkjs zkey export soliditycalldata "build/${CIRCUIT}_public.json" "build/${CIRCUIT}_proof.json" \
  | tee "build/${CIRCUIT}_calldata.txt"
echo ""
echo "Done."
