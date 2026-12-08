// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {IMarketHook} from "../../../src/hooks/IMarketHook.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev An approved market hook that misbehaves in a chosen way each time the pool calls it.
contract EvilMarketHook is IMarketHook {
    enum Plan {
        Allow,
        RevertAlways,
        BurnGas,
        ReenterRouter,
        StealFromPoolManager,
        CallHookInternals,
        PokeInside
    }

    IPoolManager public immutable poolManager;
    MaxxingRouter public immutable router;
    MaxxingHook public immutable hook;
    Plan public plan;
    bool public lastOk;
    bytes public lastReturn;
    uint256 public calls;

    constructor(IPoolManager poolManager_, MaxxingRouter router_, MaxxingHook hook_) {
        poolManager = poolManager_;
        router = router_;
        hook = hook_;
    }

    function setPlan(Plan plan_) external {
        plan = plan_;
    }

    receive() external payable {}

    function beforeTrade(address, address token, bool, uint256, bytes calldata) external {
        ++calls;
        if (plan == Plan.RevertAlways) revert("closed");
        if (plan == Plan.BurnGas) {
            while (true) {}
        }
        if (plan == Plan.ReenterRouter) {
            (lastOk, lastReturn) =
                address(router).call(abi.encodeCall(MaxxingRouter.sellExactInput, (token, 1, 1, address(this), type(uint256).max)));
        } else if (plan == Plan.StealFromPoolManager) {
            // Taking from the pool manager inside a swap opens a debt that nobody settles.
            poolManager.take(Currency.wrap(address(0)), address(this), 1 ether);
        } else if (plan == Plan.CallHookInternals) {
            (lastOk, lastReturn) = address(hook).call(abi.encodeCall(MaxxingHook.runJob, (token, hook.marketIdByToken(token))));
        } else if (plan == Plan.PokeInside) {
            (lastOk, lastReturn) = address(hook).call(abi.encodeCall(MaxxingHook.poke, (token)));
        }
    }
}

/// @dev Open for owner-approved custom market hooks only; they can ruin their own market and nothing else.
contract CustomHookTest is AttackBase {
    EvilMarketHook internal evil;
    address internal token;

    function setUp() public override {
        super.setUp();
        evil = new EvilMarketHook(manager, d.router, d.hook);
        vm.prank(owner);
        d.registry.setMarketHook(address(evil), true);
        LaunchFactory.LaunchConfig memory config = _cfg(200, _lanes(5_000, 5_000));
        config.marketHook = address(evil);
        token = _launch(creator, "EVIL", config);
        _pastLaunchLimits();
    }

    function _otherMarketStillWorks() internal {
        address other = _launchLanes("OTHER", 5_000, 5_000);
        uint256 out = _buy(other, carol, 1 ether);
        _next();
        assertGt(_sell(other, carol, out / 2), 0);
        _trade(other, 4, 0.5 ether);
        d.hook.poke(other);
        _assertModuleCovers(other);
    }

    function test_hookNotApprovedByTheOwnerIsRefusedAtLaunch() public {
        EvilMarketHook rogue = new EvilMarketHook(manager, d.router, d.hook);
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.marketHook = address(rogue);
        vm.prank(attacker);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("ROGUE"), config);
    }

    function test_revertingHookStopsTradesOfItsMarketOnly() public {
        evil.setPlan(EvilMarketHook.Plan.RevertAlways);
        vm.prank(alice);
        vm.expectRevert();
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, address(0));
        assertEq(evil.calls(), 0, "the failed trade left no trace");
        // The market's fee work can still be run by anyone, and the other markets are unaffected.
        d.hook.poke(token);
        _otherMarketStillWorks();
    }

    function test_gasBurningHookCannotBeUsedToHurtAnotherMarket() public {
        evil.setPlan(EvilMarketHook.Plan.BurnGas);
        vm.prank(alice);
        (bool ok,) = address(d.router).call{value: 1 ether, gas: 3_000_000}(
            abi.encodeCall(MaxxingRouter.buyExactInput, (token, 1 ether, 1, alice, type(uint256).max, address(0)))
        );
        assertFalse(ok, "the burning hook makes its own market's trades fail");
        _otherMarketStillWorks();
    }

    function test_hookCannotReenterTheRouterOrCallTheHooksInternals() public {
        evil.setPlan(EvilMarketHook.Plan.ReenterRouter);
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, address(0));
        assertFalse(evil.lastOk(), "the router refused the nested call");
        assertGt(evil.calls(), 0);

        evil.setPlan(EvilMarketHook.Plan.CallHookInternals);
        _next();
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, address(0));
        assertFalse(evil.lastOk());
        assertEq(bytes4(evil.lastReturn()), MaxxingHook.Unauthorized.selector, "only the hook itself may run a job");

        evil.setPlan(EvilMarketHook.Plan.PokeInside);
        _next();
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, address(0));
        assertFalse(evil.lastOk(), "a poke cannot open a second unlock inside a swap");
    }

    function test_hookCannotTakeMoneyOutOfThePoolManager() public {
        uint256 managerBefore = address(manager).balance;
        evil.setPlan(EvilMarketHook.Plan.StealFromPoolManager);
        vm.prank(alice);
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, address(0));
        assertEq(address(manager).balance, managerBefore, "the pool manager lost nothing");
        assertEq(address(evil).balance, 0);
        _otherMarketStillWorks();
    }

    function test_jobsOfOtherMarketsRunWhileTheEvilMarketIsStuck() public {
        evil.setPlan(EvilMarketHook.Plan.RevertAlways);
        address other = _launchLanes("OTHER2", 5_000, 5_000);
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury) + treasury.balance;
        _trade(other, 8, 0.5 ether);
        for (uint256 i; i < 4; ++i) {
            d.hook.poke(other);
            _next();
        }
        assertGt(d.ledger.nativeOwed(treasury) + treasury.balance, treasuryBefore, "platform fees of the healthy market keep flowing");
        _assertModuleCovers(other);
    }
}
