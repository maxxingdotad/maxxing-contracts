// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Errors} from "@openzeppelin/contracts/utils/Errors.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MarketTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev Vanity salts: the address `predictToken` gives is the address the launch gets, the salt is bound to the creator, and a
///      used salt cannot be used again with the same settings.
contract LaunchSaltTest is LaunchBase {
    bytes32 internal constant SALT = bytes32(uint256(0xC0FFEE));

    function _saltedConfig(uint16 fee, bytes memory moduleConfig) internal pure returns (LaunchFactory.LaunchConfig memory config) {
        config = _cfg(fee, moduleConfig);
        config.salt = SALT;
    }

    function _predict(address who, string memory symbol, LaunchFactory.LaunchConfig memory config) internal view returns (address) {
        return d.factory.predictToken(who, _token(symbol), config);
    }

    function test_predictedAddressIsTheLaunchedAddressForEveryFeatureSet() public {
        // No creator fee (no features), a holder reward share (rewards), a Creator Wallets payout (votes), payout and rewards
        // together (votes and rewards), and a Social Handle (rewards and the escrow stream): the prediction follows the token code.
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        bytes memory social = abi.encode(MarketModule.Config(10_000, 0, bytes32(uint256(1)), none, noShares));
        bytes[5] memory moduleConfigs = [bytes(""), _lanes(0, 10_000), _lanes(10_000, 0), _lanes(5_000, 5_000), social];
        uint16[5] memory fees = [uint16(0), 100, 200, 200, 300];
        for (uint256 i; i < moduleConfigs.length; ++i) {
            LaunchFactory.LaunchConfig memory config = _saltedConfig(fees[i], moduleConfigs[i]);
            config.salt = bytes32(uint256(SALT) + i);
            address predicted = _predict(creator, "SLT", config);
            assertTrue(predicted != address(0), "a salted launch has a prediction");
            assertEq(_launch(creator, "SLT", config), predicted, "launched address equals the prediction");
        }
    }

    function test_saltIsBoundToTheCreator() public {
        LaunchFactory.LaunchConfig memory config = _saltedConfig(0, "");
        address forCreator = _predict(creator, "BND", config);
        address forAlice = _predict(alice, "BND", config);
        assertTrue(forCreator != forAlice, "the same salt gives each creator another address");
        assertEq(_launch(alice, "BND", config), forAlice);
        assertEq(_launch(creator, "BND", config), forCreator);
    }

    function test_theDeployerSaltIsTheCreatorAndSaltHashedTogether() public {
        LaunchFactory.LaunchConfig memory config = _saltedConfig(0, "");
        address token = _launch(creator, "DSL", config);
        // Same name, symbol and metadata pointer as `_token("DSL")`, no features.
        address viaDeployer = d.marketTokens
            .predict(
                address(d.factory),
                keccak256(abi.encode(creator, SALT)),
                0,
                "Test Token",
                "DSL",
                "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi"
            );
        assertEq(token, viaDeployer);
    }

    function test_reusingASaltWithTheSameSettingsIsRefused() public {
        LaunchFactory.LaunchConfig memory config = _saltedConfig(0, "");
        _launch(creator, "RUS", config);
        vm.prank(creator);
        vm.expectRevert(Errors.FailedDeployment.selector);
        d.factory.launch(_token("RUS"), config);
    }

    function test_theSameSaltWithAnotherNameSymbolMetadataOrFeaturesGivesAnotherAddress() public {
        LaunchFactory.LaunchConfig memory config = _saltedConfig(0, "");
        address first = _launch(creator, "ONE", config);
        address otherSymbol = _launch(creator, "TWO", config);
        assertTrue(first != otherSymbol);

        // Another metadata pointer.
        LaunchFactory.TokenConfig memory tokenConfig = _token("ONE");
        tokenConfig.metadataURI = "ipfs://other";
        vm.prank(creator);
        (address otherUri,) = d.factory.launch(tokenConfig, config);
        assertTrue(otherUri != first);

        // Another feature set (a Creator Wallets payout turns on takeover votes).
        LaunchFactory.LaunchConfig memory withFee = _saltedConfig(200, _lanes(10_000, 0));
        address otherFeatures = _launch(creator, "ONE", withFee);
        assertTrue(otherFeatures != first);
        assertEq(otherFeatures, _predict(creator, "ONE", withFee));
    }

    function test_noPredictionWithoutASaltOrForAnUnknownType() public {
        assertEq(_predict(creator, "NOS", _cfg(0, "")), address(0), "zero salt");
        LaunchFactory.LaunchConfig memory config = _saltedConfig(0, "");
        config.typeId = keccak256("NOT A TYPE");
        assertEq(_predict(creator, "NOS", config), address(0), "unknown type");
        config.typeId = TypeIds.OMNICHAIN;
        assertEq(_predict(creator, "NOS", config), address(0), "an Omnichain type is not predicted here");
    }

    function test_launchesWithoutASaltGetDistinctAddresses() public {
        address a = _launch(creator, "ONE", _cfg(0, ""));
        address b = _launch(creator, "ONE", _cfg(0, ""));
        assertTrue(a != b);
    }

    function test_anOutsiderDeployingWithTheSameSaltLandsElsewhereAndCannotBlockTheCreator() public {
        LaunchFactory.LaunchConfig memory config = _saltedConfig(0, "");
        address predicted = _predict(creator, "SQT", config);
        // The deployer reserves each address to its caller, so an outsider's call with the same salt and settings gets its own.
        MarketTokenDeployer deployer = d.marketTokens;
        bytes memory data = abi.encode(uint8(0), "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi", SALT);
        vm.prank(alice);
        address squatted = deployer.deployToken("Test Token", "SQT", alice, 1_000_000_000 ether, data);
        assertTrue(squatted != predicted);
        // The same outsider cannot mint into the protocol either: the token's module can only be set by the factory.
        vm.prank(alice);
        (bool ok,) = squatted.call(abi.encodeWithSignature("setModule(address)", alice));
        assertFalse(ok);
        assertEq(_launch(creator, "SQT", config), predicted);
    }

    function test_theSaltCanBeSearchedForAnAddressWithinAFewTries() public {
        // Mining by calling `predictToken` over salts finds a token below the quote's address and one above it.
        LaunchFactory.LaunchConfig memory config = _cfgFor(address(quote18), 5_000 ether, 0, "");
        bool foundBelow;
        bool foundAbove;
        for (uint256 i = 1; i <= 64 && !(foundBelow && foundAbove); ++i) {
            config.salt = bytes32(i);
            address predicted = _predict(creator, "MNE", config);
            if (predicted < address(quote18)) foundBelow = true;
            else foundAbove = true;
        }
        assertTrue(foundBelow && foundAbove);
    }
}
