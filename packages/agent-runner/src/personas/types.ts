export type PersonaSpec = {
  /** Short id used in logs and agent.env mapping. */
  id: string;
  /** Display name for prompts. */
  name: string;
  /** Free-form addendum appended to the common system prompt. */
  systemPromptAddendum: string;
};
