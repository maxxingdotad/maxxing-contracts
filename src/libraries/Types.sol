// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title Types
/// @notice Shared types and fixed numbers of the MAXXING EVM contracts.
/// @dev Every constant is internal, so each contract that uses one compiles the value into its own code.
library Types {
    /// @notice Protocol release number, exposed as `PROTOCOL_RELEASE` by the contracts and lenses that indexers and SDKs read.
    uint8 internal constant PROTOCOL_RELEASE = 5;

    /// @notice The basis-point denominator: 10,000 basis points are 100%.
    uint16 internal constant BPS = 10_000;

    /// @notice Total supply of every market token, in token base units (1 billion tokens with 18 decimals). The whole supply is
    ///         the market's launch liquidity.
    uint256 internal constant TOTAL_SUPPLY = 1_000_000_000 ether;

    /// @notice A market's automatic jobs run once the fees waiting for them reach this share of its start cap, in basis points
    ///         (0.65%), or the payout minimum when that is larger, capped at `JOB_MAX_BATCH_BPS`.
    uint16 internal constant JOB_THRESHOLD_BPS = 65;

    /// @notice Ceiling on a market's job threshold, as a share of the start cap, in basis points (2.50%).
    uint16 internal constant JOB_MAX_BATCH_BPS = 250;

    /// @notice Default least amount paid automatically, to a holder or a fee recipient, as USD with 18 decimals ($5). Each market
    ///         converts it into its quote at its launch price and keeps that amount for good. A smaller amount waits until it
    ///         grows, and the account it is owed to can claim it at any time. `LaunchFactory` starts from this value, and its
    ///         owner can change it for later launches.
    uint256 internal constant PAYOUT_MINIMUM_USD = 5 ether;

    /// @notice The fixed facts of a market. Nothing in the record changes after launch.
    /// @dev The fields routers read on every trade sit in the first three slots, so `MarketCore.tradeInfo` reads three storage
    ///      slots rather than the whole struct.
    struct Market {
        // Slot 0 (30 bytes)
        /// @notice The market token.
        address token;
        /// @notice Launch time, in seconds since the Unix epoch.
        uint64 launchTimestamp;
        /// @notice Platform fee on each trade, in basis points of the trade's quote amount.
        uint16 protocolFeeBps;
        // Slot 1 (32 bytes)
        /// @notice The quote. Zero means the chain's native coin.
        address quote;
        /// @notice Creator (project) fee on each trade, chosen at launch, in basis points of the trade's quote amount.
        uint16 projectFeeBps;
        /// @notice Block number of the launch.
        uint64 launchBlock;
        // Slot 2 (32 bytes)
        /// @notice The adapter that holds the market's liquidity in its Uniswap v4 pool.
        address adapter;
        /// @notice Market cap at the launch price, in USD with 18 decimals.
        uint96 startingMarketCapUsd;
        // Slots 3 to 5
        /// @notice The account that launched the market.
        address creator;
        /// @notice The market's fee module. Zero when it has none.
        address module;
        /// @notice The market's optional custom trade rule. Zero when there is none.
        address marketHook;
        // Slots 6 to 8
        /// @notice The market's Uniswap v4 pool id.
        bytes32 marketId;
        /// @notice The market's launch type, as registered in `LaunchRegistry` (see `TypeIds`).
        bytes32 typeId;
        /// @notice The starting market cap in quote base units: the value of the whole supply at the launch price. It fixes the
        ///         launch price and sizes the market's automatic jobs.
        uint256 startCap;
    }
}
