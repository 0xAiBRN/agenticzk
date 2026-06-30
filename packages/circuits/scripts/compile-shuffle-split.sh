#!/usr/bin/env bash
# compile-shuffle-split.sh — production split-shuffle circuit build pipeline.
#
# Builds the THREE commitment-chain shuffle circuits that DealSystem dispatches
# per round (ZK gas milestone, 2026-05-21):
#   shuffle_first_n52  (round 0:      in-public deck + out-commit + pk → 211 sig)
#   shuffle_mid_n52    (round 1..N-2:  in-commit + out-commit + pk    →   4 sig)
#   shuffle_last_n52   (round N-1:     in-commit + out-public deck + pk → 211 sig)
#
# WHY this script exists: there was NO single recipe for the split set — the
# old `recompile-all-g13.sh` is DEPRECATED (builds the obsolete single-circuit
# verifiers) and `compile-shuffle-encrypt.sh` builds the monolithic N=52 circuit.
# The split verifiers were last built ad-hoc on 2026-05-21. This script captures
# the exact, reproducible recipe so the A1 soundness recompile (derin audit
# 2026-06-10: one-hot SelectFromN/PermutationCheck) is auditable.
#
# Produces (per circuit X):
#   build/${X}.r1cs / .sym / _js/${X}.wasm
#   build/${X}_final.zkey                         (Groth16 proving key)
#   ../contracts/src/verifiers/<Verifier>.sol      (first/last: SSTORE2-refactored)
#   ../contracts/data/<snake>_ic.bin               (first/last IC blob; mid: none)
#   build/${X}_proof.json / _public.json / _calldata.{txt,json}  (forge fixtures)
#
# Scope note: deck_commit_n52 + elgamal_decrypt are UNCHANGED by A1 (they do not
# include shuffle_encrypt_tpl / shuffle_permutation) → NOT rebuilt here; their
# frozen zkey/verifier/IC stay valid. Verify with: generate-manifest.mjs diff.
#
# Reuses the shared pot19 phase-1 ptau (powers-of-tau is circuit-independent;
# only the circuit-specific phase-2 — groth16 setup + zkey contribute — re-runs
# when the constraint system changes). Solo testnet ceremony; mainnet requires
# the ≥10-party multi-party ceremony (docs/CEREMONY_OUTREACH.md), Sahip-gated.
#
# Reuses the existing honest build/${X}_input.json witness vectors: A1 only ADDED
# an internal one-hot constraint; the input SIGNAL set is unchanged and an honest
# permutation still satisfies one-hot, so fullprove succeeds (a bad input would
# fail loudly at witness calc — never a silent bad proof).
#
# Prereqs: circom >= 2.2, snarkjs >= 0.7, Node. build/pot19_final.ptau present.

set -euo pipefail

export PATH="$HOME/.foundry/bin:$HOME/.local/share/pnpm:$HOME/.local/bin:$PATH"

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"

mkdir -p build
ENTROPY="${PTAU_ENTROPY:-$(openssl rand -hex 32)}"
PTAU_FINAL="build/pot19_final.ptau"
POT=19

if [ ! -f "$PTAU_FINAL" ]; then
  echo "HATA: $PTAU_FINAL yok — pot19 phase-1 ptau gerekli (circuit-independent SRS)." >&2
  echo "      Mevcut split build pot19 ile yapıldı; yeniden üretmek farklı SRS demektir." >&2
  exit 1
fi

mark() {
  echo ""
  echo "================================================================"
  echo "[$(date +%H:%M:%S)] $*"
  echo "================================================================"
}

