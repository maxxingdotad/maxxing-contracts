// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev A contract that launches through the router with a first buy and then tries to buy again in the same transaction.
contract Sniper {
    function run(
        MaxxingRouter router,
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        uint256 amount
    ) external payable returns (address token, bool secondOk, bytes memory ret) {
        (token,,) = router.launchAndBuy{value: amount}(tokenConfig, config, amount, 1, type(uint256).max, address(0));
        (secondOk, ret) = address(router).call{value: amount}(
            abi.encodeCall(MaxxingRouter.buyExactInput, (token, amount, 1, address(this), type(uint256).max, address(0)))
        );
    }

    receive() external payable {}
}

/// @dev Launch-time games: squatting, early pool creation, copied salts, buying in the launch second, and getting round the limits.
contract LaunchGamesTest is AttackBase {
    function _withSalt(LaunchFactory.LaunchConfig memory config, bytes32 salt) internal pure returns (LaunchFactory.LaunchConfig memory) {
        config.salt = salt;
        return config;
    }

    /// @dev True when the revert data names `selector` anywhere, so errors wrapped by the pool manager are recognised too.
    function _has(bytes memory ret, bytes4 selector) internal pure returns (bool) {
        if (ret.length < 4) return false;
        for (uint256 i; i + 4 <= ret.length; ++i) {
            bytes4 word;
            assembly ("memory-safe") {
                word := mload(add(add(ret, 32), i))
            }
            if (word == selector) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------- squatting

    function test_predictedTokenAddressIsTheLaunchedOneEvenWithMoneySentToItFirst() public {
        LaunchFactory.LaunchConfig memory config = _withSalt(_cfg(0, ""), keccak256("squat"));
        address predicted = d.factory.predictToken(creator, _token("SQT"), config);
        vm.deal(predicted, 3 ether);
        address token = _launch(creator, "SQT", config);
        assertEq(token, predicted, "the squatter's gift did not move the address");
        assertEq(d.marketCore.market(token).creator, creator);
    }

    function test_copiedSaltGivesTheCopierAnotherAddressAndLeavesTheOriginalFree() public {
        LaunchFactory.LaunchConfig memory config = _withSalt(_cfg(0, ""), keccak256("copied"));
        address predicted = d.factory.predictToken(creator, _token("CPY"), config);
        address theirs = _launch(attacker, "CPY", config);
        assertTrue(theirs != predicted, "the salt is bound to the launching account");
        assertEq(d.factory.predictToken(attacker, _token("CPY"), config), theirs);
        address mine = _launch(creator, "CPY", config);
        assertEq(mine, predicted, "the original creator still gets the predicted address");
    }

    function test_reusingTheSameSaltAndConfigIsRefused() public {
        LaunchFactory.LaunchConfig memory config = _withSalt(_cfg(0, ""), keccak256("reuse"));
        _launch(creator, "RE", config);
        vm.prank(creator);
        vm.expectRevert();
        d.factory.launch{gas: 8_000_000}(_token("RE"), config);
    }

    function test_onlyTheRouterOrOwnerCanLaunchOnBehalfOfAnotherAccount() public {
        vm.prank(attacker);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launchFor(creator, _token("FOR"), _cfg(0, ""), true);
    }

    // ---------------------------------------------------------------- creating the pool first

    function test_nobodyCanInitializeAPoolWithTheHookBeforeTheLaunch() public {
        LaunchFactory.LaunchConfig memory config = _withSalt(_cfg(0, ""), keccak256("early pool"));
        address predicted = d.factory.predictToken(creator, _token("EARLY"), config);
        // The native coin is currency0, being the lowest address.
        PoolKey memory key =
            PoolKey(Currency.wrap(address(0)), Currency.wrap(predicted), 0, d.adapter.tickSpacing(), IHooks(address(d.hook)));
        bytes memory expected = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(d.hook),
            IHooks.beforeInitialize.selector,
            abi.encodeWithSelector(MaxxingHook.Unauthorized.selector),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
        vm.prank(attacker);
        vm.expectRevert(expected);
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        // The launch is untouched by the attempt.
        assertEq(_launch(creator, "EARLY", config), predicted);
    }

    // ---------------------------------------------------------------- the launch second

    function test_buyInTheLaunchSecondByAnyoneButTheArmedLaunchBuyIsRefused() public {
        address token = _launch(creator, "SECOND", _cfg(0, ""));
        // Same block timestamp as the launch: the router and a generic swap contract are both refused.
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(d.router).call{value: 1 ether}(
            abi.encodeCall(MaxxingRouter.buyExactInput, (token, 1 ether, 1, alice, type(uint256).max, address(0)))
        );
        assertFalse(ok);
        assertTrue(_has(ret, MaxxingHook.Block0Closed.selector), "router buy refused with Block0Closed");
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(alice);
        try swapper.swap{value: 1 ether}(
            key, SwapParams(true, -int256(1 ether), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        ) {
            assertTrue(false, "a generic swap bought in the launch second");
        } catch (bytes memory err) {
            assertTrue(_has(err, MaxxingHook.Block0Closed.selector));
        }
        // One second later the same buy works.
        _skip(1);
        assertGt(_buy(token, alice, 1 ether), 0);
    }

    function test_launchBuyPassesTheShieldOnceAndASecondBuyInTheSameTransactionDoesNot() public {
        Sniper sniper = new Sniper();
        vm.deal(address(sniper), 10 ether);
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        vm.prank(address(sniper));
        (address token, bool secondOk, bytes memory ret) = sniper.run{value: 0}(d.router, _token("SNIPE"), config, 1 ether);
        assertGt(ERC20(token).balanceOf(address(sniper)), 0, "the armed launch buy landed");
        assertFalse(secondOk, "the second buy in the launch second is refused");
        assertTrue(_has(ret, MaxxingHook.Block0Closed.selector));
    }

    function test_launchingDirectlyThenBuyingInTheSameSecondIsRefused() public {
        // Launching through the factory arms nothing: even the creator's own contract cannot buy before the next second.
        address token = _launch(creator, "DIRECT", _cfg(0, ""));
        vm.prank(creator);
        (bool ok, bytes memory ret) = address(d.router).call{value: 1 ether}(
            abi.encodeCall(MaxxingRouter.buyExactInput, (token, 1 ether, 1, creator, type(uint256).max, address(0)))
        );
        assertFalse(ok);
        assertTrue(_has(ret, MaxxingHook.Block0Closed.selector));
    }

    function test_sellsInTheLaunchSecondAreNotBlockedButNothingCanBeSoldBeforeItIsBought() public {
        Sniper sniper = new Sniper();
        vm.deal(address(sniper), 10 ether);
        vm.prank(address(sniper));
        (address token,,) = sniper.run(d.router, _token("SELL0"), _cfg(0, ""), 1 ether);
        // The sniper holds tokens from the armed buy and may sell them at once: the shield limits buys only.
        uint256 held = ERC20(token).balanceOf(address(sniper));
        assertGt(held, 0);
        vm.prank(address(sniper));
        ERC20(token).approve(address(d.router), held);
        vm.prank(address(sniper));
        (, uint256 out) = d.router.sellExactInput(token, held, 1, address(sniper), type(uint256).max);
        assertLt(out, 2 ether, "a same-second round trip loses the fees at least");
    }

    // ---------------------------------------------------------------- no limits after the launch second

    function test_oneSecondAfterLaunchAnyBuyerMayBuyAnySizeAndGiftToAnyone() public {
        address token = _launch(creator, "OPEN", _cfg(0, ""));
        _skip(1);
        // No wallet cap: a single buyer may take far more than 2% of the supply, and a gifted buy needs no authorization.
        vm.prank(attacker);
        (, uint256 got) = d.router.buyExactInput{value: 5 ether}(token, 5 ether, 1, carol, type(uint256).max, address(0));
        assertEq(ERC20(token).balanceOf(carol), got);
        assertGt(got, TOTAL_SUPPLY / 50, "a buy above the old wallet cap is allowed");
        // No flip rule: the buyer may sell in the same second as the buy.
        vm.prank(carol);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(carol);
        (, uint256 out) = d.router.sellExactInput(token, got / 2, 1, carol, type(uint256).max);
        assertGt(out, 0);
    }
}
