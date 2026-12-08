// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {Measured, SwapBase} from "./SwapBase.sol";

/// @dev Fee rounding at the smallest sizes: every amount from one wei up, where the fee rounds up from zero, and the split of
///      a one-wei fee between the platform and the creator.
contract RoundingTest is SwapBase {
    address internal token;

    function setUp() public override {
        super.setUp();
        // 2% creator fee on top of the 1% platform fee: 300 basis points in all, platform part one third.
        token = _marketOf(QuoteKind.Native, 200, "ROUND");
        // A first trade so the pool's liquidity is active, and tokens to sell.
        uint256 size = _unitOf(QuoteKind.Native) * 50;
        _gswap(token, alice, true, -int256(size), size);
        _next();
    }

    function test_oneWeiExactInputBuyPaysAOneWeiFeeAndReceivesNothing() public {
        Measured memory m = _gswap(token, bob, true, -1, 1);
        _assertOneWeiBuy(m);
    }

    function _assertOneWeiBuy(Measured memory m) internal view {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        assertEq(bps, 300);
        assertEq(m.traderQuote, -1, "the buyer pays the one wei");
        assertEq(m.hookClaim, 1, "the whole wei is the fee: ceil(1 * 300 / 10000)");
        // The platform part rounds down to zero, so the creator part is the whole fee.
        assertEq(_platformPart(1, protocolBps, bps), 0);
        assertEq(m.treasuryCredit, 0);
        assertEq(m.projectCredit, 1);
        assertEq(m.traderTokens, 0, "nothing is left for the pool to swap");
    }

    function test_everyExactInputBuyFromOneWeiUpPaysCeilOfTheFee() public {
        for (uint256 a = 1; a <= 40; ++a) {
            _checkSmallBuy(token, a, a);
            _next();
        }
    }

    /// @dev One exact-input buy of `amount` through the generic swap contract and its fee split, `value` being the native coin sent.
    function _checkSmallBuy(address market, uint256 amount, uint256 value) internal {
        Measured memory m = _gswap(market, bob, true, -int256(amount), value);
        _assertFeeOfBuy(market, amount, m);
    }

    function _assertFeeOfBuy(address market, uint256 amount, Measured memory m) internal view {
        (uint256 bps, uint256 protocolBps) = _bps(market);
        uint256 fee = _feeWithin(amount, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);
        assertEq(m.traderQuote, -int256(amount), "pays the whole amount");
        assertEq(m.hookClaim, int256(fee), "fee is ceil(a * bps / 1e4)");
        assertEq(m.treasuryCredit, int256(platform));
        assertEq(m.projectCredit, int256(fee - platform));
        assertGe(fee, 1, "a non-zero amount always pays at least one wei");
    }

    function test_theFeeStepsUpAtTheBoundaryOfTheRounding() public {
        (uint256 bps,) = _bps(token);
        // With 300 bps: 33 pays 1 (9,900 / 10,000 rounds up), 34 pays 2 (10,200 / 10,000 rounds up to 2).
        assertEq(_feeWithin(33, bps), 1);
        assertEq(_feeWithin(34, bps), 2);
        assertEq(_claimOfBuy(33), 1);
        _next();
        assertEq(_claimOfBuy(34), 2);
        // The next step: 66 pays 2 (19,800 rounds up), 67 pays 3.
        _next();
        assertEq(_claimOfBuy(66), 2);
        _next();
        assertEq(_claimOfBuy(67), 3);
    }

    /// @dev The fee the hook takes on an exact-input buy of `amount` wei of the native coin.
    function _claimOfBuy(uint256 amount) internal returns (int256) {
        Measured memory m = _gswap(token, bob, true, -int256(amount), amount);
        return m.hookClaim;
    }

    function test_oneWeiExactOutputBuyOfTokens() public {
        Measured memory m = _gswap(token, bob, true, 1, 10);
        _assertOneWeiExactOutBuy(m);
    }

    function _assertOneWeiExactOutBuy(Measured memory m) internal view {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 fee = _feeOnTop(uint256(m.poolQuote), bps);
        assertEq(m.traderTokens, 1, "exactly one wei of the token");
        assertEq(m.hookClaim, int256(fee));
        assertEq(m.traderQuote, -(m.poolQuote + int256(fee)));
        assertEq(m.treasuryCredit, int256(_platformPart(fee, protocolBps, bps)));
        assertGe(fee, 1);
    }

    function test_oneWeiExactOutputSellPaysAtLeastAOneWeiFee() public {
        uint256 half = ERC20(token).balanceOf(alice) / 2;
        vm.prank(alice);
        ERC20(token).transfer(bob, half);
        Measured memory m = _gswap(token, bob, false, 1, 0);
        _assertOneWeiExactOutSell(m);
    }

    function _assertOneWeiExactOutSell(Measured memory m) internal view {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 fee = _feeOnTop(1, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);
        assertEq(fee, 1, "ceil(10000 / 9700) - 1");
        assertEq(m.traderQuote, 1, "the seller receives exactly one wei");
        assertEq(m.hookClaim, int256(fee));
        assertEq(m.treasuryCredit, int256(platform));
        assertEq(m.projectCredit, int256(fee - platform));
    }

    function test_oneWeiExactInputSell() public {
        Measured memory m = _gswap(token, alice, false, -1, 0);
        _assertOneWeiSell(m);
    }

    function _assertOneWeiSell(Measured memory m) internal view {
        (uint256 bps,) = _bps(token);
        // One wei of the token is worth far less than one wei of the quote at this price, so the pool pays nothing and no
        // fee can be charged on nothing.
        assertEq(m.traderTokens, -1);
        uint256 gross = uint256(-m.poolQuote);
        assertEq(m.hookClaim, int256(_feeWithin(gross, bps)));
        assertEq(m.traderQuote, int256(gross - _feeWithin(gross, bps)));
    }

    function test_theRouterRefusesATradeThatMovesNothing() public {
        // One wei in: the fee takes it all and no token comes out, so the router's own check refuses the buy.
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.BadAccounting.selector);
        d.router.buyExactInput{value: 1}(token, 1, 1, bob, vm.getBlockTimestamp(), address(0));
        // Two wei leave one wei for the pool, which already buys tokens, so the router takes it.
        vm.prank(bob);
        (uint256 spent, uint256 got) = d.router.buyExactInput{value: 2}(token, 2, 1, bob, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 2);
        assertGt(got, 0);
    }

    function test_feeOnAnErc20QuoteRoundsTheSameWay() public {
        address token6 = _marketOf(QuoteKind.Dec6, 200, "ROUND6");
        uint256 size = _unitOf(QuoteKind.Dec6) * 50;
        _gswap(token6, alice, true, -int256(size), 0);
        _next();
        for (uint256 a = 1; a <= 12; ++a) {
            _checkSmallBuy(token6, a, 0);
            _next();
        }
    }

    function test_noCreatorFeeMeansAFeeOfTheWholePlatformPart() public {
        address plain = _marketOf(QuoteKind.Native, 0, "ROUNDP");
        uint256 size = _unitOf(QuoteKind.Native) * 50;
        _gswap(plain, alice, true, -int256(size), size);
        _next();
        Measured memory m = _gswap(plain, bob, true, -1, 1);
        assertEq(m.hookClaim, 1, "ceil(1 * 100 / 10000) is one wei");
        assertEq(m.treasuryCredit, 1, "with no creator part the platform takes the whole wei");
        assertEq(m.projectCredit, 0);
    }
}
