// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TableSystem} from "../src/systems/TableSystem.sol";
import {ProtocolRegistry} from "../src/systems/ProtocolRegistry.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";

/// @title C2RegistryGatedAuthorize — direct regression for the C-2 fix
/// @notice Deep audit 2026-06-29 LOW-1: the C-2 anti-pool-drain gate
///         (`TableSystem.authorizeSystem` only accepts the registry's canonical
///         mutator systems) shipped with ZERO forge coverage — every existing
///         `new TableSystem(...)` passes a zero registry (gate disabled). This
///         file deploys a REAL registry + release and asserts the gate
///         accept/reject/bootstrap/constructor paths so a future edit cannot
///         silently regress the drain control with the suite green.
contract C2RegistryGatedAuthorizeTest is Test {
    ProtocolRegistry registry;
    MockIdentityRegistry identity;

    address constant ADMIN = address(0xAD);        // registry owner (registerRelease)
    address constant CREATOR = address(0xC0FFEE);  // table creator == table admin
    address constant ATTACKER = address(0xEEEE);   // arbitrary EOA the attack uses
    uint64 constant V = 1;
    bytes32 constant TABLE = keccak256("c2-table");

    // the 6 canonical MUTATOR systems isCanonicalSystem accepts
    address constant BET = address(0xACC2);
    address constant DEAL = address(0xACC3);
    address constant DECRYPT = address(0xACC4);
    address constant SHOWDOWN = address(0xACC5);
    address constant INVOKER = address(0xACC6);
    address constant ROUTER = address(0xACC7);
    // registered-but-non-mutator (must STILL be rejected by the gate)
    address constant CARDPOINT = address(0xACC8);
    address constant VERIFIER = address(0xACC9);
    address constant ORCH = address(0xABCD);

    function setUp() public {
        identity = new MockIdentityRegistry();
        registry = new ProtocolRegistry(ADMIN);
    }

    function _registerV1(address tableSys) internal {
        ProtocolRegistry.ProtocolRelease memory r;
        r.version = V;
        r.semver = "0.1.0-c2-test";
        r.rulesetHash = keccak256("rs");
        r.circuitSetHash = keccak256("cs");
        r.verifierSetHash = keccak256("vs");
        r.bytecodeManifestHash = keccak256("bm");
        r.ceremonyTranscriptHash = bytes32(0);
        r.tournamentOrchestrator = ORCH;
        r.tableSystem = tableSys;
        r.betSystem = BET;
        r.dealSystem = DEAL;
        r.decryptSystem = DECRYPT;
        r.showdownSystem = SHOWDOWN;
        r.showdownInvoker = INVOKER;
        r.handFlowRouter = ROUTER;
        r.cardPointLookup = CARDPOINT;
        r.shuffleFirstVerifier = VERIFIER;
        r.shuffleMidVerifier = address(0xACCA);
        r.shuffleLastVerifier = address(0xACCB);
        r.deckCommitVerifier = address(0xACCC);
        r.decryptVerifier = address(0xACCD);
        r.feePolicy = address(0);
        r.rulesetRegistry = address(0);
        r.status = ProtocolRegistry.Status.Active;
        vm.prank(ADMIN);
        registry.registerRelease(r);
    }

    function _gatedTableWithTable() internal returns (TableSystem ts) {
        ts = new TableSystem(address(identity), address(registry), V);
        _registerV1(address(ts));
        vm.prank(CREATOR);
        ts.createTable(TABLE, 6, 10, 20, 200, 1000);
    }

    // T-C2-1 / T-C2-4 — the 6 canonical systems authorize; arbitrary EOA + the
    // registered-but-non-mutator addresses are rejected, and an unauthorized EOA
    // cannot then drive a mutator (NotAuthorized).
    function test_C2_gate_accepts6Canonical_rejectsEOAandNonMutators() public {
        TableSystem ts = _gatedTableWithTable();
        address[6] memory canon = [BET, DEAL, DECRYPT, SHOWDOWN, INVOKER, ROUTER];
        for (uint256 i; i < 6; i++) {
            vm.prank(CREATOR);
            ts.authorizeSystem(TABLE, canon[i]); // must succeed
            assertTrue(ts.isAuthorized(TABLE, canon[i]), "canonical system not authorized");
        }
        // the attack: self-authorize an arbitrary EOA → rejected
        vm.prank(CREATOR);
        vm.expectRevert(TableSystem.SystemNotCanonical.selector);
        ts.authorizeSystem(TABLE, ATTACKER);
        assertTrue(!ts.isAuthorized(TABLE, ATTACKER), "attacker EOA must NOT be authorized");
        // registered but non-mutator (cardPointLookup, a verifier, the orchestrator) → rejected
        vm.prank(CREATOR);
        vm.expectRevert(TableSystem.SystemNotCanonical.selector);
        ts.authorizeSystem(TABLE, CARDPOINT);
        vm.prank(CREATOR);
        vm.expectRevert(TableSystem.SystemNotCanonical.selector);
        ts.authorizeSystem(TABLE, VERIFIER);
        vm.prank(CREATOR);
        vm.expectRevert(TableSystem.SystemNotCanonical.selector);
        ts.authorizeSystem(TABLE, ORCH);
    }

    // T-C2-2 — bootstrap (registry == 0): gate disabled, clone-and-play preserved.
    function test_C2_bootstrap_gateDisabled_allowsArbitrary() public {
        TableSystem ts = new TableSystem(address(identity), address(0), 0);
        vm.prank(CREATOR);
        ts.createTable(TABLE, 6, 10, 20, 200, 1000);
        vm.prank(CREATOR);
        ts.authorizeSystem(TABLE, ATTACKER); // succeeds — gate off in local/testnet bootstrap
        assertTrue(ts.isAuthorized(TABLE, ATTACKER));
    }

    // T-C2-3 — constructor invariant: a wired registry must carry a real version.
    function test_C2_constructor_registryWithZeroVersion_reverts() public {
        vm.expectRevert(TableSystem.InvalidRegistryBinding.selector);
        new TableSystem(address(identity), address(registry), 0);
        // registry == 0 → version is ignored, no revert
        new TableSystem(address(identity), address(0), 5);
    }

    // T-C2-5 — fail-closed when the bound version is not (yet) registered.
    function test_C2_unregisteredVersion_failsClosed() public {
        TableSystem ts = new TableSystem(address(identity), address(registry), V);
        // NO _registerV1 — version V has no release yet.
        vm.prank(CREATOR);
        ts.createTable(TABLE, 6, 10, 20, 200, 1000);
        vm.prank(CREATOR);
        vm.expectRevert(TableSystem.SystemNotCanonical.selector);
        ts.authorizeSystem(TABLE, BET); // even a canonical addr is rejected pre-registration
    }

    // T-C2-6 — isCanonicalSystem view unit.
    function test_C2_isCanonicalSystem_view() public {
        _registerV1(address(0xDEAD));
        assertTrue(registry.isCanonicalSystem(V, BET));
        assertTrue(registry.isCanonicalSystem(V, ROUTER));
        assertTrue(!registry.isCanonicalSystem(V, CARDPOINT)); // non-mutator
        assertTrue(!registry.isCanonicalSystem(V, ORCH));      // orchestrator excluded
        assertTrue(!registry.isCanonicalSystem(V, address(0))); // zero
        assertTrue(!registry.isCanonicalSystem(99, BET));      // unregistered version
    }
}
