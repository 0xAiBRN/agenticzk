#!/usr/bin/env node
// gen-ic-pointer-shuffle.mjs
// ZK Shuffle Gas milestone (2026-05-21) — SSTORE2 refactor for the large
// commitment-circuit Groth16 verifiers (shuffle_first / shuffle_last /
// deck_commit).
//
// Raw snarkjs output for a verifier with ~200 public signals embeds ~210 IC
// points as bytecode constants → ~36 KB runtime, well over the EIP-170 24 KB
// limit. This script applies the SAME transform `gen-ic-pointer.mjs` does for
// the legacy 418-signal verifier, but the IC count auto-detected here (210–212
// points) fits in ONE SSTORE2 blob (< 24575 B), so a single pointer — no A/B
// split.
//
// IC count is detected from the parsed constants, so one script serves every
// commitment verifier:
//   ShuffleFirst52Verifier / ShuffleLast52Verifier  — 211 signals, 212 IC
//   DeckCommitVerifier                              — 209 signals, 210 IC
//
// Usage:  node scripts/gen-ic-pointer-shuffle.mjs <VerifierName>
//   e.g.  node scripts/gen-ic-pointer-shuffle.mjs DeckCommitVerifier
//
// Inputs/outputs (per verifier <Name>):
//   src/verifiers/<Name>.snarkjs.sol.bak   pristine raw snarkjs output (created
//                                          on first run from the current .sol)
//   src/verifiers/<Name>.sol               refactored: IC consts removed,
//                                          SSTORE2 read injected
//   data/<snake>_ic.bin                    <IC> * 64 B blob
//
// Idempotent: re-runs read from the .bak, so the transform never compounds.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');

const NAME = process.argv[2];
if (!NAME || !/^[A-Za-z0-9]+$/.test(NAME)) {
  console.error('Usage: gen-ic-pointer-shuffle.mjs <VerifierName>');
  process.exit(1);
}

const SOL = path.join(ROOT, `src/verifiers/${NAME}.sol`);
const BAK = path.join(ROOT, `src/verifiers/${NAME}.snarkjs.sol.bak`);
// snake_case data filename: ShuffleFirst52Verifier -> shuffle_first52_ic.bin
const SNAKE = NAME.replace(/([a-z0-9])([A-Z])/g, '$1_$2').toLowerCase().replace(/_verifier$/, '');
const OUT_BLOB = path.join(ROOT, `data/${SNAKE}_ic.bin`);

// SSTORE2 single-blob ceiling — the contract-code size limit minus the 1-byte
// STOP prefix SSTORE2 prepends. A blob larger than this would need an A/B split.
const SSTORE2_MAX = 24575;

// On first run, snapshot the pristine snarkjs output. Thereafter read from it
// so the transform is never applied to an already-refactored file.
if (!fs.existsSync(BAK)) {
  fs.copyFileSync(SOL, BAK);
  console.log(`✓ snapshot ${path.basename(BAK)}`);
}
const src = fs.readFileSync(BAK, 'utf8');

function bigIntTo32BE(n) {
  const hex = n.toString(16).padStart(64, '0');
  if (hex.length !== 64) throw new Error(`IC value too large: ${n}`);
  return Buffer.from(hex, 'hex');
}
const hex4 = (n) => '0x' + n.toString(16).padStart(4, '0');

// 1. Parse IC consts. The IC count = (public signal count + 1) and is
//    auto-detected — first/last carry 212, deck_commit 210.
const icPairs = new Map();
const icRegex = /uint256 constant IC(\d+)x = (\d+);\s*\n\s*uint256 constant IC\1y = (\d+);/g;
let m;
while ((m = icRegex.exec(src)) !== null) {
  const i = +m[1];
  if (icPairs.has(i)) throw new Error(`Duplicate IC${i}`);
  icPairs.set(i, { x: BigInt(m[2]), y: BigInt(m[3]) });
}
const TOTAL_IC = icPairs.size;
if (TOTAL_IC < 2) throw new Error(`Cok az IC bulundu (${TOTAL_IC})`);
for (let i = 0; i < TOTAL_IC; i++) {
  if (!icPairs.has(i)) throw new Error(`IC${i} eksik (bitisik 0..${TOTAL_IC - 1} bekleniyordu)`);
}
const BLOB_SIZE = TOTAL_IC * 64;
const PUB_LEN = TOTAL_IC - 1;
if (BLOB_SIZE > SSTORE2_MAX) {
  throw new Error(`IC blob ${BLOB_SIZE} B > ${SSTORE2_MAX} B — tek pointer'a sigmaz, A/B split gerekir`);
}

