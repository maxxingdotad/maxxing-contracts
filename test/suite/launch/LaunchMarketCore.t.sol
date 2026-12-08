// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {stdError} from "forge-std/StdError.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The market record store: who may register, what a record must hold, trade info, enumeration and the module-only events.
contract LaunchMarketCoreTest is LaunchBase {
    using PoolIdLibrary for PoolKey;

    function _record(address token) internal returns (Types.Market memory m) {
        m.token = token;
        m.launchTimestamp = uint64(vm.getBlockTimestamp());
        m.protocolFeeBps = 100;
        m.quote = address(0);
        m.projectFeeBps = 200;
        m.launchBlock = uint64(vm.getBlockNumber());
        m.adapter = address(d.adapter);
        m.startingMarketCapUsd = 2_800 ether;
        m.creator = creator;
        m.module = makeAddr("module");
        m.marketHook = makeAddr("market hook");
        m.marketId = keccak256("market id");
        m.typeId = TypeIds.UNIFIED;
        m.startCap = START_CAP;
    }

    function _register(Types.Market memory m) internal {
        vm.prank(address(d.factory));
        d.marketCore.register(m);
    }

    // ---------------------------------------------------------------- register

    function test_onlyARegistrarMayRegisterAMarket() public {
        Types.Market memory m = _record(makeAddr("token"));
        address[4] memory callers = [alice, creator, owner, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(MarketCore.NotRegistrar.selector);
            d.marketCore.register(m);
        }
        _register(m);
        assertEq(d.marketCore.market(m.token).creator, creator);
    }

    function test_registerStoresEveryFieldAndEmitsTheEvent() public {
        Types.Market memory m = _record(makeAddr("token"));
        vm.expectEmit(true, true, true, true, address(d.marketCore));
        emit MarketCore.MarketRegistered(
            m.token,
            m.quote,
            m.creator,
            m.marketId,
            m.adapter,
            m.module,
            m.marketHook,
            m.protocolFeeBps,
            m.projectFeeBps,
            m.typeId,
            m.startingMarketCapUsd,
            m.startCap
        );
        _register(m);
        Types.Market memory stored = d.marketCore.market(m.token);
        assertEq(stored.token, m.token);
        assertEq(stored.launchTimestamp, m.launchTimestamp);
        assertEq(stored.protocolFeeBps, m.protocolFeeBps);
        assertEq(stored.quote, m.quote);
        assertEq(stored.projectFeeBps, m.projectFeeBps);
        assertEq(stored.launchBlock, m.launchBlock);
        assertEq(stored.adapter, m.adapter);
        assertEq(stored.startingMarketCapUsd, m.startingMarketCapUsd);
        assertEq(stored.creator, m.creator);
        assertEq(stored.module, m.module);
        assertEq(stored.marketHook, m.marketHook);
        assertEq(stored.marketId, m.marketId);
        assertEq(stored.typeId, m.typeId);
        assertEq(stored.startCap, m.startCap);
    }

    function test_registerRefusesEachMissingRequiredField() public {
        address token = makeAddr("token");
        for (uint256 field; field < 7; ++field) {
            Types.Market memory m = _record(token);
            if (field == 0) m.token = address(0);
            if (field == 1) m.creator = address(0);
            if (field == 2) m.adapter = address(0);
            if (field == 3) m.marketId = bytes32(0);
            if (field == 4) m.typeId = bytes32(0);
            if (field == 5) m.startCap = 0;
            if (field == 6) m.launchTimestamp = 0;
            vm.prank(address(d.factory));
            vm.expectRevert(MarketCore.InvalidMarket.selector);
            d.marketCore.register(m);
        }
        assertEq(d.marketCore.marketCount(), 0);
    }

    function test_registerRefusesATokenThatIsAlreadyRegistered() public {
        Types.Market memory m = _record(makeAddr("token"));
        _register(m);
        vm.prank(address(d.factory));
        vm.expectRevert(MarketCore.AlreadyRegistered.selector);
        d.marketCore.register(m);
        address launched = _launchPlain("DUP");
        m.token = launched;
        vm.prank(address(d.factory));
        vm.expectRevert(MarketCore.AlreadyRegistered.selector);
        d.marketCore.register(m);
    }

    function test_aLaunchedMarketsRecordHoldsTheLaunchFacts() public {
        uint256 blockNumber = vm.getBlockNumber();
        uint256 timestamp = vm.getBlockTimestamp();
        address token = _launch(creator, "REC", _cfg(200, _lanes(5_000, 5_000)));
        Types.Market memory m = d.marketCore.market(token);
        assertEq(m.token, token);
        assertEq(m.creator, creator);
        assertEq(m.quote, address(0));
        assertEq(m.adapter, address(d.adapter));
        assertTrue(m.module != address(0), "a 2% market has a module");
        assertEq(m.marketHook, address(0));
        assertEq(m.protocolFeeBps, 100);
        assertEq(m.projectFeeBps, 200);
        assertEq(m.launchBlock, blockNumber);
        assertEq(m.launchTimestamp, timestamp);
        assertEq(m.marketId, PoolId.unwrap(d.adapter.poolKey(token).toId()), "market id is the pool id of the adapter's key");
        assertEq(m.typeId, TypeIds.UNIFIED);
        assertEq(m.startingMarketCapUsd, 2_800 ether);
        assertEq(m.startCap, START_CAP);
    }

    function test_aMarketWithNoCreatorFeeHasNoModule() public {
        address token = _launchPlain("NOM");
        assertEq(d.marketCore.market(token).module, address(0));
    }

    // ---------------------------------------------------------------- registrars

    function test_registrarSettersAreOwnerOnlyAndValidateTheAddress() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.marketCore.setRegistrar(address(this), true);

        vm.startPrank(owner);
        vm.expectRevert(MarketCore.InvalidMarket.selector);
        d.marketCore.setRegistrar(address(0), true);
        vm.expectRevert(MarketCore.InvalidMarket.selector);
        d.marketCore.setRegistrar(address(0), false);
        vm.expectRevert(MarketCore.InvalidMarket.selector);
        d.marketCore.setRegistrar(makeAddr("no code"), true);
        vm.expectEmit(true, false, false, true, address(d.marketCore));
        emit MarketCore.RegistrarSet(address(this), true);
        d.marketCore.setRegistrar(address(this), true);
        vm.stopPrank();

        assertTrue(d.marketCore.isRegistrar(address(this)));
        Types.Market memory m = _record(makeAddr("token"));
        d.marketCore.register(m);
        assertEq(d.marketCore.marketCount(), 1);
    }

    function test_aRevokedFactoryCannotLaunchAndAnotherRegistrarDoesNotChangeTheFirst() public {
        vm.prank(owner);
        d.marketCore.setRegistrar(address(d.factory), false);
        assertFalse(d.marketCore.isRegistrar(address(d.factory)));
        vm.prank(creator);
        vm.expectRevert(MarketCore.NotRegistrar.selector);
        d.factory.launch(_token("REV"), _cfg(0, ""));
        vm.prank(owner);
        d.marketCore.setRegistrar(address(d.factory), true);
        _launch(creator, "BCK", _cfg(0, ""));
    }

    // ---------------------------------------------------------------- views

    function test_tradeInfoMatchesTheRecord() public {
        address token = _launch(creator, "TRI", _cfgFor(address(quote6), 5_000e6, 0, ""));
        (address quote, address adapter, uint16 protocolFeeBps, uint16 projectFeeBps, uint64 launchTimestamp) =
            d.marketCore.tradeInfo(token);
        Types.Market memory m = d.marketCore.market(token);
        assertEq(quote, address(quote6));
        assertEq(adapter, address(d.adapter));
        assertEq(protocolFeeBps, 10, "a 0% creator fee pays the lower platform fee");
        assertEq(projectFeeBps, 0);
        assertEq(launchTimestamp, m.launchTimestamp);
        assertGt(launchTimestamp, 0);
    }

    function test_tradeInfoAndMarketAreZeroForUnknownTokens() public view {
        address[2] memory unknown = [address(0), address(0xBEEF)];
        for (uint256 i; i < unknown.length; ++i) {
            (address quote, address adapter, uint16 p, uint16 c, uint64 t) = d.marketCore.tradeInfo(unknown[i]);
            assertEq(quote, address(0));
            assertEq(adapter, address(0));
            assertEq(p, 0);
            assertEq(c, 0);
            assertEq(t, 0);
            assertEq(d.marketCore.market(unknown[i]).token, address(0));
        }
    }

    function test_marketsAreEnumeratedInRegistrationOrderOverallAndPerCreator() public {
        address[3] memory tokens;
        tokens[0] = _launch(creator, "EN0", _cfg(0, ""));
        tokens[1] = _launch(alice, "EN1", _cfg(0, ""));
        tokens[2] = _launch(creator, "EN2", _cfg(0, ""));
        MarketCore core = d.marketCore;
        assertEq(core.marketCount(), 3);
        for (uint256 i; i < 3; ++i) {
            assertEq(core.marketAt(i), tokens[i]);
        }
        assertEq(core.creatorMarketCount(creator), 2);
        assertEq(core.creatorMarketCount(alice), 1);
        assertEq(core.creatorMarketCount(bob), 0);
        assertEq(core.creatorMarketAt(creator, 0), tokens[0]);
        assertEq(core.creatorMarketAt(creator, 1), tokens[2]);
        assertEq(core.creatorMarketAt(alice, 0), tokens[1]);
    }

    function test_enumerationPastTheEndReverts() public {
        _launch(creator, "ONE", _cfg(0, ""));
        vm.expectRevert(stdError.indexOOBError);
        d.marketCore.marketAt(1);
        vm.expectRevert(stdError.indexOOBError);
        d.marketCore.creatorMarketAt(creator, 1);
        vm.expectRevert(stdError.indexOOBError);
        d.marketCore.creatorMarketAt(bob, 0);
    }

    // ---------------------------------------------------------------- module-only events

    function test_moduleEventsAcceptOnlyTheMarketsOwnModule() public {
        address token = _launch(creator, "EVT", _cfg(200, _lanes(10_000, 0)));
        address module = d.marketCore.market(token).module;
        MarketCore core = d.marketCore;
        address[] memory accounts = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        (accounts[0], amounts[0]) = (alice, 5);
        address[4] memory callers = [alice, creator, owner, address(d.hook)];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(MarketCore.NotModule.selector);
            core.emitHoldersPaid(token, address(0), accounts, amounts);
            vm.expectRevert(MarketCore.NotModule.selector);
            core.emitPayoutPaid(token, alice, alice, 1);
            vm.expectRevert(MarketCore.NotModule.selector);
            core.emitManagerChanged(token, alice, bob);
            vm.expectRevert(MarketCore.NotModule.selector);
            core.emitCreatorPaid(token, alice, 1);
            vm.expectRevert(MarketCore.NotModule.selector);
            core.emitFeesHeld(token, 1, 1);
            vm.expectRevert(MarketCore.NotModule.selector);
            core.emitAutoPayFailed(token, alice, address(0), 1);
            vm.expectRevert(MarketCore.NotModule.selector);
            core.emitPayoutAccountVerified(token, alice, 1);
            vm.stopPrank();
        }
        vm.expectEmit(true, false, false, true, address(core));
        emit MarketCore.HoldersPaid(token, address(0), accounts, amounts);
        vm.prank(module);
        core.emitHoldersPaid(token, address(0), accounts, amounts);
    }

    function _oneHolder() internal view returns (address[] memory accounts, uint256[] memory amounts) {
        accounts = new address[](1);
        amounts = new uint256[](1);
        (accounts[0], amounts[0]) = (alice, 1);
    }

    function test_aMarketWithNoModuleHasNoEventSender() public {
        address token = _launchPlain("NOE");
        (address[] memory accounts, uint256[] memory amounts) = _oneHolder();
        vm.prank(address(0));
        vm.expectRevert(MarketCore.NotModule.selector);
        d.marketCore.emitHoldersPaid(token, address(0), accounts, amounts);
        vm.prank(alice);
        vm.expectRevert(MarketCore.NotModule.selector);
        d.marketCore.emitHoldersPaid(token, address(0), accounts, amounts);
        vm.expectRevert(MarketCore.NotModule.selector);
        d.marketCore.emitHoldersPaid(address(0xBEEF), address(0), accounts, amounts);
    }

    function test_aModuleCannotEmitForAnotherMarket() public {
        address a = _launch(creator, "MA", _cfg(200, _lanes(10_000, 0)));
        address b = _launch(creator, "MB", _cfg(200, _lanes(10_000, 0)));
        (address[] memory accounts, uint256[] memory amounts) = _oneHolder();
        vm.prank(d.marketCore.market(a).module);
        vm.expectRevert(MarketCore.NotModule.selector);
        d.marketCore.emitHoldersPaid(b, address(0), accounts, amounts);
    }

    function test_protocolReleaseIsFive() public view {
        assertEq(d.marketCore.PROTOCOL_RELEASE(), 5);
        assertEq(d.router.PROTOCOL_RELEASE(), 5);
        assertEq(d.factory.PROTOCOL_RELEASE(), 5);
    }
}
