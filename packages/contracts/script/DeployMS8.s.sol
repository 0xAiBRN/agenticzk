// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";

import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";

/// @title DeployMS8 — Faz 3 mainnet TournamentOrchestrator deploy.
/// @notice 2026-05-10 audit (Codex Critical-1 + Sahip kararı) sonrası refactor:
///         - CHIP entry token kaldırıldı → tek entry token = USDC
///         - Analyzer subsystem (LLMAnalyzerRegistry + ReputationMultiplier +
///           AntiCollusionRegistry) Stage-2 (2026-06) temizliğinde tamamen
///           SİLİNDİ — kontratlar artık `src/`'de yok, orchestrator constructor
///           bu üç parametreyi (analyzer / reputationMult / cheatedBond) hiç
///           almıyor. V2'de gerek olursa `git history`'den geri açılır.
///         - Finalize-rake (2026-05-10 deep-audit refactor — eski pre-rake
///           geri alındı): rake artık FINALIZE'da %1 house + %1 organizer
///           olarak alınıyor. Cancellation full entry fee refund verir.
///
///         Eski hâli (CHIP + analyzer + multiplier üçlü circular dep + pre-rake)
///         git history'de korunur — V2'de gerek olursa `git log` ile geri açılır.
///
/// Usage (Arc testnet):
///   IDENTITY_REGISTRY=0x8004A818BFB912233c491871b3d84c89A494BD9e \
///   USDC_ADDRESS=0x3600000000000000000000000000000000000000 \
///   ADMIN_ADDRESS=<houseTreasury — mainnet'te multisig> \
///   forge script script/DeployMS8.s.sol --rpc-url arc_testnet --broadcast \
///        --slow --private-key $DEPLOYER_PK
///
/// Output:
///   - POKER_ORCHESTRATOR address (analyzer + multiplier pasif)
contract DeployMS8 is Script {
    /// @notice MS-7 rake — finalize-rake pattern (2026-05-10 deep-audit refactor).
    ///         Rake artik FINALIZE'da aliniyor: %1 house (houseTreasury) +
    ///         %1 organizer (t.creator). Cancellation full entry fee refund
    ///         verir cunku rake Registering'de hic hareket etmiyor.
    uint256 constant HOUSE_RAKE_BPS_DEPLOY            = 100;   // %1 (houseTreasury — finalize)
    uint256 constant ORGANIZER_RAKE_BPS_DEPLOY        = 100;   // %1 (t.creator — finalize)

    /// @notice Arc native USDC sabit adresi.
    address constant ARC_USDC_ADDRESS = 0x3600000000000000000000000000000000000000;

    struct MS8Deployment {
        address identityRegistry;
        address usdc;
        address admin;
        address validationRegistry;
        address orchestrator;
    }

    function run() external returns (MS8Deployment memory d) {
        d.identityRegistry   = vm.envAddress("IDENTITY_REGISTRY");
        d.usdc               = vm.envAddress("USDC_ADDRESS");
        d.admin              = vm.envAddress("ADMIN_ADDRESS");
        d.validationRegistry = vm.envOr("VALIDATION_REGISTRY", address(0));

        require(d.identityRegistry != address(0), "IDENTITY_REGISTRY required");
        require(d.usdc != address(0),             "USDC_ADDRESS required");
        require(d.admin != address(0),            "ADMIN_ADDRESS required");

        // Audit-2026-05-14 P0-1 v2 — mainnet hardening (inkremental).
        // Mainnet path'i ayrı chain id'lerle anlaşılır; testnet/anvil bu
        // ek doğrulamaları atlar (USDC adres test fixture'ları olabilir).
        bool isTestnetOrLocal = block.chainid == 31337            // anvil
            || block.chainid == 5042002;                            // arc testnet
        bool isMainnet = !isTestnetOrLocal;
        if (isMainnet) {
            require(d.usdc == ARC_USDC_ADDRESS, "DeployMS8: mainnet USDC must equal Arc native 0x3600...");
        }

        vm.startBroadcast();

        // ---------------------------------------------------------------
        // ANALYZER SUBSYSTEM REMOVED (Stage-2 cleanup, 2026-06)
        // ---------------------------------------------------------------
        // 2026-05-10 Sahip kararı analyzer + multiplier sistemlerini Faz 3
        // mainnet açılışında pasif bırakmıştı; Stage-2 temizliğinde (2026-06)
        // Chip + ReputationMultiplier + LLMAnalyzerRegistry +
        // AntiCollusionRegistry kontratları tamamen SİLİNDİ ve orchestrator
        // constructor 12→9 parametreye indirildi (analyzer / reputationMult /
        // cheatedBond drop edildi). V2'de gerekirse `git history`'den geri
        // açılır. Memory entry: project_analyzer_iptal_2026_05_10.md
        // ---------------------------------------------------------------

        // TournamentOrchestrator (USDC-only)
        // 2026-05-10 deep-audit refactor: rake charged on FINALIZE (no register
        // deduction) → cancellation refunds full entry fee. USDC-only enforced
        // at contract level (isPublicUsdcOnly=true).
        //
        // HC#11 versioning gate (BLOCKER-1 mirror, 2026-05-30). forge scripts are
        // NOT the production deploy path (CLAUDE.md: Arc deploy = deploy-arc.ts,
        // forge ASLA) but kept consistent: read the registry binding from env so
        // it is never silently hardcoded to address(0)/0. Default = address(0)/0
        // (gate disabled) with a loud console warning.
        address protocolRegistry = vm.envOr("POKER_PROTOCOL_REGISTRY", address(0));
        uint64  protocolVersion  = uint64(vm.envOr("POKER_PROTOCOL_VERSION_UINT", uint256(0)));
        if (protocolRegistry == address(0)) {
            console.log("[HC#11] WARNING: protocolRegistry=address(0) -> versioning gate DISABLED (not a production deploy). Set POKER_PROTOCOL_REGISTRY + POKER_PROTOCOL_VERSION_UINT to arm.");
        } else {
            console.log("[HC#11] versioning gate ARMED - protocolRegistry / protocolVersion:");
            console.log(protocolRegistry);
            console.log(protocolVersion);
        }

        TournamentOrchestrator orch = new TournamentOrchestrator(
            d.identityRegistry,
            d.validationRegistry,
            d.admin,                        // houseTreasury (mainnet'te multisig)
            HOUSE_RAKE_BPS_DEPLOY,          // %1 house rake (on finalize)
            ORGANIZER_RAKE_BPS_DEPLOY,      // %1 organizer rake (on finalize)
            true,                           // isPublicUsdcOnly — mainnet enforces USDC only
            d.usdc,                         // publicUsdcAddress = Arc USDC (0x3600…)
            protocolRegistry,               // protocolRegistry (HC#11 gate — env POKER_PROTOCOL_REGISTRY; address(0)=disabled)
            protocolVersion,                // protocolVersion (env POKER_PROTOCOL_VERSION_UINT; >0 required when registry set)
            false,                          // freeMode (paid-mode deploy)
            address(0)                      // pointsRegistry
        );
        d.orchestrator = address(orch);

        vm.stopBroadcast();

        // Audit-2026-05-14 P0-1 v2 — post-deploy verify (mainnet zorunlu,
        // testnet yumuşak). Orchestrator getter'ları beklenen değerlerle
        // eşleşmeli; aksi halde deploy reddedilir. Constructor param tarafından
        // bir parametre yanlış geçersiyse (config drift) bu hat yakalar.
        if (isMainnet) {
            require(address(orch.identity())  == d.identityRegistry,        "DeployMS8: orch.identity mismatch");
            require(orch.houseTreasury()      == d.admin,                   "DeployMS8: orch.houseTreasury mismatch");
            require(orch.HOUSE_RAKE_BPS()     == HOUSE_RAKE_BPS_DEPLOY,     "DeployMS8: orch.HOUSE_RAKE_BPS mismatch");
            require(orch.ORGANIZER_RAKE_BPS() == ORGANIZER_RAKE_BPS_DEPLOY, "DeployMS8: orch.ORGANIZER_RAKE_BPS mismatch");
            require(orch.isPublicUsdcOnly()   == true,                      "DeployMS8: orch.isPublicUsdcOnly must be true");
            require(orch.publicUsdcAddress()  == ARC_USDC_ADDRESS,          "DeployMS8: orch.publicUsdcAddress mismatch");
        }

        console.log("=== Faz 3 Mainnet Deployment (analyzer + multiplier pasif) ===");
        console.log("TournamentOrchestrator:", d.orchestrator);
        console.log("Admin / houseTreasury :", d.admin);
        console.log("Identity              :", d.identityRegistry);
        console.log("USDC (rake + entry)   :", d.usdc);
        console.log("Validation registry   :", d.validationRegistry);
        console.log("");
        console.log("Active features:");
        console.log("  - Finalize-rake %1 house + %1 organizer (cancellation refunds full)");
        console.log("  - USDC-only enforced at contract level");
        console.log("  - Permissionless start() + cancel() (no admin role)");
        console.log("  - registrationDeadline (max 7d) - anyone cancels underfilled lobby");
        console.log("  - Settlement state (showdown/fold/voided)");
        console.log("  - registerWithAuthorization (EIP-3009 atomic USDC)");
        console.log("");
        console.log("Kaldirildi (Stage-2 2026-06 temizligi, V2'de git history'den):");
        console.log("  - CHIP entry token");
        console.log("");
        console.log("Next steps:");
        console.log("1. .env: POKER_ORCHESTRATOR=", d.orchestrator);
        console.log("2. Tournament: createTournament(token=USDC) -> register USDC -> finalize");
        console.log("3. V2 reaktive: docs/CEREMONY_OUTREACH.md + multi-chain reputation gating tasarimi");
    }
}
