#!/usr/bin/env node
// MS-6 cactus-kev oracle — pokersolver cross-check for HandEval.sol.
//
// Reads fixtures/handeval-dump.csv (produced by HandEvalOracleDumpTest):
//   seed,c0,c1,c2,c3,c4,c5,c6,score
//
// For each row:
//   1. Class parity — pokersolver hand name → HandEval class index
//      mapping must equal the class extracted from `score`.
//   2. Pair winner parity — for 1000 random pairs (i, i+5000), the sign of
//      (score_i - score_j) must match Hand.winners([h_i, h_j])'s verdict.
//
// Class mismatch ⇒ HandEval mis-classifies an entire hand category (showdown
// breaks). Winner mismatch ⇒ tiebreaker bug (correct class but wrong kicker
// / sub-rank ordering).
//
// Exits 0 on full parity, 1 on any mismatch. Sample mismatches are printed
// for debugging.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pokersolver from 'pokersolver';
const { Hand } = pokersolver;

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CSV_PATH = path.join(__dirname, 'fixtures', 'handeval-dump.csv');

// ---------------------------------------------------------------- mappings

// HandEval class enum (bits 20..23 of score).
const HE_CLASS_NAME = [
    'High Card',          // 0
    'Pair',               // 1
    'Two Pair',           // 2
    'Three of a Kind',    // 3
    'Straight',           // 4
    'Flush',              // 5
    'Full House',         // 6
    'Four of a Kind',     // 7
    'Straight Flush',     // 8
];

// Pokersolver hand.name → HandEval class index.
const PS_NAME_TO_HE_CLASS = {
    'High Card':          0,
    'Pair':               1,
    'Two Pair':           2,
    'Three of a Kind':    3,
    'Straight':           4,
    'Flush':              5,
    'Full House':         6,
    'Four of a Kind':     7,
    'Straight Flush':     8,
    // Pokersolver returns "Royal Flush" as a separate name, but HandEval
    // collapses it into Straight Flush class with the high-rank tiebreaker
    // (top = Ace). We accept both.
    'Royal Flush':        8,
};

// HandEval card id = suit*13 + rank, rank 0=2..12=A, suit 0..3.
// Pokersolver: rank chars '23456789TJQKA', suit chars 'shdc' (any mapping
// works — flush detection is suit-agnostic in both implementations).
const RANK_CHARS = '23456789TJQKA';
const SUIT_CHARS = 'shdc';

function cardIdToPokersolver(id) {
    const rank = id % 13;
    const suit = Math.floor(id / 13);
    return RANK_CHARS[rank] + SUIT_CHARS[suit];
}

function heClass(score) {
    return (score >> 20) & 0xF;
}

// ---------------------------------------------------------------- load CSV

if (!fs.existsSync(CSV_PATH)) {
    console.error(`[oracle] missing fixture: ${CSV_PATH}`);
    console.error(`[oracle] run \`forge test --match-contract HandEvalOracleDump\` first.`);
    process.exit(2);
}

const raw = fs.readFileSync(CSV_PATH, 'utf8').trim();
const lines = raw.split('\n');
const samples = lines.map(line => {
    const parts = line.split(',').map(Number);
    return {
        seed:  parts[0],
        cards: parts.slice(1, 8),
        score: parts[8],
    };
});

console.log(`[oracle] loaded ${samples.length} samples from ${path.basename(CSV_PATH)}`);

// ---------------------------------------------------------------- class parity

let classMismatches = 0;
const classMismatchSamples = [];
const psHands = new Array(samples.length);

for (let i = 0; i < samples.length; i++) {
    const s = samples[i];
    const psCards = s.cards.map(cardIdToPokersolver);
    const psHand = Hand.solve(psCards);
    psHands[i] = psHand;

    const heCls = heClass(s.score);
    const psCls = PS_NAME_TO_HE_CLASS[psHand.name];
    if (psCls === undefined) {
        classMismatches++;
        if (classMismatchSamples.length < 5) {
            classMismatchSamples.push({
                ...s, psName: psHand.name, reason: 'unknown PS name',
            });
        }
        continue;
    }
    if (heCls !== psCls) {
        classMismatches++;
        if (classMismatchSamples.length < 5) {
            classMismatchSamples.push({
                ...s,
                psName: psHand.name,
                psCls,
                heCls,
                heClsName: HE_CLASS_NAME[heCls],
            });
        }
    }
}

console.log(`[oracle] class parity: ${samples.length - classMismatches}/${samples.length} match`);

// ---------------------------------------------------------------- pair winner parity

const PAIR_COUNT = 1000;
let winnerMismatches = 0;
const winnerMismatchSamples = [];

// Fixed deterministic pair stream: (i, i + N/2) wraps both halves of the set.
const halfN = Math.floor(samples.length / 2);
for (let i = 0; i < PAIR_COUNT; i++) {
    const a = samples[i % halfN];
    const b = samples[(i % halfN) + halfN];
    if (a.seed === b.seed) continue;

    const heCmp = Math.sign(a.score - b.score);

    const psA = psHands[i % halfN];
    const psB = psHands[(i % halfN) + halfN];
    const winners = Hand.winners([psA, psB]);
    let psCmp;
    if (winners.length === 2) psCmp = 0;
    else if (winners[0] === psA) psCmp = 1;
    else psCmp = -1;

    if (heCmp !== psCmp) {
        winnerMismatches++;
        if (winnerMismatchSamples.length < 5) {
            winnerMismatchSamples.push({
                pair: [a.seed, b.seed],
                heCmp, psCmp,
                heA: a.score, heB: b.score,
                psA: psA.descr, psB: psB.descr,
            });
        }
    }
}

console.log(`[oracle] winner parity: ${PAIR_COUNT - winnerMismatches}/${PAIR_COUNT} match`);

// ---------------------------------------------------------------- report

if (classMismatches === 0 && winnerMismatches === 0) {
    console.log(`[oracle] ✅ all parity checks passed`);
    process.exit(0);
}

console.error(`\n[oracle] ❌ MISMATCH DETECTED`);
console.error(`  class:  ${classMismatches}/${samples.length}`);
console.error(`  winner: ${winnerMismatches}/${PAIR_COUNT}`);

if (classMismatchSamples.length > 0) {
    console.error(`\n[oracle] first ${classMismatchSamples.length} class mismatches:`);
    for (const s of classMismatchSamples) {
        console.error('  ', JSON.stringify(s));
    }
}
if (winnerMismatchSamples.length > 0) {
    console.error(`\n[oracle] first ${winnerMismatchSamples.length} winner mismatches:`);
    for (const s of winnerMismatchSamples) {
        console.error('  ', JSON.stringify(s));
    }
}

process.exit(1);
