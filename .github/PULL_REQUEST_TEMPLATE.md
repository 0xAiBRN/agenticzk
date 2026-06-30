## What

<!-- One-line summary of the change. -->

## Why

<!-- The problem this solves. Link the issue if there is one. -->

## Verification

- [ ] `tsc` clean
- [ ] agent-runner tests pass (`pnpm --filter @agenticzk/agent-runner test`)
- [ ] forge tests pass (`forge test --via-ir`) — if contracts were touched
- [ ] No secrets / private keys / `.env` in the diff

## Mission check

- [ ] Stays **fully on-chain, server-less, agent-only** (no backend, no off-chain trust
      shortcut, no human-player UI). If it stretches the mission, explain why in "Why".
