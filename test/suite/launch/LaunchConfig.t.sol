// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MarketTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev What a launch checks about its own inputs: token name and symbol, and the fee module configuration.
contract LaunchConfigTest is LaunchBase {
    function _wallets(uint256 count) internal returns (address[] memory recipients) {
        recipients = new address[](count);
        for (uint256 i; i < count; ++i) {
            recipients[i] = makeAddr(string.concat("wallet", vm.toString(i)));
        }
    }

    function _even(uint256 count) internal pure returns (uint16[] memory shares) {
        shares = new uint16[](count);
        uint16 each = uint16(10_000 / count);
        uint16 sum;
        for (uint256 i; i < count; ++i) {
            shares[i] = each;
            sum += each;
        }
        shares[count - 1] += 10_000 - sum;
    }

    function _config(uint16 payout, uint16 reward, bytes32 identity, address[] memory recipients, uint16[] memory shares)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(MarketModule.Config(payout, reward, identity, recipients, shares));
    }

    function _expectInvalidModule(bytes memory moduleConfig) internal {
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        d.factory.launch(_token("CFG"), _cfg(200, moduleConfig));
    }

    // ---------------------------------------------------------------- token metadata

    function test_nameAndSymbolMustBeNonEmptyAndWithinTheirLengths() public {
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        bytes memory invalid = abi.encodeWithSelector(LaunchFactory.InvalidMetadata.selector);
        string memory name64 = "abcdefghijklmnopabcdefghijklmnopabcdefghijklmnopabcdefghijklmnop";
        string memory symbol16 = "ABCDEFGHIJKLMNOP";
        assertEq(bytes(name64).length, 64);
        assertEq(bytes(symbol16).length, 16);

        vm.startPrank(creator);
        vm.expectRevert(invalid);
        d.factory.launch(LaunchFactory.TokenConfig("", "SYM", "ipfs://x"), config);
        vm.expectRevert(invalid);
        d.factory.launch(LaunchFactory.TokenConfig("Name", "", "ipfs://x"), config);
        vm.expectRevert(invalid);
        d.factory.launch(LaunchFactory.TokenConfig(string.concat(name64, "x"), "SYM", "ipfs://x"), config);
        vm.expectRevert(invalid);
        d.factory.launch(LaunchFactory.TokenConfig("Name", string.concat(symbol16, "X"), "ipfs://x"), config);
        (address token,) = d.factory.launch(LaunchFactory.TokenConfig(name64, symbol16, "ipfs://x"), config);
        vm.stopPrank();
        assertEq(ERC20Like(token).name(), name64);
        assertEq(ERC20Like(token).symbol(), symbol16);
    }

    function test_theMetadataPointerMayBeEmptyAndIsLimitedInLength() public {
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        vm.prank(creator);
        (address token,) = d.factory.launch(LaunchFactory.TokenConfig("Name", "EMP", ""), config);
        assertEq(bytes(ContractUriLike(token).contractURI()).length, 0);

        uint256 longest = d.marketTokens.MAX_CONTRACT_URI_BYTES();
        bytes memory uri = new bytes(longest);
        for (uint256 i; i < longest; ++i) {
            uri[i] = "a";
        }
        vm.prank(creator);
        (token,) = d.factory.launch(LaunchFactory.TokenConfig("Name", "LNG", string(uri)), config);
        assertEq(ContractUriLike(token).contractURI(), string(uri));

        vm.prank(creator);
        vm.expectRevert(MarketTokenDeployer.ContractURITooLong.selector);
        d.factory.launch(LaunchFactory.TokenConfig("Name", "TOO", string.concat(string(uri), "a")), config);
    }

    // ---------------------------------------------------------------- module configuration shape

    function test_aCreatorFeeNeedsAModuleConfigurationAndNoFeeAllowsNone() public {
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("CF1"), _cfg(0, _lanes(10_000, 0)));
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("CF2"), _cfg(200, ""));
        // A module configuration shorter than the fixed head of the encoding is refused by the factory before the module sees it.
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("CF3"), _cfg(200, new bytes(96)));
        _launch(creator, "CF4", _cfg(0, ""));
    }

    function test_anyNonEmptyModuleConfigWithNoFeeIsRefusedAtLaunch() public {
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        bytes[3] memory configs = [_lanes(0, 10_000), _lanes(10_000, 0), _config(5_000, 5_000, bytes32(uint256(1)), none, noShares)];
        for (uint256 i; i < configs.length; ++i) {
            vm.prank(creator);
            vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
            d.factory.launch(_token("NF0"), _cfg(0, configs[i]));
        }
        // One byte is enough to count as a configuration.
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("NF0"), _cfg(0, hex"00"));
    }

    function test_laneSharesMustAddUpToTenThousand() public {
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        _expectInvalidModule(_config(0, 0, bytes32(0), none, noShares));
        _expectInvalidModule(_config(0, 9_999, bytes32(0), none, noShares));
        _expectInvalidModule(_config(0, 10_001, bytes32(0), none, noShares));
        _expectInvalidModule(_config(1, 10_000, bytes32(0), none, noShares));
        _expectInvalidModule(_config(5_000, 4_999, bytes32(0), none, noShares));
        _expectInvalidModule(_config(10_000, 1, bytes32(0), _wallets(1), _even(1)));
        _expectInvalidModule(_config(type(uint16).max, type(uint16).max, bytes32(0), none, noShares));
        // Every split that does add up is accepted.
        _launch(creator, "SUM1", _cfg(100, _config(0, 10_000, bytes32(0), none, noShares)));
        _launch(creator, "SUM2", _cfg(100, _config(10_000, 0, bytes32(0), _wallets(1), _even(1))));
        _launch(creator, "SUM3", _cfg(100, _config(2_500, 7_500, bytes32(0), _wallets(1), _even(1))));
    }

    function test_withNoPayoutShareThereCanBeNoRecipientsSharesOrHandle() public {
        address[] memory one = _wallets(1);
        uint16[] memory oneShare = _even(1);
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        _expectInvalidModule(_config(0, 10_000, bytes32(0), one, oneShare));
        _expectInvalidModule(_config(0, 10_000, bytes32(0), one, noShares));
        _expectInvalidModule(_config(0, 10_000, bytes32(0), none, oneShare));
        _expectInvalidModule(_config(0, 10_000, bytes32(uint256(1)), none, noShares));
    }

    // ---------------------------------------------------------------- creator wallets

    function test_creatorWalletsNeedAtLeastOneRecipientWithMatchingShares() public {
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        _expectInvalidModule(_config(10_000, 0, bytes32(0), none, noShares));
        _expectInvalidModule(_config(10_000, 0, bytes32(0), _wallets(2), _even(1)));
        _expectInvalidModule(_config(10_000, 0, bytes32(0), _wallets(1), _even(2)));
    }

    function test_creatorWalletSharesMustBeNonZeroAndAddUpToTenThousand() public {
        address[] memory two = _wallets(2);
        uint16[] memory shares = new uint16[](2);
        (shares[0], shares[1]) = (10_000, 0);
        _expectInvalidModule(_config(10_000, 0, bytes32(0), two, shares));
        (shares[0], shares[1]) = (5_000, 4_999);
        _expectInvalidModule(_config(10_000, 0, bytes32(0), two, shares));
        (shares[0], shares[1]) = (5_000, 5_001);
        _expectInvalidModule(_config(10_000, 0, bytes32(0), two, shares));
        (shares[0], shares[1]) = (1, 9_999);
        _launch(creator, "WSH", _cfg(200, _config(10_000, 0, bytes32(0), two, shares)));
    }

    function test_creatorWalletsMustBeNonZeroAndDistinct() public {
        address[] memory two = _wallets(2);
        uint16[] memory shares = _even(2);
        two[1] = address(0);
        _expectInvalidModule(_config(10_000, 0, bytes32(0), two, shares));
        two[1] = two[0];
        _expectInvalidModule(_config(10_000, 0, bytes32(0), two, shares));
    }

    function test_atMostFiveCreatorWalletsAreAllowed() public {
        address token = _launch(creator, "FIV", _cfg(200, _config(10_000, 0, bytes32(0), _wallets(5), _even(5))));
        assertTrue(d.marketCore.market(token).module != address(0));
        _expectInvalidModule(_config(10_000, 0, bytes32(0), _wallets(6), _even(6)));
        _expectInvalidModule(_config(10_000, 0, bytes32(0), _wallets(20), _even(20)));
    }

    function test_aSocialHandleTakesNoRecipientsOrShares() public {
        address[] memory one = _wallets(1);
        uint16[] memory oneShare = _even(1);
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        _expectInvalidModule(_config(10_000, 0, bytes32(uint256(1)), one, oneShare));
        _expectInvalidModule(_config(10_000, 0, bytes32(uint256(1)), one, noShares));
        _expectInvalidModule(_config(10_000, 0, bytes32(uint256(1)), none, oneShare));
        address token = _launch(creator, "SOC", _cfg(200, _config(5_000, 5_000, bytes32(uint256(1)), none, noShares)));
        assertTrue(d.marketCore.market(token).module != address(0));
    }

    // ---------------------------------------------------------------- module state after launch

    function test_theModuleIsInitializedAtLaunchAndNotAgain() public {
        address token = _launch(creator, "INI", _cfg(200, _lanes(10_000, 0)));
        MarketModule module = _module(token);
        vm.prank(creator);
        vm.expectRevert(MarketModule.AlreadyInitialized.selector);
        module.initialize(_lanes(10_000, 0));
        assertEq(module.market(), token);
        assertEq(module.creator(), creator);
        assertEq(module.quote(), address(0));
        assertEq(module.startCap(), START_CAP);
        assertEq(module.launchedAt(), _launchedAt(token));
    }

    function test_aModuleCloneBelongsToItsMarketOnly() public {
        address token = _launch(creator, "BEL", _cfg(200, _lanes(10_000, 0)));
        MarketModule module = _module(token);
        assertEq(d.marketCore.market(token).module, address(module));
        // The implementation is not a market's module and cannot be set up.
        vm.expectRevert(MarketModule.AlreadyInitialized.selector);
        d.marketModule.initialize(_lanes(10_000, 0));
    }
}

interface ERC20Like {
    function name() external view returns (string memory);
    function symbol() external view returns (string memory);
}

interface ContractUriLike {
    function contractURI() external view returns (string memory);
}
