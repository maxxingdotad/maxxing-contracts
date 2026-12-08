// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Errors} from "@openzeppelin/contracts/utils/Errors.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {MarketTokenDeployer, DeployerSalt} from "../../../src/tokens/TokenDeployers.sol";
import {TokenBase} from "./TokenBase.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev The market token deployer: clones, salts, limits and who may do what.
contract TokenDeployerTest is TokenBase {
    function _data(uint8 features, string memory uri, bytes32 salt) private pure returns (bytes memory) {
        return abi.encode(features, uri, salt);
    }

    function test_theSettingsSitInTheCloneCode() public {
        MarketToken token = _deployNamed("Coded", "CODE", "u://x", REWARDS | VOTES, alice, bytes32(0));
        bytes memory args = Clones.fetchCloneArgs(address(token));
        assertEq(args, abi.encode(uint8(REWARDS | VOTES), "Coded", "CODE", "u://x"));
        // 45 bytes of proxy, then the arguments.
        assertEq(address(token).code.length, 45 + args.length);
    }

    function test_theConstantsAreThoseOfTheToken() public view {
        assertEq(tokens.MAX_CONTRACT_URI_BYTES(), 512);
        assertTrue(tokens.implementation().code.length > 0);
    }

    function test_anyoneMayDeployButOnlyTheFactoryMaySetTheModule() public {
        vm.prank(alice);
        MarketToken token = MarketToken(tokens.deployToken("A", "A", bob, TOTAL_SUPPLY, _data(REWARDS, "", bytes32(0))));
        assertEq(token.balanceOf(bob), TOTAL_SUPPLY);
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotFactory.selector);
        token.setModule(alice);
        vm.prank(address(tokens));
        vm.expectRevert(RewardBase.NotFactory.selector);
        token.setModule(alice);
        token.setModule(tModule);
        assertEq(token.module(), tModule);
    }

    function test_thePredictedAddressIsTheDeployedAddress() public {
        bytes32 salt = keccak256("vanity");
        address predicted = tokens.predict(address(this), salt, VOTES, "Name", "SYM", "uri");
        MarketToken token = _deployNamed("Name", "SYM", "uri", VOTES, alice, salt);
        assertEq(address(token), predicted);
    }

    function test_theSaltIsBoundToTheCaller() public {
        bytes32 salt = keccak256("vanity");
        address forThis = tokens.predict(address(this), salt, 0, "N", "S", "");
        address forAlice = tokens.predict(alice, salt, 0, "N", "S", "");
        assertTrue(forThis != forAlice);
        vm.prank(alice);
        address made = tokens.deployToken("N", "S", bob, TOTAL_SUPPLY, _data(0, "", salt));
        assertEq(made, forAlice, "alice's salt lands on alice's address");
        assertEq(address(_deployNamed("N", "S", "", 0, bob, salt)), forThis);
    }

    function test_aSaltCannotBeUsedTwiceWithTheSameSettings() public {
        bytes32 salt = keccak256("once");
        _deployNamed("N", "S", "", 0, alice, salt);
        vm.expectRevert(Errors.FailedDeployment.selector);
        tokens.deployToken("N", "S", alice, TOTAL_SUPPLY, _data(0, "", salt));
    }

    function test_everySettingChangesTheAddress() public {
        bytes32 salt = keccak256("same salt");
        address base = tokens.predict(address(this), salt, 0, "N", "S", "u");
        assertTrue(base != tokens.predict(address(this), salt, REWARDS, "N", "S", "u"));
        assertTrue(base != tokens.predict(address(this), salt, 0, "M", "S", "u"));
        assertTrue(base != tokens.predict(address(this), salt, 0, "N", "T", "u"));
        assertTrue(base != tokens.predict(address(this), salt, 0, "N", "S", "v"));
        assertTrue(base != tokens.predict(address(this), keccak256("other"), 0, "N", "S", "u"));
        // Each variant can also be deployed.
        _deployNamed("N", "S", "u", 0, alice, salt);
        _deployNamed("N", "S", "u", REWARDS, alice, salt);
        _deployNamed("M", "S", "u", 0, alice, salt);
    }

    function test_aZeroSaltGivesOrdinaryClonesThatCanRepeat() public {
        MarketToken one = _deployNamed("N", "S", "", 0, alice, bytes32(0));
        MarketToken two = _deployNamed("N", "S", "", 0, alice, bytes32(0));
        assertTrue(address(one) != address(two));
    }

    function test_theMetadataPointerLimitIsExact() public {
        bytes memory ok = new bytes(512);
        bytes memory tooLong = new bytes(513);
        for (uint256 i; i < 512; ++i) {
            ok[i] = "a";
            tooLong[i] = "a";
        }
        tooLong[512] = "a";
        tokens.deployToken("N", "S", alice, TOTAL_SUPPLY, _data(0, string(ok), bytes32(0)));
        vm.expectRevert(MarketTokenDeployer.ContractURITooLong.selector);
        tokens.deployToken("N", "S", alice, TOTAL_SUPPLY, _data(0, string(tooLong), bytes32(0)));
    }

    function test_theSupplyBoundsAreTheTokensOwn() public {
        vm.expectRevert(RewardBase.InvalidValue.selector);
        tokens.deployToken("N", "S", alice, 0, _data(REWARDS, "", bytes32(0)));
        vm.expectRevert(RewardBase.InvalidValue.selector);
        tokens.deployToken("N", "S", alice, uint256(type(uint128).max) + 1, _data(REWARDS, "", bytes32(0)));
        MarketToken largest = MarketToken(tokens.deployToken("N", "S", alice, type(uint128).max, _data(REWARDS, "", bytes32(0))));
        assertEq(largest.totalSupply(), type(uint128).max);
        MarketToken one = MarketToken(tokens.deployToken("N", "S", alice, 1, _data(0, "", bytes32(0))));
        assertEq(one.totalSupply(), 1);
    }

    function test_dataThatDoesNotDecodeIsRefused() public {
        vm.expectRevert();
        tokens.deployToken("N", "S", alice, TOTAL_SUPPLY, hex"1234");
        vm.expectRevert();
        tokens.deployToken("N", "S", alice, TOTAL_SUPPLY, "");
    }

    function test_aMintToTheZeroAddressIsRefused() public {
        vm.expectRevert();
        tokens.deployToken("N", "S", address(0), TOTAL_SUPPLY, _data(0, "", bytes32(0)));
    }

    function test_clonesAreIndependent() public {
        MarketToken one = _deployNamed("One", "ONE", "", REWARDS, tAdapter, bytes32(0));
        MarketToken two = _deployNamed("Two", "TWO", "", REWARDS, tAdapter, bytes32(0));
        one.setModule(tModule);
        assertEq(two.module(), address(0), "setting one clone's module leaves the other");
        _give(one, alice, 3 * MIN_INDEX);
        assertEq(two.balanceOf(alice), 0);
        assertEq(two.eligibleSupply(), 0);
        assertEq(one.eligibleSupply(), 3 * MIN_INDEX);
        vm.prank(alice);
        one.approve(bob, 1);
        assertEq(two.allowance(alice, bob), 0);
        assertEq(one.nonces(alice), 0);
    }

    function test_theImplementationKeepsNoModuleAndNoSupply() public view {
        MarketToken implementation = MarketToken(tokens.implementation());
        assertEq(implementation.module(), address(0));
        assertEq(implementation.totalSupply(), 0);
        assertEq(implementation.factory(), address(this));
    }
}

