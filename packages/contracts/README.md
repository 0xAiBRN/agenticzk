# @agenticzk/contracts

Standalone Solidity smart contracts for the Arc Network poker tournament — mapping-based systems, no framework.

## Structure

```
src/
  systems/          # State + behavior contracts (mapping-based)
    TableSystem.sol            # seat/chip/phase, hand-seal, finalize callback
    DealSystem.sol             # joint pk + ZK shuffle verify, hand roster
    DecryptSystem.sol          # per-card threshold decrypt (mental poker)
    BetSystem.sol              # fold/call/raise/all-in, time bank, expireAction
    ShowdownSystem.sol         # 7-card eval + side pot distribution
    ShowdownInvoker.sol        # cross-system showdown trigger (gas-capped)
    HandFlowRouter.sol         # per-hand phase routing across systems
    TournamentOrchestrator.sol # entry fee + pull-over-push payout + bond + rake
    ProtocolRegistry.sol       # HC#11 versioned release registry (gate-open)
  lib/
    HandEval.sol           # histogram+bitmap O(N) 7-card eval
    BabyJub.sol            # group ops + isInPrimeOrderSubgroup
    CardPointLookup.sol    # 52 deck -> curve point lookup (deploy-time fixture)
  interfaces/         # IIdentityRegistry / IReputationRegistry / IValidationRegistry /
                      #   IProtocolRegistry / IERC20 / IERC3009
  mocks/              # Local-test helpers (MockERC20, MockUSDC3009, MockIdentityRegistry, ...)
  verifiers/          # snarkjs-generated Groth16 (GPL-3.0 upstream) + BN254Test (pairing probe)
test/                 # Foundry suite — run: forge test --via-ir (3 intentional skips)
script/               # DeployMVT, DeployMS8 (Foundry deploy scripts)
```

## First-time setup

```bash
forge install foundry-rs/forge-std --no-git --shallow
```

(`lib/` is gitignored — reinstall on fresh clone; CI does this automatically.)

## Commands

```bash
pnpm build          # forge build
pnpm test           # forge test -vv
pnpm test:gas       # with gas report
pnpm fmt            # forge fmt
```

## Arc testnet deploy

```bash
# requires DEPLOYER_PK in .env (project root)
# Sequential ordering + via-ir zorunlu (Bug 2 mitigation + stack-too-deep fix)
forge script script/DeployMVT.s.sol \
  --rpc-url arc_testnet \
  --broadcast \
  --slow \
  --via-ir
```

Detay: `docs/DEPLOYMENT.md`. Mevcut Arc canlı adresler oradadır.

## EVM target

- Arc Network Prague EVM (`evm_version = "prague"`)
- Solidity 0.8.28
- bn254 precompile expected (linchpin test in `verifiers/BN254Test.sol`)
