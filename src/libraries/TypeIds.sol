// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TypeIds
/// @notice The launch type ids the deploy script registers in `LaunchRegistry`. A market stores its type id in `Types.Market.typeId`.
/// @dev The fee choices, token contract and fee module of each type are set in `LaunchRegistry`, not here.
library TypeIds {
    /// @notice Single-chain launch. The deploy script registers it with a creator fee of 0% to 3%, which the fee module splits
    ///         between holder rewards, paid in the quote, and Creator Wallets or a Social Handle.
    bytes32 internal constant UNIFIED = keccak256("MAXXING_TYPE_UNIFIED");
    /// @notice Omnichain (PvE) launch on two or more chains as a LayerZero OFT. Each chain launches its own supply of 1 billion
    ///         tokens, all of it in that chain's locked launch range, at a $1,500 starting market cap. `totalSupply` reports the
    ///         coin's whole supply, 1 billion times the number of chains, on every chain; `localSupply` reports what exists on
    ///         that chain after bridging.
    bytes32 internal constant OMNICHAIN = keccak256("MAXXING_TYPE_OMNICHAIN");
}