/// @dev The deployed protocol's token wiring.
contract TokenWiringTest is MaxxingBase {
    function test_theImplementationNamesTheDeployedProtocol() public view {
        MarketToken implementation = MarketToken(d.marketTokens.implementation());
        assertEq(implementation.factory(), address(d.factory));
        assertEq(implementation.adapter(), address(d.adapter));
        assertEq(implementation.poolManager(), address(manager));
        assertEq(implementation.hook(), address(d.hook));
        assertEq(implementation.feeLedger(), address(d.ledger));
        assertEq(implementation.router(), address(d.router));
    }

    function test_aLaunchedTokenSharesThatWiringAndNamesTheTakeoverContract() public {
        address token = _launchLanes("WIRE", 10_000, 0);
        MarketToken t = MarketToken(token);
        assertEq(t.factory(), address(d.factory));
        assertEq(t.adapter(), address(d.adapter));
        assertEq(t.hook(), address(d.hook));
        assertEq(t.takeover(), address(d.takeover));
        assertEq(t.module(), d.marketCore.market(token).module);
    }

    function test_everyProtocolContractAndTheModuleEarnNothing() public {
        address token = _launchLanes("EXCL", 0, 10_000);
        MarketToken t = MarketToken(token);
        address[8] memory excluded = [
            address(d.factory),
            address(d.adapter),
            address(manager),
            address(d.hook),
            address(d.ledger),
            address(d.router),
            d.marketCore.market(token).module,
            token
        ];
        for (uint256 i; i < excluded.length; ++i) {
            assertTrue(t.rewardExcluded(excluded[i]));
        }
        address[5] memory earning = [creator, alice, address(d.creatorLock), address(d.takeover), address(d.marketCore)];
        for (uint256 i; i < earning.length; ++i) {
            assertFalse(t.rewardExcluded(earning[i]));
        }
    }

    function test_nobodyButTheFactorySetsALaunchedTokensModule() public {
        address token = _launchLanes("MODSET", 0, 10_000);
        address[3] memory callers = [owner, creator, address(d.router)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RewardBase.NotFactory.selector);
            MarketToken(token).setModule(callers[i]);
        }
    }

    function test_nobodyButTheModuleDistributesOrActivates() public {
        address token = _launchLanes("MODONLY", 0, 10_000);
        address[3] memory callers = [owner, creator, address(d.factory)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RewardBase.NotModule.selector);
            MarketToken(token).distribute(0, 1);
            vm.prank(callers[i]);
            vm.expectRevert(RewardBase.NotModule.selector);
            MarketToken(token).activateRewards();
            vm.prank(callers[i]);
            vm.expectRevert(RewardBase.NotModule.selector);
            MarketToken(token).recordPayout(0, alice, 0);
        }
    }
}
