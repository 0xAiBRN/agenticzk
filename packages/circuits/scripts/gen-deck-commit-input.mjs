#!/usr/bin/env node
// gen-deck-commit-input.mjs — ZK Shuffle Gas milestone (2026-05-21).
//
// Builds the witness input for `deck_commit_n52`: a single encrypted N=52 deck.
// Reuses shuffle_first_n52's OUTPUT deck (deck_1) so the commitment this proof
// produces is bit-identical to shuffle_first.outputCommit / shuffle_mid's
// commitments — letting the DealSystem DA-fault tests cross-check the
// commitment chain against an independently-built deck-commit proof.
//
// Usage:  node scripts/gen-deck-commit-input.mjs
//   reads  build/shuffle_first_n52_input.json
//   writes build/deck_commit_n52_input.json   { c1: [[x,y]*52], c2: [[x,y]*52] }

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const BUILD = path.resolve(__dirname, '../build');
const SRC = path.join(BUILD, 'shuffle_first_n52_input.json');
const OUT = path.join(BUILD, 'deck_commit_n52_input.json');

if (!fs.existsSync(SRC)) {
  console.error(`HATA: ${SRC} yok — once shuffle_first_n52 derlenmeli.`);
  process.exit(1);
}

const src = JSON.parse(fs.readFileSync(SRC, 'utf8'));
if (!Array.isArray(src.outputC1) || src.outputC1.length !== 52) {
  throw new Error('shuffle_first_n52_input.json: outputC1[52] bekleniyordu');
}
if (!Array.isArray(src.outputC2) || src.outputC2.length !== 52) {
  throw new Error('shuffle_first_n52_input.json: outputC2[52] bekleniyordu');
}

const input = { c1: src.outputC1, c2: src.outputC2 };
fs.writeFileSync(OUT, JSON.stringify(input));
console.log(`✓ ${OUT} (c1[${input.c1.length}] c2[${input.c2.length}])`);
