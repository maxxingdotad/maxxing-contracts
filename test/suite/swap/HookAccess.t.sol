// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {QuoteToken} from "../MaxxingBase.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev Who may call the hook: the pool manager for every callback, the adapter to register a pool, a registrar to configure
///      one, the ledger to redeem, the owner for its setters.
contract HookAccessTest is SwapBase {
    address internal token;
    PoolKey internal key;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "ACCESS");
        key = d.adapter.poolKey(token);
    }

    // ---------------------------------------------------------------- callbacks only from the pool manager

    function test_everyCallbackRefusesACallerThatIsNotThePoolManager() public {
        SwapParams memory swapParams = SwapParams(true, -1, 1);
        ModifyLiquidityParams memory liq = ModifyLiquidityParams(0, 0, 0, 0);
        vm.startPrank(alice);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.beforeInitialize(alice, key, 1);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.afterInitialize(alice, key, 1, 0);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.beforeAddLiquidity(alice, key, liq, "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.beforeRemoveLiquidity(alice, key, liq, "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.afterAddLiquidity(alice, key, liq, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.afterRemoveLiquidity(alice, key, liq, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.beforeSwap(alice, key, swapParams, "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.afterSwap(alice, key, swapParams, BalanceDelta.wrap(0), "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.beforeDonate(alice, key, 1, 1, "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.afterDonate(alice, key, 1, 1, "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.unlockCallback("");
        vm.stopPrank();
    }

    function test_callbacksTheHookDoesNotUseAreNotImplemented() public {
        ModifyLiquidityParams memory liq = ModifyLiquidityParams(0, 0, 0, 0);
        vm.startPrank(address(manager));
        vm.expectRevert(BaseHook.HookNotImplemented.selector);
        d.hook.afterInitialize(alice, key, 1, 0);
        vm.expectRevert(BaseHook.HookNotImplemented.selector);
        d.hook.beforeAddLiquidity(alice, key, liq, "");
        vm.expectRevert(BaseHook.HookNotImplemented.selector);
        d.hook.beforeRemoveLiquidity(alice, key, liq, "");
        vm.expectRevert(BaseHook.HookNotImplemented.selector);
        d.hook.beforeDonate(alice, key, 1, 1, "");
        vm.stopPrank();
    }

    function test_permissionBitsOfTheHookAddressAreExactlyTheIntendedOnes() public view {
        Hooks.Permissions memory p = d.hook.getHookPermissions();
        assertTrue(p.beforeInitialize && p.beforeSwap && p.afterSwap && p.beforeSwapReturnDelta && p.afterSwapReturnDelta);
        assertFalse(p.afterInitialize || p.beforeAddLiquidity || p.afterAddLiquidity || p.beforeRemoveLiquidity || p.afterRemoveLiquidity);
        assertFalse(p.beforeDonate || p.afterDonate || p.afterAddLiquidityReturnDelta || p.afterRemoveLiquidityReturnDelta);
        uint160 expected = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        assertEq(uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK, expected);
    }

    // ---------------------------------------------------------------- pools made with this hook outside the adapter

    function test_aPoolWithThisHookCreatedByAnyoneElseIsRefused() public {
        PoolKey memory other = PoolKey(key.currency0, key.currency1, 0, key.tickSpacing + 1, IHooks(address(d.hook)));
        vm.prank(alice);
        vm.expectRevert(_wrapped(IHooks.beforeInitialize.selector, abi.encodeWithSelector(MaxxingHook.Unauthorized.selector)));
        manager.initialize(other, 1 << 96);
    }

    function test_aPoolWithThisHookForAnUnregisteredPairIsRefused() public {
        PoolKey memory other = PoolKey(Currency.wrap(address(quote6)), Currency.wrap(address(quote18)), 0, 60, IHooks(address(d.hook)));
        (other.currency0, other.currency1) = address(quote6) < address(quote18)
            ? (Currency.wrap(address(quote6)), Currency.wrap(address(quote18)))
            : (Currency.wrap(address(quote18)), Currency.wrap(address(quote6)));
        vm.prank(address(d.adapter));
        vm.expectRevert(_wrapped(IHooks.beforeInitialize.selector, abi.encodeWithSelector(MaxxingHook.Unauthorized.selector)));
        manager.initialize(other, 1 << 96);
    }

    function test_theRegisteredPoolCannotBeInitializedAgain() public {
        // Anyone but the adapter is refused by the hook; the adapter itself by the pool manager, as the pool exists.
        vm.prank(alice);
        vm.expectRevert(_wrapped(IHooks.beforeInitialize.selector, abi.encodeWithSelector(MaxxingHook.Unauthorized.selector)));
        manager.initialize(key, 1 << 96);
        vm.prank(address(d.adapter));
        vm.expectRevert(Pool.PoolAlreadyInitialized.selector);
        manager.initialize(key, 1 << 96);
    }

    function test_aRegisteredButUnconfiguredPoolCannotTrade() public {
        // The adapter registers and initializes a pool for a fresh token; nothing is configured yet.
        address fresh = address(new QuoteToken("FRESH", 18));
        PoolKey memory k = _freshKey(fresh);
        vm.startPrank(address(d.adapter));
        d.hook.registerOfficialPool(fresh, address(0), k);
        manager.initialize(k, 1 << 96);
        vm.stopPrank();
        assertEq(d.hook.poolConfig(_idOf(k)).token, fresh);
        vm.prank(alice);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(MaxxingHook.UnknownPool.selector)));
        swapper.swap{value: 1 ether}(k, SwapParams(true, -1 ether, 4_295_128_740), _settings(), "");
    }

    // ---------------------------------------------------------------- registerOfficialPool

    function test_registerOfficialPoolIsForTheAdapterOnly() public {
        PoolKey memory k = _freshKey(address(new QuoteToken("FAKE", 18)));
        vm.prank(alice);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.registerOfficialPool(address(1), address(0), k);
        vm.prank(address(d.factory));
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.registerOfficialPool(address(1), address(0), k);
    }

    function test_registerOfficialPoolRefusesAKeyThatDoesNotFit() public {
        address fresh = address(new QuoteToken("FAKE", 18));
        PoolKey memory k = _freshKey(fresh);
        vm.startPrank(address(d.adapter));
        // Zero token.
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.registerOfficialPool(address(0), address(0), k);
        // Token equal to the quote.
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.registerOfficialPool(fresh, fresh, k);
        // Another hook in the key.
        PoolKey memory wrongHook = _freshKey(fresh);
        wrongHook.hooks = IHooks(address(1));
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.registerOfficialPool(fresh, address(0), wrongHook);
        // A non-zero LP fee.
        PoolKey memory wrongFee = _freshKey(fresh);
        wrongFee.fee = 3_000;
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.registerOfficialPool(fresh, address(0), wrongFee);
        // A key that does not pair the token with the quote.
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.registerOfficialPool(fresh, address(quote18), k);
        // The token of an existing market.
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.registerOfficialPool(token, address(0), key);
        // A good registration passes once, then the same pool or token is refused.
        d.hook.registerOfficialPool(fresh, address(0), k);
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.registerOfficialPool(fresh, address(0), k);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- configurePool

    function test_configurePoolIsForRegistrarsOnly() public {
        bytes32 id = _marketId(token);
        vm.prank(alice);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.configurePool(token, id, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);
        vm.prank(owner);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.configurePool(token, id, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);
        // A stopped registrar loses the right.
        vm.prank(owner);
        d.marketCore.setRegistrar(address(d.factory), false);
        vm.prank(address(d.factory));
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.configurePool(token, id, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);
    }

    function test_configurePoolWorksOncePerPoolAndNeedsALaunchTime() public {
        bytes32 id = _marketId(token);
        // The market is already configured by its launch.
        vm.prank(address(d.factory));
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.configurePool(token, id, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);

        address fresh = address(new QuoteToken("FAKE", 18));
        PoolKey memory k = _freshKey(fresh);
        vm.prank(address(d.adapter));
        bytes32 freshId = d.hook.registerOfficialPool(fresh, address(0), k);
        vm.startPrank(address(d.factory));
        // A zero launch time, a token that does not match the pool.
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.configurePool(fresh, freshId, address(0), address(0), 100, 0, 0, 1, false);
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.configurePool(token, freshId, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);
        d.hook.configurePool(fresh, freshId, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);
        vm.expectRevert(MaxxingHook.InvalidPool.selector);
        d.hook.configurePool(fresh, freshId, address(0), address(0), 100, 0, uint40(vm.getBlockTimestamp()), 1, false);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- redeem, job and module entry points

    function test_redeemFunctionsAreForTheLedgerOnly() public {
        address[] memory quotes = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        vm.startPrank(alice);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.redeem(address(0), 1, alice);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.redeemUnlocking(address(0), 1, alice);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.redeemManyUnlocking(quotes, amounts, alice);
        vm.stopPrank();
    }

    function test_runJobIsForTheHookItselfOnly() public {
        bytes32 id = _marketId(token);
        vm.prank(alice);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.runJob(token, id);
    }

    function test_pokeOfAnUnknownTokenIsRefused() public {
        vm.expectRevert(MaxxingHook.UnknownPool.selector);
        d.hook.poke(address(0xdead));
    }

    // ---------------------------------------------------------------- owner setters

    function test_configureRunsOnceAndOnlyByTheOwnerAndNeverWithZeroes() public {
        // The deploy already configured it.
        vm.prank(owner);
        vm.expectRevert(MaxxingHook.InvalidConfig.selector);
        d.hook.configure(d.ledger, address(d.adapter), address(d.router));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.hook.configure(d.ledger, address(d.adapter), address(d.router));
        assertEq(address(d.hook.feeLedger()), address(d.ledger));
        assertEq(d.hook.adapter(), address(d.adapter));
        assertEq(d.hook.launchRouter(), address(d.router));
    }

    function test_trustedRoutersAreSetByTheOwnerOnly() public {
        assertTrue(d.hook.trustedRouter(address(d.router)));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.hook.setTrustedRouter(alice, true);
        vm.expectEmit(true, false, false, true, address(d.hook));
        emit MaxxingHook.TrustedRouterSet(alice, true);
        vm.prank(owner);
        d.hook.setTrustedRouter(alice, true);
        assertTrue(d.hook.trustedRouter(alice));
        vm.prank(owner);
        d.hook.setTrustedRouter(alice, false);
        assertFalse(d.hook.trustedRouter(alice));
    }

    function test_thePayoutMinimumLivesInTheFactoryNotTheHook() public {
        // The hook has no payout minimum any more: its functions are gone, the factory's setter is owner-only.
        (bool ok,) = address(d.hook).call(abi.encodeWithSignature("payoutMinimumUsd()"));
        assertFalse(ok);
        vm.prank(owner);
        (ok,) = address(d.hook).call(abi.encodeWithSignature("setPayoutMinimumUsd(uint256)", 1 ether));
        assertFalse(ok);
        assertEq(d.factory.holderPayoutMinimumUsd(), 5 ether, "$5 on every chain");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.factory.setHolderPayoutMinimumUsd(1 ether);
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(1 ether);
        assertEq(d.factory.holderPayoutMinimumUsd(), 1 ether);
    }

    function test_ownershipTransferIsOwnerOnly() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.hook.transferOwnership(alice);
        assertEq(d.hook.owner(), owner);
    }

    // ---------------------------------------------------------------- views

    function test_viewsOfAKnownAndAnUnknownMarket() public {
        bytes32 id = _marketId(token);
        MaxxingHook.PoolConfig memory c = d.hook.poolConfig(id);
        assertEq(c.token, token);
        assertEq(c.quote, address(0));
        assertEq(c.adapter, address(d.adapter));
        assertEq(d.hook.marketIdByToken(token), id);
        (address quote, address module) = d.hook.projectFeeDestination(token);
        assertEq(quote, address(0));
        assertEq(module, d.marketCore.market(token).module);
        assertFalse(d.hook.moduleBusy(token));

        MaxxingHook.PoolConfig memory none = d.hook.poolConfig(bytes32(uint256(1)));
        assertEq(none.token, address(0));
        assertEq(none.adapter, address(0));
        assertEq(d.hook.marketIdByToken(address(0xbeef)), bytes32(0));
        (quote, module) = d.hook.projectFeeDestination(address(0xbeef));
        assertEq(quote, address(0));
        assertEq(module, address(0));
        assertFalse(d.hook.moduleBusy(address(0xbeef)));
    }

    // ---------------------------------------------------------------- helpers

    function _freshKey(address fresh) internal view returns (PoolKey memory) {
        return PoolKey(Currency.wrap(address(0)), Currency.wrap(fresh), 0, d.adapter.tickSpacing(), IHooks(address(d.hook)));
    }

    function _idOf(PoolKey memory k) internal pure returns (bytes32) {
        return keccak256(abi.encode(k));
    }

    function _settings() internal pure returns (PoolSwapTest.TestSettings memory s) {
        return PoolSwapTest.TestSettings(false, false);
    }
}
