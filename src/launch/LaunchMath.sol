// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @title LaunchMath
/// @notice Places a market's launch liquidity: the Uniswap v4 tick range that holds the whole token supply, starting at the
///         price that gives the supply its starting market cap.
/// @dev The launch position holds only the market token and runs from the launch price to the end of the usable tick range on
///      the side where the token's price rises, so every buy moves the price along it and no price is ever out of its reach.
library LaunchMath {
    /// @notice 2^192, the scale of a squared Q64.96 price.
    uint256 internal constant Q192 = 2 ** 192;
    /// @notice 2^128, the scale used for a price ratio too large for `Q192`.
    uint256 internal constant Q128 = 2 ** 128;

    /// @notice Thrown when an input is zero or not positive, the launch price is outside the prices Uniswap v4 supports, or the
    ///         launch range would be empty.
    error InvalidLaunchMath();

    /// @notice The token-only range and the starting pool price of a launch whose whole `supply` is worth `startCap`.
    /// @dev The launch price is `startCap / supply` quote base units per token base unit. A pool's price is currency1 per
    ///      currency0, so the pool price is `startCap / supply` when the token is currency0 and `supply / startCap` otherwise.
    ///      The start tick is the tick of that price rounded to the nearest multiple of `tickSpacing`: the tick is first rounded
    ///      down to a whole tick, then to the grid, with a tick exactly half way between two grid ticks rounded up. The launch
    ///      price therefore differs from the exact one by at most half a tick spacing plus one tick, a factor of at most
    ///      1.0001^(tickSpacing / 2 + 1).
    ///      When the token is currency0 the range is [start tick, highest usable tick]; otherwise it is
    ///      [lowest usable tick, start tick]. The pool starts at the square-root price of the start tick, where the range
    ///      holds the token only. The usable ticks are the Uniswap v4 tick limits rounded inward to the grid.
    ///      Reverts `InvalidLaunchMath` when `supply` or `startCap` is zero, `tickSpacing` is not positive, the price is outside
    ///      the Uniswap v4 price limits, or the start tick leaves no room for the range inside the usable ticks.
    /// @param tokenIsCurrency0 Whether the market token is the pool's currency0.
    /// @param supply Tokens the launch position holds, in token base units.
    /// @param startCap Value of `supply` at the launch price, in quote base units.
    /// @param tickSpacing The pool's tick spacing.
    /// @return tickLower The position's lower tick.
    /// @return tickUpper The position's upper tick.
    /// @return sqrtPriceX96 The pool's starting price, as a Q64.96 square-root price: that of `tickLower` when the token is
    ///         currency0, that of `tickUpper` otherwise.
    function startRange(bool tokenIsCurrency0, uint256 supply, uint256 startCap, int24 tickSpacing)
        internal
        pure
        returns (int24 tickLower, int24 tickUpper, uint160 sqrtPriceX96)
    {
        if (tickSpacing <= 0) revert InvalidLaunchMath();
        uint160 exact = tokenIsCurrency0 ? sqrtPriceFromRatio(startCap, supply) : sqrtPriceFromRatio(supply, startCap);
        if (exact < TickMath.MIN_SQRT_PRICE || exact >= TickMath.MAX_SQRT_PRICE) revert InvalidLaunchMath();

        int24 startTick = _nearestOnGrid(TickMath.getTickAtSqrtPrice(exact), tickSpacing);
        int24 lowest = TickMath.minUsableTick(tickSpacing);
        int24 highest = TickMath.maxUsableTick(tickSpacing);
        if (tokenIsCurrency0) {
            if (startTick < lowest || startTick >= highest) revert InvalidLaunchMath();
            tickLower = startTick;
            tickUpper = highest;
        } else {
            if (startTick <= lowest || startTick > highest) revert InvalidLaunchMath();
            tickLower = lowest;
            tickUpper = startTick;
        }
        sqrtPriceX96 = TickMath.getSqrtPriceAtTick(startTick);
    }

    /// @notice Converts an amount ratio to a square-root price, rounding down.
    /// @dev Works for any ratio from 2^-192 up to, but not including, 2^128 without overflow. A ratio below 2^64 is scaled by
    ///      2^192 before the square root; a larger one is scaled by 2^128 and the root is shifted up by 32 bits, which keeps at
    ///      least 96 significant bits. In both cases the scaled ratio fits in 256 bits. The relative rounding error is below
    ///      2^-31 for every ratio inside the Uniswap v4 price limits, far less than one tick (2^-14.3 in square-root terms).
    ///      Reverts `InvalidLaunchMath` when either amount is zero, the ratio is 2^128 or more, or the result is zero.
    /// @param amount1 The currency1 amount.
    /// @param amount0 The currency0 amount.
    /// @return The square-root price, as Q64.96.
    function sqrtPriceFromRatio(uint256 amount1, uint256 amount0) internal pure returns (uint160) {
        if (amount0 == 0 || amount1 == 0) revert InvalidLaunchMath();
        uint256 root;
        if ((amount1 >> 64) < amount0) {
            // amount1 / amount0 < 2^64, so the ratio scaled by 2^192 is below 2^256 and its root below 2^128.
            root = Math.sqrt(FullMath.mulDiv(amount1, Q192, amount0));
        } else if ((amount1 >> 128) < amount0) {
            // 2^64 <= amount1 / amount0 < 2^128: the ratio scaled by 2^128 is below 2^256, its root is at least 2^96 and
            // below 2^128, and the shifted root is below 2^160.
            root = Math.sqrt(FullMath.mulDiv(amount1, Q128, amount0)) << 32;
        } else {
            revert InvalidLaunchMath();
        }
        if (root == 0) revert InvalidLaunchMath();
        return uint160(root);
    }

    /// @dev Rounds a tick to the nearest multiple of `spacing`; a tick exactly half way between two multiples rounds up, toward
    ///      positive infinity. The result may lie outside the Uniswap v4 tick limits; the caller checks it.
    /// @param tick The tick, within the Uniswap v4 tick limits.
    /// @param spacing The tick spacing, greater than zero.
    /// @return The nearest multiple of `spacing`.
    function _nearestOnGrid(int24 tick, int24 spacing) private pure returns (int24) {
        int256 wide = tick;
        int256 step = spacing;
        // Solidity division truncates toward zero, so a negative tick off the grid is first brought down to the multiple below.
        int256 floor = (wide / step) * step;
        if (wide < 0 && floor != wide) floor -= step;
        if ((wide - floor) * 2 >= step) floor += step;
        // |floor| is at most |tick| + spacing, which fits in 24 bits for every tick and spacing an int24 can hold here:
        // when spacing exceeds |tick| the result is -spacing, 0 or spacing.
        return int24(floor);
    }
}
