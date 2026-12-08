// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchRegistry} from "../../../src/core/LaunchRegistry.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The events of a launch carry the values of the market that was created.
contract LaunchEventsTest is LaunchBase {
    function _find(Vm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (Vm.Log memory found, uint256 count) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic0) {
                if (count == 0) found = logs[i];
                ++count;
            }
        }
    }

    function _launchRecorded(string memory symbol, LaunchFactory.LaunchConfig memory config)
        internal
        returns (address token, Vm.Log[] memory logs)
    {
        vm.recordLogs();
        token = _launch(creator, symbol, config);
        logs = vm.getRecordedLogs();
    }

    function test_launchEventCarriesTheMarketsValues() public {
        LaunchFactory.LaunchConfig memory config = _cfg(200, _lanes(5_000, 5_000));
        (address token, Vm.Log[] memory logs) = _launchRecorded("EV1", config);
        (Vm.Log memory log, uint256 count) = _find(logs, address(d.factory), LaunchFactory.Launch.selector);
        assertEq(count, 1, "exactly one Launch event");
        // The event has no limits field: its signature ends with the price, and the data is exactly the listed values.
        assertEq(
            LaunchFactory.Launch.selector,
            keccak256(
                "Launch(address,address,bytes32,string,string,string,address,address,address,bytes32,uint16,uint16,uint256,uint256,uint160)"
            )
        );
        assertEq(address(uint160(uint256(log.topics[1]))), token);
        assertEq(address(uint160(uint256(log.topics[2]))), creator);
        assertEq(log.topics[3], d.marketCore.market(token).marketId);
        assertEq(log.topics.length, 4);
        address module = d.marketCore.market(token).module;
        assertTrue(module != address(0));
        bytes memory expected = abi.encode(
            "Test Token",
            "EV1",
            "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi",
            address(0),
            address(d.adapter),
            module,
            TypeIds.UNIFIED,
            uint16(100),
            uint16(200),
            uint256(2_800 ether),
            START_CAP,
            _sqrtPrice(token)
        );
        assertEq(log.data, expected, "the event's data is exactly the market's values, with the pool's price before any trade");
    }

    function test_launchEventForAnErc20QuoteAndNoFee() public {
        (address token, Vm.Log[] memory logs) = _launchRecorded("EV2", _cfgFor(address(quote6), 5_000e6, 0, ""));
        (Vm.Log memory log,) = _find(logs, address(d.factory), LaunchFactory.Launch.selector);
        (,,, address quote,, address module,,, uint16 projectFeeBps,, uint256 startCap,) =
            abi.decode(log.data, (string, string, string, address, address, address, bytes32, uint16, uint16, uint256, uint256, uint160));
        assertEq(quote, address(quote6));
        assertEq(module, address(0), "a 0% market has no module");
        assertEq(projectFeeBps, 0);
        assertEq(startCap, 5_000e6);
        assertEq(address(uint160(uint256(log.topics[1]))), token);
    }

    function test_marketRegisteredEventMatchesTheRecord() public {
        LaunchFactory.LaunchConfig memory config = _cfgFor(address(quote18), 7_000 ether, 0, "");
        (address token, Vm.Log[] memory logs) = _launchRecorded("EV3", config);
        (Vm.Log memory log, uint256 count) = _find(logs, address(d.marketCore), MarketCore.MarketRegistered.selector);
        assertEq(count, 1);
        assertEq(address(uint160(uint256(log.topics[1]))), token);
        assertEq(address(uint160(uint256(log.topics[2]))), address(quote18));
        assertEq(address(uint160(uint256(log.topics[3]))), creator);
        (
            bytes32 marketId,
            address adapter,
            address module,
            address marketHook,
            uint16 p,
            uint16 c,
            bytes32 typeId,
            uint256 usd,
            uint256 startCap
        ) = abi.decode(log.data, (bytes32, address, address, address, uint16, uint16, bytes32, uint256, uint256));
        assertEq(marketId, d.marketCore.market(token).marketId);
        assertEq(adapter, address(d.adapter));
        assertEq(module, address(0));
        assertEq(marketHook, address(0));
        assertEq(p, 10, "a 0% creator fee pays the lower platform fee");
        assertEq(c, 0);
        assertEq(typeId, TypeIds.UNIFIED);
        assertEq(usd, 2_800 ether);
        assertEq(startCap, 7_000 ether);
    }

    function test_adapterLaunchMarketCreatedEventMatchesThePosition() public {
        (address token, Vm.Log[] memory logs) = _launchRecorded("EV4", _cfg(0, ""));
        (Vm.Log memory log, uint256 count) = _find(logs, address(d.adapter), UniswapV4Adapter.LaunchMarketCreated.selector);
        assertEq(count, 1);
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        assertEq(address(uint160(uint256(log.topics[1]))), token);
        assertEq(log.topics[2], m.marketId);
        assertEq(address(uint160(uint256(log.topics[3]))), address(0));
        (uint256 startCap, uint128 liquidity, uint160 sqrtPrice, int24 lower, int24 upper) =
            abi.decode(log.data, (uint256, uint128, uint160, int24, int24));
        assertEq(startCap, START_CAP);
        assertEq(liquidity, m.launch.liquidity);
        assertEq(sqrtPrice, _sqrtPrice(token));
        assertEq(lower, m.launch.lower);
        assertEq(upper, m.launch.upper);
    }

    function test_hookRegistersThePoolOnce() public {
        (address token, Vm.Log[] memory logs) = _launchRecorded("EV5", _cfg(0, ""));
        (Vm.Log memory log, uint256 count) = _find(logs, address(d.hook), MaxxingHook.PoolRegistered.selector);
        assertEq(count, 1);
        assertEq(address(uint160(uint256(log.topics[1]))), token);
        assertEq(d.hook.marketIdByToken(token), d.marketCore.market(token).marketId);
    }

    function test_moduleConfiguredEventCarriesTheLanesAndWallets() public {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 10_000);
        _assertConfigured("EV6", 300, _lanes(4_000, 6_000), creator, 4_000, 6_000, wallets, shares, bytes32(0), 0);
    }

    function test_moduleConfiguredEventForAPayoutOnlyLaunch() public {
        address[] memory wallets = new address[](2);
        uint16[] memory shares = new uint16[](2);
        (wallets[0], shares[0]) = (alice, 7_500);
        (wallets[1], shares[1]) = (bob, 2_500);
        bytes memory config = abi.encode(MarketModule.Config(10_000, 0, bytes32(0), wallets, shares));
        _assertConfigured("EV6A", 200, config, creator, 10_000, 0, wallets, shares, bytes32(0), 0);
    }

    function test_moduleConfiguredEventForARewardOnlyLaunch() public {
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        // With no payout lane nobody manages wallets, so the manager field is zero.
        _assertConfigured("EV6B", 200, _lanes(0, 10_000), address(0), 0, 10_000, none, noShares, bytes32(0), 0);
    }

    function test_moduleConfiguredEventForASocialHandleLaunch() public {
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        bytes32 handle = keccak256("handle");
        bytes memory config = abi.encode(MarketModule.Config(6_000, 4_000, handle, none, noShares));
        // The Social Handle is claimed later, so there is no manager and the claim runs for the 3 day window the fixture sets.
        _assertConfigured("EV6C", 200, config, address(0), 6_000, 4_000, none, noShares, handle, uint64(vm.getBlockTimestamp() + 3 days));
    }

    /// @dev Launches with `moduleConfig` and checks the one `MarketConfigured` event: exact topics and exact data.
    function _assertConfigured(
        string memory symbol,
        uint16 fee,
        bytes memory moduleConfig,
        address expectedManager,
        uint16 payout,
        uint16 reward,
        address[] memory recipients,
        uint16[] memory shares,
        bytes32 identity,
        uint64 deadline
    ) internal {
        (address token, Vm.Log[] memory logs) = _launchRecorded(symbol, _cfg(fee, moduleConfig));
        (Vm.Log memory log, uint256 count) = _find(logs, address(d.marketCore), MarketCore.MarketConfigured.selector);
        assertEq(count, 1, "exactly one MarketConfigured event");
        assertEq(
            MarketCore.MarketConfigured.selector,
            keccak256("MarketConfigured(address,address,address,uint16,uint16,uint8,address[],uint16[],bytes32,uint64)")
        );
        assertEq(log.topics.length, 3);
        assertEq(address(uint160(uint256(log.topics[1]))), token);
        assertEq(address(uint160(uint256(log.topics[2]))), d.marketCore.market(token).module);
        assertEq(log.data, abi.encode(expectedManager, payout, reward, uint8(0), recipients, shares, identity, deadline));
    }

    function test_noModuleEventsForAMarketWithoutAFee() public {
        (, Vm.Log[] memory logs) = _launchRecorded("EV7", _cfg(0, ""));
        (, uint256 count) = _find(logs, address(d.marketCore), MarketCore.MarketConfigured.selector);
        assertEq(count, 0);
    }

    function test_routerLaunchAndBuyEventCarriesTheBuy() public {
        vm.recordLogs();
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy{value: 1 ether}(_token("EV8"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (Vm.Log memory log, uint256 count) = _find(logs, address(d.router), MaxxingRouter.LaunchAndBuy.selector);
        assertEq(count, 1);
        assertEq(address(uint160(uint256(log.topics[1]))), token);
        assertEq(address(uint160(uint256(log.topics[2]))), creator);
        (uint256 quoteSpent, uint256 tokensOut) = abi.decode(log.data, (uint256, uint256));
        assertEq(quoteSpent, spent);
        assertEq(tokensOut, bought);
        assertEq(spent, 1 ether);
        (, count) = _find(logs, address(d.factory), LaunchFactory.Launch.selector);
        assertEq(count, 1, "the factory's Launch event is emitted once");
    }

    function test_routerLaunchWithNoBuyEmitsZeroes() public {
        vm.recordLogs();
        vm.prank(creator);
        (address token,,) = d.router.launchAndBuy(_token("EV9"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (Vm.Log memory log, uint256 count) = _find(logs, address(d.router), MaxxingRouter.LaunchAndBuy.selector);
        assertEq(count, 1);
        assertEq(address(uint160(uint256(log.topics[1]))), token);
        (uint256 quoteSpent, uint256 tokensOut) = abi.decode(log.data, (uint256, uint256));
        assertEq(quoteSpent, 0);
        assertEq(tokensOut, 0);
    }

    function test_registryAndFactorySettersEmitTheirValues() public {
        vm.startPrank(owner);
        vm.expectEmit(true, false, false, true, address(d.registry));
        emit LaunchRegistry.QuoteListed(address(quote18), true);
        d.registry.setListedQuote(address(quote18), true);
        vm.expectEmit(true, false, false, true, address(d.registry));
        emit LaunchRegistry.QuoteDenied(address(quote6), true);
        d.registry.setDeniedQuote(address(quote6), true);
        vm.expectEmit(false, false, false, true, address(d.registry));
        emit LaunchRegistry.OpenQuotesSet(false);
        d.registry.setOpenQuotes(false);
        vm.expectEmit(true, false, false, true, address(d.registry));
        emit LaunchRegistry.AdapterSet(ADAPTER_ID, address(d.adapter));
        d.registry.setAdapter(ADAPTER_ID, address(d.adapter));
        vm.expectEmit(false, false, false, true, address(d.factory));
        emit LaunchFactory.LaunchesPausedSet(true);
        d.factory.setLaunchesPaused(true);
        vm.expectEmit(false, false, false, true, address(d.factory));
        emit LaunchFactory.HolderPayoutMinimumSet(7 ether);
        d.factory.setHolderPayoutMinimumUsd(7 ether);
        vm.stopPrank();
        assertEq(d.factory.holderPayoutMinimumUsd(), 7 ether);
    }
}
