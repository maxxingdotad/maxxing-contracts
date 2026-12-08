// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev Helpers shared by the launch tests: pool and position reads, token ordering, exact-output buys on the pool, and decoding of
///      the errors the pool manager wraps around a hook's revert.
abstract contract LaunchBase is MaxxingBase {
    using StateLibrary for IPoolManager;

    /// @dev Last vanity salt `_launchOrdered` used, so a second launch with the same name never repeats an address.
    uint256 internal saltCursor;

    // ---------------------------------------------------------------- reads

    function _poolId(address token) internal view returns (PoolId) {
        return PoolId.wrap(d.marketCore.market(token).marketId);
    }

    function _sqrtPrice(address token) internal view returns (uint160 price) {
        (price,,,) = manager.getSlot0(_poolId(token));
    }

    function _tokenIs0(address token) internal view returns (bool) {
        return d.adapter.marketLiquidity(token).tokenIsCurrency0;
    }

    /// @dev Liquidity the pool manager holds for the adapter's launch position.
    function _poolLaunchLiquidity(address token) internal view returns (uint128) {
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        bytes32 key = Position.calculatePositionKey(address(d.adapter), m.launch.lower, m.launch.upper, d.adapter.positionSalt(token));
        return manager.getPositionLiquidity(_poolId(token), key);
    }

    /// @dev The market cap the pool's price gives the whole supply, in quote base units scaled by 1e18.
    function _marketCapWad(address token) internal view returns (uint256) {
        uint256 sqrtPrice = _sqrtPrice(token);
        uint256 scaledSupply = TOTAL_SUPPLY * 1e18;
        if (_tokenIs0(token)) {
            return FullMath.mulDiv(FullMath.mulDiv(scaledSupply, sqrtPrice, 1 << 96), sqrtPrice, 1 << 96);
        }
        return FullMath.mulDiv(FullMath.mulDiv(scaledSupply, 1 << 96, sqrtPrice), 1 << 96, sqrtPrice);
    }

    function _launchedAt(address token) internal view returns (uint256) {
        return d.marketCore.market(token).launchTimestamp;
    }

    // ---------------------------------------------------------------- launches

    function _quoteOf(uint8 kind) internal view returns (address) {
        return kind == 0 ? address(0) : (kind == 1 ? address(quote18) : address(quote6));
    }

    /// @dev Launches a market with no fee and no limits whose token is (or is not) the pool's currency0, by trying vanity salts.
    ///      A native-coin market always has the token as currency1.
    function _launchOrdered(address quote, bool wantToken0, uint256 startCap, string memory symbol) internal returns (address token) {
        LaunchFactory.LaunchConfig memory config = _cfgFor(quote, startCap, 0, "");
        for (uint256 i = saltCursor + 1; i <= saltCursor + 256; ++i) {
            config.salt = bytes32(i);
            address predicted = d.factory.predictToken(creator, _token(symbol), config);
            if ((predicted < quote) == wantToken0) {
                saltCursor = i;
                return _launch(creator, symbol, config);
            }
        }
        revert("no salt gives the wanted token order");
    }

    // ---------------------------------------------------------------- trades on the pool

    /// @dev Buys exactly `tokensOut` through the generic swap contract, whatever the quote is. The quote is the input.
    function _poolBuyExactOut(address token, address who, uint256 tokensOut) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        address quote = d.marketCore.market(token).quote;
        bool zeroForOne = Currency.unwrap(key.currency0) == quote;
        SwapParams memory params =
            SwapParams(zeroForOne, int256(tokensOut), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
        if (quote == address(0)) {
            vm.prank(who);
            swapper.swap{value: 500 ether}(key, params, PoolSwapTest.TestSettings(false, false), "");
        } else {
            vm.prank(who);
            ERC20(quote).approve(address(swapper), type(uint256).max);
            vm.prank(who);
            swapper.swap(key, params, PoolSwapTest.TestSettings(false, false), "");
        }
    }

    /// @dev A router exact-input buy that reports the revert instead of bubbling it.
    function _tryBuy(address token, address who, uint256 amountIn) internal returns (bool ok, bytes memory ret) {
        address quote = d.marketCore.market(token).quote;
        if (quote != address(0)) {
            vm.prank(who);
            ERC20(quote).approve(address(d.router), type(uint256).max);
        }
        vm.prank(who);
        (ok, ret) = address(d.router).call{value: quote == address(0) ? amountIn : 0}(
            abi.encodeCall(MaxxingRouter.buyExactInput, (token, amountIn, 1, who, vm.getBlockTimestamp(), address(0)))
        );
    }

    /// @dev A router exact-input sell that reports the revert instead of bubbling it.
    function _trySell(address token, address who, uint256 amountIn) internal returns (bool ok, bytes memory ret) {
        vm.prank(who);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(who);
        (ok, ret) = address(d.router).call(abi.encodeCall(MaxxingRouter.sellExactInput, (token, amountIn, 1, who, vm.getBlockTimestamp())));
    }

    // ---------------------------------------------------------------- errors wrapped by the pool manager

    /// @dev The revert data the pool manager produces when the hook's `beforeSwap` reverts with `inner`.
    function _wrappedBeforeSwap(bytes memory inner) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(d.hook),
            IHooks.beforeSwap.selector,
            inner,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    /// @dev Splits a `WrappedError` into the inner revert data of the hook.
    function decodeWrapped(bytes calldata data)
        external
        pure
        returns (bytes4 wrapper, address target, bytes4 hookSelector, bytes memory reason)
    {
        wrapper = bytes4(data[:4]);
        (target, hookSelector, reason,) = abi.decode(data[4:], (address, bytes4, bytes, bytes));
    }

    /// @dev Asserts the call failed with the pool manager's wrapper around a `beforeSwap` revert whose own selector is `want`.
    function _assertHookRevert(bool ok, bytes memory ret, bytes4 want) internal view {
        assertFalse(ok, "call should have reverted");
        (bytes4 wrapper, address target, bytes4 hookSelector, bytes memory reason) = this.decodeWrapped(ret);
        assertEq(wrapper, CustomRevert.WrappedError.selector, "not a wrapped hook error");
        assertEq(target, address(d.hook), "wrapped error names another contract");
        assertEq(hookSelector, IHooks.beforeSwap.selector, "wrapped error names another callback");
        assertEq(bytes4(reason), want, "inner error");
    }
}
