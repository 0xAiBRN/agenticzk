#!/usr/bin/env bash
# ZK Shuffle Gas milestone (2026-05-21) — deck-commit DA-fault circuit build.
#
# Builds `deck_commit_n52` — the DealSystem.reportShuffleDAFault adjudication
# circuit (deck PUBLIC, Poseidon commitment as the public output, 209 signals).
#
# Produces:
#   build/deck_commit_n52.r1cs / .sym / _js/*.wasm
#   build/deck_commit_n52_final.zkey
#   ../contracts/src/verifiers/DeckCommitVerifier.sol   (raw snarkjs — SSTORE2
#       refactor is a separate step: gen-ic-pointer-shuffle.mjs)
#   build/deck_commit_n52_proof.json / _public.json / _calldata.txt / _calldata.json
#
# Solo-ceremony only — the multi-party trusted setup re-runs every circuit
# (deck_commit included) before mainnet. Reuses the shared pot19 phase-1 ptau.
#
# Prereqs: circom >= 2.2, snarkjs >= 0.7, Node. shuffle_first_n52 must already
# be built (gen-deck-commit-input.mjs reuses its output deck as the fixture).

set -euo pipefail

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"

mkdir -p build
ENTROPY="${PTAU_ENTROPY:-$(openssl rand -hex 32)}"
CIRCUIT="deck_commit_n52"
VERIFIER_NAME="DeckCommitVerifier"
POT=19

echo "[1/8] Compile circuit: $CIRCUIT (pot$POT)"
circom "src/${CIRCUIT}.circom" --r1cs --wasm --sym -o build/ -l node_modules

echo "[2/8] Powers of Tau phase 1 (pot${POT})"
PTAU_FINAL="build/pot${POT}_final.ptau"
if [ ! -f "$PTAU_FINAL" ]; then
  snarkjs powersoftau new bn128 $POT "build/pot${POT}_0000.ptau" -v
  snarkjs powersoftau contribute "build/pot${POT}_0000.ptau" "build/pot${POT}_0001.ptau" \
    --name="agenticzk-solo-ceremony" -v -e="$ENTROPY"
  snarkjs powersoftau prepare phase2 "build/pot${POT}_0001.ptau" "$PTAU_FINAL" -v
else
  echo "  $PTAU_FINAL already present — reusing."
fi

echo "[3/8] Groth16 setup ($CIRCUIT)"
snarkjs groth16 setup "build/${CIRCUIT}.r1cs" "$PTAU_FINAL" "build/${CIRCUIT}_0000.zkey"

echo "[4/8] zkey contribute (solo)"
snarkjs zkey contribute "build/${CIRCUIT}_0000.zkey" "build/${CIRCUIT}_final.zkey" \
  --name="deck-commit-solo" -v -e="$ENTROPY"

echo "[5/8] Export Solidity verifier ($VERIFIER_NAME)"
mkdir -p ../contracts/src/verifiers
VERIFIER_OUT="../contracts/src/verifiers/${VERIFIER_NAME}.sol"
snarkjs zkey export solidityverifier "build/${CIRCUIT}_final.zkey" "$VERIFIER_OUT"
sed -i "s/contract Groth16Verifier {/contract ${VERIFIER_NAME} {/" "$VERIFIER_OUT"
echo "  -> $VERIFIER_OUT (contract renamed)"

echo "[6/8] Input (deck-commit fixture — reuses shuffle_first_n52 output deck)"
node scripts/gen-deck-commit-input.mjs

echo "[7/8] Witness + proof"
snarkjs groth16 fullprove "build/${CIRCUIT}_input.json" \
  "build/${CIRCUIT}_js/${CIRCUIT}.wasm" "build/${CIRCUIT}_final.zkey" \
  "build/${CIRCUIT}_proof.json" "build/${CIRCUIT}_public.json"

echo "[8/8] Solidity calldata -> JSON fixture"
snarkjs zkey export soliditycalldata "build/${CIRCUIT}_public.json" "build/${CIRCUIT}_proof.json" \
  > "build/${CIRCUIT}_calldata.txt"
node scripts/calldata-txt-to-json.mjs "build/${CIRCUIT}_calldata.txt" "build/${CIRCUIT}_calldata.json"

echo ""
echo "ALL DONE — deck_commit_n52 built."
