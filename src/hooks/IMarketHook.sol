// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IMarketHook
/// @notice A custom trade rule checked before each of a market's trades. A market's rule is picked at launch, from the
///         registry's approved list, and cannot be changed afterwards.
/// @dev `MaxxingHook` calls implementations from its `beforeSwap`, so `msg.sender` is the market's swap hook.
interface IMarketHook {
    /// @notice Checks a trade before it runs. Reverts to refuse the trade.
    /// @dev Called for buys and sells alike, before the swap's fees are taken. An implementation that keeps state should check
    ///      that the caller is the market's swap hook.
    /// @param router The contract that opened the swap on the pool manager.
    /// @param token The market token.
    /// @param isBuy True for a buy of the market token, false for a sell.
    /// @param amountIn Exact input of the trade, before fees: quote for a buy, market tokens for a sell, in base units.
    /// @param hookData The swap's hook data.
    function beforeTrade(address router, address token, bool isBuy, uint256 amountIn, bytes calldata hookData) external;
}
