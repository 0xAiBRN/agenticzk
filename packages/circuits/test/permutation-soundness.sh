#!/usr/bin/env bash
# Permutation-integrity soundness regression (A1, derin audit 2026-06-10).
#
# The shuffle permutation/selection logic (shuffle_permutation.circom
# PermutationCheck AND shuffle_encrypt_tpl.circom SelectFromN) historically
# bounded the index arrays with only circomlib `LessThan(7)`. That admits a
# field-wraparound negative window {p-76..p-1}: an attacker setting positions[i]
# there makes every IsEqual evaluate 0, satisfying the i=0 row vacuously and
# DROPPING one card while DUPLICATING another — with a fully valid proof
# (PoC-confirmed). The fix adds a one-hot constraint (`sel[N] === 1`: exactly one
# selector fires per row).
#
# This test compiles BOTH circuits and asserts, at the R1CS / witness level:
#   Part 1 — PermutationCheck (shuffle_permutation.circom):
#     - ATTACK  (non-permutation deck via positions[0]=p-76)  -> REJECTED
#     - HONEST  (identity permutation)                        -> ACCEPTED
#     - NAIVE   (positions[0]=N, the old G13 attack)          -> REJECTED
#   Part 2 — SelectFromN (shuffle_encrypt_tpl.circom — the PRODUCTION selector
#            the on-chain shuffle_encrypt zkey actually uses; see harness):
#     - ATTACK  (positions=p-76, wraparound window)           -> REJECTED
#     - HONEST  (positions in [0,N))                          -> ACCEPTED
#     - NAIVE   (positions=N, out of range)                   -> REJECTED
#
# A regression that reverts the one-hot fix in EITHER circuit makes its ATTACK
# pass again -> this test fails. Soundness ("nobody can rig the deck") cannot be
# checked by Groth16 math alone (a valid proof of a rigged witness still
# verifies), so this witness-vs-R1CS check is the only guard for it.
# See .audit/2026-06-10 (A1).
set -euo pipefail

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Returns "ACCEPTED" iff a satisfying witness exists for input json $2 against the
# circuit compiled at basename $1 (no ext), else "REJECTED".
result_of () {
  local name="$1" inp="$2"
  local wasm="$WORK/${name}_js/${name}.wasm"
  local r1cs="$WORK/${name}.r1cs"
  if snarkjs wc "$wasm" "$inp" "$WORK/w.wtns" >/dev/null 2>&1 \
     && snarkjs wchk "$r1cs" "$WORK/w.wtns" >/dev/null 2>&1; then
    echo "ACCEPTED"
  else
    echo "REJECTED"
  fi
}

fail=0
check () { # name expected actual
  if [ "$2" = "$3" ]; then echo "  OK   $1: $3 (expected $2)";
  else echo "  FAIL $1: got $3, expected $2"; fail=1; fi
}

# ===========================================================================
# Part 1 — PermutationCheck (shuffle_permutation.circom): inverse-perm proof.
# ===========================================================================
echo "[1/2] compile + check PermutationCheck (shuffle_permutation.circom)"
circom src/shuffle_permutation.circom --r1cs --wasm --sym -o "$WORK" -l node_modules >/dev/null
python3 - "$WORK" <<'PY'
import json, sys
work = sys.argv[1]
p = 21888242871839275222246405745257275088548364400416034343698204186575808495617
N = 52
# ATTACK: values is NOT a permutation (0 dropped, 1 duplicated); positions[0]
# uses the LessThan negative-window value p-76 so the i=0 row collapses to 0===0.
attack_values    = [1, 1] + list(range(2, N))
attack_positions = [p - 76, 0] + list(range(2, N))
json.dump({"values":[str(v) for v in attack_values],
           "positions":[str(x) for x in attack_positions]},
          open(f"{work}/attack.json", "w"))
# HONEST: identity permutation.
ident = list(range(N))
json.dump({"values":[str(v) for v in ident], "positions":[str(v) for v in ident]},
          open(f"{work}/honest.json", "w"))
# NAIVE: the pre-G13 attack positions[0]=N (blocked by LessThan already).
naive_positions = [N, 0] + list(range(2, N))
json.dump({"values":[str(v) for v in attack_values],
           "positions":[str(x) for x in naive_positions]},
          open(f"{work}/naive.json", "w"))
PY
check "PermCheck ATTACK (rigged deck)"    REJECTED "$(result_of shuffle_permutation "$WORK/attack.json")"
check "PermCheck HONEST (identity perm)"  ACCEPTED "$(result_of shuffle_permutation "$WORK/honest.json")"
check "PermCheck NAIVE  (positions[0]=N)" REJECTED "$(result_of shuffle_permutation "$WORK/naive.json")"

# ===========================================================================
# Part 2 — SelectFromN (shuffle_encrypt_tpl.circom): the PRODUCTION selector.
# The shuffle_encrypt zkey (registered on-chain) picks each card coordinate with
# THIS template — distinct from Part 1's circuit. Without this block a regression
# reverting its `sel[N]===1` one-hot would go unnoticed. See selectfromn_harness.
# ===========================================================================
echo "[2/2] compile + check SelectFromN (shuffle_encrypt_tpl.circom — production selector)"
circom test/selectfromn_harness.circom --r1cs --wasm --sym -o "$WORK" -l node_modules >/dev/null
python3 - "$WORK" <<'PY'
import json, sys
work = sys.argv[1]
p = 21888242871839275222246405745257275088548364400416034343698204186575808495617
N = 5
vals = [10, 20, 30, 40, 50]
# HONEST: an in-range index → exactly one selector fires (sel===1).
json.dump({"values":[str(v) for v in vals], "positions":"2"},
          open(f"{work}/sel_honest.json", "w"))
# ATTACK: field-wraparound negative-window index → every IsEqual=0, sel=0,
# `sel[N]===1` fails. Pre-fix this collapsed `out` to 0 with a valid proof.
json.dump({"values":[str(v) for v in vals], "positions":str(p - 76)},
          open(f"{work}/sel_attack.json", "w"))
# NAIVE: out-of-range index == N → every IsEqual=0, sel=0 → rejected.
json.dump({"values":[str(v) for v in vals], "positions":str(N)},
          open(f"{work}/sel_naive.json", "w"))
PY
check "SelectFromN ATTACK (wraparound idx)" REJECTED "$(result_of selectfromn_harness "$WORK/sel_attack.json")"
check "SelectFromN HONEST (in-range idx)"   ACCEPTED "$(result_of selectfromn_harness "$WORK/sel_honest.json")"
check "SelectFromN NAIVE  (idx==N)"         REJECTED "$(result_of selectfromn_harness "$WORK/sel_naive.json")"

if [ "$fail" -ne 0 ]; then
  echo "PERMUTATION SOUNDNESS REGRESSION — the one-hot constraint is missing or broken." >&2
  exit 1
fi
echo "permutation soundness OK — rigged-deck witness rejected in BOTH the perm-check AND the production SelectFromN."
