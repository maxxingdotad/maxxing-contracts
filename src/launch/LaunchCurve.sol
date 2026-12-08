// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IQuoteValuation
/// @notice Converts a USD amount into quote units. Each call returns 0 when no usable price exists.
/// @dev Implemented by `PoolDiscoveryValuation`. USD amounts use 18 decimals; quote amounts are in the quote token's base units.
interface IQuoteValuation {
    /// @notice The quote amount worth `usdValue`, from the default routes.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, or 0 when unpriced.
    function amountForUsd(address quote, uint256 usdValue) external view returns (uint256 quoteAmount);
    /// @notice The quote amount worth `usdValue` along an explicit route.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @param route The ABI-encoded route, or empty for the default routes.
    /// @return quoteAmount The quote amount, or 0 when the route is unusable.
    function amountForUsdVia(address quote, uint256 usdValue, bytes calldata route) external view returns (uint256 quoteAmount);
    /// @notice The default-route valuation with where it came from and whether it meets the depth and liquidity floors.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, or 0 when unpriced.
    /// @return source Where the price came from, as `PoolDiscoveryValuation.Source`.
    /// @return depthUsd The route's depth at 1% price impact, in USD with 18 decimals.
    /// @return qualified Whether every leg of the route meets the floors without a fallback rate.
    function priceInfoDetailed(address quote, uint256 usdValue)
        external
        view
        returns (uint256 quoteAmount, uint8 source, uint256 depthUsd, bool qualified);
    /// @notice The quote amount worth `usdValue` by prices no trader can move: exactly $1 for the chain's dollar, and the
    ///         owner's fallback rate for any other quote. No pool is read.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return The quote amount, or 0 for a quote with no fallback rate.
    function referenceAmount(address quote, uint256 usdValue) external view returns (uint256);
}

