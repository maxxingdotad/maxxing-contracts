// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IV3PoolFactory, IV3PoolState, V3PoolDiscovery} from "../libraries/V3PoolDiscovery.sol";
import {V4PoolDiscovery} from "../libraries/V4PoolDiscovery.sol";
import {PriceReference} from "../libraries/PriceReference.sol";

/// @title IUsdAssetDecimals
/// @notice The decimals of the chain's USD stablecoin.
interface IUsdAssetDecimals {
    /// @notice The token's decimals.
    /// @return The number of decimals.
    function decimals() external view returns (uint8);
}

/// @title IV3PoolTokens
/// @notice The pair and fee tier of a Uniswap v3 pool, used to confirm a route's pool against the factory.
interface IV3PoolTokens {
    /// @notice The pool's first token, the one with the lower address.
    /// @return The token address.
    function token0() external view returns (address);
    /// @notice The pool's second token, the one with the higher address.
    /// @return The token address.
    function token1() external view returns (address);
    /// @notice The pool's fee tier.
    /// @return The fee, in hundredths of a basis point.
    function fee() external view returns (uint24);
}

/// @title PoolDiscoveryValuation
/// @notice Prices a USD amount in any quote token from live Uniswap v4 and v3 pools. `LaunchCurve` uses it to turn a market's
///         starting market cap in USD into its start cap in the market's quote.
/// @dev The chain's USD stablecoin (`usdAsset`) counts as exactly $1. Any other quote is priced along two default routes: USD to
///      native coin to quote, and USD straight to quote. Each leg uses the deepest searched v4 pool or the deepest v3 fee tier, and
///      prefers a v3 pool with a `TWAP_SECONDS` time-weighted price when it meets the depth floor. Every leg of a route is checked
///      for depth at 1% price impact (`minDepthUsd`) and raw in-range liquidity (`minLiquidity`); a route qualifies only when
///      every leg passes and none rests on a fallback rate. When no pool prices the native coin or the quote, the owner's
///      fallback rate for it is used, and the result is reported as unqualified.
///      v4 prices and v3 prices without enough oracle history are spot readings, which can be moved within a transaction.
///      Every pricing function is a view. The owner sets the floors and fallback rates, and configures v3 once.
contract PoolDiscoveryValuation is Ownable {
    /// @notice Where a valuation came from.
    enum Source {
        // No price.
        None,
        // The quote is `usdAsset`, valued at exactly $1.
        Stable,
        // Live pool prices.
        Pool,
        // A route resting on an owner-set fallback rate.
        Fallback
    }

    /// @notice One leg of an explicit valuation route passed to `amountForUsdVia`.
    struct PriceHop {
        /// @notice `HOP_V4` or `HOP_V3`. Any other value makes the route unusable.
        uint8 kind;
        /// @notice The v3 pool, for a `HOP_V3` leg. It must be the factory's pool for its pair and fee.
        address pool;
        /// @notice The v4 pool key, for a `HOP_V4` leg.
        PoolKey key;
    }

    /// @notice The depth and provenance of one pricing leg.
    struct HopAssessment {
        /// @notice Input the leg can take at about 1% price impact, in USD with 18 decimals.
        uint256 depthUsd;
        /// @notice Whether a pool priced the leg.
        bool priceConfirmed;
        /// @notice Whether the leg rests on an owner-set fallback rate.
        bool usedFallback;
    }

    /// @notice `PriceHop.kind` of a Uniswap v4 leg.
    uint8 public constant HOP_V4 = 1;
    /// @notice `PriceHop.kind` of a Uniswap v3 leg.
    uint8 public constant HOP_V3 = 2;
    /// @notice Window of the v3 time-weighted average price, in seconds (30 minutes).
    uint32 public constant TWAP_SECONDS = 1_800;
    /// @notice A v3 pool wins a leg unless the v4 pool has at least this many times its raw in-range liquidity (a v3 pool with a
    ///         time-weighted price that meets the depth floor wins regardless).
    uint256 public constant V3_PREFERENCE = 10;
    /// @dev Divides a leg's virtual input reserve to get the input that moves the price about 1%: the square-root price moves 0.5%,
    ///      which takes 1/200 of the virtual reserve.
    uint256 private constant IMPACT_DIVISOR = 200;

    /// @notice The Uniswap v4 `StateView` contract that reads v4 pool state.
    IStateView public immutable stateView;
    /// @notice The chain's USD stablecoin, valued at exactly $1.
    address public immutable usdAsset;
    /// @notice 10 to the power of `usdAsset`'s decimals.
    uint256 public immutable usdScale;

    /// @notice Least raw in-range liquidity every leg of a qualified default route must have, in the pool's liquidity units. Zero
    ///         disables the check. Not applied to explicit routes.
    uint128 public minLiquidity;
    /// @notice Least depth at 1% price impact every leg of a qualified route must have, in USD with 18 decimals. Zero disables
    ///         the check.
    uint256 public minDepthUsd;
    /// @notice Owner-set rate used when no pool prices a quote, in the quote's base units per 1 USD. Zero for none.
    mapping(address quote => uint256 amount) public fallbackQuotePerUsd;
    /// @notice The Uniswap v3 factory. Zero until `configureV3`, and v3 pools are not used until then.
    address public v3Factory;
    /// @notice The chain's wrapped native coin, which stands for the native coin in v3 pools.
    address public weth;

    /// @notice Emitted when the owner sets `minLiquidity`.
    /// @param minLiquidity The new floor, in the pool's liquidity units.
    event MinLiquiditySet(uint128 minLiquidity);
    /// @notice Emitted when the owner sets `minDepthUsd`.
    /// @param minDepthUsd The new floor, in USD with 18 decimals.
    event MinDepthUsdSet(uint256 minDepthUsd);
    /// @notice Emitted once, when the owner configures v3.
    /// @param factory The Uniswap v3 factory.
    /// @param weth The chain's wrapped native coin.
    event V3Configured(address indexed factory, address indexed weth);
    /// @notice Emitted when the owner sets a quote's fallback rate.
    /// @param quote The quote token, or zero for the native coin.
    /// @param quotePerUsd The new rate, in the quote's base units per 1 USD. Zero removes it.
    event FallbackRateSet(address indexed quote, uint256 quotePerUsd);

    /// @notice Thrown when a configured address has no code.
    error InvalidValuation();
    /// @notice Thrown when `configureV3` is called a second time.
    error AlreadyConfigured();

    /// @notice Creates the valuation contract.
    /// @dev Reads `usdAsset`'s decimals once. Reverts with `InvalidValuation` when `stateView_` or `usdAsset_` has no code.
    /// @param owner_ The owner, who sets the floors and fallback rates.
    /// @param stateView_ The Uniswap v4 `StateView` contract.
    /// @param usdAsset_ The chain's USD stablecoin.
    constructor(address owner_, address stateView_, address usdAsset_) Ownable(owner_) {
        if (stateView_.code.length == 0 || usdAsset_.code.length == 0) revert InvalidValuation();
        stateView = IStateView(stateView_);
        usdAsset = usdAsset_;
        usdScale = 10 ** uint256(IUsdAssetDecimals(usdAsset_).decimals());
    }

    /// @notice Turns on v3 pools, once.
    /// @dev Only the owner. Reverts with `AlreadyConfigured` when v3 is already configured and with `InvalidValuation` when either
    ///      address has no code.
    /// @param factory_ The Uniswap v3 factory.
    /// @param weth_ The chain's wrapped native coin.
    function configureV3(address factory_, address weth_) external onlyOwner {
        if (v3Factory != address(0)) revert AlreadyConfigured();
        if (factory_.code.length == 0 || weth_.code.length == 0) revert InvalidValuation();
        v3Factory = factory_;
        weth = weth_;
        emit V3Configured(factory_, weth_);
    }

    /// @notice Sets the raw in-range liquidity floor for every leg of a qualified default route. Only the owner.
    /// @param minLiquidity_ The floor, in the pool's liquidity units. Zero disables it.
    function setMinLiquidity(uint128 minLiquidity_) external onlyOwner {
        minLiquidity = minLiquidity_;
        emit MinLiquiditySet(minLiquidity_);
    }

    /// @notice Sets the depth floor at 1% price impact for every leg of a qualified route. Only the owner.
    /// @param minDepthUsd_ The floor, in USD with 18 decimals. Zero disables it.
    function setMinDepthUsd(uint256 minDepthUsd_) external onlyOwner {
        minDepthUsd = minDepthUsd_;
        emit MinDepthUsdSet(minDepthUsd_);
    }

    /// @notice Sets the rate used for a quote when no pool prices it. Only the owner. A result that uses it is never qualified.
    /// @dev The rate is also the quote's reference price (see `referenceAmount`), whether or not a pool prices the quote.
    /// @param quote The quote token, or zero for the native coin.
    /// @param quotePerUsd_ The rate, in the quote's base units per 1 USD. Zero removes it.
    function setFallbackRate(address quote, uint256 quotePerUsd_) external onlyOwner {
        fallbackQuotePerUsd[quote] = quotePerUsd_;
        emit FallbackRateSet(quote, quotePerUsd_);
    }

    /// @notice The quote amount worth `usdValue` by the only two prices no trader can move: exactly $1 for `usdAsset`, and the
    ///         owner's fallback rate for any other quote. No pool is read.
    /// @dev The fallback rate is set by hand and may be out of date, so this is a rough reference, not a price to trade at.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return The quote amount, in the quote's base units. Zero for a quote with no fallback rate.
    function referenceAmount(address quote, uint256 usdValue) external view returns (uint256) {
        return (quote == usdAsset ? usdScale : fallbackQuotePerUsd[quote]) * usdValue / 1 ether;
    }

    /// @notice The quote amount worth `usdValue`, from the default routes, qualified or not.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when nothing prices it.
    function amountForUsd(address quote, uint256 usdValue) external view returns (uint256 quoteAmount) {
        (quoteAmount,,,,) = _priceDetailed(quote, usdValue);
    }

    /// @notice The default-route valuation with its source and the route's raw liquidity.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when nothing prices it.
    /// @return source Where the price came from.
    /// @return liquidity The smallest raw in-range liquidity of the chosen route's legs. The largest value for `usdAsset`, zero for
    ///         a fallback rate.
    function priceInfo(address quote, uint256 usdValue) external view returns (uint256 quoteAmount, Source source, uint128 liquidity) {
        (quoteAmount, source, liquidity,,) = _priceDetailed(quote, usdValue);
    }

    /// @notice The default-route valuation with its source, its depth, and whether every leg meets the floors.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when nothing prices it.
    /// @return source Where the price came from.
    /// @return depthUsd The smallest depth at 1% price impact of the chosen route's legs, in USD with 18 decimals. The largest
    ///         value for `usdAsset`, zero for a route resting on a fallback rate.
    /// @return qualified Whether every leg of the chosen route was priced by a pool and meets `minDepthUsd` and `minLiquidity`.
    function priceInfoDetailed(address quote, uint256 usdValue)
        external
        view
        returns (uint256 quoteAmount, Source source, uint256 depthUsd, bool qualified)
    {
        (quoteAmount, source,, depthUsd, qualified) = _priceDetailed(quote, usdValue);
    }

    /// @notice The quote amount worth `usdValue` along an explicit route, or along the default routes when `route` is empty.
    /// @dev The route is `abi.encode(address from, PriceHop[] hops)`. `from` must be `usdAsset` or zero (the native coin, priced
    ///      through the default USD-to-native leg, which must qualify when `minDepthUsd` is set). Each hop must start in the
    ///      currency the previous one ended in, and the last must end in `quote`; the native coin and `weth` count as the same.
    ///      With `minDepthUsd` set, every hop must meet it. Any failure returns zero. Reverts when `route` does not decode.
    ///      Hops may name any v4 pool, with any hook, and any v3 pool the factory created.
    /// @param quote The quote token, or zero for the native coin.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @param route The ABI-encoded route, or empty for the default routes.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when the route is unusable.
    function amountForUsdVia(address quote, uint256 usdValue, bytes calldata route) external view returns (uint256 quoteAmount) {
        if (route.length == 0) {
            (quoteAmount,,,,) = _priceDetailed(quote, usdValue);
            return quoteAmount;
        }
        (address from, PriceHop[] memory hops) = abi.decode(route, (address, PriceHop[]));
        return _priceVia(quote, usdValue, from, hops);
    }

    /// @dev Walks an explicit route and returns the quote amount, or zero when any hop fails. Every hop's depth is measured
    ///      against the full `usdValue`, since each hop carries the same value in a different currency.
    function _priceVia(address quote, uint256 usdValue, address from, PriceHop[] memory hops) private view returns (uint256 amount) {
        if (usdValue == 0 || hops.length == 0) return 0;
        address current;
        uint256 requiredDepth = minDepthUsd;
        if (from == usdAsset) {
            amount = usdValue * usdScale / 1 ether;
            current = usdAsset;
        } else if (from == address(0)) {
            bool nativeQualified;
            (amount,,,, nativeQualified) = _priceDetailed(address(0), usdValue);
            if (amount == 0) return 0;
            if (requiredDepth != 0 && !nativeQualified) return 0;
            current = address(0);
        } else {
            return 0;
        }
        for (uint256 i; i < hops.length && amount != 0; ++i) {
            uint256 hopDepth;
            (amount, current, hopDepth) = _hop(hops[i], current, amount, usdValue);
            if (requiredDepth != 0 && hopDepth < requiredDepth) return 0;
        }
        if (!_sameAsset(current, quote)) return 0;
    }

    /// @dev Prices one explicit hop by its kind. An unknown kind returns zero.
    function _hop(PriceHop memory hop, address current, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, address next, uint256 depthUsd)
    {
        if (hop.kind == HOP_V4) return _v4Hop(hop.key, current, amountIn, usdValue);
        if (hop.kind == HOP_V3) return _v3Hop(hop.pool, current, amountIn, usdValue);
        return (0, current, 0);
    }

    /// @dev Prices a v4 hop at the pool's spot price. Returns zero when the hop does not start in `current` or the pool is not
    ///      initialized or has no in-range liquidity.
    function _v4Hop(PoolKey memory key, address current, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, address next, uint256 depthUsd)
    {
        address c0 = Currency.unwrap(key.currency0);
        address c1 = Currency.unwrap(key.currency1);
        bool zeroForOne;
        if (_sameAsset(current, c0)) zeroForOne = true;
        else if (!_sameAsset(current, c1)) return (0, current, 0);
        PoolId id = PoolIdLibrary.toId(key);
        (uint160 sqrtPrice,,,) = stateView.getSlot0(id);
        uint128 liq = stateView.getLiquidity(id);
        if (sqrtPrice == 0 || liq == 0) return (0, current, 0);
        depthUsd = _depthUsd(liq, sqrtPrice, zeroForOne, amountIn, usdValue);
        return (PriceReference.quote(sqrtPrice, amountIn, zeroForOne), zeroForOne ? c1 : c0, depthUsd);
    }

    /// @dev Prices a v3 hop at the pool's 30-minute average price, or its spot price when the pool's history is too short.
    function _v3Hop(address pool, address current, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, address next, uint256 depthUsd)
    {
        if (v3Factory == address(0) || pool.code.length == 0) return (0, current, 0);
        (address t0, address t1, bool ok) = _v3Pair(pool);
        if (!ok) return (0, current, 0);
        bool zeroForOne;
        if (_sameAsset(current, t0)) zeroForOne = true;
        else if (!_sameAsset(current, t1)) return (0, current, 0);
        uint128 liq = IV3PoolState(pool).liquidity();
        (uint160 sqrtPrice,) = _averagePrice(pool);
        if (sqrtPrice == 0 || liq == 0) return (0, current, 0);
        depthUsd = _depthUsd(liq, sqrtPrice, zeroForOne, amountIn, usdValue);
        return (PriceReference.quote(sqrtPrice, amountIn, zeroForOne), zeroForOne ? t1 : t0, depthUsd);
    }

    /// @dev Reads a v3 pool's pair and confirms the factory created it, so a look-alike contract cannot pose as a pool.
    function _v3Pair(address pool) private view returns (address t0, address t1, bool ok) {
        try IV3PoolTokens(pool).token0() returns (address a) {
            t0 = a;
        } catch {
            return (t0, t1, false);
        }
        try IV3PoolTokens(pool).token1() returns (address b) {
            t1 = b;
        } catch {
            return (t0, t1, false);
        }
        try IV3PoolTokens(pool).fee() returns (uint24 fee) {
            ok = IV3PoolFactory(v3Factory).getPool(t0, t1, fee) == pool;
        } catch {
            return (t0, t1, false);
        }
    }

    /// @dev Equal addresses, or the native coin (zero) and `weth` in either order once v3 is configured.
    function _sameAsset(address a, address b) private view returns (bool) {
        if (a == b) return true;
        return weth != address(0) && ((a == address(0) && b == weth) || (a == weth && b == address(0)));
    }

    /// @dev The default valuation. The USD-to-native leg falls back to the native coin's fallback rate when no pool prices it.
    ///      Among the native and direct USD routes, a qualified route wins, and of two qualified routes the one giving more quote.
    ///      With none qualified, a route is returned unqualified: the direct USD route when it exists and the native route rests on
    ///      the native fallback rate, otherwise the one giving more quote. With no route at all, the quote's own fallback rate is
    ///      used.
    function _priceDetailed(address quote, uint256 usdValue)
        private
        view
        returns (uint256 amount, Source source, uint128 liquidity, uint256 depthUsd, bool qualified)
    {
        if (usdValue == 0) return (0, Source.None, 0, 0, false);
        uint256 usdAmount = usdValue * usdScale / 1 ether;
        if (quote == usdAsset) return (usdAmount, Source.Stable, type(uint128).max, type(uint256).max, true);

        uint256 requiredDepth = minDepthUsd;
        (uint256 nativeAmount, uint128 nativeLiq, HopAssessment memory usdToNative) = _spot(usdAsset, address(0), usdAmount, usdValue);
        if (nativeAmount == 0) {
            nativeAmount = fallbackQuotePerUsd[address(0)] * usdValue / 1 ether;
            if (nativeAmount != 0) {
                usdToNative = HopAssessment(0, false, true);
            }
        }
        if (quote == address(0)) {
            if (nativeAmount == 0) return (0, Source.None, 0, 0, false);
            bool ok = _qualifies(usdToNative, requiredDepth) && nativeLiq >= minLiquidity;
            return (nativeAmount, usdToNative.usedFallback ? Source.Fallback : Source.Pool, nativeLiq, usdToNative.depthUsd, ok);
        }

        uint256 viaNative;
        uint128 viaNativeLiq;
        HopAssessment memory nativeToQuote;
        if (nativeAmount != 0) {
            (viaNative, viaNativeLiq, nativeToQuote) = _spot(address(0), quote, nativeAmount, usdValue);
        }
        (uint256 viaUsd, uint128 viaUsdLiq, HopAssessment memory usdToQuote) = _spot(usdAsset, quote, usdAmount, usdValue);

        // The two-leg route qualifies only when both legs qualify on their own: no fallback rate on the first leg, and both legs
        // above the depth and liquidity floors.
        bool nativeQualified = viaNative != 0 && _qualifies(usdToNative, requiredDepth) && _qualifies(nativeToQuote, requiredDepth)
            && nativeLiq >= minLiquidity && viaNativeLiq >= minLiquidity;
        bool usdQualified = viaUsd != 0 && _qualifies(usdToQuote, requiredDepth) && viaUsdLiq >= minLiquidity;

        uint256 nativeRouteDepth = usdToNative.depthUsd < nativeToQuote.depthUsd ? usdToNative.depthUsd : nativeToQuote.depthUsd;
        uint128 nativeRouteLiq = nativeLiq < viaNativeLiq ? nativeLiq : viaNativeLiq;
        Source nativeRouteSource = usdToNative.usedFallback ? Source.Fallback : Source.Pool;

        if (nativeQualified || usdQualified) {
            if (!usdQualified || (nativeQualified && viaNative >= viaUsd)) {
                return (viaNative, Source.Pool, nativeRouteLiq, nativeRouteDepth, true);
            }
            return (viaUsd, Source.Pool, viaUsdLiq, usdToQuote.depthUsd, true);
        }
        if (viaNative != 0 || viaUsd != 0) {
            // A route priced only by pools wins over one resting on the native fallback rate.
            if (viaUsd != 0 && (viaNative == 0 || usdToNative.usedFallback)) {
                return (viaUsd, Source.Pool, viaUsdLiq, usdToQuote.depthUsd, false);
            }
            if (viaUsd == 0 || viaNative >= viaUsd) {
                return (viaNative, nativeRouteSource, nativeRouteLiq, nativeRouteDepth, false);
            }
            return (viaUsd, Source.Pool, viaUsdLiq, usdToQuote.depthUsd, false);
        }

        amount = fallbackQuotePerUsd[quote] * usdValue / 1 ether;
        return (amount, amount == 0 ? Source.None : Source.Fallback, 0, 0, false);
    }

    /// @dev Whether a pool priced the leg, without a fallback rate, at a depth of at least `requiredDepthUsd`.
    function _qualifies(HopAssessment memory hop, uint256 requiredDepthUsd) private pure returns (bool) {
        return hop.priceConfirmed && !hop.usedFallback && hop.depthUsd >= requiredDepthUsd;
    }

    /// @dev Prices one default leg from the deepest searched v4 pool and the deepest v3 fee tier. v4 is read at its spot price; v3
    ///      at its 30-minute average price, or its spot price when the pool's history is too short.
    function _spot(address tokenIn, address tokenOut, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, uint128 liquidity, HopAssessment memory hop)
    {
        if (amountIn == 0 || tokenIn == tokenOut) return (0, 0, hop);

        (bool found4, PoolKey memory key4, uint128 liq4, uint160 sqrtPrice4) = V4PoolDiscovery.best(address(stateView), tokenIn, tokenOut);
        uint256 out4;
        uint256 depth4;
        if (found4 && liq4 != 0 && sqrtPrice4 != 0) {
            bool inIs0 = tokenIn == Currency.unwrap(key4.currency0);
            out4 = PriceReference.quote(sqrtPrice4, amountIn, inIs0);
            depth4 = _depthUsd(liq4, sqrtPrice4, inIs0, amountIn, usdValue);
        }

        address wrappedIn = tokenIn == address(0) ? weth : tokenIn;
        address wrappedOut = tokenOut == address(0) ? weth : tokenOut;
        (address pool3,, uint128 liq3) = V3PoolDiscovery.best(v3Factory, wrappedIn, wrappedOut);
        uint256 out3;
        uint256 depth3;
        bool hasTwap3;
        if (pool3 != address(0) && liq3 != 0) {
            uint160 sqrtPrice3;
            (sqrtPrice3, hasTwap3) = _averagePrice(pool3);
            if (sqrtPrice3 != 0) {
                bool inIs0 = wrappedIn < wrappedOut;
                out3 = PriceReference.quote(sqrtPrice3, amountIn, inIs0);
                depth3 = _depthUsd(liq3, sqrtPrice3, inIs0, amountIn, usdValue);
            }
        }

        // v3 wins when it has a 30-minute average price and meets the depth floor, since an average is harder to move than a spot
        // price; or when v4 has less than `V3_PREFERENCE` times its raw liquidity; or when v4 gives no price.
        bool v3BeatsV4 = out3 != 0 && ((hasTwap3 && depth3 >= minDepthUsd) || uint256(liq3) * V3_PREFERENCE > liq4 || out4 == 0);
        if (v3BeatsV4) {
            return (out3, liq3, HopAssessment(depth3, true, false));
        }
        if (out4 != 0) {
            return (out4, liq4, HopAssessment(depth4, true, false));
        }
    }

    /// @dev Input the leg can take at about 1% price impact, in USD with 18 decimals: the input currency's virtual reserve at the
    ///      current price (`L / sqrtP` for currency0, `L * sqrtP` for currency1) divided by `IMPACT_DIVISOR`, valued at the rate
    ///      `usdValue / amountIn`. Uses in-range liquidity only, so it assumes the liquidity stays constant over that move.
    function _depthUsd(uint128 liquidity, uint160 sqrtPrice, bool inIs0, uint256 amountIn, uint256 usdValue)
        private
        pure
        returns (uint256)
    {
        if (liquidity == 0 || sqrtPrice == 0 || amountIn == 0 || usdValue == 0) return 0;
        uint256 virtualIn = inIs0 ? FullMath.mulDiv(liquidity, 1 << 96, sqrtPrice) : FullMath.mulDiv(liquidity, sqrtPrice, 1 << 96);
        uint256 denom = amountIn * IMPACT_DIVISOR;
        return FullMath.mulDiv(virtualIn, usdValue, denom);
    }

    /// @dev The v3 pool's square-root price at its arithmetic-mean tick over `TWAP_SECONDS`, rounded toward negative infinity as
    ///      Uniswap's oracle library does. When `observe` reverts (the pool's history is too short), returns the spot price and
    ///      `isTwap` false.
    function _averagePrice(address pool) private view returns (uint160 sqrtPrice, bool isTwap) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = TWAP_SECONDS;
        try IV3PoolState(pool).observe(secondsAgos) returns (int56[] memory ticks, uint160[] memory) {
            int56 delta = ticks[1] - ticks[0];
            int56 average = delta / int56(int32(TWAP_SECONDS));
            if (delta < 0 && delta % int56(int32(TWAP_SECONDS)) != 0) --average;
            return (TickMath.getSqrtPriceAtTick(int24(average)), true);
        } catch {
            return (V3PoolDiscovery.sqrtPrice(pool), false);
        }
    }
}
