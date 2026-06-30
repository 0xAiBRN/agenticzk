// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProtocolRegistry} from "../src/systems/ProtocolRegistry.sol";

/// @title ProtocolRegistryTest
/// @notice Codex versioning rapor (2026-05-28) P0 invariant'larını sabitler:
///           1. Yalnız admin register/setStatus yapabilir
///           2. Versiyonlar monotonik artar, history immutable
///           3. Status geçişleri tek yönlü (Active→Deprecated→ClaimsOnly→Frozen)
///           4. `getActiveRelease` sadece status==Active iken döner
///           5. `areClaimsAllowed` Frozen DIŞINDA hep true (escrow safety rail)
///           6. Admin 2-step transfer (yanlış adrese kilitleme korunur)
contract ProtocolRegistryTest is Test {
    ProtocolRegistry internal registry;

    address internal admin    = makeAddr("admin");
    address internal alice    = makeAddr("alice");      // future admin
    address internal attacker = makeAddr("attacker");

    function setUp() public {
        registry = new ProtocolRegistry(admin);
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    function _validRelease(uint64 ver, string memory semver)
        internal
        pure
        returns (ProtocolRegistry.ProtocolRelease memory r)
    {
        r.version                   = ver;
        r.semver                    = semver;
        r.registeredAt              = 0; // contract sets
        r.rulesetHash               = keccak256(bytes(string.concat("ruleset-", semver)));
        r.circuitSetHash            = keccak256(bytes(string.concat("circuit-", semver)));
        r.verifierSetHash           = keccak256(bytes(string.concat("verifier-", semver)));
        r.bytecodeManifestHash      = keccak256(bytes(string.concat("bytecode-", semver)));
        r.ceremonyTranscriptHash    = bytes32(0); // testnet solo
        r.tournamentOrchestrator    = address(0xACC0);
        r.tableSystem               = address(0xACC1);
        r.betSystem                 = address(0xACC2);
        r.dealSystem                = address(0xACC3);
        r.decryptSystem             = address(0xACC4);
        r.showdownSystem            = address(0xACC5);
        r.showdownInvoker           = address(0xACC6);
        r.handFlowRouter            = address(0xACC7);
        r.cardPointLookup           = address(0xACC8);
        r.shuffleFirstVerifier      = address(0xACC9);
        r.shuffleMidVerifier        = address(0xACCA);
        r.shuffleLastVerifier       = address(0xACCB);
        r.deckCommitVerifier        = address(0xACCC);
        r.decryptVerifier           = address(0xACCD);
        r.feePolicy                 = address(0);     // opsiyonel
        r.rulesetRegistry           = address(0);     // opsiyonel
        r.status                    = ProtocolRegistry.Status.Active; // contract overrides
    }

    // -----------------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------------

    function test_constructor_admin_set() public view {
        assertEq(registry.admin(), admin);
        assertEq(registry.latestVersion(), 0);
    }

    function test_constructor_zeroAdmin_reverts() public {
        vm.expectRevert(ProtocolRegistry.InvalidAddress.selector);
        new ProtocolRegistry(address(0));
    }

    // -----------------------------------------------------------------------
    // registerRelease
    // -----------------------------------------------------------------------

    function test_registerRelease_firstRelease_setsActive() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        vm.prank(admin);
        registry.registerRelease(rel);

        ProtocolRegistry.ProtocolRelease memory stored = registry.getRelease(1);
        assertEq(stored.version, 1);
        assertEq(stored.semver, "0.1.0");
        assertEq(uint8(stored.status), uint8(ProtocolRegistry.Status.Active));
        assertEq(registry.latestVersion(), 1);
        assertEq(registry.versionCount(), 1);
    }

    function test_registerRelease_nonAdmin_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        vm.prank(attacker);
        vm.expectRevert(ProtocolRegistry.NotAdmin.selector);
        registry.registerRelease(rel);
    }

    function test_registerRelease_zeroAddressField_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        rel.tableSystem = address(0);
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidAddress.selector);
        registry.registerRelease(rel);
    }

    function test_registerRelease_nonMonotonic_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel1 = _validRelease(5, "0.5.0");
        vm.prank(admin);
        registry.registerRelease(rel1);

        ProtocolRegistry.ProtocolRelease memory rel2 = _validRelease(3, "0.3.0"); // backwards
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidVersion.selector);
        registry.registerRelease(rel2);
    }

    function test_registerRelease_sameVersion_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        vm.prank(admin);
        registry.registerRelease(rel);

        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidVersion.selector);
        registry.registerRelease(rel); // same version
    }

    function test_registerRelease_autoDeprecatesPreviousActive() public {
        ProtocolRegistry.ProtocolRelease memory rel1 = _validRelease(1, "0.1.0");
        vm.prank(admin);
        registry.registerRelease(rel1);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.Active));

        ProtocolRegistry.ProtocolRelease memory rel2 = _validRelease(2, "0.2.0");
        vm.prank(admin);
        registry.registerRelease(rel2);

        // v1 otomatik Deprecated, v2 yeni Active.
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.Deprecated));
        assertEq(uint8(registry.getRelease(2).status), uint8(ProtocolRegistry.Status.Active));
        assertEq(registry.latestVersion(), 2);
    }

    function test_registerRelease_optionalModulesCanBeZero() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        // feePolicy ve rulesetRegistry zaten 0 (helper'da). Geçmeli.
        vm.prank(admin);
        registry.registerRelease(rel);
        assertEq(registry.getRelease(1).feePolicy, address(0));
        assertEq(registry.getRelease(1).rulesetRegistry, address(0));
    }

    // -----------------------------------------------------------------------
    // setStatus — valid transitions
    // -----------------------------------------------------------------------

    function test_setStatus_activeToDeprecated_ok() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.Deprecated);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.Deprecated));
    }

    function test_setStatus_activeToClaimsOnly_ok() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.ClaimsOnly);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.ClaimsOnly));
    }

    function test_setStatus_activeToFrozen_ok() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.Frozen);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.Frozen));
    }

    function test_setStatus_deprecatedToClaimsOnly_ok() public {
        _register(1, "0.1.0");
        _register(2, "0.2.0"); // v1 auto-deprecated
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.ClaimsOnly);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.ClaimsOnly));
    }

    function test_setStatus_claimsOnlyToFrozen_ok() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.ClaimsOnly);
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.Frozen);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.Frozen));
    }

    // -----------------------------------------------------------------------
    // setStatus — invalid transitions (regression: tek yönlü disiplin)
    // -----------------------------------------------------------------------

    function test_setStatus_frozenToActive_reverts() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.Frozen);

        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidStatusTransition.selector);
        registry.setStatus(1, ProtocolRegistry.Status.Active);
    }

    function test_setStatus_claimsOnlyToActive_reverts() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.ClaimsOnly);

        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidStatusTransition.selector);
        registry.setStatus(1, ProtocolRegistry.Status.Active);
    }

    function test_setStatus_deprecatedToActive_reverts() public {
        _register(1, "0.1.0");
        _register(2, "0.2.0"); // v1 auto-deprecated

        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidStatusTransition.selector);
        registry.setStatus(1, ProtocolRegistry.Status.Active);
    }

    function test_setStatus_unknownVersion_reverts() public {
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.UnknownVersion.selector);
        registry.setStatus(99, ProtocolRegistry.Status.Deprecated);
    }

    function test_setStatus_nonAdmin_reverts() public {
        _register(1, "0.1.0");
        vm.prank(attacker);
        vm.expectRevert(ProtocolRegistry.NotAdmin.selector);
        registry.setStatus(1, ProtocolRegistry.Status.Deprecated);
    }

    // -----------------------------------------------------------------------
    // disableNewGames — Codex P0 helper
    // -----------------------------------------------------------------------

    function test_disableNewGames_movesActiveToClaimsOnly() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.disableNewGames(1);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.ClaimsOnly));
    }

    function test_disableNewGames_movesDeprecatedToClaimsOnly() public {
        _register(1, "0.1.0");
        _register(2, "0.2.0"); // v1 auto-deprecated
        vm.prank(admin);
        registry.disableNewGames(1);
        assertEq(uint8(registry.getRelease(1).status), uint8(ProtocolRegistry.Status.ClaimsOnly));
    }

    function test_disableNewGames_alreadyClaimsOnly_reverts() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.disableNewGames(1);
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidStatusTransition.selector);
        registry.disableNewGames(1);
    }

    // -----------------------------------------------------------------------
    // Admin transfer — 2-step (Ownable2Step pattern)
    // -----------------------------------------------------------------------

    function test_transferAdmin_pendingSetButAdminUnchanged() public {
        vm.prank(admin);
        registry.transferAdmin(alice);
        assertEq(registry.admin(), admin, "admin unchanged until accept");
        assertEq(registry.pendingAdmin(), alice);
    }

    function test_acceptAdmin_completesTransfer() public {
        vm.prank(admin);
        registry.transferAdmin(alice);

        vm.prank(alice);
        registry.acceptAdmin();

        assertEq(registry.admin(), alice);
        assertEq(registry.pendingAdmin(), address(0));
    }

    function test_acceptAdmin_byNonPending_reverts() public {
        vm.prank(admin);
        registry.transferAdmin(alice);

        vm.prank(attacker);
        vm.expectRevert(ProtocolRegistry.NotPendingAdmin.selector);
        registry.acceptAdmin();
    }

    function test_transferAdmin_zero_reverts() public {
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.InvalidAddress.selector);
        registry.transferAdmin(address(0));
    }

    function test_transferAdmin_nonAdmin_reverts() public {
        vm.prank(attacker);
        vm.expectRevert(ProtocolRegistry.NotAdmin.selector);
        registry.transferAdmin(alice);
    }

    function test_transferAdmin_oldAdminLosesPower_afterAccept() public {
        vm.prank(admin);
        registry.transferAdmin(alice);
        vm.prank(alice);
        registry.acceptAdmin();

        // Old admin can no longer register
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.NotAdmin.selector);
        registry.registerRelease(rel);

        // New admin can.
        vm.prank(alice);
        registry.registerRelease(rel);
        assertEq(registry.latestVersion(), 1);
    }

    // -----------------------------------------------------------------------
    // Views — agent boot + orchestrator gate semantics
    // -----------------------------------------------------------------------

    function test_getActiveRelease_noRegistration_reverts() public {
        vm.expectRevert(ProtocolRegistry.NoActiveRelease.selector);
        registry.getActiveRelease();
    }

    function test_getActiveRelease_returnsLatestActive() public {
        _register(1, "0.1.0");
        ProtocolRegistry.ProtocolRelease memory r = registry.getActiveRelease();
        assertEq(r.version, 1);
    }

    function test_getActiveRelease_latestDeprecated_reverts() public {
        _register(1, "0.1.0");
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.Deprecated);
        vm.expectRevert(ProtocolRegistry.NoActiveRelease.selector);
        registry.getActiveRelease();
    }

    function test_isReadyForNewGames_true_onlyForActive() public {
        _register(1, "0.1.0");
        assertTrue(registry.isReadyForNewGames(1));

        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.ClaimsOnly);
        assertFalse(registry.isReadyForNewGames(1));
    }

    function test_areClaimsAllowed_trueExceptFrozen() public {
        _register(1, "0.1.0");
        // Active
        assertTrue(registry.areClaimsAllowed(1));
        // Deprecated
        _register(2, "0.2.0");
        assertTrue(registry.areClaimsAllowed(1));
        // ClaimsOnly
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.ClaimsOnly);
        assertTrue(registry.areClaimsAllowed(1));
        // Frozen
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.Frozen);
        assertFalse(registry.areClaimsAllowed(1));
    }

    function test_allVersions_iteration() public {
        _register(1, "0.1.0");
        _register(5, "0.5.0");
        _register(7, "0.7.0");

        uint64[] memory vs = registry.allVersions();
        assertEq(vs.length, 3);
        assertEq(vs[0], 1);
        assertEq(vs[1], 5);
        assertEq(vs[2], 7);
    }

    // -----------------------------------------------------------------------
    // HC#11 placeholder-hash guard (audit-2026-05-30) — registerRelease rejects
    // a release whose mandatory integrity hashes are bytes32(0) ("kagit ustunde
    // versiyonlama" YASAK). ceremonyTranscriptHash==0 stays legitimate (solo
    // testnet single-party setup).
    // -----------------------------------------------------------------------

    function test_registerRelease_zeroRulesetHash_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        rel.rulesetHash = bytes32(0);
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.PlaceholderHash.selector);
        registry.registerRelease(rel);
    }

    function test_registerRelease_zeroCircuitSetHash_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        rel.circuitSetHash = bytes32(0);
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.PlaceholderHash.selector);
        registry.registerRelease(rel);
    }

    function test_registerRelease_zeroVerifierSetHash_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        rel.verifierSetHash = bytes32(0);
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.PlaceholderHash.selector);
        registry.registerRelease(rel);
    }

    function test_registerRelease_zeroBytecodeManifestHash_reverts() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        rel.bytecodeManifestHash = bytes32(0);
        vm.prank(admin);
        vm.expectRevert(ProtocolRegistry.PlaceholderHash.selector);
        registry.registerRelease(rel);
    }

    // ceremonyTranscriptHash == 0 is ALLOWED (solo testnet — no multi-party
    // ceremony yet; the bound single-party setup is committed by circuitSetHash).
    function test_registerRelease_zeroCeremonyHash_allowed() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        rel.ceremonyTranscriptHash = bytes32(0); // already 0 in helper; explicit
        vm.prank(admin);
        registry.registerRelease(rel); // must NOT revert
        assertEq(registry.latestVersion(), 1);
    }

    // -----------------------------------------------------------------------
    // HIGH-1 — isReadyForNewGamesFor orchestrator-bind semantics
    // -----------------------------------------------------------------------

    function test_isReadyForNewGamesFor_trueOnlyForBoundOrchestrator() public {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(1, "0.1.0");
        rel.tournamentOrchestrator = address(0xBEEF);
        vm.prank(admin);
        registry.registerRelease(rel);

        assertTrue(registry.isReadyForNewGamesFor(1, address(0xBEEF)), "bound orch ready");
        assertFalse(registry.isReadyForNewGamesFor(1, address(0xDEAD)), "wrong orch not ready");
        assertFalse(registry.isReadyForNewGamesFor(99, address(0xBEEF)), "unknown version not ready");

        // killed version -> false even for the right orchestrator
        vm.prank(admin);
        registry.setStatus(1, ProtocolRegistry.Status.ClaimsOnly);
        assertFalse(
            registry.isReadyForNewGamesFor(1, address(0xBEEF)),
            "killed version not ready even for bound orch"
        );
    }

    // -----------------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------------

    function _register(uint64 ver, string memory semver) internal {
        ProtocolRegistry.ProtocolRelease memory rel = _validRelease(ver, semver);
        vm.prank(admin);
        registry.registerRelease(rel);
    }
}
