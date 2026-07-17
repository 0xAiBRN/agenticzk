// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {ProtocolRegistry} from "../src/systems/ProtocolRegistry.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";

/// @title ProtocolRegistryGateTest — DESIGN 4 (HC#11 versioning gate)
/// @notice Proves the `createTournament` versioning gate is a REAL escrow-safety
///         rail, not a write-only audit log (HC#11 "registry gerçek bir kapı
///         olsun" + audit-2026-05-30 D4):
///           1. Gate OPEN  — orchestrator bound to `protocolRegistry==address(0)`
///              bypasses the gate entirely (bootstrap / local / MVT path that
///              every other test relies on). createTournament succeeds.
///           2. Gate ENFORCED — orchestrator bound to a real registry + an
///              Active release at version V lets createTournament succeed.
///           3. Kill-switch — `disableNewGames(V)` flips the release to
///              ClaimsOnly so `isReadyForNewGames(V)` returns false and
///              createTournament reverts `NewGamesDisabled`. A FRESH version V2
///              registered Active re-opens new escrow on an orchestrator bound to
///              V2 (the lifecycle is one-directional: V can never go back to
///              Active, so re-enabling means a new versioned release — proving the
///              switch is real, not a no-op).
///           4. Wrong version — orchestrator bound to version V but the registry
///              has NO Active release at V reverts `NewGamesDisabled`.
///
/// @dev    Mirrors CodexMainnetReadiness20260526.t.sol setUp style (real
///         TournamentOrchestrator + MockIdentityRegistry + MockERC20) and the
///         `_validRelease` helper shape from ProtocolRegistry.t.sol. The
///         registry's release lifecycle (registerRelease → Active,
///         disableNewGames → ClaimsOnly, ClaimsOnly→Active INVALID) is read
///         directly from ProtocolRegistry.sol before asserting. Tournament
///         creation success is verified via the orchestrator's `creatorOf` view.
contract ProtocolRegistryGateTest is Test {
    MockIdentityRegistry internal identity;
    MockERC20 internal token;
    ProtocolRegistry internal registry;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);

    bytes32 constant TID_1 = keccak256("gate-tournament-1");
    bytes32 constant TID_2 = keccak256("gate-tournament-2");
    bytes32 constant TID_3 = keccak256("gate-tournament-3");
    uint256 constant ENTRY = 1_000_000;

    uint64 constant V1 = 1;
    uint64 constant V2 = 2;

    function setUp() public {
        identity = new MockIdentityRegistry();
        token    = new MockERC20();
        registry = new ProtocolRegistry(ADMIN);
        // No players are registered/seated: the gate sits at the top of
        // createTournament (before any escrow / token pull), so these tests
        // exercise the gate purely on creation. ALICE is kept only as a stable
        // named address for parity with sibling fixtures.
    }

    // ----------------------------------------------------------------- helpers

    /// @dev Construct an orchestrator with the post-analyzer-removal 9-arg
    ///      signature. The trailing (registry_, version_) is the HC#11 binding;
    ///      passing (address(0), 0) is the bootstrap/local bypass (gate disabled).
    function _newOrchestrator(address registry_, uint64 version_)
        internal
        returns (TournamentOrchestrator)
    {
        return new TournamentOrchestrator(
            address(identity), address(0),
            address(0), 0, 0, false, address(0),
            registry_, version_,
            false, address(0)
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

    /// @dev Create a standard 2-slot tournament through `orch`. Reverts bubble
    ///      up to the caller so the gate-revert assertions can wrap a direct
    ///      call. The gate check sits BEFORE any storage write, so a reverted
    ///      create leaves no partial state.
    function _create(TournamentOrchestrator orch, bytes32 tid) internal {
        vm.prank(ADMIN);
        orch.createTournament(
            tid, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );
    }

    /// @dev Minimal-but-valid release with all 14 mandatory addresses non-zero
    ///      (registerRelease reverts InvalidAddress otherwise). Mirrors the
    ///      `_validRelease` helper in ProtocolRegistry.t.sol. registeredAt/status
    ///      are overwritten by the contract on register.
    function _validRelease(uint64 ver, string memory semver)
        internal
        pure
        returns (ProtocolRegistry.ProtocolRelease memory r)
    {
        r.version                = ver;
        r.semver                 = semver;
        r.registeredAt           = 0;
        r.rulesetHash            = keccak256(bytes(string.concat("ruleset-", semver)));
        r.circuitSetHash         = keccak256(bytes(string.concat("circuit-", semver)));
        r.verifierSetHash        = keccak256(bytes(string.concat("verifier-", semver)));
        r.bytecodeManifestHash   = keccak256(bytes(string.concat("bytecode-", semver)));
        r.ceremonyTranscriptHash = bytes32(0);
        r.tournamentOrchestrator = address(0xACC0);
        r.tableSystem            = address(0xACC1);
        r.betSystem              = address(0xACC2);
        r.dealSystem             = address(0xACC3);
        r.decryptSystem          = address(0xACC4);
        r.showdownSystem         = address(0xACC5);
        r.showdownInvoker        = address(0xACC6);
        r.handFlowRouter         = address(0xACC7);
        r.cardPointLookup        = address(0xACC8);
        r.shuffleFirstVerifier   = address(0xACC9);
        r.shuffleMidVerifier     = address(0xACCA);
        r.shuffleLastVerifier    = address(0xACCB);
        r.deckCommitVerifier     = address(0xACCC);
        r.decryptVerifier        = address(0xACCD);
        r.feePolicy              = address(0);
        r.rulesetRegistry        = address(0);
        r.status                 = ProtocolRegistry.Status.Active;
    }

    function _registerActive(uint64 ver, string memory semver) internal {
        vm.prank(ADMIN);
        registry.registerRelease(_validRelease(ver, semver));
    }

    /// @dev Bind the registered release's canonical orchestrator to the REAL
    ///      deployed orchestrator address (HIGH-1). The post-fix gate calls
    ///      `isReadyForNewGamesFor(version, address(this))`, so the registered
    ///      `tournamentOrchestrator` field MUST equal the orchestrator that
    ///      runs createTournament — deploy-before-register ordering.
    function _validReleaseFor(uint64 ver, string memory semver, address orch)
        internal
        pure
        returns (ProtocolRegistry.ProtocolRelease memory r)
    {
        r = _validRelease(ver, semver);
        r.tournamentOrchestrator = orch;
    }

    function _registerActiveFor(uint64 ver, string memory semver, address orch) internal {
        vm.prank(ADMIN);
        registry.registerRelease(_validReleaseFor(ver, semver, orch));
    }

    // ------------------------------------------------------------------- TESTS

    // 1) Gate OPEN — registry==address(0) is the bootstrap/local bypass that
    //    every other test in the suite relies on. No registry read happens.
    function test_gateOpen_zeroRegistry_createTournamentSucceeds() public {
        TournamentOrchestrator orch = _newOrchestrator(address(0), 0);

        // sanity: the binding is the disabled-gate sentinel
        assertEq(address(orch.protocolRegistry()), address(0), "registry must be unbound");
        assertEq(orch.protocolVersion(), 0, "version must be 0 when unbound");

        _create(orch, TID_1);

        // tournament was actually created (creator recorded) — gate did not block
        assertEq(orch.creatorOf(TID_1), ADMIN, "tournament created under open gate");
    }

    // 2) Gate ENFORCED, release Active — bound orchestrator + Active release at V
    //    lets createTournament through (isReadyForNewGames(V) == true).
    function test_gateEnforced_activeRelease_createTournamentSucceeds() public {
        // Deploy-before-register: the gate now binds orchestrator identity
        // (HIGH-1), so the registered release's canonical orchestrator MUST be
        // the real deployed orch.
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orch));
        assertTrue(registry.isReadyForNewGames(V1), "V1 must be Active/ready");
        assertTrue(
            registry.isReadyForNewGamesFor(V1, address(orch)),
            "orch is the canonical orchestrator for V1"
        );

        assertEq(address(orch.protocolRegistry()), address(registry), "registry bound");
        assertEq(orch.protocolVersion(), V1, "version bound to V1");

        _create(orch, TID_1);

        assertEq(orch.creatorOf(TID_1), ADMIN, "tournament created while release Active");
    }

    // 3) Kill-switch is a REAL escrow rail. disableNewGames(V1) -> ClaimsOnly ->
    //    isReadyForNewGames(V1) false -> createTournament reverts. Re-enabling is
    //    a NEW versioned Active release (ClaimsOnly->Active is INVALID by the
    //    registry lifecycle), and an orchestrator bound to V2 can open escrow
    //    again — proving disableNewGames actually closes the door, not a no-op.
    function test_killSwitch_disableNewGames_blocksThenNewVersionReopens() public {
        // Deploy-before-register so the canonical orchestrator bound to V1 is
        // the real orchV1 (HIGH-1 orchestrator-identity bind).
        TournamentOrchestrator orchV1 = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orchV1));

        // door open first
        assertTrue(registry.isReadyForNewGames(V1), "V1 ready before kill");
        _create(orchV1, TID_1);
        assertEq(orchV1.creatorOf(TID_1), ADMIN, "create succeeds before kill");

        // flip the kill switch — Active -> ClaimsOnly
        vm.prank(ADMIN);
        registry.disableNewGames(V1);
        assertFalse(registry.isReadyForNewGames(V1), "V1 no longer ready after kill");

        // SAME orchestrator (bound to V1) can no longer open new escrow. Use a
        // fresh tournamentId so the only possible revert is the gate, not
        // TournamentExists from the create above.
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orchV1.createTournament(
            TID_2, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );

        // re-enable == register a FRESH Active version (lifecycle is one-way;
        // ClaimsOnly -> Active reverts InvalidStatusTransition, so the only
        // honest re-open is a new release). An orchestrator bound to V2 works.
        TournamentOrchestrator orchV2 = _newOrchestrator(address(registry), V2);
        _registerActiveFor(V2, "0.2.0-testnet", address(orchV2));
        assertTrue(registry.isReadyForNewGames(V2), "V2 ready after fresh register");

        _create(orchV2, TID_3);
        assertEq(orchV2.creatorOf(TID_3), ADMIN, "new escrow re-opened on fresh Active version");

        // and the OLD version stays closed — the kill is durable, not reset by
        // registering a newer release.
        assertFalse(registry.isReadyForNewGames(V1), "V1 stays closed after V2 register");
    }

    // 4) Wrong version — orchestrator bound to V1 but the registry has NO release
    //    at V1 (only an Active release at V2 exists). HARDENED behavior: even
    //    though Status.Active is the enum default (0), isReadyForNewGames now
    //    requires existence first (`_releases[version].version != 0`), so an
    //    UNREGISTERED version reads as NOT ready and the gate BLOCKS. This is the
    //    fix for the silent-gate-disable footgun: a mis-bound / off-by-one
    //    protocolVersion can no longer slip past createTournament. (Previously the
    //    unwritten slot's default Active(0) made the gate read true — that
    //    dangerous default is now a regression guard.)
    function test_wrongVersion_unregisteredBoundVersion_blocks() public {
        // Only V2 is registered Active; the orchestrator is bound to V1, which is
        // an UNKNOWN version (never registered).
        _registerActive(V2, "0.2.0-testnet");

        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);

        // Existence-before-status: unregistered V1 -> version==0 -> NOT ready.
        bool ready = registry.isReadyForNewGames(V1);
        assertFalse(ready, "unregistered version is NOT ready (existence-before-status)");
        assertFalse(
            registry.isReadyForNewGamesFor(V1, address(orch)),
            "unregistered version is NOT ready for any orchestrator"
        );

        // Consequently createTournament bound to the unknown V1 reverts.
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orch.createTournament(
            TID_1, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );
    }

    // 4b) Wrong version, BLOCKING case — bind to a version that WAS registered
    //     then killed (V1 -> ClaimsOnly), while a newer V2 is Active. The
    //     orchestrator bound to the killed V1 is blocked even though V2 is live.
    //     This is the production "stale binding" rail: an old deploy bound to a
    //     retired version cannot open escrow once that version is closed.
    function test_wrongVersion_boundToKilledVersionWhileNewerActive_reverts() public {
        // Deploy-before-register so the killed V1's canonical orchestrator is the
        // real orch — the revert is then driven SOLELY by the ClaimsOnly status,
        // not an orchestrator-identity mismatch (single-cause honesty).
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orch));
        vm.prank(ADMIN);
        registry.disableNewGames(V1);              // V1 -> ClaimsOnly
        TournamentOrchestrator orchV2 = _newOrchestrator(address(registry), V2);
        _registerActiveFor(V2, "0.2.0-testnet", address(orchV2));  // V2 Active

        assertFalse(registry.isReadyForNewGames(V1), "V1 killed");
        assertTrue(registry.isReadyForNewGames(V2), "V2 active");

        // orchestrator bound to the killed V1 is blocked despite V2 being live
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orch.createTournament(
            TID_1, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );
    }

    // ----------------------------------------------------- v4 register kill-switch
    // (v4 audit 2026-06-11, Sahip kararı) — the kill-switch must ALSO stop NEW MONEY
    // entering an EXISTING tournament (register / registerWithAuthorization), not
    // only createTournament. The gate sits right after the phase check (before
    // table-bind / agent / deposit checks), so these need no table/deposit fixture.

    // 5) register() into an existing tournament is refused once the switch is flipped.
    function test_killSwitch_blocksRegister_existingTournament() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orch));
        _create(orch, TID_1);                       // gate open → tournament created
        vm.prank(ADMIN);
        registry.disableNewGames(V1);               // kill-switch → V1 ClaimsOnly
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orch.register(TID_1, 1);                     // new money refused
    }

    // 6) Same gate on the PRODUCTION EIP-3009 money-in path — must not be a bypass of
    //    (5). The gate fires before any token interaction, so dummy sig args are fine.
    function test_killSwitch_blocksRegisterWithAuthorization_existingTournament() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orch));
        _create(orch, TID_1);
        vm.prank(ADMIN);
        registry.disableNewGames(V1);
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orch.registerWithAuthorization(TID_1, 1, ENTRY, 0, 0, bytes32(0), 0, bytes32(0), bytes32(0));
    }

    // 7) Not over-blocking — while the release is Active, register() must get PAST the
    //    kill-switch gate and revert on the NEXT check (TableSystemNotBound), proving
    //    the gate engages only on a real kill, not on every register.
    function test_killSwitch_registerPassesGateWhenActive() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orch));
        _create(orch, TID_1);                       // Active, no table bound
        vm.expectRevert(TournamentOrchestrator.TableSystemNotBound.selector);
        orch.register(TID_1, 1);                     // past the gate → next check fires
    }

    // 8) Bootstrap bypass — a zero-registry orchestrator (local/MVT) skips the gate
    //    on register() too (no registry read), so the wider suite is unaffected.
    function test_killSwitch_zeroRegistry_registerSkipsGate() public {
        TournamentOrchestrator orch = _newOrchestrator(address(0), 0);
        _create(orch, TID_1);
        // No registry → gate disabled → register() falls through to the next check.
        vm.expectRevert(TournamentOrchestrator.TableSystemNotBound.selector);
        orch.register(TID_1, 1);
    }

    // ----------------------------------------------------- HIGH-1 / D5-D regression
    // (Codex HIGH-1 2026-05-30) — the gate binds orchestrator identity on-chain:
    // a NON-CANONICAL orchestrator bound to the same Active version cannot open
    // escrow, even with identical constructor args. The registry's
    // release->orchestrator binding is a REAL rail, not just an off-chain
    // doctor.ts assertion.

    // HIGH-1 core PoC — registry's V1 names orchA as canonical; orchB (identical
    // args) is rejected by the on-chain bind.
    function test_high1_nonCanonicalOrchestrator_boundSameVersion_blocks() public {
        TournamentOrchestrator orchA = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orchA)); // canonical = orchA
        assertTrue(registry.isReadyForNewGames(V1), "version-level gate open");
        assertTrue(registry.isReadyForNewGamesFor(V1, address(orchA)), "orchA is canonical");

        // canonical orchA opens escrow fine
        _create(orchA, TID_1);
        assertEq(orchA.creatorOf(TID_1), ADMIN, "canonical orchestrator opens escrow");

        // attacker deploys orchB with identical (registry, V1) binding
        TournamentOrchestrator orchB = _newOrchestrator(address(registry), V1);
        assertFalse(registry.isReadyForNewGamesFor(V1, address(orchB)), "orchB not canonical");
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orchB.createTournament(
            TID_2, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );
    }

    // D5-D-1 — registry has a DIFFERENT orchestrator (placeholder 0xACC0 from
    // _validRelease) registered for V1; the real deployed orch is blocked.
    function test_gateAddressBind_registeredDifferentOrchestrator_reverts() public {
        _registerActive(V1, "0.1.0-testnet"); // canonical = 0xACC0 (placeholder)
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        assertFalse(
            registry.isReadyForNewGamesFor(V1, address(orch)),
            "real orch is NOT the registered (0xACC0) orchestrator"
        );

        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orch.createTournament(
            TID_1, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );
    }

    // D5-D-2 — POSITIVE control: with the MATCHING orchestrator registered, the
    // same call succeeds. Proves D5-D-1's revert is solely the address mismatch.
    function test_gateAddressBind_registeredMatchingOrchestrator_succeeds() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orch));

        _create(orch, TID_1);
        assertEq(orch.creatorOf(TID_1), ADMIN, "matching orchestrator opens escrow");
    }

    // D5-D-3 — address-bind and kill-switch are INDEPENDENT gates: a matching
    // orchestrator still gets killed by disableNewGames.
    function test_gateAddressBind_killSwitchStillIndependent() public {
        TournamentOrchestrator orch = _newOrchestrator(address(registry), V1);
        _registerActiveFor(V1, "0.1.0-testnet", address(orch));
        _create(orch, TID_1); // matching + Active -> succeeds

        vm.prank(ADMIN);
        registry.disableNewGames(V1); // Active -> ClaimsOnly

        // still the canonical orchestrator, but the kill-switch closes the door
        vm.prank(ADMIN);
        vm.expectRevert(TournamentOrchestrator.NewGamesDisabled.selector);
        orch.createTournament(
            TID_2, address(token), ENTRY, 2, 4,
            uint64(block.timestamp + 1 days), _bps2(), _rep2()
        );
    }
}