// 2. Single binary blob.
const blob = Buffer.alloc(BLOB_SIZE);
for (let i = 0; i < TOTAL_IC; i++) {
  const ic = icPairs.get(i);
  bigIntTo32BE(ic.x).copy(blob, i * 64);
  bigIntTo32BE(ic.y).copy(blob, i * 64 + 32);
}
fs.mkdirSync(path.dirname(OUT_BLOB), { recursive: true });
fs.writeFileSync(OUT_BLOB, blob);
console.log(`✓ ${OUT_BLOB} (${blob.length} byte)`);

// 3. Refactor the verifier.
let out = src;

// 3a. Strip the IC constant declarations.
out = out.replace(
  /[ \t]*uint256 constant IC\d+x = \d+;\s*\n[ \t]*uint256 constant IC\d+y = \d+;\s*\n\s*\n/g,
  ''
);
out = out.replace(
  /[ \t]*uint256 constant IC\d+x = \d+;\s*\n[ \t]*uint256 constant IC\d+y = \d+;\s*\n/g,
  ''
);

// 3b. pragma + SSTORE2 import.
out = out.replace(
  /pragma solidity >=0\.7\.0 <0\.9\.0;/,
  'pragma solidity ^0.8.4;\n\nimport {SSTORE2} from "solady/utils/SSTORE2.sol";'
);

// 3c. Immutable pointer + constructor at the contract body head.
const constructorBlock = `
    /// @notice IC[0..${TOTAL_IC - 1}] blobu (${TOTAL_IC} element x 64 byte = ${BLOB_SIZE} byte) icin SSTORE2 pointer.
    /// @dev    ${PUB_LEN} public-signal verifier: ${TOTAL_IC} IC noktasi tek SSTORE2 blob'una
    ///         sigar (${BLOB_SIZE} B < ${SSTORE2_MAX + 1} B), bu yuzden tek pointer (A/B split yok).
    address public immutable IC_POINTER;

    /// @param icBlob IC[0..${TOTAL_IC - 1}] buyuk-endian 64-byte (x|y) tuple dizisi (${BLOB_SIZE} byte).
    constructor(bytes memory icBlob) {
        require(icBlob.length == ${BLOB_SIZE}, "IC_BLOB_SIZE");
        IC_POINTER = SSTORE2.write(icBlob);
    }

`;
const contractHead = new RegExp(`contract ${NAME} \\{\\n(\\s*// Scalar field size)`);
if (!contractHead.test(out)) throw new Error('contract head pattern bulunamadi');
out = out.replace(contractHead, `contract ${NAME} {\n${constructorBlock}$1`);

