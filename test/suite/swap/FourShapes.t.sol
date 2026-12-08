// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Measured, SwapBase} from "./SwapBase.sol";

/// @dev The four swap shapes through the generic swap contract, on every quote kind and creator fee: the fee to the wei by the
///      formulas, the split between platform and creator part, what the trader pays and receives, and what the pool sees.
contract FourShapesTest is SwapBase {
    function test_nativeQuoteFee0() public {
        _matrix(QuoteKind.Native, 0);
    }

    function test_nativeQuoteFee1() public {
        _matrix(QuoteKind.Native, 100);
    }

    function test_nativeQuoteFee2() public {
        _matrix(QuoteKind.Native, 200);
    }

    function test_nativeQuoteFee3() public {
        _matrix(QuoteKind.Native, 300);
    }

    function test_18DecimalQuoteFee0() public {
        _matrix(QuoteKind.Dec18, 0);
    }

    function test_18DecimalQuoteFee1() public {
        _matrix(QuoteKind.Dec18, 100);
    }

    function test_18DecimalQuoteFee2() public {
        _matrix(QuoteKind.Dec18, 200);
    }

    function test_18DecimalQuoteFee3() public {
        _matrix(QuoteKind.Dec18, 300);
    }

    function test_6DecimalQuoteFee0() public {
        _matrix(QuoteKind.Dec6, 0);
    }

    function test_6DecimalQuoteFee1() public {
        _matrix(QuoteKind.Dec6, 100);
    }

    function test_6DecimalQuoteFee2() public {
        _matrix(QuoteKind.Dec6, 200);
    }

    function test_6DecimalQuoteFee3() public {
        _matrix(QuoteKind.Dec6, 300);
    }

    /// @dev Runs exact-input buy, exact-input sell, exact-output buy and exact-output sell on a fresh market.
    function _matrix(QuoteKind kind, uint16 feeBps) internal {
        address token = _marketOf(kind, feeBps, "SHAPES");
        uint256 unit = _unitOf(kind);
        uint256 bought = _exactInputBuy(token, unit * 10);
        _next();
        _exactInputSell(token, bought / 3);
        _next();
        _exactOutputBuy(token, bought / 4, unit * 50);
        _next();
        vm.prank(alice);
        ERC20(token).transfer(carol, bought / 3);
        _exactOutputSell(token, unit * 3);
    }

    function _exactInputBuy(address token, uint256 amountIn) internal returns (uint256 tokensOut) {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 fee = _feeWithin(amountIn, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);

        vm.recordLogs();
        Measured memory m = _gswap(token, alice, true, -int256(amountIn), _nativeFor(token, amountIn));
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        assertEq(m.traderQuote, -int256(amountIn), "buyer pays the whole input");
        assertEq(m.managerQuote, int256(amountIn), "pool manager receives the whole input");
        assertEq(m.hookClaim, int256(fee), "hook claim is ceil(A*bps/1e4)");
        assertEq(m.treasuryCredit, int256(platform), "platform part rounds down");
        assertEq(m.projectCredit, int256(fee - platform), "creator part is the rest");
        assertApproxEqAbs(m.poolQuote, int256(amountIn - fee), 1, "pool sees the input without the fee");
        assertGt(m.traderTokens, 0, "buyer receives tokens");
        assertTrue(m.sqrtAfter != m.sqrtBefore, "price moved");

        assertTrue(e.found && e.isBuy, "Buy event");
        assertEq(e.token, token);
        assertEq(e.trader, address(swapper), "generic swap contract is the reported trader");
        assertEq(e.referrer, address(0));
        assertEq(e.marketId, _marketId(token));
        assertEq(e.quote, amountIn, "Buy.quoteIn is the gross amount");
        assertEq(e.tokens, uint256(m.traderTokens));
        assertEq(e.platformFee, platform);
        assertEq(e.projectFee, fee - platform);
        assertEq(e.sqrtPrice, m.sqrtAfter);
        return uint256(m.traderTokens);
    }

    function _exactInputSell(address token, uint256 tokensIn) internal {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        vm.recordLogs();
        Measured memory m = _gswap(token, alice, false, -int256(tokensIn), 0);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        uint256 gross = uint256(-m.poolQuote);
        uint256 fee = _feeWithin(gross, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);
        assertGt(gross, 0, "pool paid something");

        assertEq(m.traderTokens, -int256(tokensIn), "seller gives the whole input");
        assertEq(m.traderQuote, int256(gross - fee), "seller gets the pool's output less the fee");
        assertEq(m.managerQuote, -int256(gross - fee), "pool manager pays out the net amount");
        assertEq(m.hookClaim, int256(fee), "hook claim is ceil(G*bps/1e4)");
        assertEq(m.treasuryCredit, int256(platform));
        assertEq(m.projectCredit, int256(fee - platform));

        assertTrue(e.found && !e.isBuy, "Sell event");
        assertEq(e.quote, gross, "Sell.quoteOut is the pool output before fees");
        assertEq(e.tokens, tokensIn);
        assertEq(e.platformFee, platform);
        assertEq(e.projectFee, fee - platform);
        assertEq(e.sqrtPrice, m.sqrtAfter);
    }

    function _exactOutputBuy(address token, uint256 tokensOut, uint256 maxIn) internal {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        vm.recordLogs();
        Measured memory m = _gswap(token, bob, true, int256(tokensOut), _nativeFor(token, maxIn));
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        uint256 poolIn = uint256(m.poolQuote);
        uint256 fee = _feeOnTop(poolIn, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);

        assertEq(m.traderTokens, int256(tokensOut), "buyer receives exactly the asked tokens");
        assertEq(m.traderQuote, -int256(poolIn + fee), "buyer pays the pool's input plus the fee on top");
        assertEq(m.managerQuote, int256(poolIn + fee));
        assertEq(m.hookClaim, int256(fee), "hook claim is ceil(X*1e4/(1e4-bps)) - X");
        assertEq(m.treasuryCredit, int256(platform));
        assertEq(m.projectCredit, int256(fee - platform));
        // The fee is exactly `bps` of what the buyer paid, rounded up.
        assertGe((poolIn + fee) * (BPS - bps), poolIn * BPS, "fee covers bps of the total");

        assertTrue(e.found && e.isBuy);
        assertEq(e.quote, poolIn + fee);
        assertEq(e.tokens, tokensOut);
        assertEq(e.platformFee, platform);
        assertEq(e.projectFee, fee - platform);
    }

    function _exactOutputSell(address token, uint256 quoteOut) internal {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 fee = _feeOnTop(quoteOut, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);
        vm.recordLogs();
        Measured memory m = _gswap(token, carol, false, int256(quoteOut), 0);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        assertEq(m.traderQuote, int256(quoteOut), "seller receives exactly the asked quote");
        assertEq(m.managerQuote, -int256(quoteOut), "pool manager pays out the asked amount");
        assertEq(m.hookClaim, int256(fee), "hook claim is ceil(N*1e4/(1e4-bps)) - N");
        assertEq(m.treasuryCredit, int256(platform));
        assertEq(m.projectCredit, int256(fee - platform));
        assertLt(m.traderTokens, 0, "seller gave tokens");
        // The pool paid out the asked amount plus the fee: its reserve falls by at least that, at most one unit more.
        assertGe(uint256(-m.poolQuote), quoteOut + fee, "pool pays out net plus fee");
        assertLe(uint256(-m.poolQuote), quoteOut + fee + 1);

        assertTrue(e.found && !e.isBuy);
        assertEq(e.quote, quoteOut + fee, "Sell.quoteOut is the pool output before fees");
        assertEq(e.tokens, uint256(-m.traderTokens));
        assertEq(e.platformFee, platform);
        assertEq(e.projectFee, fee - platform);
    }
}
