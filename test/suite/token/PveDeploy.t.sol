// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Errors} from "@openzeppelin/contracts/utils/Errors.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {SameAddress} from "../../../src/tokens/SameAddress.sol";
import {PveBase, PveMockEndpoint} from "./PveBase.sol";

/// @dev Creating an omnichain token with the deployer: what is fixed, what is refused, and the address it lands on.
contract PveDeployTest is PveBase {
    function test_deploymentFixesTheBridgeAndGivesUpControl() public {
        PvEToken token = _deployPve(REWARDS | VOTES, alice);
        assertEq(token.peers(ETH_EID), _selfPeer("Omni", "OMNI", bytes32(0)));
        assertEq(token.peers(SOL_EID), solanaPeer);
        assertEq(token.owner(), address(0));
        assertEq(endpoint.delegates(address(token)), address(0));
        assertEq(endpoint.setConfigCalls(), 4, "a send and a receive configuration for each of the two peers");
        assertEq(address(token.endpoint()), address(endpoint));
    }

    function test_theBridgeCannotBeChangedAfterwards() public {
        PvEToken token = _deployPve(0, alice);
        address[3] memory callers = [address(this), address(pve), alice];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", callers[i]));
            token.setPeer(ETH_EID, bytes32(uint256(1)));
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", callers[i]));
            token.setDelegate(callers[i]);
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", callers[i]));
            token.transferOwnership(callers[i]);
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", callers[i]));
            token.renounceOwnership();
        }
    }

    function test_enforcedDeliveryGasIsSetForEveryPeer() public {
        PvEToken token = _deployPve(0, alice);
        bytes memory expected = abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), LZ_RECEIVE_GAS);
        assertEq(token.enforcedOptions(ETH_EID, 1), expected);
        assertEq(token.enforcedOptions(SOL_EID, 1), expected);
        assertEq(pve.LZ_RECEIVE_GAS(), LZ_RECEIVE_GAS);
    }

    function test_theTokenKeepsItsSettings() public {
        PvEToken token = _deployPve(REWARDS | VOTES | ESCROW, alice);
        assertEq(token.name(), "Omni");
        assertEq(token.symbol(), "OMNI");
        assertEq(token.contractURI(), "ipfs://omni");
        assertEq(token.decimals(), 18);
        assertEq(token.features(), REWARDS | VOTES | ESCROW);
        assertEq(token.chainCount(), 3);
        assertEq(token.localCap(), 3 * CHAIN_SUPPLY);
        assertEq(token.totalSupply(), 3 * CHAIN_SUPPLY, "the coin-wide supply on every chain");
        assertEq(token.localSupply(), CHAIN_SUPPLY);
        assertEq(token.balanceOf(alice), CHAIN_SUPPLY);
        assertEq(token.burned(), 0);
        assertEq(token.bridgeFeeTo(), bridgeFeeTo);
        assertEq(token.BRIDGE_FEE_BPS(), 20);
        assertEq(token.SOLANA_EID(), SOL_EID);
    }

    function test_aTokenCanBeLaunchedWithAnyValidFeatureSet() public {
        uint8[6] memory sets = [0, 1, 2, 3, 5, 7];
        for (uint256 i; i < sets.length; ++i) {
            PvEToken token = _deployPveSalted(sets[i], alice, bytes32(uint256(i + 1)));
            assertEq(token.features(), sets[i]);
        }
    }

    function test_invalidFeatureSetsAreRefusedLikeOnASingleChainToken() public {
        uint8[4] memory invalid = [ESCROW, ESCROW | VOTES, 8, 255];
        for (uint256 i; i < invalid.length; ++i) {
            bytes memory data = _pveData("Omni", "OMNI", bytes32(0), invalid[i], "");
            vm.expectRevert(RewardBase.InvalidValue.selector);
            pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, data);
        }
    }

    function test_theMetadataPointerLimitApplies() public {
        bytes memory tooLong = new bytes(513);
        for (uint256 i; i < tooLong.length; ++i) {
            tooLong[i] = "a";
        }
        bytes memory data = _pveData("Omni", "OMNI", bytes32(0), 0, string(tooLong));
        vm.expectRevert(RewardBase.ContractURITooLong.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, data);
    }

    function test_theSupplyBoundsAreChecked() public {
        // The coin-wide supply is the chain supply times the number of chains, and it must stay below 2^128.
        uint256 tooMuch = type(uint128).max / 3 + 1;
        bytes memory data = abi.encode(_peerEids(), _peers("Omni", "OMNI", bytes32(0)), bytes32(0), uint8(0), "");
        vm.expectRevert();
        pve.deployToken("Omni", "OMNI", alice, tooMuch, data);
        vm.expectRevert();
        pve.deployToken("Omni", "OMNI", alice, 0, data);
    }

    // ---------------------------------------------------------------- who may deploy

    function test_onlyTheFactoryDeploys() public {
        bytes memory data = _pveData("Omni", "OMNI", bytes32(0), 0, "");
        vm.prank(alice);
        vm.expectRevert(PveTokenDeployer.NotFactory.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, data);
    }

    function test_theImplementationCannotBeInitialisedOrUsed() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        pveImplementation.initialize("X", "X", alice, 1 ether, alice, 2, 0, "");
        assertEq(pveImplementation.totalSupply(), 0);
        assertEq(pveImplementation.localSupply(), 0);
        assertEq(pveImplementation.owner(), address(0));
    }

    function test_aCloneCannotBeInitialisedAgain() public {
        PvEToken token = _deployPve(0, alice);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        token.initialize("X", "X", alice, 1 ether, alice, 2, 0, "");
    }

    function test_onlyTheFactoryCanSetThePveTokensModule() public {
        PvEToken token = _deployPve(REWARDS, alice);
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotFactory.selector);
        token.setModule(tModule);
        token.setModule(tModule);
        assertEq(token.module(), tModule);
    }

    // ---------------------------------------------------------------- peers and chain lists

    function test_aCoinNeedsAtLeastOnePeer() public {
        bytes memory data = abi.encode(new uint32[](0), new bytes32[](0), bytes32(0), uint8(0), "");
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, data);
    }

    function test_peerListsOfDifferentLengthsAreRefused() public {
        bytes32[] memory onePeer = new bytes32[](1);
        onePeer[0] = _selfPeer("Omni", "OMNI", bytes32(0));
        bytes memory data = abi.encode(_peerEids(), onePeer, bytes32(0), uint8(0), "");
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, data);
    }

    function test_theLocalChainCannotBeItsOwnPeer() public {
        uint32[] memory eids = new uint32[](2);
        (eids[0], eids[1]) = (SOL_EID, BASE_EID);
        bytes32[] memory peers = new bytes32[](2);
        peers[0] = solanaPeer;
        peers[1] = _selfPeer("Omni", "OMNI", bytes32(0));
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, abi.encode(eids, peers, bytes32(0), uint8(0), ""));
    }

    function test_chainIdsMustAscendAndNeverRepeat() public {
        bytes32 self = _selfPeer("Omni", "OMNI", bytes32(0));
        uint32[] memory descending = new uint32[](2);
        (descending[0], descending[1]) = (SOL_EID, ETH_EID);
        bytes32[] memory peers = new bytes32[](2);
        (peers[0], peers[1]) = (solanaPeer, self);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, abi.encode(descending, peers, bytes32(0), uint8(0), ""));
        uint32[] memory repeated = new uint32[](2);
        (repeated[0], repeated[1]) = (ETH_EID, ETH_EID);
        (peers[0], peers[1]) = (self, self);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, abi.encode(repeated, peers, bytes32(0), uint8(0), ""));
    }

    function test_anEvmPeerMustBeTheCoinsOwnAddress() public {
        bytes32[] memory peers = _peers("Omni", "OMNI", bytes32(0));
        peers[0] = _addr(alice);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, abi.encode(_peerEids(), peers, bytes32(0), uint8(0), ""));
    }

    function test_solanaNeedsANonZeroPeerButNotTheCoinsAddress() public {
        bytes32[] memory peers = _peers("Omni", "OMNI", bytes32(0));
        peers[1] = bytes32(0);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, abi.encode(_peerEids(), peers, bytes32(0), uint8(0), ""));
        peers[1] = keccak256("another store account");
        PvEToken token =
            PvEToken(pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, abi.encode(_peerEids(), peers, bytes32(0), uint8(0), "")));
        assertEq(token.peers(SOL_EID), keccak256("another store account"));
    }

    function test_theSameCoinCannotBeDeployedTwice() public {
        _deployPve(0, alice);
        bytes memory data = _pveData("Omni", "OMNI", bytes32(0), 0, "");
        vm.expectRevert(Errors.FailedDeployment.selector);
        pve.deployToken("Omni", "OMNI", alice, CHAIN_SUPPLY, data);
    }

    // ---------------------------------------------------------------- addresses

    function test_thePredictedAddressIsTheDeployedAddress() public {
        address predicted = pve.predict("Omni", "OMNI", CHAIN_SUPPLY, _chainEids(), bytes32(0));
        assertEq(address(_deployPve(0, alice)), predicted);
    }

    function test_theAddressDependsOnNameSymbolSupplyChainsAndSalt() public view {
        uint32[] memory chains = _chainEids();
        address base = pve.predict("Omni", "OMNI", CHAIN_SUPPLY, chains, bytes32(0));
        assertTrue(base != pve.predict("Omna", "OMNI", CHAIN_SUPPLY, chains, bytes32(0)));
        assertTrue(base != pve.predict("Omni", "OMNA", CHAIN_SUPPLY, chains, bytes32(0)));
        assertTrue(base != pve.predict("Omni", "OMNI", CHAIN_SUPPLY - 1, chains, bytes32(0)));
        assertTrue(base != pve.predict("Omni", "OMNI", CHAIN_SUPPLY, chains, bytes32(uint256(1))));
        uint32[] memory shorter = new uint32[](2);
        (shorter[0], shorter[1]) = (ETH_EID, BASE_EID);
        assertTrue(base != pve.predict("Omni", "OMNI", CHAIN_SUPPLY, shorter, bytes32(0)), "another chain list is another coin");
    }

    function test_theAddressIgnoresFeaturesRecipientAndMetadata() public {
        address predicted = pve.predict("Omni", "OMNI", CHAIN_SUPPLY, _chainEids(), bytes32(0));
        PvEToken token = _deployPve(REWARDS | VOTES | ESCROW, bob);
        assertEq(address(token), predicted);
    }

    function test_predictRefusesAChainListThatIsNotAscending() public {
        uint32[] memory bad = new uint32[](2);
        (bad[0], bad[1]) = (SOL_EID, ETH_EID);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        pve.predict("Omni", "OMNI", CHAIN_SUPPLY, bad, bytes32(0));
    }

    function test_theSameCoinLandsOnTheSameAddressOnAnotherChain() public {
        // Two "chains": the deployer sits at one address through CREATE3, but the endpoint and chain id differ between them.
        SameAddress same = new SameAddress();
        uint256 snapshot = vm.snapshotState();
        bytes32 placeSalt = keccak256("pve deployer place");
        address first = same.deploy(placeSalt, _deployerCode(address(endpoint)));
        address tokenOnBase = PveTokenDeployer(first).predict("Omni", "OMNI", CHAIN_SUPPLY, _chainEids(), bytes32(0));
        vm.revertToState(snapshot);

        PveMockEndpoint ethEndpoint = new PveMockEndpoint(ETH_EID);
        address second = same.deploy(placeSalt, _deployerCode(address(ethEndpoint)));
        assertEq(second, first, "the deployer has one address on both chains");
        assertEq(PveTokenDeployer(second).predict("Omni", "OMNI", CHAIN_SUPPLY, _chainEids(), bytes32(0)), tokenOnBase);
    }

    function _deployerCode(address endpoint_) private returns (bytes memory) {
        PvEToken implementation = _implementation(endpoint_, address(this));
        return abi.encodePacked(
            type(PveTokenDeployer).creationCode, abi.encode(address(this), bridgeFeeTo, _route(endpoint_), address(implementation))
        );
    }

    // ---------------------------------------------------------------- deployer construction

    function test_theDeployerRefusesAnInvalidRoute() public {
        PveTokenDeployer.Route memory route = _route(address(endpoint));
        PveTokenDeployer.Route memory bad;

        bad = _route(address(endpoint));
        bad.endpoint = address(0);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, bad, address(pveImplementation));

        bad = _route(address(endpoint));
        bad.verifiers = new address[](0);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, bad, address(pveImplementation));

        bad = _route(address(endpoint));
        bad.verifierThreshold = 0;
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, bad, address(pveImplementation));

        bad = _route(address(endpoint));
        bad.verifierThreshold = 3;
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, bad, address(pveImplementation));

        bad = _route(address(endpoint));
        (bad.verifiers[0], bad.verifiers[1]) = (bad.verifiers[1], bad.verifiers[0]);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, bad, address(pveImplementation));

        bad = _route(address(endpoint));
        bad.verifiers[1] = bad.verifiers[0];
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, bad, address(pveImplementation));

        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(0), bridgeFeeTo, route, address(pveImplementation));
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), address(0), route, address(pveImplementation));
    }

    function test_theDeployerRefusesAnImplementationThatDoesNotMatch() public {
        PveTokenDeployer.Route memory route = _route(address(endpoint));
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, route, address(0xdead1));
        PvEToken otherFactory = _implementation(address(endpoint), alice);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, route, address(otherFactory));
        PveMockEndpoint otherEndpoint = new PveMockEndpoint(ETH_EID);
        PvEToken otherEndpointToken = _implementation(address(otherEndpoint), address(this));
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), bridgeFeeTo, route, address(otherEndpointToken));
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        new PveTokenDeployer(address(this), alice, route, address(pveImplementation));
    }

    function test_theTokenImplementationNeedsAFeeReceiver() public {
        vm.expectRevert(RewardBase.InvalidValue.selector);
        new PvEToken(address(endpoint), address(0), address(this), tAdapter, tPoolManager, tHook, tLedger, tRouter, tTakeover);
    }

    function test_theDeployerReadsBackItsRoute() public view {
        assertEq(pve.factory(), address(this));
        assertEq(pve.bridgeFeeTo(), bridgeFeeTo);
        assertEq(pve.endpoint(), address(endpoint));
        assertEq(pve.sendLibrary(), address(0x33));
        assertEq(pve.receiveLibrary(), address(0x44));
        assertEq(pve.executor(), address(0x55));
        assertEq(pve.confirmations(), 1);
        assertEq(pve.verifierThreshold(), 2);
        assertEq(pve.implementation(), address(pveImplementation));
        assertEq(pve.MIN_CHAINS(), 2);
    }
}
