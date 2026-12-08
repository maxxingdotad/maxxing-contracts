// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev The four swap shapes through the router: what the caller pays and receives, the refund of what an exact-output trade does
///      not use, the recipient, the referrer, and that the router keeps nothing.
contract RouterTradesTest is SwapBase {
    function test_buyExactInputNative() public {
        _buyExactIn(QuoteKind.Native);
    }

    function test_buyExactInput18Decimals() public {
        _buyExactIn(QuoteKind.Dec18);
    }

    function test_buyExactInput6Decimals() public {
        _buyExactIn(QuoteKind.Dec6);
    }

    function test_sellExactInputNative() public {
        _sellExactIn(QuoteKind.Native);
    }

    function test_sellExactInput18Decimals() public {
        _sellExactIn(QuoteKind.Dec18);
    }

    function test_sellExactInput6Decimals() public {
        _sellExactIn(QuoteKind.Dec6);
    }

    function test_buyExactOutputNative() public {
        _buyExactOut(QuoteKind.Native);
    }

    function test_buyExactOutput18Decimals() public {
        _buyExactOut(QuoteKind.Dec18);
    }

    function test_buyExactOutput6Decimals() public {
        _buyExactOut(QuoteKind.Dec6);
    }

    function test_sellExactOutputNative() public {
        _sellExactOut(QuoteKind.Native);
    }

    function test_sellExactOutput18Decimals() public {
        _sellExactOut(QuoteKind.Dec18);
    }

    function test_sellExactOutput6Decimals() public {
        _sellExactOut(QuoteKind.Dec6);
    }

    function test_routerKeepsNothingAfterAnyShape() public {
        for (uint256 k; k < 3; ++k) {
            QuoteKind kind = QuoteKind(k);
            address token = _marketOf(kind, 200, string.concat("KEEP", vm.toString(k)));
            uint256 unit = _unitOf(kind);
            (, uint256 got) = _routerBuy(token, alice, alice, unit * 10);
            _next();
            _routerSellExactOut(token, alice, alice, unit, got / 2);
            _next();
            _routerBuyExactOut(token, alice, alice, got / 10, unit * 50);
            _next();
            _routerSell(token, alice, alice, got / 10);
            assertEq(address(d.router).balance, 0, "router holds no native coin");
            assertEq(ERC20(token).balanceOf(address(d.router)), 0, "router holds no market tokens");
            assertEq(ERC20(address(quote18)).balanceOf(address(d.router)), 0);
            assertEq(ERC20(address(quote6)).balanceOf(address(d.router)), 0);
        }
    }

    function test_buyForAnotherRecipientPaysFromCallerAndDeliversToRecipient() public {
        address token = _marketOf(QuoteKind.Native, 200, "GIFT");
        uint256 amount = _unitOf(QuoteKind.Native) * 5;
        uint256 aliceBefore = alice.balance;
        (uint256 spent, uint256 got) = _routerBuy(token, alice, bob, amount);
        assertEq(spent, amount);
        assertEq(aliceBefore - alice.balance, amount, "the caller pays");
        assertEq(ERC20(token).balanceOf(bob), got, "the recipient gets the tokens");
        assertEq(ERC20(token).balanceOf(alice), 0);
    }

    function test_sellToAnotherRecipientPaysTheRecipient() public {
        address token = _marketOf(QuoteKind.Native, 200, "TOELSE");
        (, uint256 got) = _routerBuy(token, alice, alice, _unitOf(QuoteKind.Native) * 5);
        _next();
        uint256 carolBefore = carol.balance;
        uint256 aliceBefore = alice.balance;
        (uint256 sold, uint256 out) = _routerSell(token, alice, carol, got);
        assertEq(sold, got);
        assertEq(carol.balance - carolBefore, out, "the recipient gets the quote");
        assertEq(alice.balance, aliceBefore, "the seller gets none");
    }

    function test_referrerIsBoundOnTheFirstBuyAndEarnsFromIt() public {
        address token = _marketOf(QuoteKind.Native, 0, "REFBIND");
        uint256 amount = _unitOf(QuoteKind.Native) * 5;
        assertEq(d.referrals.referrerOf(alice), address(0));
        vm.recordLogs();
        vm.prank(alice);
        d.router.buyExactInput{value: amount}(token, amount, 1, alice, vm.getBlockTimestamp(), bob);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
        assertEq(d.referrals.referrerOf(alice), bob);
        assertEq(e.trader, alice, "the trusted router reports the wallet as the trader");
        // The router sends no hook data, so the event names no referrer; the ledger finds the bound one instead.
        assertEq(e.referrer, address(0));
        assertEq(
            d.ledger.quoteOwed(address(0), bob), e.platformFee * 5_000 / BPS * 6_000 / BPS, "level 1 gets 60% of half the platform fee"
        );
        // A later buy naming someone else does not change the binding and does not revert.
        _next();
        vm.prank(alice);
        d.router.buyExactInput{value: amount}(token, amount, 1, alice, vm.getBlockTimestamp(), carol);
        assertEq(d.referrals.referrerOf(alice), bob);
    }

    function test_selfAsReferrerIsIgnoredWithoutBlockingTheBuy() public {
        address token = _marketOf(QuoteKind.Native, 0, "REFSELF");
        uint256 amount = _unitOf(QuoteKind.Native) * 5;
        vm.prank(alice);
        (uint256 spent,) = d.router.buyExactInput{value: amount}(token, amount, 1, alice, vm.getBlockTimestamp(), alice);
        assertEq(spent, amount);
        assertEq(d.referrals.referrerOf(alice), address(0));
    }

    // ---------------------------------------------------------------- shapes

    function _buyExactIn(QuoteKind kind) internal {
        address token = _marketOf(kind, 200, "RBUY");
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 amount = _unitOf(kind) * 7;
        address quote = _quoteOf(token);
        uint256 before = _quoteBalance(quote, alice);
        vm.recordLogs();
        (uint256 spent, uint256 got) = _routerBuy(token, alice, alice, amount);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        uint256 fee = _feeWithin(amount, bps);
        assertEq(spent, amount);
        assertEq(before - _quoteBalance(quote, alice), amount, "exactly the input leaves the wallet");
        assertEq(ERC20(token).balanceOf(alice), got);
        assertEq(e.quote, amount);
        assertEq(e.tokens, got);
        assertEq(e.platformFee, _platformPart(fee, protocolBps, bps));
        assertEq(e.projectFee, fee - e.platformFee);
        assertEq(e.trader, alice);
    }

    function _sellExactIn(QuoteKind kind) internal {
        address token = _marketOf(kind, 200, "RSELL");
        (uint256 bps, uint256 protocolBps) = _bps(token);
        (, uint256 got) = _routerBuy(token, alice, alice, _unitOf(kind) * 20);
        _next();
        uint256 tokensIn = got / 2;
        vm.recordLogs();
        (uint256 sold, uint256 out) = _routerSell(token, alice, alice, tokensIn);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        uint256 fee = _feeWithin(e.quote, bps);
        assertEq(sold, tokensIn);
        assertEq(out, e.quote - fee, "the seller gets the pool output less the fee");
        assertEq(e.tokens, tokensIn);
        assertEq(e.platformFee, _platformPart(fee, protocolBps, bps));
        assertEq(e.projectFee, fee - e.platformFee);
        assertEq(e.trader, alice);
    }

    function _buyExactOut(QuoteKind kind) internal {
        address token = _marketOf(kind, 200, "RBUYX");
        (uint256 bps, uint256 protocolBps) = _bps(token);
        address quote = _quoteOf(token);
        uint256 tokensOut = 3_000_000 ether;
        uint256 maxIn = _unitOf(kind) * 100;
        uint256 before = _quoteBalance(quote, alice);
        vm.recordLogs();
        (uint256 spent, uint256 got) = _routerBuyExactOut(token, alice, alice, tokensOut, maxIn);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        assertEq(got, tokensOut, "exactly the asked tokens");
        assertEq(ERC20(token).balanceOf(alice), tokensOut);
        assertLt(spent, maxIn, "less than the maximum is spent");
        assertEq(before - _quoteBalance(quote, alice), spent, "the unused part of the maximum comes back in the same call");
        uint256 poolIn = spent - e.platformFee - e.projectFee;
        uint256 fee = _feeOnTop(poolIn, bps);
        assertEq(e.platformFee + e.projectFee, fee, "fee is ceil(X*1e4/(1e4-bps)) - X");
        assertEq(e.platformFee, _platformPart(fee, protocolBps, bps));
        assertEq(e.quote, spent);
    }

    function _sellExactOut(QuoteKind kind) internal {
        address token = _marketOf(kind, 200, "RSELLX");
        (uint256 bps, uint256 protocolBps) = _bps(token);
        address quote = _quoteOf(token);
        (, uint256 got) = _routerBuy(token, alice, alice, _unitOf(kind) * 30);
        _next();
        uint256 quoteOut = _unitOf(kind) * 4;
        uint256 balanceBefore = ERC20(token).balanceOf(alice);
        uint256 quoteBefore = _quoteBalance(quote, bob);
        vm.recordLogs();
        (uint256 sold, uint256 received) = _routerSellExactOut(token, alice, bob, quoteOut, got);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        assertEq(received, quoteOut, "exactly the asked quote");
        assertEq(_quoteBalance(quote, bob) - quoteBefore, quoteOut, "reaches the recipient");
        assertLt(sold, got, "fewer tokens than the maximum are sold");
        assertEq(balanceBefore - ERC20(token).balanceOf(alice), sold, "the unused tokens come back in the same call");
        uint256 fee = _feeOnTop(quoteOut, bps);
        assertEq(e.platformFee + e.projectFee, fee);
        assertEq(e.platformFee, _platformPart(fee, protocolBps, bps));
        assertEq(e.quote, quoteOut + fee);
        assertEq(e.tokens, sold);
    }

    // ---------------------------------------------------------------- router call shorthands

    function _routerBuy(address token, address who, address to, uint256 amount) internal returns (uint256 spent, uint256 got) {
        uint256 value = _nativeFor(token, amount);
        vm.prank(who);
        return d.router.buyExactInput{value: value}(token, amount, 1, to, vm.getBlockTimestamp(), address(0));
    }

    function _routerBuyExactOut(address token, address who, address to, uint256 tokensOut, uint256 maxIn)
        internal
        returns (uint256 spent, uint256 got)
    {
        uint256 value = _nativeFor(token, maxIn);
        vm.prank(who);
        return d.router.buyExactOutput{value: value}(token, tokensOut, maxIn, to, vm.getBlockTimestamp(), address(0));
    }

    function _routerSell(address token, address who, address to, uint256 amount) internal returns (uint256 sold, uint256 out) {
        vm.prank(who);
        return d.router.sellExactInput(token, amount, 1, to, vm.getBlockTimestamp());
    }

    function _routerSellExactOut(address token, address who, address to, uint256 quoteOut, uint256 maxTokens)
        internal
        returns (uint256 sold, uint256 received)
    {
        vm.prank(who);
        return d.router.sellExactOutput(token, quoteOut, maxTokens, to, vm.getBlockTimestamp());
    }
}
