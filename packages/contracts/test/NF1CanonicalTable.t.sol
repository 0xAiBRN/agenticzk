// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {ProtocolRegistry} from "../src/systems/ProtocolRegistry.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MinimalTableSystemStub} from "./helpers/MinimalTableSystemStub.sol";

/// @title NF1CanonicalTableTest — NF-1 (HIGH, hard audit 2026-06-03)
/// @notice Proves bindTable enforces the registry's CANONICAL tableSystem
///         on-chain, so a malicious tournament creator can no longer bind a
///         FAKE TableSystem and drain escrow via finalizeFromCallback.
///
///         The attack the guard closes:
///           1. Attacker deploys a fake TableSystem that merely implements
///              acceptTournamentBinding (so bindTable's reverse-bind passes).
///           2. Attacker creates a tournament and binds the fake table BEFORE
///              anyone registers (passing the t.registered==0 ordering guard).
///           3. Players register, depositing entry fees into orchestrator escrow.
///           4. The fake table calls finalizeFromCallback with an attacker-chosen
///              ranking and the prize pool is paid to the attacker.
///         The reverse-bind + ordering guard are NOT sufficient (a fake table
///         trivially accepts the bind). When a registry is wired, the bound table
///         MUST equal registry.canonicalTableSystem(protocolVersion).
///
/// @dev    Mirrors ProtocolRegistryGate.t.sol setup style (real orchestrator +
///         ProtocolRegistry + Mock identity/token) and adds two table stubs: the
///         canonical one (registered in the release) and a fake one (not
///         registered). The registry==address(0) bootstrap path that every other
///         bindTable test relies on is also asserted to stay open (backward-compat).
contract NF1CanonicalTableTest is Test {
    MockIdentityRegistry internal identity;
    MockERC20 internal token;
    ProtocolRegistry internal registry;
    MinimalTableSystemStub internal canonicalTable;
    MinimalTableSystemStub internal fakeTable;

    address constant ADMIN = address(0xAD);
    address constant CREATOR = address(0xC0FFEE);

    bytes32 constant TID = keccak256("nf1-tournament");
    bytes32 constant TABLE_ID = keccak256("nf1-table");
    uint256 constant ENTRY = 1_000_000;
    uint64 constant V1 = 1;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token = new MockERC20();
        registry = new ProtocolRegistry(ADMIN);
        canonicalTable = new MinimalTableSystemStub();
        fakeTable = new MinimalTableSystemStub();
    }

    // --------------------------------------------------------------- helpers

    function _newOrchestrator(address registry_, uint64 version_)
        internal
        returns (TournamentOrchestrator)
    {
        return new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            registry_, version_, false, address(0)
        );
    }

    function _bps2() internal pure returns (uint16[] memory bps) {
        bps = new uint16[](2);
        bps[0] = 7000; bps[1] = 3000;
    }

    function _rep2() internal pure returns (int64[] memory rep) {
        rep = new int64[](2);
        rep[0] = 30; rep[1] = 10;
    }

    /// @dev Register an Active release at V1 whose canonical orchestrator is
    ///      `orch` (so createTournament's HIGH-1 gate passes) and whose canonical
    ///      tableSystem is `tableSys` (so NF-1's bindTable gate compares against
    ///      it). All other 12 mandatory addresses are dummy non-zero placeholders.
    function _registerRelease(address orch, address tableSys) internal {
        ProtocolRegistry.ProtocolRelease memory r;
        r.version = V1;
        r.semver = "0.1.0-testnet-nf1";
        r.registeredAt = 0;
        r.rulesetHash = keccak256("ruleset-nf1");
        r.circuitSetHash = keccak256("circuit-nf1");
        r.verifierSetHash = keccak256("verifier-nf1");
        r.bytecodeManifestHash = keccak256("bytecode-nf1");
        r.ceremonyTranscriptHash = bytes32(0);
        r.tournamentOrchestrator = orch;
        r.tableSystem = tableSys;
        r.betSystem = address(0xACC2);
        r.dealSystem = address(0xACC3);
        r.decryptSystem = address(0xACC4);
        r.showdownSystem = address(0xACC5);
        r.showdownInvoker = address(0xACC6);
        r.handFlowRouter = address(0xACC7);
        r.cardPointLookup = address(0xACC8);
        r.shuffleFirstVerifier = address(0xACC9);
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

    function _createTournament(TournamentOrchestrator orch) internal {
        vm.prank(CREATOR);
        orch.createTournament(
            TID, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );
    }

    // ----------------------------------------------------------------- TESTS

    /// @dev View sanity: canonicalTableSystem returns the registered table for a
    ///      known version and address(0) for an unregistered one.
    function test_NF1_canonicalTableSystemView() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerRelease(address(orch), address(canonicalTable));

        assertEq(
            registry.canonicalTableSystem(V1),
            address(canonicalTable),
            "registered version returns its canonical table"
        );
        assertEq(
            registry.canonicalTableSystem(99),
            address(0),
            "unregistered version returns address(0)"
        );
    }

    /// @dev POSITIVE control: binding the registry's canonical tableSystem
    ///      succeeds and records the binding.
    function test_NF1_canonicalTable_bindSucceeds() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerRelease(address(orch), address(canonicalTable));
        _createTournament(orch);

        vm.prank(CREATOR);
        orch.bindTable(TID, address(canonicalTable), TABLE_ID);

        assertEq(
            orch.tableSystemOf(TID),
            address(canonicalTable),
            "canonical table bound"
        );
    }

    /// @dev CORE PoC: a FAKE table (a contract that DOES accept the reverse-bind,
    ///      so the only thing stopping it is NF-1) is rejected with
    ///      TableSystemNotCanonical. Without the fix this bind would succeed and
    ///      the fake table could later drain escrow via finalizeFromCallback.
    function test_NF1_fakeTable_bindReverts() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerRelease(address(orch), address(canonicalTable));
        _createTournament(orch);

        // sanity: the fake table is NOT the canonical one
        assertTrue(
            address(fakeTable) != registry.canonicalTableSystem(V1),
            "fake table is not canonical"
        );

        vm.prank(CREATOR);
        vm.expectRevert(TournamentOrchestrator.TableSystemNotCanonical.selector);
        orch.bindTable(TID, address(fakeTable), TABLE_ID);

        // nothing was bound — the guard fires before any state write
        assertEq(orch.tableSystemOf(TID), address(0), "no table bound after revert");
    }

    /// @dev BACKWARD-COMPAT: an orchestrator with registry==address(0) (the
    ///      bootstrap/MVT/local path every other bindTable test relies on) accepts
    ///      ANY table — the NF-1 guard short-circuits exactly like the
    ///      createTournament gate.
    function test_NF1_zeroRegistry_acceptsAnyTable() public {
        TournamentOrchestrator orch = _newOrchestrator(address(0), 0);
        _createTournament(orch);

        vm.prank(CREATOR);
        orch.bindTable(TID, address(fakeTable), TABLE_ID);

        assertEq(
            orch.tableSystemOf(TID),
            address(fakeTable),
            "any table binds when registry is unbound (bootstrap bypass)"
        );
    }
}
