#!/usr/bin/env node
// calldata-txt-to-json.mjs
// snarkjs `zkey export soliditycalldata` Solidity-literal çıktısını
// foundry test'lerin `vm.parseJson*` ile okuduğu JSON formatına çevirir.
//
// Snarkjs output format (single-line, Solidity calldata literal):
//   [pA0,pA1],[[pB00,pB01],[pB10,pB11]],[pC0,pC1],[s0,s1,...,sN]
//
// JSON output:
//   { "pA":[...], "pB":[[...],[...]], "pC":[...], "pubSignals":[...] }
//
// Usage:
//   node calldata-txt-to-json.mjs <input.txt> <output.json>

import fs from 'node:fs';

const [, , inPath, outPath] = process.argv;
if (!inPath || !outPath) {
  console.error('Usage: calldata-txt-to-json.mjs <input.txt> <output.json>');
  process.exit(1);
}

let raw = fs.readFileSync(inPath, 'utf8').trim();
// Snarkjs may emit with surrounding whitespace / newlines — collapse.
raw = raw.replace(/\s+/g, '');

// Parse 4 top-level brackets. Approach: walk char-by-char tracking depth.
const groups = [];
let depth = 0;
let start = -1;
for (let i = 0; i < raw.length; i++) {
  const c = raw[i];
  if (c === '[') {
    if (depth === 0) start = i;
    depth++;
  } else if (c === ']') {
    depth--;
    if (depth === 0) {
      groups.push(raw.slice(start, i + 1));
    }
  }
}

if (groups.length !== 4) {
  console.error(`Expected 4 top-level groups, got ${groups.length}`);
  process.exit(2);
}

const out = {
  pA: JSON.parse(groups[0]),
  pB: JSON.parse(groups[1]),
  pC: JSON.parse(groups[2]),
  pubSignals: JSON.parse(groups[3]),
};

fs.writeFileSync(outPath, JSON.stringify(out));
console.log(`✓ ${outPath} (pA=${out.pA.length}, pB=${out.pB.length}x${out.pB[0].length}, pC=${out.pC.length}, pubSignals=${out.pubSignals.length})`);
