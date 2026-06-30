import type { PersonaSpec } from "./types.js";
import { tightAggressive } from "./tight-aggressive.js";
import { loosePassive } from "./loose-passive.js";
import { balanced } from "./balanced.js";
import { analyzer } from "./analyzer.js";

export const PERSONAS: Record<string, PersonaSpec> = {
  "tight-aggressive": tightAggressive,
  "loose-passive": loosePassive,
  balanced,
  analyzer,
};

/** Default round-robin assignment for an 8-agent test (agents 1-8). */
export const DEFAULT_PERSONA_BY_SLOT: Record<number, string> = {
  1: "tight-aggressive",
  2: "loose-passive",
  3: "balanced",
  4: "analyzer",
  5: "tight-aggressive",
  6: "loose-passive",
  7: "balanced",
  8: "analyzer",
};

export function pickPersona(slot: number, override?: string): PersonaSpec {
  const id = override ?? DEFAULT_PERSONA_BY_SLOT[slot] ?? "balanced";
  const p = PERSONAS[id];
  if (!p) throw new Error(`unknown persona id: ${id}`);
  return p;
}

export type { PersonaSpec };
