// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchRegistry} from "../../../src/core/LaunchRegistry.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev What a launch may choose: token types, creator fees, quotes, adapters and market hooks, and who may change those lists.
contract LaunchRegistryTest is LaunchBase {
    bytes32 internal constant OTHER_TYPE = keccak256("OTHER_TEST_TYPE");

    function _unauthorized(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
    }

    function _type(address module, uint16 protocolFee, uint8 mask, bool ownerOnly, bool enabled)
        internal
        view
        returns (LaunchRegistry.TokenType memory)
    {
        return LaunchRegistry.TokenType(module, protocolFee, mask, d.registry.TOKEN_UNIFIED(), ownerOnly, enabled, address(d.marketTokens));
    }

    function _setType(bytes32 id, LaunchRegistry.TokenType memory t) internal {
        vm.prank(owner);
        d.registry.setTokenType(id, t);
    }

    function _launchExpecting(address who, LaunchFactory.LaunchConfig memory config, bytes memory error) internal {
        vm.prank(who);
        vm.expectRevert(error);
        d.factory.launch(_token("REG"), config);
    }

    // ---------------------------------------------------------------- what the deploy registers

    function test_deployRegistersTheUnifiedTypeAndTheAdapter() public view {
        (address module, uint16 protocolFee, uint8 mask, uint8 kind, bool ownerOnly, bool enabled, address deployer) =
            d.registry.tokenTypes(TypeIds.UNIFIED);
        assertEq(module, address(d.marketModule));
        assertEq(protocolFee, 100);
        assertEq(mask, 0x0F);
        assertEq(kind, d.registry.TOKEN_UNIFIED());
        assertFalse(ownerOnly);
        assertTrue(enabled);
        assertEq(deployer, address(d.marketTokens));
        assertEq(d.registry.adapters(ADAPTER_ID), address(d.adapter));
        assertTrue(d.registry.openQuotes());
        assertTrue(d.registry.listedQuote(address(0)));
        assertTrue(d.registry.quoteAllowed(address(0)));
    }

    // ---------------------------------------------------------------- creator fee mask

    function _lanesFor(uint16 fee) internal view returns (bytes memory) {
        return fee == 0 ? bytes("") : _lanes(10_000, 0);
    }

    function test_creatorFeesOfZeroOneTwoAndThreePercentAreAccepted() public {
        uint16[4] memory fees = [uint16(0), 100, 200, 300];
        for (uint256 i; i < fees.length; ++i) {
            address token = _launch(creator, "FEE", _cfg(fees[i], _lanesFor(fees[i])));
            assertEq(d.marketCore.market(token).projectFeeBps, fees[i]);
            assertEq(d.marketCore.market(token).protocolFeeBps, fees[i] == 0 ? 10 : 100);
        }
    }

    function test_creatorFeesOtherThanWholePercentsUpToThreeAreRefused() public {
        uint16[8] memory fees = [uint16(1), 50, 99, 101, 150, 301, 400, 10_000];
        for (uint256 i; i < fees.length; ++i) {
            _launchExpecting(creator, _cfg(fees[i], _lanes(10_000, 0)), abi.encodeWithSelector(LaunchFactory.InvalidProjectFee.selector));
        }
        _launchExpecting(
            creator, _cfg(type(uint16).max, _lanes(10_000, 0)), abi.encodeWithSelector(LaunchFactory.InvalidProjectFee.selector)
        );
    }

    function test_aTypeMaskLimitsWhichCreatorFeesItAllows() public {
        // Mask 0b0101 allows 0% and 2% only.
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x05, false, true));
        LaunchFactory.LaunchConfig memory config = _cfg(200, _lanes(10_000, 0));
        config.typeId = OTHER_TYPE;
        _launch(creator, "M2", config);
        config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        _launch(creator, "M0", config);
        for (uint16 fee = 100; fee <= 300; fee += 200) {
            config = _cfg(fee, _lanes(10_000, 0));
            config.typeId = OTHER_TYPE;
            _launchExpecting(creator, config, abi.encodeWithSelector(LaunchFactory.InvalidProjectFee.selector));
        }
    }

    function test_aTypeWithNoModuleAllowsOnlyAZeroCreatorFee() public {
        _setType(OTHER_TYPE, _type(address(0), 100, 0x0F, false, true));
        LaunchFactory.LaunchConfig memory config = _cfg(100, _lanes(10_000, 0));
        config.typeId = OTHER_TYPE;
        _launchExpecting(creator, config, abi.encodeWithSelector(LaunchFactory.InvalidProjectFee.selector));
        config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        address token = _launch(creator, "NOM", config);
        assertEq(d.marketCore.market(token).module, address(0));
    }

    function test_aTypesProtocolFeeIsCopiedIntoTheMarket() public {
        _setType(OTHER_TYPE, _type(address(d.marketModule), 40, 0x0F, false, true));
        LaunchFactory.LaunchConfig memory config = _cfg(100, _lanes(10_000, 0));
        config.typeId = OTHER_TYPE;
        address token = _launch(creator, "PF", config);
        assertEq(d.marketCore.market(token).protocolFeeBps, 40);
        assertEq(d.marketCore.market(token).typeId, OTHER_TYPE);
        // Changing the type afterwards does not touch the live market.
        _setType(OTHER_TYPE, _type(address(d.marketModule), 90, 0x0F, false, true));
        assertEq(d.marketCore.market(token).protocolFeeBps, 40);
    }

    // ---------------------------------------------------------------- type state

    function test_unknownAndDisabledTypesAreRefused() public {
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.typeId = keccak256("NOT A TYPE");
        _launchExpecting(creator, config, abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
        config.typeId = TypeIds.OMNICHAIN;
        (,,,,, bool omnichainEnabled,) = d.registry.tokenTypes(TypeIds.OMNICHAIN);
        if (omnichainEnabled) return;
        _launchExpecting(creator, config, abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
    }

    function test_aDisabledTypeIsRefusedUntilItIsEnabledAgain() public {
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x0F, false, false));
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        _launchExpecting(creator, config, abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x0F, false, true));
        _launch(creator, "ENA", config);
    }

    function test_anOwnerOnlyTypeLaunchesForTheOwnerAndNobodyElse() public {
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x0F, true, true));
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        _launchExpecting(creator, config, abi.encodeWithSelector(LaunchFactory.OwnerOnly.selector));
        address token = _launch(owner, "OWN", config);
        assertEq(d.marketCore.market(token).creator, owner);
        // The owner launching for someone else (through `launchFor`) is allowed too.
        vm.prank(owner);
        (address forCreator,) = d.factory.launchFor(creator, _token("OWF"), config, false);
        assertEq(d.marketCore.market(forCreator).creator, creator);
    }

    function test_setTokenTypeRefusesInvalidDefinitions() public {
        vm.startPrank(owner);
        LaunchRegistry.TokenType memory good = _type(address(d.marketModule), 100, 0x0F, false, true);
        bytes memory invalid = abi.encodeWithSelector(LaunchRegistry.InvalidValue.selector);

        vm.expectRevert(invalid);
        d.registry.setTokenType(bytes32(0), good);

        LaunchRegistry.TokenType memory t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.protocolFeeBps = 101;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.projectFeeMask = 0;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.projectFeeMask = 0x10;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.tokenKind = 5;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.tokenDeployer = makeAddr("no code");
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.moduleImplementation = makeAddr("no code");
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        // A module implementation that cannot receive the native coin would never be paid its fees.
        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.moduleImplementation = address(d.registry);
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        // The limits themselves are accepted.
        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.protocolFeeBps = 100;
        t.projectFeeMask = 0x0F;
        t.tokenKind = d.registry.TOKEN_UNIFIED();
        d.registry.setTokenType(OTHER_TYPE, t);
        vm.stopPrank();
    }

    function test_setTokenTypeEmitsTheTypeEvent() public {
        LaunchRegistry.TokenType memory t = _type(address(d.marketModule), 70, 0x03, true, true);
        vm.expectEmit(true, false, false, true, address(d.registry));
        emit LaunchRegistry.TokenTypeSet(
            OTHER_TYPE, address(d.marketModule), 70, 0x03, d.registry.TOKEN_UNIFIED(), true, true, address(d.marketTokens)
        );
        _setType(OTHER_TYPE, t);
    }

    // ---------------------------------------------------------------- quotes

    function test_listedAndOpenQuotesAreAllowedAndTheNativeCoinOnlyWhenListed() public {
        assertTrue(d.registry.quoteAllowed(address(quote18)), "open quotes allow any contract");
        vm.startPrank(owner);
        d.registry.setOpenQuotes(false);
        assertFalse(d.registry.quoteAllowed(address(quote18)));
        d.registry.setListedQuote(address(quote18), true);
        assertTrue(d.registry.quoteAllowed(address(quote18)));
        d.registry.setListedQuote(address(0), false);
        assertFalse(d.registry.quoteAllowed(address(0)));
        d.registry.setOpenQuotes(true);
        assertFalse(d.registry.quoteAllowed(address(0)), "the native coin is never an open quote");
        vm.stopPrank();
    }

    function test_launchWithAQuoteTheRegistryDoesNotAllowIsRefused() public {
        vm.prank(owner);
        d.registry.setOpenQuotes(false);
        _launchExpecting(
            creator, _cfgFor(address(quote18), 5_000 ether, 0, ""), abi.encodeWithSelector(LaunchFactory.QuoteNotAllowed.selector)
        );
        vm.prank(owner);
        d.registry.setListedQuote(address(quote18), true);
        _launch(creator, "LST", _cfgFor(address(quote18), 5_000 ether, 0, ""));
    }

    function test_aDeniedQuoteIsRefusedWhetherListedOrOpen() public {
        vm.startPrank(owner);
        d.registry.setListedQuote(address(quote18), true);
        d.registry.setDeniedQuote(address(quote18), true);
        d.registry.setDeniedQuote(address(0), true);
        vm.stopPrank();
        assertFalse(d.registry.quoteAllowed(address(quote18)));
        assertFalse(d.registry.quoteAllowed(address(0)));
        _launchExpecting(
            creator, _cfgFor(address(quote18), 5_000 ether, 0, ""), abi.encodeWithSelector(LaunchFactory.QuoteNotAllowed.selector)
        );
        _launchExpecting(creator, _cfg(0, ""), abi.encodeWithSelector(LaunchFactory.QuoteNotAllowed.selector));
        vm.prank(owner);
        d.registry.setDeniedQuote(address(quote18), false);
        _launch(creator, "UND", _cfgFor(address(quote18), 5_000 ether, 0, ""));
    }

    function test_anAddressWithoutCodeIsNeverAnOpenQuoteAndCannotBeListed() public {
        address eoa = makeAddr("not a token");
        assertFalse(d.registry.quoteAllowed(eoa));
        _launchExpecting(creator, _cfgFor(eoa, 5_000 ether, 0, ""), abi.encodeWithSelector(LaunchFactory.QuoteNotAllowed.selector));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(LaunchRegistry.InvalidValue.selector));
        d.registry.setListedQuote(eoa, true);
        // Unlisting and listing the native coin need no code.
        vm.startPrank(owner);
        d.registry.setListedQuote(eoa, false);
        d.registry.setListedQuote(address(0), true);
        vm.stopPrank();
    }

    function test_aLiveMarketKeepsTradingWhenItsQuoteIsDeniedLater() public {
        address token = _launch(creator, "LIV", _cfgFor(address(quote18), 5_000 ether, 0, ""));
        _pastLaunchLimits();
        vm.prank(owner);
        d.registry.setDeniedQuote(address(quote18), true);
        assertGt(_buy(token, alice, 10 ether), 0);
    }

    // ---------------------------------------------------------------- adapters and market hooks

    function test_adapterIdsPointAtAdaptersAndRemovingOneStopsNewLaunches() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(LaunchRegistry.InvalidValue.selector));
        d.registry.setAdapter(bytes32(0), address(d.adapter));
        d.registry.setAdapter(ADAPTER_ID, address(0));
        vm.stopPrank();
        assertEq(d.registry.adapters(ADAPTER_ID), address(0));
        _launchExpecting(creator, _cfg(0, ""), abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
        vm.prank(owner);
        d.registry.setAdapter(ADAPTER_ID, address(d.adapter));
        _launch(creator, "ADP", _cfg(0, ""));
    }

    function test_marketHookApprovalValidatesTheAddress() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(LaunchRegistry.InvalidValue.selector));
        d.registry.setMarketHook(address(0), true);
        vm.expectRevert(abi.encodeWithSelector(LaunchRegistry.InvalidValue.selector));
        d.registry.setMarketHook(address(0), false);
        vm.expectRevert(abi.encodeWithSelector(LaunchRegistry.InvalidValue.selector));
        d.registry.setMarketHook(makeAddr("no code"), true);
        d.registry.setMarketHook(address(d.marketModule), true);
        assertTrue(d.registry.approvedMarketHook(address(d.marketModule)));
        d.registry.setMarketHook(address(d.marketModule), false);
        assertFalse(d.registry.approvedMarketHook(address(d.marketModule)));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- owner only

    function test_everyRegistrySetterIsOwnerOnly() public {
        LaunchRegistry r = d.registry;
        LaunchRegistry.TokenType memory t = _type(address(d.marketModule), 100, 0x0F, false, true);
        address[2] memory callers = [alice, creator];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setTokenType(OTHER_TYPE, t);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setAdapter(ADAPTER_ID, address(d.adapter));
            vm.expectRevert(_unauthorized(callers[i]));
            r.setMarketHook(address(d.marketModule), true);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setListedQuote(address(quote18), true);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setDeniedQuote(address(quote18), true);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setOpenQuotes(false);
            vm.stopPrank();
        }
        assertTrue(r.openQuotes());
    }

    function test_factorySettersAreOwnerOnlyAndPauseStopsLaunchesOnly() public {
        LaunchFactory f = d.factory;
        vm.startPrank(alice);
        vm.expectRevert(_unauthorized(alice));
        f.setLaunchesPaused(true);
        vm.expectRevert(_unauthorized(alice));
        f.setPveSigner(alice);
        vm.expectRevert(_unauthorized(alice));
        f.setHolderPayoutMinimumUsd(1);
        vm.stopPrank();

        address live = _launchPlain("LIV");
        vm.prank(owner);
        f.setLaunchesPaused(true);
        _launchExpecting(creator, _cfg(0, ""), abi.encodeWithSelector(LaunchFactory.LaunchesPaused.selector));
        assertGt(_buy(live, alice, 1 ether), 0, "trading on a live market is never paused");
        vm.prank(owner);
        f.setLaunchesPaused(false);
        _launch(creator, "RES", _cfg(0, ""));
    }

    function test_factoryConfigureWorksOnceOnly() public {
        LaunchFactory f = d.factory;
        (address mc, address reg, address cur, address pm, address td) = _wiring();
        assertEq(mc, address(d.marketCore));
        assertEq(reg, address(d.registry));
        assertEq(cur, address(d.curves));
        assertEq(pm, address(manager));
        assertEq(td, address(d.marketTokens));
        assertEq(f.launchRouter(), address(d.router));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(LaunchFactory.AlreadyConfigured.selector));
        f.configure(_wire(address(d.marketTokens)), address(d.router));
        vm.prank(alice);
        vm.expectRevert(_unauthorized(alice));
        f.configure(_wire(address(d.marketTokens)), address(d.router));
    }

    function _wire(address tokenDeployer) internal view returns (LaunchFactory.Wiring memory) {
        return LaunchFactory.Wiring(d.marketCore, d.registry, d.curves, address(manager), tokenDeployer);
    }

    function test_factoryConfigureRefusesIncompleteWiring() public {
        LaunchFactory fresh = new LaunchFactory(owner);
        vm.startPrank(owner);
        // The core does not list this factory as a registrar.
        vm.expectRevert(abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
        fresh.configure(_wire(address(d.marketTokens)), address(d.router));
        d.marketCore.setRegistrar(address(fresh), true);
        vm.expectRevert(abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
        fresh.configure(_wire(address(d.marketTokens)), address(0));
        vm.expectRevert(abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
        fresh.configure(_wire(makeAddr("no code")), address(d.router));
        fresh.configure(_wire(address(d.marketTokens)), address(d.router));
        vm.stopPrank();
    }

    function _wiring() internal view returns (address, address, address, address, address) {
        (bool ok, bytes memory data) = address(d.factory).staticcall(abi.encodeWithSignature("wiring()"));
        require(ok, "wiring() reverted");
        return abi.decode(data, (address, address, address, address, address));
    }

    function test_adapterIsBoundToTheFactoryOnce() public view {
        assertEq(d.adapter.factory(), address(d.factory));
        UniswapV4Adapter a = d.adapter;
        assertEq(address(a.poolManager()), address(manager));
        assertEq(a.hook(), address(d.hook));
        assertEq(a.tickSpacing(), 60);
    }
}
