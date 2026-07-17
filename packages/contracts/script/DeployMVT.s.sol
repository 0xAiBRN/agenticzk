// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";

import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {TableSystem}            from "../src/systems/TableSystem.sol";
import {BetSystem}              from "../src/systems/BetSystem.sol";
import {ShowdownSystem}         from "../src/systems/ShowdownSystem.sol";
import {DealSystem}             from "../src/systems/DealSystem.sol";
import {DecryptSystem}          from "../src/systems/DecryptSystem.sol";
import {HandFlowRouter}         from "../src/systems/HandFlowRouter.sol";
// RandomnessSystem was removed — no system contract used it (Arc hardcodes
// block.prevrandao = 0, so there is no usable on-chain randomness source).
import {ShowdownInvoker}        from "../src/systems/ShowdownInvoker.sol";

import {ShuffleFirst52Verifier} from "../src/verifiers/ShuffleFirst52Verifier.sol";
import {ShuffleMid52Verifier}   from "../src/verifiers/ShuffleMid52Verifier.sol";
import {ShuffleLast52Verifier}  from "../src/verifiers/ShuffleLast52Verifier.sol";
import {DeckCommitVerifier}     from "../src/verifiers/DeckCommitVerifier.sol";
import {DecryptVerifier}        from "../src/verifiers/DecryptVerifier.sol";

import {CardPointLookup}        from "../src/lib/CardPointLookup.sol";

import {MockERC20}                       from "../src/mocks/MockERC20.sol";
import {MockIdentityRegistry}            from "../src/mocks/MockIdentityRegistry.sol";
import {MockValidationRegistry}          from "../src/mocks/MockValidationRegistry.sol";

