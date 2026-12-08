// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Vm} from "forge-std/Vm.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {QuoteToken} from "../MaxxingBase.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev The hook's configuration surface after the simplification: `configure` takes three addresses and works once, `configurePool`
///      is for registrars only and has no launch-limit argument, and the fee-free buy, the buyback reference and the launch-limit
///      hooks address are gone (their selectors are not in the contract).
contract HookSurfaceTest is SwapBase {
    MaxxingHook internal fresh;
    address internal token;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "SURFACE");
        // A second hook that nobody has configured yet, at an address that carries the permission bits the constructor checks.
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        address at_ = address(uint160(flags) | (uint160(0x4444) << 144));
        deployCodeTo("MaxxingHook.sol:MaxxingHook", abi.encode(owner, manager, d.marketCore, d.hook.JOB_GAS()), at_);
        fresh = MaxxingHook(payable(at_));
    }

    // ---------------------------------------------------------------- configure

    function test_configureTakesTheLedgerTheAdapterAndTheLaunchRouter() public {
        assertEq(address(fresh.feeLedger()), address(0));
        assertEq(fresh.adapter(), address(0));
        assertEq(fresh.launchRouter(), address(0));
        vm.prank(owner);
        fresh.configure(d.ledger, address(d.adapter), address(d.router));
        assertEq(address(fresh.feeLedger()), address(d.ledger));
        assertEq(fresh.adapter(), address(d.adapter));
        assertEq(fresh.launchRouter(), address(d.router));
    }

    function test_configureCanBeCalledOnlyOnce() public {
        vm.startPrank(owner);
        fresh.configure(d.ledger, address(d.adapter), address(d.router));
        vm.expectRevert(MaxxingHook.InvalidConfig.selector);
        fresh.configure(d.ledger, address(d.adapter), address(d.router));
        // Different values do not get a second try either.
        vm.expectRevert(MaxxingHook.InvalidConfig.selector);
        fresh.configure(FeeLedger(payable(address(0x1234))), address(0x5678), address(0x9abc));
        vm.stopPrank();
        assertEq(address(fresh.feeLedger()), address(d.ledger), "the first values stand");
        assertEq(fresh.launchRouter(), address(d.router));
    }

    function test_configureRefusesEachZeroAddress() public {
        vm.startPrank(owner);
        vm.expectRevert(MaxxingHook.InvalidConfig.selector);
        fresh.configure(FeeLedger(payable(address(0))), address(d.adapter), address(d.router));
        vm.expectRevert(MaxxingHook.InvalidConfig.selector);
        fresh.configure(d.ledger, address(0), address(d.router));
        vm.expectRevert(MaxxingHook.InvalidConfig.selector);
        fresh.configure(d.ledger, address(d.adapter), address(0));
        vm.stopPrank();
        assertEq(address(fresh.feeLedger()), address(0), "a refused call stores nothing, so a good call still works");
        vm.prank(owner);
        fresh.configure(d.ledger, address(d.adapter), address(d.router));
    }

    function test_configureIsForTheOwnerOnly() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        fresh.configure(d.ledger, address(d.adapter), address(d.router));
        vm.prank(address(d.factory));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(d.factory)));
        fresh.configure(d.ledger, address(d.adapter), address(d.router));
    }

    function test_theDeployedHookIsConfiguredAndCannotBeConfiguredAgain() public {
        vm.prank(owner);
        vm.expectRevert(MaxxingHook.InvalidConfig.selector);
        d.hook.configure(d.ledger, address(d.adapter), address(d.router));
    }

    // ---------------------------------------------------------------- configurePool

    function test_configurePoolIsRegistrarOnlyForEveryOtherCaller() public {
        bytes32 id = _marketId(token);
        address[4] memory callers = [alice, owner, address(d.adapter), address(d.router)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(MaxxingHook.Unauthorized.selector);
            d.hook.configurePool(token, id, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);
        }
    }

    function test_aRegistrarConfiguresAPoolOnceWithTheNineArgumentForm() public {
        address made = address(new QuoteToken("MADE", 18));
        PoolKey memory key = PoolKey(Currency.wrap(address(0)), Currency.wrap(made), 0, d.adapter.tickSpacing(), IHooks(address(d.hook)));
        vm.prank(address(d.adapter));
        bytes32 id = d.hook.registerOfficialPool(made, address(0), key);
        address module = makeAddr("module");
        vm.startPrank(address(d.factory));
        d.hook.configurePool(made, id, module, address(0), 100, 200, uint40(vm.getBlockTimestamp()), 7, false);
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.configurePool(made, id, module, address(0), 100, 200, uint40(vm.getBlockTimestamp()), 7, false);
        vm.stopPrank();
        (address quote, address stored) = d.hook.projectFeeDestination(made);
        assertEq(quote, address(0));
        assertEq(stored, module);
    }

    // ---------------------------------------------------------------- selectors that are gone

    function _callAbsent(bytes memory data) internal {
        // Called by the owner, the factory and the module in turn, so that a missing selector, not a refused caller, is what the
        // empty revert shows (a refused caller reverts with an error selector).
        address[3] memory callers = [owner, address(d.factory), d.marketCore.market(token).module];
        for (uint256 i; i < callers.length; ++i) {
            vm.deal(callers[i], 1 ether);
            vm.prank(callers[i]);
            (bool ok, bytes memory ret) = address(d.hook).call{value: 1 wei}(data);
            assertFalse(ok, "the call reverts");
            assertEq(ret.length, 0, "with no error data: the function is not in the contract");
        }
    }

    function test_buyWithoutFeeIsNotOnTheHook() public {
        _callAbsent(abi.encodeWithSignature("buyWithoutFee(address,uint256,uint256)", token, 1 ether, 1));
    }

    function test_theBuybackReferenceIsNotOnTheHook() public {
        _callAbsent(abi.encodeWithSignature("buybackReference(address)", token));
    }

    function test_theLaunchHooksAddressIsNotOnTheHook() public {
        _callAbsent(abi.encodeWithSignature("launchHooks()"));
    }

    function test_theOldFourAddressConfigureIsNotOnTheHook() public {
        _callAbsent(abi.encodeWithSignature("configure(address,address,address,address)", d.ledger, d.adapter, address(1), d.router));
    }

    function test_theOldElevenArgumentConfigurePoolIsNotOnTheHook() public {
        _callAbsent(
            abi.encodeWithSignature(
                "configurePool(address,bytes32,address,address,uint16,uint16,uint16,uint40,uint256,uint256,bool)",
                token,
                _marketId(token),
                address(0),
                address(0),
                100,
                0,
                0,
                uint40(vm.getBlockTimestamp()),
                1,
                1,
                false
            )
        );
    }

    function test_theOldTenArgumentConfigurePoolIsNotOnTheHook() public {
        _callAbsent(
            abi.encodeWithSignature(
                "configurePool(address,bytes32,address,address,uint16,uint16,uint40,uint256,uint256,bool)",
                token,
                _marketId(token),
                address(0),
                address(0),
                100,
                0,
                uint40(vm.getBlockTimestamp()),
                1,
                1,
                false
            )
        );
    }

    function test_thePayoutMinimumFunctionsAreNotOnTheHook() public {
        _callAbsent(abi.encodeWithSignature("payoutMinimumUsd()"));
        _callAbsent(abi.encodeWithSignature("setPayoutMinimumUsd(uint256)", 1 ether));
    }

    function test_noProtocolBuyEventIsEmittedByATrade() public {
        vm.recordLogs();
        vm.prank(alice);
        d.router.buyExactInput{value: _unitOf(QuoteKind.Native) * 50}(
            token, _unitOf(QuoteKind.Native) * 50, 1, alice, vm.getBlockTimestamp(), address(0)
        );
        bytes32 protocolBuy = keccak256("ProtocolBuy(address,address,bytes32,uint256,uint256,uint160)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 buys;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics.length == 0 || logs[i].topics[0] != protocolBuy, "no ProtocolBuy event");
            if (logs[i].emitter == address(d.hook) && logs[i].topics[0] == BUY_TOPIC) ++buys;
        }
        assertEq(buys, 1, "the trade emitted its Buy event");
    }
}
