// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {IMarketHook} from "../../../src/hooks/IMarketHook.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {MarketQuoter} from "../../../src/lens/MarketQuoter.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {LensBase, TradeLog} from "./LensBase.sol";

/// @dev A custom market hook that accepts every trade.
contract AcceptingMarketHook is IMarketHook {
    function beforeTrade(address, address, bool, uint256, bytes calldata) external {}
}

/// @dev Every quote of `MarketQuoter` against the trade the router then makes, on each quote kind and creator fee.
contract QuoterTest is LensBase {
    MarketQuoter internal quoter;

    function setUp() public override {
        super.setUp();
        quoter = d.quoter;
    }

    // ---------------------------------------------------------------- quote equals trade

    function _checkBuyIn(address token, uint256 amountIn, uint256 bps, uint16 protocolBps) internal {
        MarketQuoter.Quote memory q = quoter.quoteBuy(token, amountIn);
        uint160 before = _sqrtPrice(token);
        _recordLogs();
        (uint256 spent, uint256 got) = _buyIn(token, alice, amountIn);
        TradeLog memory t = _tradeLog();
        assertTrue(q.complete, "buy quote complete");
        assertEq(spent, amountIn, "buy spends the input");
        assertEq(q.amountInUsed, amountIn, "quote input");
        assertEq(got, q.amountOut, "buy tokens out");
        assertEq(q.sqrtPriceBefore, before, "price before");
        assertEq(q.sqrtPriceAfter, t.sqrtPrice, "price after");
        assertTrue(t.isBuy);
        assertEq(t.platformFee, q.platformFee, "buy platform fee");
        assertEq(t.projectFee, q.projectFee, "buy project fee");
        uint256 total = q.platformFee + q.projectFee;
        assertEq(total, _feeWithin(amountIn, bps), "exact-input buy fee is ceil(A*bps/1e4)");
        assertEq(q.platformFee, _platformPart(total, protocolBps, bps), "platform part rounds down");
        _checkMove(q);
    }

    function _checkSellIn(address token, uint256 amountIn, uint256 bps, uint16 protocolBps) internal {
        MarketQuoter.Quote memory q = quoter.quoteSell(token, amountIn);
        uint160 before = _sqrtPrice(token);
        _recordLogs();
        (uint256 spent, uint256 got) = _sellIn(token, alice, amountIn);
        TradeLog memory t = _tradeLog();
        assertTrue(q.complete, "sell quote complete");
        assertEq(spent, amountIn, "sell spends the input");
        assertEq(q.amountInUsed, amountIn, "quote input");
        assertEq(got, q.amountOut, "sell quote out");
        assertEq(q.sqrtPriceBefore, before, "price before");
        assertEq(q.sqrtPriceAfter, t.sqrtPrice, "price after");
        assertFalse(t.isBuy);
        assertEq(t.first, amountIn, "event tokens in");
        assertEq(t.platformFee, q.platformFee, "sell platform fee");
        assertEq(t.projectFee, q.projectFee, "sell project fee");
        uint256 total = q.platformFee + q.projectFee;
        assertEq(total, _feeWithin(t.second, bps), "exact-input sell fee is ceil(G*bps/1e4)");
        assertEq(q.amountOut, t.second - total, "seller gets the pool output less the fee");
        assertEq(q.platformFee, _platformPart(total, protocolBps, bps), "platform part rounds down");
        _checkMove(q);
    }

    function _checkBuyOut(address token, uint256 tokensOut, uint256 bps, uint16 protocolBps) internal {
        MarketQuoter.Quote memory q = quoter.quoteBuyExactOutput(token, tokensOut);
        assertTrue(q.complete, "exact-output buy quote complete");
        assertEq(q.amountOut, tokensOut, "quote output is the request");
        uint160 before = _sqrtPrice(token);
        _recordLogs();
        (uint256 spent, uint256 got) = _buyExactOut(token, alice, tokensOut, q.amountInUsed);
        TradeLog memory t = _tradeLog();
        assertEq(spent, q.amountInUsed, "buyer pays the quoted amount");
        assertEq(got, tokensOut, "buyer gets exactly the tokens asked for");
        assertEq(q.sqrtPriceBefore, before, "price before");
        assertEq(q.sqrtPriceAfter, t.sqrtPrice, "price after");
        assertTrue(t.isBuy);
        assertEq(t.first, q.amountInUsed, "event quote in, fees included");
        assertEq(t.second, tokensOut, "event tokens out");
        assertEq(t.platformFee, q.platformFee, "platform fee");
        assertEq(t.projectFee, q.projectFee, "project fee");
        uint256 total = q.platformFee + q.projectFee;
        assertEq(total, _feeOnTop(q.amountInUsed - total, bps), "exact-output buy fee is ceil(X*1e4/(1e4-bps)) - X");
        assertEq(q.platformFee, _platformPart(total, protocolBps, bps), "platform part rounds down");
        _checkMove(q);
    }

    function _checkSellOut(address token, uint256 quoteOut, uint256 bps, uint16 protocolBps) internal {
        MarketQuoter.Quote memory q = quoter.quoteSellExactOutput(token, quoteOut);
        assertTrue(q.complete, "exact-output sell quote complete");
        assertEq(q.amountOut, quoteOut, "quote output is the request");
        uint160 before = _sqrtPrice(token);
        _recordLogs();
        (uint256 spent, uint256 got) = _sellExactOut(token, alice, quoteOut, q.amountInUsed);
        TradeLog memory t = _tradeLog();
        assertEq(spent, q.amountInUsed, "seller spends the quoted tokens");
        assertEq(got, quoteOut, "seller gets exactly the quote asked for");
        assertEq(q.sqrtPriceBefore, before, "price before");
        assertEq(q.sqrtPriceAfter, t.sqrtPrice, "price after");
        assertFalse(t.isBuy);
        assertEq(t.first, q.amountInUsed, "event tokens in");
        assertEq(t.platformFee, q.platformFee, "platform fee");
        assertEq(t.projectFee, q.projectFee, "project fee");
        uint256 total = q.platformFee + q.projectFee;
        assertEq(t.second, quoteOut + total, "the pool pays the output plus the fee");
        assertEq(total, _feeOnTop(quoteOut, bps), "exact-output sell fee is ceil(N*1e4/(1e4-bps)) - N");
        assertEq(q.platformFee, _platformPart(total, protocolBps, bps), "platform part rounds down");
        _checkMove(q);
    }

    /// @dev `priceMoveBps` against a separate calculation at 1e18 precision, which may differ by one basis point of rounding.
    function _checkMove(MarketQuoter.Quote memory q) internal pure {
        (uint256 hi, uint256 lo) =
            q.sqrtPriceAfter > q.sqrtPriceBefore ? (q.sqrtPriceAfter, q.sqrtPriceBefore) : (q.sqrtPriceBefore, q.sqrtPriceAfter);
        uint256 root = FullMath.mulDiv(hi, 1e18, lo);
        uint256 ratio = root * root / 1e18;
        uint256 expected = ratio * 10_000 / 1e18 - 10_000;
        uint256 diff = expected > q.priceMoveBps ? expected - q.priceMoveBps : q.priceMoveBps - expected;
        // The contract rounds the ratio down in basis points and then multiplies it by the price ratio again, so its error is up to
        // the price ratio itself in basis points, plus one for this calculation.
        assertLe(diff, ratio / 1e18 + 1, "price move in basis points");
    }

    /// @dev All four shapes at three sizes each, at the pool's present state, trading as alice.
    function _checkAllShapes(address token) internal {
        Types.Market memory m = d.marketCore.market(token);
        uint256 bps = uint256(m.protocolFeeBps) + m.projectFeeBps;
        uint256 cap = m.startCap;
        uint256[3] memory buys = [cap / 1000, cap / 10, cap / 2];
        uint256[3] memory buyOuts = [uint256(1_000e18), 10_000_000e18, 100_000_000e18];
        uint256[3] memory sellOuts = [cap / 10_000, cap / 100, cap / 20];
        for (uint256 i; i < 3; ++i) {
            _checkBuyIn(token, buys[i], bps, m.protocolFeeBps);
            _next();
            _checkBuyOut(token, buyOuts[i], bps, m.protocolFeeBps);
            _next();
        }
        uint256 held = _tokenBalance(token, alice);
        uint256[3] memory sells = [held / 100, held / 3, held / 2];
        for (uint256 i; i < 3; ++i) {
            _checkSellIn(token, sells[i], bps, m.protocolFeeBps);
            _next();
            _checkSellOut(token, sellOuts[i], bps, m.protocolFeeBps);
            _next();
        }
    }

    function _tokenBalance(address token, address who) internal view returns (uint256) {
        return ERC20Like(token).balanceOf(who);
    }

    /// @dev Fresh pool, then after other traders bought, then after they sold part of it back.
    function _runKind(uint8 kind, uint16 fee) internal {
        address token = _market(kind, fee, "QT");
        _checkAllShapes(token);
        _next();
        (, uint256 got) = _buyIn(token, bob, _startCapOf(kind));
        _next();
        _checkAllShapes(token);
        _next();
        _sellIn(token, bob, got / 2);
        _next();
        _checkAllShapes(token);
    }

    function test_quotesEqualTradesNativeNoCreatorFee() public {
        _runKind(NATIVE, 0);
    }

    function test_quotesEqualTradesNativeOnePercent() public {
        _runKind(NATIVE, 100);
    }

    function test_quotesEqualTradesNativeTwoPercent() public {
        _runKind(NATIVE, 200);
    }

    function test_quotesEqualTradesNativeThreePercent() public {
        _runKind(NATIVE, 300);
    }

    function test_quotesEqualTrades18DecimalNoCreatorFee() public {
        _runKind(ERC18, 0);
    }

    function test_quotesEqualTrades18DecimalOnePercent() public {
        _runKind(ERC18, 100);
    }

    function test_quotesEqualTrades18DecimalTwoPercent() public {
        _runKind(ERC18, 200);
    }

    function test_quotesEqualTrades18DecimalThreePercent() public {
        _runKind(ERC18, 300);
    }

    function test_quotesEqualTrades6DecimalNoCreatorFee() public {
        _runKind(ERC6, 0);
    }

    function test_quotesEqualTrades6DecimalOnePercent() public {
        _runKind(ERC6, 100);
    }

    function test_quotesEqualTrades6DecimalTwoPercent() public {
        _runKind(ERC6, 200);
    }

    function test_quotesEqualTrades6DecimalThreePercent() public {
        _runKind(ERC6, 300);
    }

    // ---------------------------------------------------------------- edges

    function test_aOneWeiBuyQuotesZeroTokensAndTheTradeReverts() public {
        address token = _market(NATIVE, 200, "ONEWEI");
        MarketQuoter.Quote memory q = quoter.quoteBuy(token, 1);
        assertEq(q.amountOut, 0, "the fee takes the only wei");
        assertEq(q.platformFee + q.projectFee, 1, "the fee rounds up from zero to one wei");
        vm.prank(alice);
        vm.expectRevert();
        d.router.buyExactInput{value: 1}(token, 1, 0, alice, vm.getBlockTimestamp(), address(0));
    }

    function test_quoteFeeRoundsUpFromZeroOnATinyBuy() public {
        address token = _market(NATIVE, 100, "TINY");
        // 2 bps... total 200 bps: 1 wei * 200 / 10,000 rounds up to 1 wei, 49 wei to 1 wei, 51 wei to 2 wei.
        assertEq(quoter.quoteBuy(token, 49).platformFee + quoter.quoteBuy(token, 49).projectFee, 1);
        assertEq(quoter.quoteBuy(token, 51).platformFee + quoter.quoteBuy(token, 51).projectFee, 2);
        // 50 wei at 200 bps is exactly 1 wei: platform 100/200 of it rounds down to 0, the creator gets the rest.
        MarketQuoter.Quote memory q = quoter.quoteBuy(token, 50);
        assertEq(q.platformFee, 0);
        assertEq(q.projectFee, 1);
    }

    function test_quoteOfAnUnreachableAmountIsIncomplete() public {
        address token = _market(NATIVE, 0, "FAR");
        // The range runs to the tick edge, so only an astronomical amount (1e50 wei) uses it up.
        MarketQuoter.Quote memory buy = quoter.quoteBuy(token, 1e50);
        assertFalse(buy.complete, "more quote than the curve can take");
        assertGt(buy.amountOut, 0);
        MarketQuoter.Quote memory out = quoter.quoteBuyExactOutput(token, TOTAL_SUPPLY);
        assertFalse(out.complete, "the whole supply cannot be bought");
        _next();
        _buyIn(token, alice, 1 ether);
        MarketQuoter.Quote memory sell = quoter.quoteSellExactOutput(token, 1_000_000 ether);
        assertFalse(sell.complete, "the pool cannot pay out that much");
    }

    function test_theRouterRefusesWhatTheQuoterCallsIncomplete() public {
        address token = _market(NATIVE, 0, "FAR2");
        assertFalse(quoter.quoteBuyExactOutput(token, TOTAL_SUPPLY).complete);
        vm.prank(alice);
        vm.expectRevert();
        d.router.buyExactOutput{value: 1_000_000 ether}(token, TOTAL_SUPPLY, 1_000_000 ether, alice, vm.getBlockTimestamp(), address(0));
    }

    function test_quoteManyEqualsTheSingleQuotes() public {
        address a = _market(NATIVE, 100, "MANYA");
        address b = _market(ERC6, 300, "MANYB");
        _buyIn(a, alice, 1 ether);
        _buyIn(b, alice, 100e6);
        address[] memory tokens = new address[](4);
        uint256[] memory amounts = new uint256[](4);
        bool[] memory isBuys = new bool[](4);
        (tokens[0], amounts[0], isBuys[0]) = (a, 0.3 ether, true);
        (tokens[1], amounts[1], isBuys[1]) = (a, 1_000_000e18, false);
        (tokens[2], amounts[2], isBuys[2]) = (b, 50e6, true);
        (tokens[3], amounts[3], isBuys[3]) = (b, 10_000e18, false);
        MarketQuoter.Quote[] memory many = quoter.quoteMany(tokens, amounts, isBuys);
        assertEq(many.length, 4);
        for (uint256 i; i < 4; ++i) {
            MarketQuoter.Quote memory one = isBuys[i] ? quoter.quoteBuy(tokens[i], amounts[i]) : quoter.quoteSell(tokens[i], amounts[i]);
            assertEq(abi.encode(many[i]), abi.encode(one), "same quote as the single call");
        }
        assertEq(quoter.quoteMany(new address[](0), new uint256[](0), new bool[](0)).length, 0);
    }

    function test_quoteManyRefusesArraysOfDifferentLength() public {
        address[] memory tokens = new address[](2);
        vm.expectRevert(MarketQuoter.LengthMismatch.selector);
        quoter.quoteMany(tokens, new uint256[](1), new bool[](2));
        vm.expectRevert(MarketQuoter.LengthMismatch.selector);
        quoter.quoteMany(tokens, new uint256[](2), new bool[](3));
    }

    function test_exactOutputQuotesRefuseAmountsAboveTheInt256Limit() public {
        address token = _market(NATIVE, 100, "BIG");
        vm.expectRevert(MarketQuoter.AmountTooLarge.selector);
        quoter.quoteBuyExactOutput(token, uint256(type(int256).max) + 1);
        vm.expectRevert(MarketQuoter.AmountTooLarge.selector);
        quoter.quoteSellExactOutput(token, uint256(type(int256).max) + 1);
    }

    function test_aTokenWithNoMarketCannotBeQuoted() public {
        address unknown = makeAddr("not a market");
        vm.expectRevert();
        quoter.quoteBuy(unknown, 1 ether);
        vm.expectRevert();
        quoter.quoteSell(unknown, 1 ether);
        vm.expectRevert();
        quoter.quoteBuyExactOutput(unknown, 1 ether);
        vm.expectRevert();
        quoter.quoteSellExactOutput(unknown, 1 ether);
    }

    function test_quoterReadsTheRouterAndRegistry() public view {
        assertEq(address(quoter.router()), address(d.router));
        assertEq(address(quoter.marketCore()), address(d.marketCore));
        assertEq(quoter.MAX_STEPS(), 256);
    }

    // ---------------------------------------------------------------- exactOutputAllowed

    function test_exactOutputAllowedOnAPlainMarketAndNotOnAnUnknownAddress() public {
        address token = _market(NATIVE, 100, "ALLOW");
        assertTrue(quoter.exactOutputAllowed(token));
        assertFalse(quoter.exactOutputAllowed(makeAddr("not a market")));
        assertFalse(quoter.exactOutputAllowed(address(0)));
    }

    function test_exactOutputAllowedForARegisteredMarketAtEveryAgeAndItsQuoteMatchesTheTrade() public {
        address token = _launch(creator, "ANYAGE", _cfg(0, ""));
        assertTrue(quoter.exactOutputAllowed(token), "no launch limits delay exact-output trades, even in the launch second");
        _next();
        assertTrue(quoter.exactOutputAllowed(token));
        _skip(3 days);
        assertTrue(quoter.exactOutputAllowed(token));
        uint256 quoted = quoter.quoteBuyExactOutput(token, 1_000e18).amountInUsed;
        (uint256 spent, uint256 got) = _buyExactOut(token, alice, 1_000e18, 1 ether);
        assertEq(got, 1_000e18);
        assertEq(spent, quoted);
    }

    function test_exactOutputAllowedIsFalseOnAMarketWithACustomHookAndTheHookRefuses() public {
        AcceptingMarketHook hook = new AcceptingMarketHook();
        vm.prank(owner);
        d.registry.setMarketHook(address(hook), true);
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.marketHook = address(hook);
        address token = _launch(creator, "HOOKED", config);
        assertFalse(quoter.exactOutputAllowed(token), "false at once");
        _pastLaunchLimits();
        assertFalse(quoter.exactOutputAllowed(token), "and for good");
        assertTrue(quoter.exactOutputAllowed(_launchPlain("NOHOOK")), "a plain market next to it still allows it");
        _expectExactInputOnly(token);
        // Exact-input trades still work.
        (, uint256 got) = _buyIn(token, alice, 1 ether);
        assertGt(got, 0);
    }

    function _expectExactInputOnly(address token) internal {
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(d.router).call{value: 1 ether}(
            abi.encodeCall(d.router.buyExactOutput, (token, 1_000e18, 1 ether, alice, vm.getBlockTimestamp(), address(0)))
        );
        assertFalse(ok, "exact-output buy refused");
        assertTrue(_contains(ret, MaxxingHook.ExactInputOnly.selector), "refused with ExactInputOnly");
    }
}

interface ERC20Like {
    function balanceOf(address who) external view returns (uint256);
}