/// @title LaunchCurve
/// @notice Turns the starting market cap a creator picks, in USD, into the launch's start cap: the same market cap in the
///         market's quote token, which fixes the launch price and sizes the market's automatic fee jobs.
/// @dev A direct start cap supplied with the launch is used exactly as given, within `MIN_DIRECT_START_CAP` and
///      `MAX_DIRECT_START_CAP`: the pools the default valuation reads can be moved by anyone, so they never override a start cap
///      the launch states. With no direct start cap the default valuation prices the market cap. A creator-supplied route is
///      used only when the default valuation of the quote is zero or not qualified, and it can only raise the start cap above
///      the default valuation, never lower it. Every function is a view or pure function that anyone may call; `LaunchFactory`
///      reads them at launch.
contract LaunchCurve {
    /// @notice Lowest starting market cap of a single-chain launch, in USD with 18 decimals ($2,000). Fixed: changing it needs a
    ///         new deployment.
    uint256 public constant MIN_STARTING_MARKET_CAP_USD = 2_000 ether;
    /// @notice Highest starting market cap of a single-chain launch, in USD with 18 decimals ($50,000). Fixed: changing it needs a
    ///         new deployment.
    uint256 public constant MAX_STARTING_MARKET_CAP_USD = 50_000 ether;
    /// @notice The fixed starting market cap of every Omnichain (PvE) launch, in USD with 18 decimals ($1,500).
    uint256 public constant PVE_STARTING_MARKET_CAP_USD = 1_500 ether;
    /// @notice Lowest direct start cap a creator may supply, in the quote token's base units.
    uint256 public constant MIN_DIRECT_START_CAP = 1_000;
    /// @notice Highest direct start cap a creator may supply, in the quote token's base units.
    uint256 public constant MAX_DIRECT_START_CAP = type(uint112).max;
    /// @notice A launch's USD minimums are converted at its own start cap, but never at less than the valuation's reference
    ///         amount for the same USD market cap divided by this.
    uint256 public constant REFERENCE_FLOOR_DIVISOR = 10;

    /// @notice The contract that prices USD amounts in quote tokens.
    IQuoteValuation public immutable valuation;

    /// @notice Thrown when the starting market cap is not allowed, a direct start cap is out of bounds, no start cap in quote
    ///         can be worked out, or the valuation address has no code at deployment.
    error InvalidStartingMarketCap();

    /// @param valuation_ The valuation contract. Must have code.
    constructor(address valuation_) {
        if (valuation_.code.length == 0) revert InvalidStartingMarketCap();
        valuation = IQuoteValuation(valuation_);
    }

    /// @notice Whether a single-chain launch may start at this market cap.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @return True when it is from `MIN_STARTING_MARKET_CAP_USD` to `MAX_STARTING_MARKET_CAP_USD`, both included.
    function isAllowed(uint256 startingMarketCapUsd) public pure returns (bool) {
        return startingMarketCapUsd >= MIN_STARTING_MARKET_CAP_USD && startingMarketCapUsd <= MAX_STARTING_MARKET_CAP_USD;
    }

    /// @notice The start cap of a single-chain launch priced through the default routes.
    /// @dev Reverts `InvalidStartingMarketCap` when the starting market cap is outside the allowed range or the quote cannot be
    ///      priced.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @param quote The quote token, or zero for the native coin.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd The starting market cap, in USD with 18 decimals: `startingMarketCapUsd`.
    function startCapForLaunch(uint256 startingMarketCapUsd, address quote) external view returns (uint256 startCap, uint256 usd) {
        if (!isAllowed(startingMarketCapUsd)) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, "");
    }

    /// @notice The start cap of a single-chain launch from a direct amount or a creator-supplied route, or from the default
    ///         routes.
    /// @dev See `_startCap` for how `route` is used. Reverts `InvalidStartingMarketCap` when the starting market cap is outside
    ///      the allowed range, a direct start cap is out of bounds, or no start cap can be worked out. A revert of the valuation on a
    ///      creator-supplied route is passed on unchanged.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @param quote The quote token, or zero for the native coin.
    /// @param route Empty for the default routes, a 32-byte direct start cap in quote base units, or an ABI-encoded valuation
    ///        route.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd The starting market cap, in USD with 18 decimals: `startingMarketCapUsd`.
    function startCapForLaunchVia(uint256 startingMarketCapUsd, address quote, bytes calldata route)
        external
        view
        returns (uint256 startCap, uint256 usd)
    {
        if (!isAllowed(startingMarketCapUsd)) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, route);
    }

    /// @notice The start cap of an Omnichain (PvE) launch priced through the default routes.
    /// @dev Reverts `InvalidStartingMarketCap` unless the starting market cap is exactly `PVE_STARTING_MARKET_CAP_USD`, or when the
    ///      quote cannot be priced.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @param quote The quote token, or zero for the native coin.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd The starting market cap, in USD with 18 decimals: `startingMarketCapUsd`.
    function startCapForPve(uint256 startingMarketCapUsd, address quote) external view returns (uint256 startCap, uint256 usd) {
        if (startingMarketCapUsd != PVE_STARTING_MARKET_CAP_USD) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, "");
    }

    /// @notice The start cap of an Omnichain (PvE) launch from a direct amount or a creator-supplied route, or from the default
    ///         routes.
    /// @dev See `_startCap` for how `route` is used. Reverts `InvalidStartingMarketCap` unless the starting market cap is exactly
    ///      `PVE_STARTING_MARKET_CAP_USD`, or when a direct start cap is out of bounds or no start cap can be worked out. A revert
    ///      of the valuation on a creator-supplied route is passed on unchanged.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @param quote The quote token, or zero for the native coin.
    /// @param route Empty for the default routes, a 32-byte direct start cap in quote base units, or an ABI-encoded valuation
    ///        route.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd The starting market cap, in USD with 18 decimals: `startingMarketCapUsd`.
    function startCapForPveVia(uint256 startingMarketCapUsd, address quote, bytes calldata route)
        external
        view
        returns (uint256 startCap, uint256 usd)
    {
        if (startingMarketCapUsd != PVE_STARTING_MARKET_CAP_USD) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, route);
    }

    /// @notice The quote amount a launch's USD minimums (payout minimums) are converted at, and the USD amount it stands for.
    /// @dev The launch's own start cap per USD of starting market cap is its implied price. A launch may state any start cap,
    ///      so a made-up one, a tiny start cap against a huge market cap, would turn the USD minimums into dust amounts, and
    ///      automatic payouts of dust would cost more in gas than they are worth. The basis is therefore never less than the
    ///      valuation's reference amount for the same USD market cap, which comes from no pool, divided by
    ///      `REFERENCE_FLOOR_DIVISOR`. The reference may be out of date, hence the divisor: it only has to tell a real price
    ///      from dust. A quote with no reference, or a reference call that reverts, sets no floor.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @param quote The quote token, or zero for the native coin.
    /// @param startCap The launch's start cap, in the quote token's base units.
    /// @return basis The quote amount worth `usd` when converting USD minimums, in the quote token's base units.
    /// @return usd The starting market cap, in USD with 18 decimals: `startingMarketCapUsd`.
    function minimumsBasis(uint256 startingMarketCapUsd, address quote, uint256 startCap)
        external
        view
        returns (uint256 basis, uint256 usd)
    {
        usd = startingMarketCapUsd;
        basis = startCap;
        try valuation.referenceAmount(quote, usd) returns (uint256 referenceQuote) {
            uint256 floor = referenceQuote / REFERENCE_FLOOR_DIVISOR;
            if (floor > basis) basis = floor;
        } catch {}
    }

    /// @dev Works out the start cap. A 32-byte route is a direct start cap: it is checked against the bounds and used as given,
    ///      and the valuation is not read. Otherwise the default valuation of the starting market cap is read; when
    ///      `priceInfoDetailed` reverts, `amountForUsd` is tried, and when both revert the default is 0. An empty route, or a
    ///      qualified non-zero default, uses the default. Any other route is priced by `amountForUsdVia`, and the larger of that
    ///      and the default is used. Reverts `InvalidStartingMarketCap` when the result is zero or above `MAX_DIRECT_START_CAP`,
    ///      or a direct start cap is out of bounds.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @param quote The quote token, or zero for the native coin.
    /// @param route Empty, a 32-byte direct start cap, or an ABI-encoded valuation route.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd The starting market cap, in USD with 18 decimals: `startingMarketCapUsd`.
    function _startCap(uint256 startingMarketCapUsd, address quote, bytes memory route)
        private
        view
        returns (uint256 startCap, uint256 usd)
    {
        usd = startingMarketCapUsd;

        // A stated start cap is final. The default valuation reads pools at their price in this block, which anyone can set or
        // leave standing, so it must not be able to shrink or inflate a start cap the launch (or the PvE signer) chose.
        if (route.length == 32) {
            startCap = abi.decode(route, (uint256));
            if (startCap < MIN_DIRECT_START_CAP || startCap > MAX_DIRECT_START_CAP) revert InvalidStartingMarketCap();
            return (startCap, usd);
        }

        uint256 defaultQuote;
        bool defaultQualified;
        try valuation.priceInfoDetailed(quote, usd) returns (uint256 amt, uint8, uint256, bool qual) {
            defaultQuote = amt;
            defaultQualified = qual;
        } catch {
            try valuation.amountForUsd(quote, usd) returns (uint256 amt) {
                defaultQuote = amt;
            } catch {}
        }

        // A creator-supplied route is ignored whenever the default valuation returned a qualified stable or pool price, and
        // otherwise can only raise the start cap above the default.
        if (route.length == 0 || (defaultQualified && defaultQuote != 0)) {
            startCap = defaultQuote;
        } else {
            startCap = valuation.amountForUsdVia(quote, usd, route);
            if (defaultQuote > startCap) startCap = defaultQuote;
        }

        // A valuation-priced start cap has the same ceiling as a stated one, so the market's batch and fee amounts stay within the
        // sizes the module and the fee ledger store them in.
        if (startCap == 0 || startCap > MAX_DIRECT_START_CAP) revert InvalidStartingMarketCap();
    }
}