/// @title DeployMVT — one-shot deploy for the agenticzk MVT stack.
/// @notice Deploys every contract required for a tournament to run and wires
///         the orchestrator against Arc's ERC-8004 IdentityRegistry. A local
///         MockIdentityRegistry is deployed only when `IDENTITY_REGISTRY` is
///         unset (anvil / unit tests).
///
/// @dev Per-table system authorization (`TableSystem.authorizeSystem`) is
///      NOT performed here because tables are created lazily per tournament.
///      The tournament runner creates the table and authorizes the Bet /
///      Deal / Decrypt / Showdown systems on that table in the same tx.
///
/// Usage (local anvil):
///   anvil &
///   forge script script/DeployMVT.s.sol --rpc-url local --broadcast \
///        --private-key $LOCAL_PK
///   # IDENTITY_REGISTRY + USDC_ADDRESS unset → MockIdentityRegistry + MockERC20 deployed.
///
/// Usage (Arc testnet):
///   export DEPLOYER_PK=0x...
///   # Arc resmi ERC-8004 IdentityRegistry (Arc testnet):
///   export IDENTITY_REGISTRY=0x8004A818BFB912233c491871b3d84c89A494BD9e
///   # Arc native USDC (6-dec ERC-20 interface of the 18-dec native gas token):
///   export USDC_ADDRESS=0x3600000000000000000000000000000000000000
///   forge script script/DeployMVT.s.sol --rpc-url arc_testnet --broadcast \
///        --private-key $DEPLOYER_PK
contract DeployMVT is Script {
    struct Deployment {
        address identityRegistry;
        address validationRegistry;
        address orchestrator;
        address tableSystem;
        address betSystem;
        address showdownSystem;
        address shuffleFirstVerifier;
        address shuffleMidVerifier;
        address shuffleLastVerifier;
        address deckCommitVerifier;
        address dealSystem;
        address decryptVerifier;
        address decryptSystem;
        address handFlowRouter;
        address cardPointLookup;
        address showdownInvoker;
        address usdc;
        bool    identityWasMocked;
        bool    validationWasMocked;
        bool    usdcWasMocked;
    }

    /// @notice Arc native USDC sabit adresi — mainnet ve testnet ortak.
    address constant ARC_USDC_ADDRESS = 0x3600000000000000000000000000000000000000;

    function run() external returns (Deployment memory d) {
        d.identityRegistry   = vm.envOr("IDENTITY_REGISTRY",   address(0));
        d.validationRegistry = vm.envOr("VALIDATION_REGISTRY", address(0));
        d.usdc               = vm.envOr("USDC_ADDRESS",        address(0));

        // F2 (audit 2026-05-08) — ceremony participant gate. The Groth16
        // verifiers were generated from a powers-of-tau ceremony; mainnet
        // deployment requires ≥10 independent participants for the trusted
        // setup to be considered binding (see docs/CEREMONY_OUTREACH.md).
        // Testnet/local deploys may run with a single contributor, but
        // anyone deploying to a known mainnet chain id without the proper
        // CEREMONY_PARTICIPANTS env set should be blocked at the script
        // layer. Override with CEREMONY_PARTICIPANTS=10 (or higher) once
        // the multi-party ceremony has actually been completed.
        uint256 ceremonyParticipants = vm.envOr("CEREMONY_PARTICIPANTS", uint256(1));
        // Mainnet chain ids — Arc mainnet TBD; reject any non-testnet deploy
        // that hasn't gone through the ceremony. Add Arc mainnet id here when
        // launched.
        bool isTestnetOrLocal = block.chainid == 31337            // anvil
            || block.chainid == 5042002;                            // arc testnet
        bool isMainnet = !isTestnetOrLocal;
        if (isMainnet && ceremonyParticipants < 10) {
            revert(
                "DeployMVT: refusing mainnet deploy with fewer than 10 ceremony "
                "participants. Run the multi-party ceremony per docs/CEREMONY_OUTREACH.md "
                "and set CEREMONY_PARTICIPANTS=<n>."
            );
        }
        // Audit-2026-05-14 P0-1 v2 — mainnet hardening (inkremental):
        // ceremony gate'in üstüne USDC adres + mainnet-mock yasak ek hatlar.
        // Testnet path bozulmasın diye sadece isMainnet=true iken devreye girer.
        if (isMainnet) {
            require(d.usdc != address(0),             "DeployMVT: mainnet USDC_ADDRESS required");
            require(d.usdc == ARC_USDC_ADDRESS,       "DeployMVT: mainnet USDC must equal Arc native 0x3600...");
            require(d.identityRegistry != address(0), "DeployMVT: mainnet IDENTITY_REGISTRY required (no MockIdentity allowed)");
        }

        vm.startBroadcast();

        if (d.identityRegistry == address(0)) {
            require(!isMainnet, "DeployMVT: mainnet forbids MockIdentityRegistry");
            d.identityRegistry = address(new MockIdentityRegistry());
            d.identityWasMocked = true;
        }

        // ValidationRegistry is optional; only deploy a mock when explicitly
        // requested (DEPLOY_VALIDATION_MOCK=true) so existing local flows that
        // don't need attestations stay slim.
        if (d.validationRegistry == address(0) && vm.envOr("DEPLOY_VALIDATION_MOCK", false)) {
            require(!isMainnet, "DeployMVT: mainnet forbids MockValidationRegistry");
            d.validationRegistry = address(new MockValidationRegistry());
            d.validationWasMocked = true;
        }

        // Faz 1 MVT path: rake disabled (sadece motor demo). Analyzer subsystem
        // Stage-2 (2026-06) temizliğinde silindi — orchestrator ctor 12→9 param.
        // - houseRakeBps=0 + organizerRakeBps=0 + houseTreasury=0 → finalize
        //   rake-free path.
        // - isPublicUsdcOnly=false → MockERC20 fixture token'ları kabul edilir.
        // HC#11 versioning gate (BLOCKER-1 mirror, 2026-05-30). MVT/local deploys
        // normally leave the gate disabled, but read from env instead of a silent
        // hardcoded address(0)/0 so the binding is overridable + auditable. forge
        // is NOT the production deploy path (CLAUDE.md: Arc deploy = deploy-arc.ts).
        address mvtProtocolRegistry = vm.envOr("POKER_PROTOCOL_REGISTRY", address(0));
        uint64  mvtProtocolVersion  = uint64(vm.envOr("POKER_PROTOCOL_VERSION_UINT", uint256(0)));
        if (mvtProtocolRegistry == address(0)) {
            console.log("[HC#11] MVT: protocolRegistry=address(0) -> versioning gate DISABLED (expected for MVT/local).");
        }
        d.orchestrator   = address(new TournamentOrchestrator(
            d.identityRegistry,
            d.validationRegistry,
            address(0), // houseTreasury (disabled)
            0,          // HOUSE_RAKE_BPS
            0,          // ORGANIZER_RAKE_BPS
            false,      // isPublicUsdcOnly (MVT accepts mock tokens)
            address(0), // publicUsdcAddress (ignored when isPublicUsdcOnly=false)
            mvtProtocolRegistry, // protocolRegistry (HC#11 gate — env POKER_PROTOCOL_REGISTRY; address(0)=disabled)
            mvtProtocolVersion,  // protocolVersion (env POKER_PROTOCOL_VERSION_UINT)
            false,               // freeMode (paid-mode MVT fixture)
            address(0)           // pointsRegistry
        ));
        // H1 (CRIT-01 fix, 2026-05-06) — TableSystem now takes the
        // IdentityRegistry so `joinTable` can enforce agentId ownership when
        // the table is tournament-bound. Stand-alone (cash-table) operation
        // is unaffected: the check skips when `tournamentOf[tableId] == 0`.
        // MR-1 (hard audit 2026-06-30) — bind TableSystem to the SAME
        // (protocolRegistry, protocolVersion) as the orchestrator above. The
        // prior hardcoded (address(0), 0) created a split-brain: with
        // POKER_PROTOCOL_REGISTRY set, the orchestrator armed the HC#11 gate
        // while TableSystem shipped the C-2 authorizeSystem gate OFF. Now both
        // bind identically (address(0)/0 only when the env leaves them unset →
        // a fully gate-disabled local/Anvil build, never a half-armed one).
        d.tableSystem    = address(new TableSystem(d.identityRegistry, mvtProtocolRegistry, mvtProtocolVersion));
        // MS-5 K5 — ReputationRegistry left as address(0) here. Local/Anvil
        // and the existing test fixture path keep event-only (Faz 1) mode.
        // Production Arc deploys override with the real ERC-8004 registry
        // address (`0x8004B663…`) once IReputationRegistry is verified
        // against the live ABI.
        d.betSystem      = address(new BetSystem(TableSystem(d.tableSystem), address(0)));
        // 2026-05-10 — Codex audit High #7-B: TableSystem ↔ BetSystem one-shot
        // bağlama. advancePhase guard'ı bu olmadan `BetSystemNotConfigured`
        // revert eder; deploy zamanında bir kere bağlanır, sonra immutable.
        TableSystem(d.tableSystem).setBetSystem(d.betSystem);
        d.showdownSystem = address(new ShowdownSystem());

        // ZK Shuffle Gas milestone (2026-05-21) — the shuffle is verified by
        // three commitment-circuit verifiers (first / mid / last) plus the
        // deck_commit DA-fault adjudication verifier. first / last / deck_commit
        // are SSTORE2-refactored (their IC tables overflow EIP-170); mid is
        // tiny (4 public signals) and takes no constructor arg. All four fit
        // the 24 KB code-size limit, so there is no mock-verifier fallback —
        // the legacy ~40 KB single verifier was the only reason one existed.
        d.shuffleFirstVerifier = address(
            new ShuffleFirst52Verifier(vm.readFileBinary("data/shuffle_first52_ic.bin"))
        );
        d.shuffleMidVerifier = address(new ShuffleMid52Verifier());
        d.shuffleLastVerifier = address(
            new ShuffleLast52Verifier(vm.readFileBinary("data/shuffle_last52_ic.bin"))
        );
        d.deckCommitVerifier = address(
            new DeckCommitVerifier(vm.readFileBinary("data/deck_commit_ic.bin"))
        );
        // MB-1 (audit 2026-05-13): DealSystem wires the optional ReputationRegistry
        // for shuffle-timeout / DA-fault slashes. Mainnet launch keeps it pasif via
        // address(0), mirroring the analyzer pasif pattern; V2 multi-chain
        // reputation gating reactivates it.
        d.dealSystem = address(new DealSystem(
            d.shuffleFirstVerifier,
            d.shuffleMidVerifier,
            d.shuffleLastVerifier,
            d.deckCommitVerifier,
            d.tableSystem,
            address(0)
        ));

        d.decryptVerifier  = address(new DecryptVerifier());
        d.decryptSystem    = address(new DecryptSystem(d.dealSystem, d.decryptVerifier, d.tableSystem, address(0)));
        d.handFlowRouter   = address(new HandFlowRouter(d.tableSystem, d.betSystem, d.dealSystem, d.decryptSystem));

        // B3.7.E — On-chain showdown resolution. CardPointLookup loads m_k = k·G
        // for k = 1..52 from data/card-points.json (precomputed by
        // packages/circuits/scripts/gen-card-points.mjs). ShowdownInvoker is
        // the entry point that recovers plaintexts on-chain and settles pots.
        //
        // Batched init: each point's BabyJub.isInPrimeOrderSubgroup check
        // (MB-2 audit 2026-05-13) costs ~2-3M gas in practice (modexp
        // precompile over 252-bit subgroup order), so 52 points in a single
        // tx ≈ 130-160M gas — far exceeds Arc's per-tx block limit (~30M).
        // We split into 7 batches of 8 (last batch = 4), ~20M gas each,
        // then lock().
        (uint256[] memory cpXs, uint256[] memory cpYs) = _loadCardPoints();
        CardPointLookup _cardLookup = new CardPointLookup();
        uint8 batchSize = 8;
        for (uint8 start = 0; start < 52; start += batchSize) {
            uint8 end = start + batchSize > 52 ? 52 : start + batchSize;
            uint256 len = uint256(end) - uint256(start);
            uint256[] memory bx = new uint256[](len);
            uint256[] memory by = new uint256[](len);
            for (uint256 i = 0; i < len; i++) {
                bx[i] = cpXs[start + i];
                by[i] = cpYs[start + i];
            }
            _cardLookup.setCards(start, end, bx, by);
        }
        _cardLookup.lock();
        d.cardPointLookup = address(_cardLookup);
        d.showdownInvoker = address(new ShowdownInvoker(
            d.dealSystem,
            d.decryptSystem,
            d.tableSystem,
            d.showdownSystem,
            d.cardPointLookup
        ));

        if (d.usdc == address(0)) {
            require(!isMainnet, "DeployMVT: mainnet forbids MockERC20 (USDC_ADDRESS required)");
            d.usdc = address(new MockERC20());
            d.usdcWasMocked = true;
        }

        vm.stopBroadcast();

        _logDeployment(d);
    }

    /// @dev Load m_k = k·G for k = 1..52 from data/card-points.json.
    ///      The JSON is generated by `packages/circuits/scripts/gen-card-points.mjs`
    ///      using circomlibjs (Base8 subgroup) — same primitive used by the
    ///      Circom shuffle / decrypt circuits.
    function _loadCardPoints() internal view returns (uint256[] memory xs, uint256[] memory ys) {
        string memory raw = vm.readFile("data/card-points.json");
        xs = new uint256[](52);
        ys = new uint256[](52);
        for (uint256 i = 0; i < 52; i++) {
            string memory base = string.concat(".points[", vm.toString(i), "]");
            xs[i] = vm.parseJsonUint(raw, string.concat(base, ".x"));
            ys[i] = vm.parseJsonUint(raw, string.concat(base, ".y"));
        }
    }

    function _logDeployment(Deployment memory d) internal pure {
        console.log("=== agenticzk MVT deployment ===");
        if (d.identityWasMocked) {
            console.log("IdentityRegistry (Mock):", d.identityRegistry);
        } else {
            console.log("IdentityRegistry (Arc) :", d.identityRegistry);
        }
        if (d.validationRegistry == address(0)) {
            console.log("ValidationRegistry    : (disabled)");
        } else if (d.validationWasMocked) {
            console.log("ValidationRegistry (Mock):", d.validationRegistry);
        } else {
            console.log("ValidationRegistry (Arc):", d.validationRegistry);
        }
        console.log("TournamentOrchestrator:", d.orchestrator);
        console.log("TableSystem           :", d.tableSystem);
        console.log("BetSystem             :", d.betSystem);
        console.log("ShowdownSystem        :", d.showdownSystem);
        console.log("ShuffleFirst52Verifier:", d.shuffleFirstVerifier);
        console.log("ShuffleMid52Verifier  :", d.shuffleMidVerifier);
        console.log("ShuffleLast52Verifier :", d.shuffleLastVerifier);
        console.log("DeckCommitVerifier    :", d.deckCommitVerifier);
        console.log("DealSystem            :", d.dealSystem);
        console.log("DecryptVerifier       :", d.decryptVerifier);
        console.log("DecryptSystem         :", d.decryptSystem);
        console.log("HandFlowRouter        :", d.handFlowRouter);
        console.log("CardPointLookup       :", d.cardPointLookup);
        console.log("ShowdownInvoker       :", d.showdownInvoker);
        if (d.usdcWasMocked) {
            console.log("USDC (MockERC20)      :", d.usdc);
        } else {
            console.log("USDC (external)       :", d.usdc);
        }
    }
}
