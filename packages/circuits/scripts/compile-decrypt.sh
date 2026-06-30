#!/usr/bin/env bash
# Milestone 2 Stage 4 — partial-decryption circuit build pipeline.
#
# Produces:
#   build/elgamal_decrypt.r1cs / .sym / _js/*.wasm
#   build/elgamal_decrypt_final.zkey
#   ../contracts/src/verifiers/DecryptVerifier.sol
#   build/elgamal_decrypt_proof.json / _public.json / _calldata.txt

set -euo pipefail

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"

mkdir -p build
ENTROPY="${PTAU_ENTROPY:-$(openssl rand -hex 32)}"
CIRCUIT="elgamal_decrypt"
# Two 253-bit scalar muls -> ~6K constraints, pot14 (16384) is ample.
POT=14

echo "[1/7] Compile circuit: $CIRCUIT (pot$POT)"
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
  --name="decrypt-solo" -v -e="$ENTROPY"

echo "[5/7] Export Solidity verifier"
mkdir -p ../contracts/src/verifiers
VERIFIER_OUT="../contracts/src/verifiers/DecryptVerifier.sol"
snarkjs zkey export solidityverifier "build/${CIRCUIT}_final.zkey" "$VERIFIER_OUT"
sed -i 's/contract Groth16Verifier {/contract DecryptVerifier {/' "$VERIFIER_OUT"
echo "  -> $VERIFIER_OUT (contract renamed)"

echo "[6/7] Input (deterministic test vector)"
node scripts/gen-decrypt-input.js

echo "[7/7] Witness + proof + calldata"
snarkjs groth16 fullprove build/elgamal_decrypt_input.json \
  "build/${CIRCUIT}_js/${CIRCUIT}.wasm" "build/${CIRCUIT}_final.zkey" \
  build/elgamal_decrypt_proof.json build/elgamal_decrypt_public.json

echo ""
echo "=== soliditycalldata (Foundry test icin) ==="
snarkjs zkey export soliditycalldata build/elgamal_decrypt_public.json build/elgamal_decrypt_proof.json \
  | tee build/elgamal_decrypt_calldata.txt
echo ""
echo "Done."