# circuit_name  verifier_name  needs_ic_pointer(1/0)
build_one() {
  local CIRCUIT="$1" VERIFIER_NAME="$2" IC_POINTER="$3"
  local INPUT="build/${CIRCUIT}_input.json"

  if [ ! -f "$INPUT" ]; then
    echo "HATA: $INPUT yok — honest witness input gerekli (reuse-input recipe)." >&2
    exit 1
  fi

  mark "[$CIRCUIT] 1/7 circom compile (--r1cs --wasm --sym)"
  circom "src/${CIRCUIT}.circom" --r1cs --wasm --sym -o build/ -l node_modules

  mark "[$CIRCUIT] 2/7 groth16 setup (reuse pot${POT})"
  snarkjs groth16 setup "build/${CIRCUIT}.r1cs" "$PTAU_FINAL" "build/${CIRCUIT}_0000.zkey"

  mark "[$CIRCUIT] 3/7 zkey contribute (solo testnet ceremony)"
  snarkjs zkey contribute "build/${CIRCUIT}_0000.zkey" "build/${CIRCUIT}_final.zkey" \
    --name="${CIRCUIT}-solo-a1-recompile" -v -e="$ENTROPY"

  mark "[$CIRCUIT] 4/7 export Solidity verifier ($VERIFIER_NAME)"
  mkdir -p ../contracts/src/verifiers
  local VERIFIER_OUT="../contracts/src/verifiers/${VERIFIER_NAME}.sol"
  snarkjs zkey export solidityverifier "build/${CIRCUIT}_final.zkey" "$VERIFIER_OUT"
  sed -i "s/contract Groth16Verifier {/contract ${VERIFIER_NAME} {/" "$VERIFIER_OUT"
  echo "  -> $VERIFIER_OUT (contract renamed)"

  # Export the verification key JSON — the bridge artifact between the zkey and the
  # deployed verifier (hard-audit 2026-06-12 GAP1). The manifest hashes this file
  # (vk.sha256), and at the ceremony re-register it binds zkey -> vk -> verifier so
  # a silent swap (a zkey whose sha256 matches the manifest but whose verifier was
  # exported from a DIFFERENT vk) is caught. The verifier .sol above is exported
  # FROM this same zkey, so this vk.json is its exact provenance pair. See
  # .audit/2026-06-12_vk-verifier-bind-design.md for the canonical bind.
  snarkjs zkey export verificationkey "build/${CIRCUIT}_final.zkey" "build/${CIRCUIT}_vk.json"
  echo "  -> build/${CIRCUIT}_vk.json (vk->verifier bind provenance)"

  if [ "$IC_POINTER" = "1" ]; then
    mark "[$CIRCUIT] 5/7 SSTORE2 IC-pointer refactor ($VERIFIER_NAME)"
    # CRITICAL: gen-ic-pointer-shuffle.mjs reads from <Name>.snarkjs.sol.bak when
    # present (idempotency snapshot). A stale .bak from a PRIOR build would inject
    # the OLD verifier's IC points over our fresh zkey → silent mismatch. Drop it
    # so the script re-snapshots THIS run's raw snarkjs output as the new pristine.
    rm -f "../contracts/src/verifiers/${VERIFIER_NAME}.snarkjs.sol.bak"
    node ../contracts/scripts/gen-ic-pointer-shuffle.mjs "${VERIFIER_NAME}"
  else
    echo "  [$CIRCUIT] 5/7 IC-pointer atlandı (küçük verifier, inline IC — EIP-170 altı)"
  fi

  mark "[$CIRCUIT] 6/7 fullprove (reuse honest input → forge fixture)"
  snarkjs groth16 fullprove "$INPUT" \
    "build/${CIRCUIT}_js/${CIRCUIT}.wasm" "build/${CIRCUIT}_final.zkey" \
    "build/${CIRCUIT}_proof.json" "build/${CIRCUIT}_public.json"

  mark "[$CIRCUIT] 7/7 soliditycalldata → JSON fixture"
  snarkjs zkey export soliditycalldata "build/${CIRCUIT}_public.json" "build/${CIRCUIT}_proof.json" \
    > "build/${CIRCUIT}_calldata.txt"
  node scripts/calldata-txt-to-json.mjs "build/${CIRCUIT}_calldata.txt" "build/${CIRCUIT}_calldata.json"

  echo ""
  echo "[$CIRCUIT] DONE — verifier + IC blob + fixture refreshed."
}

mark "A1 SOUNDNESS RECOMPILE — split shuffle set (first/mid/last), entropy hidden"
build_one shuffle_first_n52 ShuffleFirst52Verifier 1
build_one shuffle_mid_n52   ShuffleMid52Verifier   0
build_one shuffle_last_n52  ShuffleLast52Verifier  1

mark "ALL DONE — 3 split verifiers rebuilt. Next: generate-manifest.mjs + forge."
echo "verifier sizes:"
ls -la ../contracts/src/verifiers/Shuffle{First,Mid,Last}52Verifier.sol
echo "IC blobs:"
ls -la ../contracts/data/shuffle_{first,last}52_ic.bin
