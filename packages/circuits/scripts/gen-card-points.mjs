#!/usr/bin/env node
// Pre-compute m_k = k · G for k = 1..52 on BabyJubJub (Base8 subgroup) and
// emit (x, y) tuples as JSON. The keccak256(x ‖ y) hashing is deferred to the
// Solidity constructor — that way there's exactly one keccak implementation
// in the trust chain (the EVM's), no JS-side hash impl to keep in sync.
//
// Why off-chain at all: a Solidity scalar-mul (Montgomery ladder, ~256 add/double
// pairs) for 52 cards would burn ~10M+ gas at deploy. circomlibjs.addPoint is
// effectively free off-chain, so we precompute the points and inline them as
// constructor params. The Solidity side only does 52 keccaks + 52 SSTOREs.

import { buildBabyjub } from "circomlibjs";
import { writeFileSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));

const bj = await buildBabyjub();
const F = bj.F;
const G = bj.Base8;

const points = [];
let acc = G;
for (let k = 1; k <= 52; k++) {
  if (k > 1) acc = bj.addPoint(acc, G);
  points.push({
    k,
    x: F.toObject(acc[0]).toString(),
    y: F.toObject(acc[1]).toString(),
  });
}

// Output goes to contracts/data so DeployMVT.s.sol can read it via vm.readFile.
const dataDir = join(__dirname, "..", "..", "contracts", "data");
mkdirSync(dataDir, { recursive: true });
const outJson = join(dataDir, "card-points.json");
writeFileSync(
  outJson,
  JSON.stringify(
    {
      curve: "BabyJubJub (Base8 subgroup)",
      generator: { x: F.toObject(G[0]).toString(), y: F.toObject(G[1]).toString() },
      note: "m_k = k·G for k=1..52. Solidity caller hashes via keccak256(abi.encodePacked(x, y)).",
      points,
    },
    null,
    2,
  ),
);

console.log(`Wrote 52 card points → ${outJson}`);
console.log(`m_1  (k=1):  x=${points[0].x.slice(0, 20)}... y=${points[0].y.slice(0, 20)}...`);
console.log(`m_52 (k=52): x=${points[51].x.slice(0, 20)}... y=${points[51].y.slice(0, 20)}...`);
