// SPDX-License-Identifier: Apache-2.0
pragma circom 2.1.0;

// Milestone 1 Gun 1 — LINCHPIN toy circuit.
// Proves knowledge of x such that x*x = y (public).
// Trivial — purpose is to exercise the full snarkjs → Solidity verifier → bn254 precompile chain.
//
// Z2 (audit 2026-05-08) — TEST/CI FIXTURE ONLY. This circuit is not used by
// the poker engine; it lives here as a smoke target for the snarkjs +
// circom + verifier pipeline (CI workflow `.github/workflows/ci.yml`
// "Compile linchpin circuit (smoke)" step). Mainnet deploy artifacts
// MUST NOT include linchpin's verifier; production verifiers are
// `shuffle.sol`, `decrypt.sol`, `permutation.sol`, `joint.sol`.

template XSquared() {
    signal input x;
    signal input y;
    y === x * x;
}

component main { public [y] } = XSquared();
