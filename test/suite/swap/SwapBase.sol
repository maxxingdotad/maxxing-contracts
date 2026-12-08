// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev Everything a swap test measures around one trade, taken from balances, the pool and the fee ledger.
struct Measured {
    // Quote the trader's wallet gained (negative when it paid).
    int256 traderQuote;
    // Market tokens the trader's wallet gained (negative when it sold).
    int256 traderTokens;
    // Quote the pool manager's own balance gained.
    int256 managerQuote;
    // Quote claims (ERC-6909) the hook gained: the fee.
    int256 hookClaim;
    // Treasury credit gained in the fee ledger.
    int256 treasuryCredit;
    // Project fee gained in the ledger.
    int256 projectCredit;
    // Quote the pool's own reserve moved, from the price change and the liquidity: positive when the pool received quote.
    int256 poolQuote;
    // Pool sqrt price before and after.
    uint160 sqrtBefore;
    uint160 sqrtAfter;
}

/// @dev Helpers shared by the swap-area tests: markets of every quote kind and creator fee, trades through the generic swap
///      contract with every measurement the fee formulas need, and the four fee formulas written out independently of the hook.
abstract contract SwapBase is MaxxingBase {
    using StateLibrary for IPoolManager;

    uint256 internal constant BPS = 10_000;

    /// @dev The quote kinds the matrix tests run over.
    enum QuoteKind {
        Native,
        Dec18,
        Dec6
    }

    // ---------------------------------------------------------------- markets

    function _quoteAddress(QuoteKind kind) internal view returns (address) {
        if (kind == QuoteKind.Native) return address(0);
        return kind == QuoteKind.Dec18 ? address(quote18) : address(quote6);
    }

    /// @dev Start cap in the kind's base units: the same market scale in each.
    function _startCapOf(QuoteKind kind) internal pure returns (uint256) {
        if (kind == QuoteKind.Native) return 1.689 ether;
        return kind == QuoteKind.Dec18 ? 5_000 ether : 5_000e6;
    }

    /// @dev A trade size that is a small part of the market, in the kind's base units.
    function _unitOf(QuoteKind kind) internal pure returns (uint256) {
        return _startCapOf(kind) / 1_000;
    }

    /// @dev Launches a market of a quote kind with a creator fee in basis points (0, 100, 200 or 300), already past the launch
    ///      block and second. A creator fee above zero pays its whole share to `creatorWallet`.
    function _marketOf(QuoteKind kind, uint16 feeBps, string memory symbol) internal returns (address token) {
        bytes memory moduleConfig = feeBps == 0 ? bytes("") : _lanes(10_000, 0);
        token = _launch(creator, symbol, _cfgFor(_quoteAddress(kind), _startCapOf(kind), feeBps, moduleConfig));
        _pastLaunchLimits();
        _approveAll(token);
    }

    /// @dev Gives each wallet's approvals to the generic swap contract and the router, for the market's quote and token.
    function _approveAll(address token) internal {
        address quote = d.marketCore.market(token).quote;
        address[4] memory wallets = [creator, alice, bob, carol];
        for (uint256 i; i < wallets.length; ++i) {
            vm.startPrank(wallets[i]);
            ERC20(token).approve(address(swapper), type(uint256).max);
            ERC20(token).approve(address(d.router), type(uint256).max);
            if (quote != address(0)) {
                ERC20(quote).approve(address(swapper), type(uint256).max);
                ERC20(quote).approve(address(d.router), type(uint256).max);
            }
            vm.stopPrank();
        }
    }

    /// @dev Total fee in basis points and the protocol part, as the market stores them.
    function _bps(address token) internal view returns (uint256 total, uint256 protocol) {
        (,, uint16 protocolBps, uint16 projectBps,) = d.marketCore.tradeInfo(token);
        return (uint256(protocolBps) + projectBps, protocolBps);
    }

    function _quoteOf(address token) internal view returns (address) {
        return d.marketCore.market(token).quote;
    }

    // ---------------------------------------------------------------- the four fee formulas, independent of the hook

    /// @dev Exact-input buy of `a` and exact-input sell paying out `g`: the fee contained in a gross amount, rounded up.
    function _feeWithin(uint256 gross, uint256 bps) internal pure returns (uint256) {
        return (gross * bps + BPS - 1) / BPS;
    }

    /// @dev Exact-output buy that costs the pool `x` and exact-output sell that pays the trader `n`: the fee added on top.
    function _feeOnTop(uint256 net, uint256 bps) internal pure returns (uint256) {
        return (net * BPS + (BPS - bps) - 1) / (BPS - bps) - net;
    }

    /// @dev The platform part of a total fee rounds down; the creator part is the rest.
    function _platformPart(uint256 fee, uint256 protocolBps, uint256 totalBps) internal pure returns (uint256) {
        return totalBps == 0 ? 0 : fee * protocolBps / totalBps;
    }

    // ---------------------------------------------------------------- generic swaps with measurements

    function _isTokenZero(address token) internal view returns (bool) {
        return token < _quoteOf(token);
    }

    function _poolId(address token) internal view returns (PoolId) {
        return PoolIdLibrary.toId(d.adapter.poolKey(token));
    }

    function _marketId(address token) internal view returns (bytes32) {
        return PoolId.unwrap(_poolId(token));
    }

    /// @dev Direction of a buy: the quote is the input.
    function _zeroForOne(address token, bool isBuy) internal view returns (bool) {
        return isBuy != _isTokenZero(token);
    }

    /// @dev Swaps through the generic swap contract. `amountSpecified` is negative for exact input. Native coin is sent with the
    ///      call up to `maxNative` (the swap contract returns what it does not use). Returns every measurement.
    function _gswap(address token, address who, bool isBuy, int256 amountSpecified, uint256 maxNative) internal returns (Measured memory) {
        return _gswapLimit(token, who, isBuy, amountSpecified, 0, maxNative);
    }

    /// @dev `_gswap` with an explicit price limit (zero: none).
    function _gswapLimit(address token, address who, bool isBuy, int256 amountSpecified, uint160 limit, uint256 maxNative)
        internal
        returns (Measured memory)
    {
        Before memory b = _snapshot(token, who);
        _rawSwap(token, who, isBuy, amountSpecified, limit, _quoteOf(token) == address(0) && isBuy ? maxNative : 0);
        return _measure(token, who, isBuy, b);
    }

    /// @dev State read before a swap.
    struct Before {
        uint256 quote;
        uint256 tokens;
        uint256 manager;
        uint256 claim;
        uint256 treasury;
        uint256 project;
        uint160 sqrtPrice;
        uint128 liquidity;
    }

    function _snapshot(address token, address who) internal view returns (Before memory b) {
        address quote = _quoteOf(token);
        PoolId id = _poolId(token);
        b.quote = _quoteBalance(quote, who);
        b.tokens = ERC20(token).balanceOf(who);
        b.manager = _quoteBalance(quote, address(manager));
        b.claim = manager.balanceOf(address(d.hook), uint256(uint160(quote)));
        b.treasury = d.ledger.quoteOwed(quote, d.ledger.treasury());
        b.project = d.ledger.projectOwed(token);
        (b.sqrtPrice,,,) = manager.getSlot0(id);
        b.liquidity = manager.getLiquidity(id);
    }

    function _measure(address token, address who, bool isBuy, Before memory b) internal view returns (Measured memory m) {
        address quote = _quoteOf(token);
        PoolId id = _poolId(token);
        (uint160 sqrt1,,,) = manager.getSlot0(id);
        m.sqrtBefore = b.sqrtPrice;
        m.sqrtAfter = sqrt1;
        m.traderQuote = int256(_quoteBalance(quote, who)) - int256(b.quote);
        m.traderTokens = int256(ERC20(token).balanceOf(who)) - int256(b.tokens);
        m.managerQuote = int256(_quoteBalance(quote, address(manager))) - int256(b.manager);
        m.hookClaim = int256(manager.balanceOf(address(d.hook), uint256(uint160(quote)))) - int256(b.claim);
        m.treasuryCredit = int256(d.ledger.quoteOwed(quote, d.ledger.treasury())) - int256(b.treasury);
        m.projectCredit = int256(d.ledger.projectOwed(token)) - int256(b.project);
        // The pool's reserve of the quote, from the price move at constant liquidity. Rounded so that it matches the pool: what
        // the pool pays out rounds down, what it takes in rounds up. Before the first trade the price can sit on the edge of the
        // one range, where the liquidity is not yet active, so the liquidity after the trade is used then.
        uint128 liq = b.liquidity != 0 ? b.liquidity : manager.getLiquidity(id);
        m.poolQuote = isBuy
            ? int256(_poolQuoteAmount(token, b.sqrtPrice, sqrt1, liq, true))
            : -int256(_poolQuoteAmount(token, b.sqrtPrice, sqrt1, liq, false));
    }

    /// @dev The quote amount between two sqrt prices at constant liquidity, as the pool's own math computes it.
    function _poolQuoteAmount(address token, uint160 a, uint160 b, uint128 liquidity, bool roundUp) internal view returns (uint256) {
        (uint160 lo, uint160 hi) = a < b ? (a, b) : (b, a);
        return _isTokenZero(token)
            ? SqrtPriceMath.getAmount1Delta(lo, hi, liquidity, roundUp)
            : SqrtPriceMath.getAmount0Delta(lo, hi, liquidity, roundUp);
    }

    /// @dev A plain swap through the generic swap contract that can revert, with an explicit price limit (zero: none).
    function _rawSwap(address token, address who, bool isBuy, int256 amountSpecified, uint160 limit, uint256 value) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        bool zfo = _zeroForOne(token, isBuy);
        if (limit == 0) limit = zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        vm.prank(who);
        swapper.swap{value: value}(key, SwapParams(zfo, amountSpecified, limit), PoolSwapTest.TestSettings(false, false), "");
    }

    /// @dev What the pool manager reverts with when the hook reverts with `reason` inside `callback`.
    function _wrapped(bytes4 callback, bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(d.hook), callback, reason, abi.encodePacked(Hooks.HookCallFailed.selector)
        );
    }

    // ---------------------------------------------------------------- fee jobs

    /// @dev The market's job threshold as the factory sizes it: `JOB_THRESHOLD_BPS` of the start cap, at least the factory's payout
    ///      minimum in the quote ($5), at most `JOB_MAX_BATCH_BPS` of the start cap.
    function _jobThreshold(address market) internal view returns (uint256 t) {
        uint256 startCap = d.marketCore.market(market).startCap;
        (uint256 basis, uint256 usd) = d.curves.minimumsBasis(2_800 ether, _quoteOf(market), startCap);
        uint256 hookMin = usd == 0 ? 1 : basis * d.factory.holderPayoutMinimumUsd() / usd;
        if (hookMin == 0) hookMin = 1;
        uint256 byStartCap = startCap * 65 / BPS;
        t = byStartCap > hookMin ? byStartCap : hookMin;
        uint256 maxBatch = startCap * 250 / BPS;
        if (t > maxBatch) t = maxBatch;
        if (t == 0) t = 1;
    }

    /// @dev A native-coin buy through the generic swap contract with only 600,000 gas, so no waiting job fits in it.
    function _tradeWithLittleGas(address market, address who, uint256 amount) internal {
        PoolKey memory key = d.adapter.poolKey(market);
        SwapParams memory params = SwapParams(true, -int256(amount), TickMath.MIN_SQRT_PRICE + 1);
        vm.prank(who);
        swapper.swap{value: amount, gas: 600_000}(key, params, PoolSwapTest.TestSettings(false, false), "");
    }

    /// @dev A buy of 60 job thresholds that puts the market's creator fees (2% markets) above the threshold and skips the job.
    function _waitingWork(address market, address who) internal {
        _tradeWithLittleGas(market, who, _jobThreshold(market) * 60);
    }

    /// @dev The creator part of the fee on a buy of `volume` in a market with a 2% creator fee: the total rounds up, the platform
    ///      part (1% of 3%) rounds down.
    function _creatorPart(uint256 volume) internal pure returns (uint256) {
        uint256 fee = _feeWithin(volume, 300);
        return fee - fee * 100 / 300;
    }

    function _quoteClaimId(address token) internal view returns (uint256) {
        return uint256(uint160(_quoteOf(token)));
    }

    // ---------------------------------------------------------------- events

    bytes32 internal constant BUY_TOPIC = keccak256("Buy(address,address,address,bytes32,uint256,uint256,uint256,uint256,uint160)");
    bytes32 internal constant SELL_TOPIC = keccak256("Sell(address,address,address,bytes32,uint256,uint256,uint256,uint256,uint160)");

    /// @dev The hook's last `Buy` or `Sell` among recorded logs. `isBuy` tells which was found.
    struct TradeEvent {
        bool found;
        bool isBuy;
        address token;
        address trader;
        address referrer;
        bytes32 marketId;
        uint256 quote;
        uint256 tokens;
        uint256 platformFee;
        uint256 projectFee;
        uint160 sqrtPrice;
    }

    function _lastTradeEvent(Vm.Log[] memory logs) internal view returns (TradeEvent memory e) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook)) continue;
            bytes32 t = logs[i].topics[0];
            if (t != BUY_TOPIC && t != SELL_TOPIC) continue;
            e.found = true;
            e.isBuy = t == BUY_TOPIC;
            e.token = address(uint160(uint256(logs[i].topics[1])));
            e.trader = address(uint160(uint256(logs[i].topics[2])));
            e.referrer = address(uint160(uint256(logs[i].topics[3])));
            (e.marketId, e.quote, e.tokens, e.platformFee, e.projectFee, e.sqrtPrice) =
                abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
            // Buy carries (quoteIn, tokensOut); Sell carries (tokensIn, quoteOut).
            if (!e.isBuy) (e.quote, e.tokens) = (e.tokens, e.quote);
        }
    }

    // ---------------------------------------------------------------- generic-swap shorthands

    /// @dev Native coin to send with a generic buy of this market, or zero.
    function _nativeFor(address token, uint256 amount) internal view returns (uint256) {
        return _quoteOf(token) == address(0) ? amount : 0;
    }
}
