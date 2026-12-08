// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchCurve} from "../../../src/launch/LaunchCurve.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {FuzzBase, Lanes} from "./FuzzBase.sol";

/// @dev Launch configurations: every random valid one launches and is recorded as given; every random invalid one is refused with
///      the error of the rule it breaks.
contract LaunchConfigFuzzTest is FuzzBase {
    function _text(uint256 length, bytes1 fill) internal pure returns (string memory) {
        bytes memory raw = new bytes(length);
        for (uint256 i; i < length; ++i) {
            raw[i] = fill;
        }
        return string(raw);
    }

    function _launchRaw(LaunchFactory.TokenConfig memory tokenConfig, LaunchFactory.LaunchConfig memory config)
        internal
        returns (address token)
    {
        vm.prank(creator);
        (token,) = d.factory.launch(tokenConfig, config);
    }

    function _expectRefusal(bytes4 selector, LaunchFactory.LaunchConfig memory config) internal {
        vm.expectRevert(selector);
        _launchRaw(_token("BAD"), config);
    }

    /// @dev A valid 2% launch splitting the fee evenly, with one Creator Wallet: the base the invalid cases each break once.
    function _base() internal view returns (LaunchFactory.LaunchConfig memory) {
        (address[] memory recipients, uint16[] memory shares) = _oneRecipient(creatorWallet);
        return _cfgFor(address(0), START_CAP, 200, _laneConfig(5_000, 5_000, recipients, shares));
    }

    // ---------------------------------------------------------------- valid configurations

    function testFuzz_randomValidConfigsAlwaysLaunch(uint256 seed) public {
        uint8 kind = uint8(seed % 3);
        uint256 cap = _startCapFor(seed >> 8, kind);
        uint16 fee = _creatorFee(seed >> 100);
        Lanes memory lanes = _randomLanes(seed >> 4);
        (address[] memory recipients, uint16[] memory shares) = _randomRecipients(seed >> 120);
        if (lanes.payout == 0) (recipients, shares) = (new address[](0), new uint16[](0));
        bytes memory moduleConfig = fee == 0 ? bytes("") : _laneConfig(lanes.payout, lanes.reward, recipients, shares);
        LaunchFactory.LaunchConfig memory config = _cfgFor(_quoteOf(kind), cap, fee, moduleConfig);
        LaunchFactory.TokenConfig memory tokenConfig = _token("OK");
        tokenConfig.name = _text(1 + (seed >> 150) % 64, "N");
        tokenConfig.symbol = _text(1 + (seed >> 160) % 16, "S");

        address token = _launchRaw(tokenConfig, config);

        Types.Market memory market = d.marketCore.market(token);
        assertEq(market.token, token, "token");
        assertEq(market.creator, creator, "creator");
        assertEq(market.quote, _quoteOf(kind), "quote");
        assertEq(market.startCap, cap, "start cap as stated");
        assertEq(market.projectFeeBps, fee, "creator fee");
        assertEq(market.module != address(0), fee != 0, "a module exists exactly when there is a creator fee");
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY, "supply");
        assertEq(
            ERC20(token).balanceOf(address(d.adapter)) + ERC20(token).balanceOf(address(manager)),
            TOTAL_SUPPLY,
            "the whole supply sits in the pool manager and the adapter"
        );
        assertGt(d.adapter.marketLiquidity(token).launch.liquidity, 0, "the launch position has liquidity");
        assertEq(ERC20(token).name(), tokenConfig.name, "name");
        assertEq(ERC20(token).symbol(), tokenConfig.symbol, "symbol");
        if (fee != 0) {
            MarketModule module = MarketModule(payable(market.module));
            assertEq(module.market(), token, "module market");
            assertEq(module.startCap(), cap, "module start cap");
            assertEq(module.recipientCount(), lanes.payout == 0 ? 0 : recipients.length, "wallets");
            (uint16 payout, uint16 reward, bool hasRewardToken, uint8 target) = module.laneConfig();
            assertEq(payout, lanes.payout, "payout lane");
            assertEq(reward, lanes.reward, "reward lane");
            assertEq(hasRewardToken, lanes.reward != 0, "holder rewards on exactly when there is a reward share");
            assertEq(target, 0, "the payout lane starts with the Creator Wallets");
            assertEq(module.manager(), lanes.payout == 0 ? address(0) : creator, "the creator manages the wallets");
        }
    }

    // ---------------------------------------------------------------- invalid configurations

    /// @dev Breaks exactly one rule of a valid launch, chosen by `seed`; the launch must be refused with that rule's error.
    function testFuzz_randomInvalidConfigsNeverLaunch(uint256 seed, uint256 raw) public {
        uint256 rule = seed % 13;
        LaunchFactory.LaunchConfig memory config = _base();
        (address[] memory recipients, uint16[] memory shares) = _oneRecipient(creatorWallet);
        bytes4 selector = LaunchFactory.InvalidLaunch.selector;

        if (rule == 0) {
            // A creator fee that is not a whole percent up to 3%.
            uint256 bad = raw % 20_000;
            if (bad % 100 == 0 && bad <= 300) bad += 1;
            config.projectFeeBps = uint16(bad);
            selector = LaunchFactory.InvalidProjectFee.selector;
        } else if (rule == 1) {
            // No creator fee, yet a module configuration.
            config.projectFeeBps = 0;
        } else if (rule == 2) {
            // Lane shares that do not add up to 10,000.
            uint256 payout = raw % 10_001;
            uint256 reward = (raw >> 16) % 10_001;
            if (payout + reward == BPS) reward += 1;
            config.moduleConfig = _laneConfig(uint16(payout), uint16(reward), recipients, shares);
            selector = MarketModule.InvalidModuleConfig.selector;
        } else if (rule == 3) {
            // Wallet shares that do not add up to 10,000.
            shares[0] = uint16(raw % 10_000);
            if (shares[0] == 0) shares[0] = 1;
            config.moduleConfig = _laneConfig(5_000, 5_000, recipients, shares);
            selector = MarketModule.InvalidModuleConfig.selector;
        } else if (rule == 4) {
            // More wallets than shares, or the other way round.
            address[] memory two = new address[](2);
            (two[0], two[1]) = (creatorWallet, alice);
            uint16[] memory one = new uint16[](1);
            one[0] = 10_000;
            config.moduleConfig =
                raw % 2 == 0 ? _laneConfig(5_000, 5_000, two, one) : _laneConfig(5_000, 5_000, recipients, new uint16[](2));
            selector = MarketModule.InvalidModuleConfig.selector;
        } else if (rule == 5) {
            // Six or more wallets.
            uint256 count = 6 + raw % 3;
            address[] memory many = new address[](count);
            uint16[] memory manyShares = new uint16[](count);
            for (uint256 i; i < count; ++i) {
                many[i] = address(uint160(0xD0000 + i));
                manyShares[i] = uint16(BPS / count);
            }
            manyShares[count - 1] += uint16(BPS - (BPS / count) * count);
            config.moduleConfig = _laneConfig(5_000, 5_000, many, manyShares);
            selector = MarketModule.InvalidModuleConfig.selector;
        } else if (rule == 6) {
            // A zero wallet, a zero share or the same wallet twice.
            address[] memory two = new address[](2);
            uint16[] memory twoShares = new uint16[](2);
            (two[0], two[1]) = (creatorWallet, alice);
            (twoShares[0], twoShares[1]) = (5_000, 5_000);
            uint256 kind = raw % 3;
            if (kind == 0) two[1] = address(0);
            else if (kind == 1) (twoShares[0], twoShares[1]) = (0, 10_000);
            else two[1] = creatorWallet;
            config.moduleConfig = _laneConfig(5_000, 5_000, two, twoShares);
            selector = MarketModule.InvalidModuleConfig.selector;
        } else if (rule == 7) {
            // A payout share with no wallets, or wallets with no payout share.
            config.moduleConfig =
                raw % 2 == 0 ? _laneConfig(5_000, 5_000, new address[](0), new uint16[](0)) : _laneConfig(0, 10_000, recipients, shares);
            selector = MarketModule.InvalidModuleConfig.selector;
        } else if (rule == 8) {
            // A stated start cap outside what a launch may state.
            uint256 bad = raw % 2 == 0 ? raw % MIN_START_CAP : uint256(type(uint112).max) + 1 + (raw >> 8) % type(uint112).max;
            config.quotePrice = abi.encode(bad);
            selector = LaunchCurve.InvalidStartingMarketCap.selector;
        } else if (rule == 9) {
            // No stated start cap and no bound on the one the pools give.
            config.quotePrice = raw % 2 == 0 ? bytes("") : new bytes(1 + (raw >> 8) % 31);
            selector = LaunchFactory.StartCapNotStated.selector;
        } else if (rule == 10) {
            // A module configuration too short to be one, with a creator fee that needs it.
            config.moduleConfig = new bytes(raw % 128);
        } else if (rule == 11) {
            // A token name or symbol that is empty or too long.
            LaunchFactory.TokenConfig memory tokenConfig = _token("BAD");
            uint256 which = raw % 4;
            if (which == 0) tokenConfig.name = "";
            else if (which == 1) tokenConfig.symbol = "";
            else if (which == 2) tokenConfig.name = _text(65 + (raw >> 8) % 64, "N");
            else tokenConfig.symbol = _text(17 + (raw >> 8) % 64, "S");
            vm.expectRevert(LaunchFactory.InvalidMetadata.selector);
            _launchRaw(tokenConfig, config);
            return;
        } else {
            // A lock or vest on a launch that does not go through the router.
            if (raw % 2 == 0) config.lockDuration = uint32(1 + raw % 1_000_000);
            else config.vestDuration = uint32(1 + raw % 1_000_000);
        }
        _expectRefusal(selector, config);
    }

    /// @dev A starting market cap in dollars below the single-chain minimum ($2,000) is refused whatever the stated start cap.
    function testFuzz_startingMarketCapBelowTheMinimumIsRefused(uint256 raw) public {
        LaunchFactory.LaunchConfig memory config = _base();
        config.startingMarketCapUsd = raw % d.curves.MIN_STARTING_MARKET_CAP_USD();
        _expectRefusal(LaunchCurve.InvalidStartingMarketCap.selector, config);
    }
}
