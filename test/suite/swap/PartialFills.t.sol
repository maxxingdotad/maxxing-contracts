// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {Measured, SwapBase} from "./SwapBase.sol";

/// @dev Trades that would only partly fill: refused where the fee was charged on the full amount, allowed for an exact-input sell
///      that stops at its own price limit, and the far end of the curve.
contract PartialFillsTest is SwapBase {
    using StateLibrary for IPoolManager;

    address internal token;
    uint256 internal unit;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "PARTIAL");
        unit = _unitOf(QuoteKind.Native);
    }

    function _partialFill() internal view returns (bytes memory) {
        return _wrapped(IHooks.afterSwap.selector, abi.encodeWithSelector(MaxxingHook.PartialFill.selector));
    }

    /// @dev A price limit a small step from the pool's current price, on the side a swap in this direction moves towards.
    function _nearLimit(address market, bool isBuy) internal view returns (uint160) {
        (uint160 now_,,,) = manager.getSlot0(_poolId(market));
        return _zeroForOne(market, isBuy) ? now_ * 9_999 / 10_000 : now_ * 10_001 / 10_000;
    }

    function _swapExternal(address market, address who, bool isBuy, int256 amountSpecified, uint160 limit, uint256 value) external {
        require(msg.sender == address(this));
        _rawSwap(market, who, isBuy, amountSpecified, limit, value);
    }

    // ---------------------------------------------------------------- refused part fills

    function test_exactInputBuyStoppedByItsPriceLimitIsRefused() public {
        _gswap(token, alice, true, -int256(unit * 5), unit * 5);
        _next();
        uint160 limit = _nearLimit(token, true);
        vm.expectRevert(_partialFill());
        this._swapExternal(token, bob, true, -int256(unit * 500), limit, unit * 500);
    }

    function test_exactOutputBuyStoppedByItsPriceLimitIsRefused() public {
        _gswap(token, alice, true, -int256(unit * 5), unit * 5);
        _next();
        uint160 limit = _nearLimit(token, true);
        vm.expectRevert(_partialFill());
        this._swapExternal(token, bob, true, int256(1_000_000_000 ether / 10), limit, unit * 500);
    }

    function test_exactOutputSellStoppedByItsPriceLimitIsRefused() public {
        Measured memory first = _gswap(token, alice, true, -int256(unit * 50), unit * 50);
        _next();
        uint160 limit = _nearLimit(token, false);
        vm.expectRevert(_partialFill());
        this._swapExternal(token, alice, false, int256(unit * 40), limit, 0);
        assertGt(first.traderTokens, 0);
    }

    function test_exactOutputBuyOfTheWholeSupplyIsRefused() public {
        // The last sliver of the range costs more quote than the pool manager's 128-bit amounts can carry, so the pool manager
        // refuses the swap before the hook sees a fill.
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        this._swapExternal(token, bob, true, int256(TOTAL_SUPPLY), 0, 1_000 ether);
    }

    function test_sellThatSwapsNothingOnANeverBoughtMarketIsRefused() public {
        // Nobody bought, so no price move is paid for: a sell would only slide the price through empty ticks.
        deal(token, alice, 1_000 ether);
        vm.expectRevert(_partialFill());
        this._swapExternal(token, alice, false, -int256(1_000 ether), 0, 0);
        vm.prank(alice);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(_partialFill());
        d.router.sellExactInput(token, 1_000 ether, 1, alice, vm.getBlockTimestamp());
    }

    function test_sellThatRunsOutOfLiquidityIsRefused() public {
        Measured memory bought = _gswap(token, alice, true, -int256(unit * 5), unit * 5);
        _next();
        // Tokens the pool never sold, so the sell goes past the point where the launch position starts.
        deal(token, alice, uint256(bought.traderTokens) * 3);
        vm.expectRevert(_partialFill());
        this._swapExternal(token, alice, false, -int256(uint256(bought.traderTokens) * 3), 0, 0);
        vm.prank(alice);
        vm.expectRevert(_partialFill());
        d.router.sellExactInput(token, uint256(bought.traderTokens) * 3, 1, alice, vm.getBlockTimestamp());
    }

    function test_routerRefusesAnExactOutputBuyOfTheWholeSupply() public {
        vm.prank(alice);
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        d.router.buyExactOutput{value: 1_000 ether}(token, TOTAL_SUPPLY, 1_000 ether, alice, vm.getBlockTimestamp(), address(0));
    }

    // ---------------------------------------------------------------- allowed part fill

    function test_exactInputSellStoppedByItsOwnLimitWithLiquidityLeftIsAllowed() public {
        Measured memory bought = _gswap(token, alice, true, -int256(unit * 100), unit * 100);
        _next();
        uint160 limit = _nearLimit(token, false);
        uint256 offered = uint256(bought.traderTokens);
        Measured memory sold = _gswapLimit(token, alice, false, -int256(offered), limit, 0);
        assertLt(uint256(-sold.traderTokens), offered, "only part of the tokens were taken");
        assertGt(uint256(-sold.traderTokens), 0);
        assertEq(sold.sqrtAfter, limit, "the swap stopped at the limit");
        (uint256 bps,) = _bps(token);
        uint256 gross = uint256(-sold.poolQuote);
        assertEq(sold.hookClaim, int256(_feeWithin(gross, bps)), "the fee is charged on what the pool actually paid");
        assertEq(sold.traderQuote, int256(gross - _feeWithin(gross, bps)));
    }

    // ---------------------------------------------------------------- far end of the curve

    function test_buyingNearlyTheWholeSupplyKeepsTheFeeExact() public {
        address token18 = _marketOf(QuoteKind.Dec18, 200, "FAREND");
        quote18.mint(alice, 1e36);
        vm.prank(alice);
        quote18.approve(address(swapper), type(uint256).max);
        (uint256 bps, uint256 protocolBps) = _bps(token18);

        // 99.9% of the supply is a price multiple of about a million.
        uint256 tokensOut = TOTAL_SUPPLY * 999 / 1_000;
        Measured memory m = _gswap(token18, alice, true, int256(tokensOut), 0);
        // The pool crosses several 256-tick words on the way, and each step rounds its input up by one unit, so the price-move
        // estimate can sit a few units under what the pool took. The fee is checked against what the buyer really paid.
        uint256 paid = uint256(-m.traderQuote);
        uint256 fee = uint256(m.hookClaim);
        uint256 poolIn = paid - fee;
        assertApproxEqAbs(poolIn, uint256(m.poolQuote), 16, "the pool took what the price move says");
        assertEq(fee, _feeOnTop(poolIn, bps), "the fee on top is exact far along the curve");
        assertEq(m.traderTokens, int256(tokensOut));
        assertEq(m.treasuryCredit, int256(_platformPart(fee, protocolBps, bps)));
        assertGt(poolIn, 1_000 * _startCapOf(QuoteKind.Dec18), "the last tenth of a percent costs far more than the start cap");

        // The rest of the curve is a price move too large for the pool manager's 128-bit amounts: an ask beyond what is left is
        // refused, a small ask still fills.
        _next();
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        this._swapExternal(token18, alice, true, int256(TOTAL_SUPPLY / 500), 0, 0);
        _next();
        Measured memory last = _gswap(token18, alice, true, int256(TOTAL_SUPPLY / 5_000), 0);
        assertEq(last.traderTokens, int256(TOTAL_SUPPLY / 5_000));
    }

    function test_exactInputBuyAtTheInt128LimitFillsWithTheExactFee() public {
        address token18 = _marketOf(QuoteKind.Dec18, 200, "INT128IN");
        quote18.mint(alice, uint256(uint128(type(int128).max)));
        vm.prank(alice);
        quote18.approve(address(swapper), type(uint256).max);
        _checkFeeAtInt128Max(token18);
    }

    function _checkFeeAtInt128Max(address token18) internal {
        (uint256 bps, uint256 protocolBps) = _bps(token18);
        uint256 amount = uint256(uint128(type(int128).max));
        Measured memory m = _gswap(token18, alice, true, -int256(amount), 0);
        uint256 fee = _feeWithin(amount, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);
        assertEq(m.traderQuote, -int256(amount));
        assertEq(m.hookClaim, int256(fee));
        assertEq(m.treasuryCredit, int256(platform));
        assertEq(m.projectCredit, int256(fee - platform));
        assertGt(m.traderTokens, 0);
    }

    function test_swapsAboveTheInt128LimitAreRefused() public {
        address token18 = _marketOf(QuoteKind.Dec18, 0, "ABOVE128");
        quote18.mint(alice, uint256(1) << 130);
        vm.prank(alice);
        quote18.approve(address(swapper), type(uint256).max);
        // Exact input of 2^127: more than a 128-bit delta can carry once the pool takes it.
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        this._swapExternal(token18, alice, true, -int256(uint256(1) << 127), 0, 0);
        // Exact output of more tokens than a 128-bit amount holds.
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        this._swapExternal(token18, alice, true, int256(uint256(uint128(type(int128).max)) + 1), 0, 0);
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        this._swapExternal(token18, alice, true, int256(type(int128).max), 0, 0);
    }
}
