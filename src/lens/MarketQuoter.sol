// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {ProtocolFeeLibrary} from "@uniswap/v4-core/src/libraries/ProtocolFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MarketCore} from "../core/MarketCore.sol";
import {Types} from "../libraries/Types.sol";
import {MaxxingRouter} from "../market/MaxxingRouter.sol";
import {UniswapV4Adapter} from "../market/UniswapV4Adapter.sol";

/// @title MarketQuoter
/// @notice Read-only quotes for buys and sells of MAXXING markets, for an exact input or an exact output, worked out from the
///         market's Uniswap v4 pool state, singly or many in one call.
/// @dev Reads the pool manager directly through `StateLibrary` and replays the v4 swap math tick by tick, with v4-core's own
///      `SwapMath`, so amounts round as they do in the pool. Applies the market's platform and creator fees the way `MaxxingHook`
///      takes them: always in the quote, on the trade's quote volume, with the total rounded up, the platform fee its pro-rata
///      share rounded down and the creator fee the rest.
///      - Exact-input buy of `A` quote: fee `ceil(A * bps / 10,000)`; the pool swaps `A` less the fee.
///      - Exact-input sell paying out `G` quote: fee `ceil(G * bps / 10,000)`; the seller receives `G` less the fee.
///      - Exact-output buy that costs the pool `X` quote: fee `ceil(X * 10,000 / (10,000 - bps)) - X`; the buyer pays `X` plus
///        the fee.
///      - Exact-output sell for `N` quote: fee `ceil(N * 10,000 / (10,000 - bps)) - N`; the pool pays out `N` plus the fee.
///      `bps` is the platform fee plus the creator fee. A complete quote equals what a trade through `MaxxingRouter` gives at the
///      same pool state. The quoter does not apply the Block 0 Shield or a market's custom trade rule, so a quoted trade can
///      still be refused; `exactOutputAllowed` tells whether the hook accepts exact-output trades at all. A quote token that
///      takes a tax on transfers delivers less than quoted. Holds no state.
contract MarketQuoter {
    using StateLibrary for IPoolManager;

    /// @notice Most swap steps one quote replays. Each step ends at the next initialized tick or at the end of a tick bitmap
    ///         word. A quote that needs more steps ends early with `complete` false.
    uint256 public constant MAX_STEPS = 256;

    /// @notice The result of one quote.
    struct Quote {
        /// @notice Output after fees: market tokens on a buy, quote on a sell, in base units. On a complete exact-output quote it
        ///         equals the requested output. When `complete` is false it covers only the part the replay swapped.
        uint256 amountOut;
        /// @notice Input of the trade, in base units: quote, fees included, on a buy; market tokens on a sell. On an exact-input
        ///         quote it equals the requested input. On an exact-output quote it is the input the trade needs; when `complete`
        ///         is false it covers only the part the replay swapped.
        uint256 amountInUsed;
        /// @notice Platform fee, in quote base units: the total fee times the platform fee rate over both rates, rounded down.
        uint256 platformFee;
        /// @notice Creator fee, in quote base units: the total fee less `platformFee`.
        uint256 projectFee;
        /// @notice The pool's square-root price before the trade, as Q64.96 (currency1 per currency0 of the pool).
        uint160 sqrtPriceBefore;
        /// @notice The pool's square-root price after the trade, as Q64.96 (currency1 per currency0 of the pool).
        uint160 sqrtPriceAfter;
        /// @notice How far the price moves, in basis points of the lower of the two prices, rounded down.
        uint256 priceMoveBps;
        /// @notice True when the replay swapped the whole requested amount. False when the price reached the pool's limit first,
        ///         in which case the trade itself reverts: the hook and the router require a full fill. Also false when the
        ///         replay stopped at `MAX_STEPS`, in which case the trade itself may still fill. The amounts of an incomplete
        ///         quote are indicative only.
        bool complete;
    }

    /// @dev Running state of a replayed swap.
    struct Walk {
        // Current square-root price, as Q64.96.
        uint160 sqrtPrice;
        // Current tick.
        int24 tick;
        // Liquidity in range at `sqrtPrice`.
        uint128 liquidity;
        // Part of the specified amount not yet swapped, in base units: input for an exact-input swap, output for an exact-output
        // swap.
        uint256 remaining;
        // Running total of the other side, in base units: output collected by an exact-input swap, input owed (pool fee included)
        // by an exact-output swap.
        uint256 other;
        // LP fee plus any Uniswap protocol fee for this direction, in hundredths of a basis point.
        uint24 swapFee;
        // Square-root price at which the replay stops: one unit inside the pool's price bounds.
        uint160 limit;
        // The pool's tick spacing.
        int24 spacing;
        // True for an exact-output swap.
        bool exactOutput;
    }

    /// @notice The MAXXING router, whose trades the quotes mirror.
    MaxxingRouter public immutable router;
    /// @notice The market registry.
    MarketCore public immutable marketCore;

    /// @notice Thrown when the arrays passed to `quoteMany` differ in length.
    error LengthMismatch();
    /// @notice Thrown when a quoted amount is above 2^255 - 1, the largest amount a Uniswap v4 swap can specify.
    error AmountTooLarge();

    /// @notice Creates the quoter for one router.
    /// @param router_ The MAXXING router. The market registry is read from it.
    constructor(MaxxingRouter router_) {
        router = router_;
        marketCore = router_.marketCore();
    }

    /// @notice Quotes a buy of `token` with exactly `amountIn` quote.
    /// @dev The fee is taken from the input before the swap: `ceil(amountIn * bps / 10,000)`, and the pool swaps the rest. An
    ///      input so small that the fee takes all of it quotes zero tokens; the trade itself reverts. Reverts when `token` is not
    ///      a registered market.
    /// @param token The market token.
    /// @param amountIn Quote to spend, fees included, in quote base units.
    /// @return result The quote.
    function quoteBuy(address token, uint256 amountIn) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        UniswapV4Adapter adapter = UniswapV4Adapter(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        uint256 fee = _feeWithin(amountIn, bps);
        result.amountInUsed = amountIn;
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        (, result.amountOut, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, _quoteIsCurrency0(adapter, token, market_.quote), amountIn - fee, false);
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Quotes a sell of exactly `amountIn` tokens of `token`.
    /// @dev The fee is taken from the swap's quote output `G`: `ceil(G * bps / 10,000)`. Reverts when `token` is not a registered
    ///      market.
    /// @param token The market token.
    /// @param amountIn Market tokens to sell, in token base units.
    /// @return result The quote.
    function quoteSell(address token, uint256 amountIn) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        UniswapV4Adapter adapter = UniswapV4Adapter(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        uint256 gross;
        result.amountInUsed = amountIn;
        (, gross, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, !_quoteIsCurrency0(adapter, token, market_.quote), amountIn, false);
        uint256 fee = _feeWithin(gross, bps);
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        result.amountOut = gross - fee;
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Quotes a buy of exactly `tokensOut` tokens of `token`: the quote the buyer pays for them.
    /// @dev The pool takes `X` quote for the tokens and the fee is added on top: `ceil(X * 10,000 / (10,000 - bps)) - X`, so
    ///      `amountInUsed` is `X` plus the fee, which is what `MaxxingRouter.buyExactOutput` spends. When the pool cannot deliver
    ///      `tokensOut`, `complete` is false, `amountOut` is what it can deliver and `amountInUsed` its cost; the trade itself
    ///      reverts. The hook refuses exact-output trades on some markets (see `exactOutputAllowed`); the quote is returned all
    ///      the same. Reverts with `AmountTooLarge` when `tokensOut` is above 2^255 - 1, and when `token` is not a registered
    ///      market.
    /// @param token The market token.
    /// @param tokensOut Market tokens to buy, in token base units.
    /// @return result The quote. `amountInUsed` is the quote to pay, fees included, in quote base units.
    function quoteBuyExactOutput(address token, uint256 tokensOut) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        UniswapV4Adapter adapter = UniswapV4Adapter(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        uint256 poolIn;
        (result.amountOut, poolIn, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, _quoteIsCurrency0(adapter, token, market_.quote), tokensOut, true);
        uint256 fee = _feeOnTop(poolIn, bps);
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        result.amountInUsed = poolIn + fee;
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Quotes a sell of `token` that pays the seller exactly `quoteOut` quote after fees: the tokens it takes.
    /// @dev The fee is added to the amount the pool pays out: `ceil(quoteOut * 10,000 / (10,000 - bps)) - quoteOut`, and
    ///      `amountInUsed` is the tokens the pool takes for `quoteOut` plus the fee, which is what
    ///      `MaxxingRouter.sellExactOutput` sells. When the pool cannot pay that much, `complete` is false and the quote covers
    ///      what the pool can pay, with the fee charged on that amount as on an exact-input sell; the trade itself reverts. The
    ///      hook refuses exact-output trades on some markets (see `exactOutputAllowed`); the quote is returned all the same.
    ///      Reverts with `AmountTooLarge` when `quoteOut` plus the fee is above 2^255 - 1, and when `token` is not a registered
    ///      market.
    /// @param token The market token.
    /// @param quoteOut Quote to receive after fees, in quote base units.
    /// @return result The quote. `amountInUsed` is the market tokens to sell, in token base units.
    function quoteSellExactOutput(address token, uint256 quoteOut) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        UniswapV4Adapter adapter = UniswapV4Adapter(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        if (quoteOut > uint256(type(int256).max)) revert AmountTooLarge();
        uint256 fee = _feeOnTop(quoteOut, bps);
        uint256 paid;
        (paid, result.amountInUsed, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, !_quoteIsCurrency0(adapter, token, market_.quote), quoteOut + fee, true);
        if (result.complete) {
            result.amountOut = quoteOut;
        } else {
            // The pool paid out less than asked: show the part it paid, with the fee an exact-input sell of it would carry.
            fee = _feeWithin(paid, bps);
            result.amountOut = paid - fee;
        }
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Whether the hook accepts exact-output trades of `token` now.
    /// @dev The hook refuses them, with `ExactInputOnly`, on a market with a custom trade rule. The exact-output quotes do not
    ///      check this.
    /// @param token The market token.
    /// @return True when exact-output trades are accepted. False for an address that is not a registered market.
    function exactOutputAllowed(address token) external view returns (bool) {
        Types.Market memory market_ = marketCore.market(token);
        return market_.launchTimestamp != 0 && market_.marketHook == address(0);
    }

    /// @notice Quotes several exact-input buys and sells, each against the current pool state, independently of the others.
    /// @dev Reverts with `LengthMismatch` when the three arrays differ in length, and when any token is not a registered market.
    /// @param tokens The market token of each trade.
    /// @param amountsIn The input of each trade: quote for a buy, market tokens for a sell, in base units.
    /// @param isBuys For each trade, true for a buy and false for a sell.
    /// @return results One quote per trade, in the order given.
    function quoteMany(address[] calldata tokens, uint256[] calldata amountsIn, bool[] calldata isBuys)
        external
        view
        returns (Quote[] memory results)
    {
        uint256 len = tokens.length;
        if (len != amountsIn.length || len != isBuys.length) revert LengthMismatch();
        results = new Quote[](len);
        for (uint256 i; i < len; ++i) {
            results[i] = isBuys[i] ? quoteBuy(tokens[i], amountsIn[i]) : quoteSell(tokens[i], amountsIn[i]);
        }
    }

    /// @dev Whether the market's quote is currency0 of its pool, which is the swap direction (`zeroForOne`) of a buy.
    function _quoteIsCurrency0(UniswapV4Adapter adapter, address token, address quote) private view returns (bool) {
        return Currency.unwrap(adapter.poolKey(token).currency0) == quote;
    }

    /// @dev Replays a swap of `amount` from the pool's current state, with the pool's LP fee plus any Uniswap protocol fee, up
    ///      to `MAX_STEPS` steps or the price limit. `amount` is the input of an exact-input swap or the output of an
    ///      exact-output swap. Returns the part of `amount` that was swapped, the total of the other side (output of an
    ///      exact-input swap, input of an exact-output swap), the square-root price before and after, and whether all of
    ///      `amount` was swapped. Reverts with `AmountTooLarge` when `amount` is above 2^255 - 1.
    function _walk(UniswapV4Adapter adapter, bytes32 marketId, bool zeroForOne, uint256 amount, bool exactOutput)
        private
        view
        returns (uint256 swapped, uint256 other, uint160 before, uint160 afterSwap, bool complete)
    {
        if (amount > uint256(type(int256).max)) revert AmountTooLarge();
        IPoolManager pm = adapter.poolManager();
        PoolId id = PoolId.wrap(marketId);
        (uint160 sqrtPrice, int24 tick, uint24 protocolFee, uint24 lpFee) = pm.getSlot0(id);
        before = sqrtPrice;
        uint16 oneWayFee = zeroForOne ? ProtocolFeeLibrary.getZeroForOneFee(protocolFee) : ProtocolFeeLibrary.getOneForZeroFee(protocolFee);
        Walk memory walk = Walk(
            sqrtPrice,
            tick,
            pm.getLiquidity(id),
            amount,
            0,
            oneWayFee == 0 ? lpFee : ProtocolFeeLibrary.calculateSwapFee(oneWayFee, lpFee),
            zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
            adapter.tickSpacing(),
            exactOutput
        );
        for (uint256 i; i < MAX_STEPS && walk.remaining != 0 && walk.sqrtPrice != walk.limit; ++i) {
            _step(pm, id, walk, zeroForOne);
        }
        return (amount - walk.remaining, walk.other, before, walk.sqrtPrice, walk.remaining == 0);
    }

    /// @dev One swap step to the next initialized tick (or the end of the bitmap word), as `Pool.swap` in v4-core does it, crossing
    ///      the tick's liquidity when it is reached. An exact-input step uses up input (pool fee included) and collects output;
    ///      an exact-output step uses up output and adds up the input it costs (pool fee included).
    function _step(IPoolManager pm, PoolId id, Walk memory walk, bool zeroForOne) private view {
        (int24 next, bool initialized) = _nextTick(pm, id, walk.tick, walk.spacing, zeroForOne);
        if (next < TickMath.MIN_TICK) next = TickMath.MIN_TICK;
        if (next > TickMath.MAX_TICK) next = TickMath.MAX_TICK;
        uint160 sqrtNext = TickMath.getSqrtPriceAtTick(next);
        uint160 start = walk.sqrtPrice;
        (uint160 reached, uint256 stepIn, uint256 stepOut, uint256 stepFee) = SwapMath.computeSwapStep(
            start,
            SwapMath.getSqrtPriceTarget(zeroForOne, sqrtNext, walk.limit),
            walk.liquidity,
            walk.exactOutput ? int256(walk.remaining) : -int256(walk.remaining),
            walk.swapFee
        );
        walk.sqrtPrice = reached;
        if (walk.exactOutput) {
            walk.remaining -= stepOut;
            walk.other += stepIn + stepFee;
        } else {
            walk.remaining -= stepIn + stepFee;
            walk.other += stepOut;
        }
        if (reached == sqrtNext) {
            if (initialized) {
                (, int128 net) = pm.getTickLiquidity(id, next);
                walk.liquidity = LiquidityMath.addDelta(walk.liquidity, zeroForOne ? -net : net);
            }
            walk.tick = zeroForOne ? next - 1 : next;
        } else if (reached != start) {
            walk.tick = TickMath.getTickAtSqrtPrice(reached);
        }
    }

    /// @dev `TickBitmap.nextInitializedTickWithinOneWord` from v4-core, reading the bitmap through `StateLibrary`.
    function _nextTick(IPoolManager pm, PoolId id, int24 tick, int24 spacing, bool lte)
        private
        view
        returns (int24 next, bool initialized)
    {
        unchecked {
            int24 compressed = tick / spacing;
            if (tick < 0 && tick % spacing != 0) --compressed;
            if (lte) {
                int16 word = int16(compressed >> 8);
                uint8 bit = uint8(uint24(compressed) & 0xff);
                uint256 masked = pm.getTickBitmap(id, word) & (type(uint256).max >> (uint256(type(uint8).max) - bit));
                initialized = masked != 0;
                next = initialized
                    ? (compressed - int24(uint24(bit - BitMath.mostSignificantBit(masked)))) * spacing
                    : (compressed - int24(uint24(bit))) * spacing;
            } else {
                int24 above = compressed + 1;
                int16 word = int16(above >> 8);
                uint8 bit = uint8(uint24(above) & 0xff);
                uint256 masked = pm.getTickBitmap(id, word) & ~((uint256(1) << bit) - 1);
                initialized = masked != 0;
                next = initialized
                    ? (above + int24(uint24(BitMath.leastSignificantBit(masked) - bit))) * spacing
                    : (above + int24(uint24(type(uint8).max - bit))) * spacing;
            }
        }
    }

    /// @dev Price move in basis points: (higher price / lower price - 1) x 10,000, from the squared ratio of square-root prices,
    ///      rounded down. Zero for a pool with no price.
    function _moveBps(uint160 before, uint160 afterSwap) private pure returns (uint256) {
        if (before == 0) return 0;
        uint160 high = afterSwap > before ? afterSwap : before;
        uint160 low = afterSwap > before ? before : afterSwap;
        uint256 ratio = FullMath.mulDiv(FullMath.mulDiv(high, Types.BPS, low), high, low);
        return ratio - Types.BPS;
    }

    /// @dev The fee contained in a gross quote amount: `bps` of `gross`, rounded up, as `MaxxingHook` computes it.
    function _feeWithin(uint256 gross, uint256 bps) private pure returns (uint256) {
        return (gross * bps + Types.BPS - 1) / Types.BPS;
    }

    /// @dev The fee to add to a net quote amount so that the fee is `bps` of the total, rounded up, as `MaxxingHook` computes
    ///      it. `bps` is always below 10,000.
    function _feeOnTop(uint256 net, uint256 bps) private pure returns (uint256) {
        uint256 rest = Types.BPS - bps;
        return (net * Types.BPS + rest - 1) / rest - net;
    }

    /// @dev Splits a total fee as `MaxxingHook` does: the platform fee is its pro-rata share rounded down, the creator fee is
    ///      the rest.
    function _splitFee(uint256 totalFee, uint256 protocolBps, uint256 bps) private pure returns (uint256 platformFee, uint256 projectFee) {
        if (totalFee == 0) return (0, 0);
        platformFee = totalFee * protocolBps / bps;
        projectFee = totalFee - platformFee;
    }
}
