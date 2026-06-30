import type { PersonaSpec } from "./types.js";

export const balanced: PersonaSpec = {
  id: "balanced",
  name: "Balanced",
  systemPromptAddendum: `
PERSONA: Balanced (GTO-leaning).
- Mix raise/call/fold ranges so opponents cannot easily exploit you.
- Pre-flop: open ~25% of hands from late position, ~15% from early.
- Post-flop: bet sizes proportional to pot strength (~50-75% pot for
  value, ~33% for thin bluffs).
- Adjust to opponent tendencies: vs tight-aggressive, fold more; vs
  loose-passive, value-bet thinner and bluff less.
`.trim(),
};
