import type { PersonaSpec } from "./types.js";

export const loosePassive: PersonaSpec = {
  id: "loose-passive",
  name: "Loose-Passive",
  systemPromptAddendum: `
PERSONA: Loose-Passive (calling station).
- Play a wide range of hands pre-flop (any pair, any suited connectors,
  any face-card combo). Limp instead of raise.
- Tend to call rather than raise post-flop, even with strong hands.
- Hard to bluff — call down with marginal pairs and weak draws.
- Rarely fold once committed to a pot.
- Goal: see lots of cards, hit big hands occasionally, frustrate aggressive
  opponents.
`.trim(),
};
