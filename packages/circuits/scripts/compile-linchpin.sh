#!/usr/bin/env bash
# Milestone 1 Gun 1 LINCHPIN build pipeline.
# Runs circom + snarkjs ceremony to produce Solidity verifier + test calldata.
#
# Prereqs: circom >= 2.2, snarkjs >= 0.7
# Entropy: pass via $PTAU_ENTROPY env var, else random.

set -euo pipefail

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"

mkdir -p build
ENTROPY="${PTAU_ENTROPY:-$(openssl rand -hex 32)}"

echo "[1/6] Compile circuit"
circom src/linchpin.circom --r1cs --wasm --sym -o build/

echo "[2/6] Powers of Tau phase 1"
if [ ! -f build/pot12_final.ptau ]; then
  snarkjs powersoftau new bn128 12 build/pot12_0000.ptau -v
  snarkjs powersoftau contribute build/pot12_0000.ptau build/pot12_0001.ptau \
    --name="linchpin" -v -e="$ENTROPY"
  snarkjs powersoftau prepare phase2 build/pot12_0001.ptau build/pot12_final.ptau -v
fi

echo "[3/6] Groth16 setup"
snarkjs groth16 setup build/linchpin.r1cs build/pot12_final.ptau build/linchpin_0000.zkey

echo "[4/6] zkey contribute"
snarkjs zkey contribute build/linchpin_0000.zkey build/linchpin_final.zkey \
  --name="linchpin-setup" -v -e="$ENTROPY"

echo "[5/6] Export Solidity verifier"
VERIFIER_OUT="../contracts/src/verifiers/LinchpinVerifier.sol"
snarkjs zkey export solidityverifier build/linchpin_final.zkey "$VERIFIER_OUT"
echo "  -> $VERIFIER_OUT"

echo "[6/6] Witness + proof + calldata"
echo '{"x": 3, "y": 9}' > build/input.json
snarkjs groth16 fullprove build/input.json \
  build/linchpin_js/linchpin.wasm build/linchpin_final.zkey \
  build/proof.json build/public.json

echo ""
echo "=== soliditycalldata (paste into verifier call) ==="
snarkjs zkey export soliditycalldata build/public.json build/proof.json
echo ""
echo "Done."
