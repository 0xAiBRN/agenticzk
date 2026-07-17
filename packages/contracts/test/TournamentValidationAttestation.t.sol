// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {MockValidationRegistry} from "../src/mocks/MockValidationRegistry.sol";
import {TournamentOrchestrator} from "../src/systems/TournamentOrchestrator.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {IValidationRegistry} from "../src/interfaces/IValidationRegistry.sol";

/// @dev 2026-05-10 deep-audit refactor: admin-driven finalize was removed.
contract ValidationAttestBindStub {
    function acceptTournamentBinding(bytes32, bytes32) external {}

    /// @dev BLOCKER-2 — mirror production ITableSystemForfeitView so
    ///      _runFinalize's pre-start-forfeit lookup resolves (default false).
    function preStartForfeited(bytes32, uint256) external pure returns (bool) {
        return false;
    }
    function fireFinalize(address orch, bytes32 tid, bytes32 tableId, uint256[] memory ranking) external {
        (bool ok, bytes memory ret) = orch.call(
            abi.encodeWithSignature(
                "finalizeFromCallback(bytes32,bytes32,uint256[])",
                tid, tableId, ranking
            )
        );
        if (!ok) { assembly { revert(add(ret, 32), mload(ret)) } }
    }
}

/// @notice Verifies that TournamentOrchestrator.finalize emits ERC-8004
///         ValidationRegistry attestations when wired with a non-zero
///         registry, and silently skips when wired with address(0).
contract TournamentValidationAttestationTest is Test {
    MockIdentityRegistry internal identity;
    MockValidationRegistry internal validation;
    TournamentOrchestrator internal tourney;
    MockERC20 internal token;

    address constant ADMIN = address(0xAD);
    address constant ALICE = address(0xA11CE);
    address constant BOB   = address(0xB0B);
    address constant CAROL = address(0xCA);

    ValidationAttestBindStub internal stub;
    bytes32 internal constant TABLE_ID = keccak256("validation-table");

    uint256 constant ENTRY = 1_000_000;
    bytes32 constant TID   = keccak256("validation-001");

    uint256 internal aliceAgent;
    uint256 internal bobAgent;
    uint256 internal carolAgent;

    function _setUpCommon(address validationRegistryAddr) internal {
        identity   = new MockIdentityRegistry();
        validation = MockValidationRegistry(validationRegistryAddr);
        token      = new MockERC20();

        vm.prank(ADMIN);
        tourney = new TournamentOrchestrator(
            address(identity), validationRegistryAddr,
            address(0), 0, 0, false, address(0),
            address(0), 0,
            false, address(0)
        );

        aliceAgent = identity.registerFor(ALICE, "ipfs://alice");
        bobAgent   = identity.registerFor(BOB,   "ipfs://bob");
        carolAgent = identity.registerFor(CAROL, "ipfs://carol");

        address[3] memory players = [ALICE, BOB, CAROL];
        for (uint256 i = 0; i < players.length; i++) {
            token.mint(players[i], 10 * ENTRY);
            vm.prank(players[i]);
            token.approve(address(tourney), type(uint256).max);
        }

        uint16[] memory bps = new uint16[](3);
        bps[0] = 5000; bps[1] = 3000; bps[2] = 2000;
        int64[] memory rep = new int64[](3);
        rep[0] = 30; rep[1] = 10; rep[2] = 0;

        vm.prank(ADMIN);
        tourney.createTournament(TID, address(token), ENTRY, 2, 4, uint64(block.timestamp + 1 days), bps, rep);

        // 2026-05-10 refactor: bind stub during Registering so the callback
        // finalize path works in test bodies below.
        stub = new ValidationAttestBindStub();
        vm.prank(ADMIN); tourney.bindTable(TID, address(stub), TABLE_ID);

        vm.prank(ALICE); token.transfer(address(tourney), ENTRY);
        vm.prank(ALICE); tourney.depositFor(TID, aliceAgent, ENTRY);

        vm.prank(ALICE); tourney.register(TID, aliceAgent);
        vm.prank(BOB); token.transfer(address(tourney), ENTRY);
        vm.prank(BOB); tourney.depositFor(TID, bobAgent, ENTRY);
        vm.prank(BOB); tourney.register(TID, bobAgent);
        vm.prank(CAROL); token.transfer(address(tourney), ENTRY);
        vm.prank(CAROL); tourney.depositFor(TID, carolAgent, ENTRY);
        vm.prank(CAROL); tourney.register(TID, carolAgent);
        tourney.start(TID); // permissionless
    }

    /// @dev Helper: fires finalize via the bound stub. Auto-pads to full
    ///      roster since callback enforces ranking.length == registered.
    function _finalizeViaCallback(uint256[] memory payoutRanking) internal {
        uint256[] memory roster = tourney.rosterOf(TID);
        uint256[] memory full = new uint256[](roster.length);
        for (uint256 i = 0; i < payoutRanking.length; i++) full[i] = payoutRanking[i];
        uint256 next = payoutRanking.length;
        for (uint256 i = 0; i < roster.length && next < roster.length; i++) {
            bool seen;
            for (uint256 j = 0; j < payoutRanking.length; j++) {
                if (payoutRanking[j] == roster[i]) { seen = true; break; }
            }
            if (!seen) full[next++] = roster[i];
        }
        stub.fireFinalize(address(tourney), TID, TABLE_ID, full);
    }

    function _ranking() internal view returns (uint256[] memory r) {
        r = new uint256[](3);
        r[0] = aliceAgent; r[1] = bobAgent; r[2] = carolAgent;
    }

    function test_finalize_writesAttestationPerRanking() public {
        _setUpCommon(address(new MockValidationRegistry()));

        _finalizeViaCallback(_ranking());

        assertEq(validation.responseCount(), 3, "3 attestations emitted (one per rank)");

        // Spot-check the first attestation matches the deterministic hash scheme.
        bytes32 expectedReqHash = keccak256(abi.encodePacked("arcent-poker:rank", TID, aliceAgent, uint8(0)));
        uint256 idx1based = validation.responseIndex(expectedReqHash);
        assertGt(idx1based, 0, "Alice's attestation indexed");

        MockValidationRegistry.Response memory resp = validation.responseAt(idx1based - 1);
        assertEq(resp.requestHash, expectedReqHash, "requestHash deterministic");
        assertEq(resp.response, uint8(1), "ACCEPT response code");
        assertEq(resp.tag, "tournament-finalized-zk-verified", "expected tag");
        assertEq(resp.sender, address(tourney), "msg.sender = orchestrator");
    }

    function test_finalize_emitsAttestationSentEvents() public {
        _setUpCommon(address(new MockValidationRegistry()));

        vm.recordLogs();
        _finalizeViaCallback(_ranking());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sentSig = keccak256("ValidationAttestationSent(bytes32,uint256,bytes32)");
        uint256 sentCount;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sentSig) sentCount++;
        }
        assertEq(sentCount, 3, "3 ValidationAttestationSent events");
    }

    function test_finalize_disabledRegistry_skipsAttestation() public {
        // Wire orchestrator with address(0) — attestation pathway entirely off.
        _setUpCommon(address(0));

        vm.recordLogs();
        _finalizeViaCallback(_ranking());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sentSig   = keccak256("ValidationAttestationSent(bytes32,uint256,bytes32)");
        bytes32 failedSig = keccak256("ValidationAttestationFailed(bytes32,uint256,bytes32,bytes)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0) {
                assertTrue(logs[i].topics[0] != sentSig,   "no sent events when disabled");
                assertTrue(logs[i].topics[0] != failedSig, "no failed events when disabled");
            }
        }
    }

    function test_finalize_revertingRegistry_doesNotBrickFinalize() public {
        RevertingValidationRegistry rev = new RevertingValidationRegistry();
        _setUpCommon(address(rev));

        vm.recordLogs();
        _finalizeViaCallback(_ranking());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 failedSig = keccak256("ValidationAttestationFailed(bytes32,uint256,bytes32,bytes)");
        uint256 failedCount;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == failedSig) failedCount++;
        }
        assertEq(failedCount, 3, "3 ValidationAttestationFailed events (one per rank)");

        (, , , , , , TournamentOrchestrator.Phase ph, ) = tourney.tournamentOf(TID);
        assertEq(uint256(ph), uint256(TournamentOrchestrator.Phase.Finalized),
            "finalize still completes despite registry revert");
    }
}

contract RevertingValidationRegistry is IValidationRegistry {
    error AlwaysFails();
    function validationResponse(
        bytes32, uint8, string calldata, bytes32, string calldata
    ) external pure {
        revert AlwaysFails();
    }
}
