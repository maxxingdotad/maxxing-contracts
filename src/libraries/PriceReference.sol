// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @title PriceReference
/// @notice Converts an amount from one currency of a Uniswap pool to the other at a given spot price.
/// @dev A reference value only: it ignores fees, liquidity and price impact, so a real swap returns less.
library PriceReference {
    /// @notice Converts `amountIn` at `sqrtPriceX96` (currency1 per currency0), ignoring fees and price impact.
    /// @dev Rounds down. When `sqrtPriceX96` is above 2^128 - 1 its square does not fit in 256 bits, so the price is first reduced
    ///      to a Q128 ratio, itself rounded down; the precision lost is negligible at such prices. Reverts on a zero price when
    ///      the input is currency1, and when the result does not fit in 256 bits.
    /// @param sqrtPriceX96 Square root of the price (currency1 per currency0, in base units) as a Q64.96 number.
    /// @param amountIn Amount of the input currency, in its base units.
    /// @param zeroForOne True when the input is currency0.
    /// @return amountOut Amount of the other currency at that price, in its base units.
    function quote(uint160 sqrtPriceX96, uint256 amountIn, bool zeroForOne) internal pure returns (uint256 amountOut) {
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * sqrtPriceX96;
            amountOut = zeroForOne
                ? FullMath.mulDiv(ratioX192, amountIn, uint256(1) << 192)
                : FullMath.mulDiv(uint256(1) << 192, amountIn, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, uint256(1) << 64);
            amountOut = zeroForOne
                ? FullMath.mulDiv(ratioX128, amountIn, uint256(1) << 128)
                : FullMath.mulDiv(uint256(1) << 128, amountIn, ratioX128);
        }
    }
}