// 3d. checkPairing gains an icMem parameter.
out = out.replace(
  /function checkPairing\(pA, pB, pC, pubSignals, pMem\) -> isOk \{/,
  'function checkPairing(pA, pB, pC, pubSignals, pMem, icMem) -> isOk {'
);

// 3e. IC0 base term -> mload(icMem).
out = out.replace(/mstore\(_pVk, IC0x\)/, 'mstore(_pVk, mload(icMem))');
out = out.replace(
  /mstore\(add\(_pVk, 32\), IC0y\)/,
  'mstore(add(_pVk, 32), mload(add(icMem, 0x20)))'
);

// 3f. g1_mulAccC IC{i} references -> mload(icMem + i*64).
out = out.replace(
  /g1_mulAccC\(_pVk, IC(\d+)x, IC\1y, calldataload\(add\(pubSignals, (\d+)\)\)\)/g,
  (full, iStr, sigOff) => {
    const i = +iStr;
    return `g1_mulAccC(_pVk, mload(add(icMem, ${hex4(i * 64)})), mload(add(icMem, ${hex4(i * 64 + 32)})), calldataload(add(pubSignals, ${sigOff})))`;
  }
);

// 3g. checkPairing call site gains icMem.
out = out.replace(
  /checkPairing\(_pA, _pB, _pC, _pubSignals, pMem\)/,
  'checkPairing(_pA, _pB, _pC, _pubSignals, pMem, icMem)'
);

// 3h. Reserve icMem + extcodecopy the IC blob in from the SSTORE2 pointer.
out = out.replace(
  /let pMem := mload\(0x40\)\n([ \t]*)mstore\(0x40, add\(pMem, pLastMem\)\)/,
  (full, indent) =>
    `let pMem := mload(0x40)\n${indent}let icMem := add(pMem, pLastMem)\n` +
    `${indent}mstore(0x40, add(icMem, ${BLOB_SIZE}))\n\n` +
    `${indent}// GUVENLIK (audit 2026-05-22 K#1, regen-restored 2026-06-11): extcodecopy\n` +
    `${indent}// EVM'de success flag DONDURMEZ. IC pointer bos/yanlis adrese set\n` +
    `${indent}// edilirse icMem sessizce 0 dolar -> dejenere (0,0) IC noktalari ->\n` +
    `${indent}// SAHTE bir ZK proof verifier'dan gecebilir. Fail-closed: SSTORE2 blob\n` +
    `${indent}// KESIN ${BLOB_SIZE + 1} byte (1 STOP prefix + ${BLOB_SIZE} IC data); degilse revert.\n` +
    `${indent}// (Bu guard el-yamasi DEGIL, scriptin urettigidir -> regen'de kaybolmaz.)\n` +
    `${indent}if iszero(eq(extcodesize(ptr), ${BLOB_SIZE + 1})) { revert(0, 0) }\n` +
    `${indent}// SSTORE2 pointer kontratindan IC blob'unu icMem'e yukle\n` +
    `${indent}// (STOP prefix 1 byte skip -> start = 1)\n` +
    `${indent}extcodecopy(ptr, icMem, 1, ${BLOB_SIZE})`
);

// 3i. Declare the ptr local before the assembly block.
out = out.replace(
  new RegExp(
    `function verifyProof\\(uint\\[2\\] calldata _pA, uint\\[2\\]\\[2\\] calldata _pB, uint\\[2\\] calldata _pC, uint\\[${PUB_LEN}\\] calldata _pubSignals\\) public view returns \\(bool\\) \\{\\n([ \\t]*)assembly \\{`
  ),
  (full, indent) =>
    `function verifyProof(uint[2] calldata _pA, uint[2][2] calldata _pB, uint[2] calldata _pC, uint[${PUB_LEN}] calldata _pubSignals) public view returns (bool) {\n${indent}address ptr = IC_POINTER;\n${indent}assembly {`
);

// 4. Sanity checks.
const residual = out.match(/\bIC\d+[xy]\b/g);
if (residual && residual.length) {
  throw new Error(`Rezidüel IC referansi: ${residual.slice(0, 8).join(', ')}`);
}
if (!out.includes('IC_POINTER')) throw new Error('IC_POINTER enjekte edilmedi');
if (!out.includes('extcodecopy(ptr, icMem')) throw new Error('extcodecopy enjekte edilmedi');
// K#1 fail-closed guard MUST be present (audit 2026-05-22; regression 2026-06-11).
if (!out.includes(`if iszero(eq(extcodesize(ptr), ${BLOB_SIZE + 1}))`)) {
  throw new Error(`K#1 fail-closed extcodesize guard (${BLOB_SIZE + 1}) enjekte edilmedi`);
}
if (!out.includes('checkPairing(_pA, _pB, _pC, _pubSignals, pMem, icMem)')) {
  throw new Error('checkPairing cagri yeri guncellenmedi');
}

fs.writeFileSync(SOL, out);
console.log(`✓ ${SOL} (${out.length} byte) — SSTORE2 refactor OK`);
console.log(`  public signal: ${PUB_LEN}, IC toplam: ${TOTAL_IC}, blob: ${BLOB_SIZE} byte (tek pointer)`);
