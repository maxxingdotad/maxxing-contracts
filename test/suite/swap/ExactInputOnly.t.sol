// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {SwapBase} from "./SwapBase.sol";
import {RecordingMarketHook} from "./MockMarketHooks.sol";

/// @dev Exact-output swaps are refused only on custom-hook markets and are allowed on plain markets. A custom hook sees
///      exact-input trades with the right direction, amount and wallets. `MarketQuoter.exactOutputAllowed` follows the same rule.
contract ExactInputOnlyTest is SwapBase {
    uint256 internal unit;

    function setUp() public override {
        super.setUp();
        unit = _unitOf(QuoteKind.Native);
    }

    function _customMarket() internal returns (address token, RecordingMarketHook hook_) {
        hook_ = new RecordingMarketHook();
        vm.prank(owner);
        d.registry.setMarketHook(address(hook_), true);
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.marketHook = address(hook_);
        token = _launch(creator, "CUSTOM", config);
        _next();
        _approveAll(token);
    }

    function _exactInputOnlyError() internal view returns (bytes memory) {
        return _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(MaxxingHook.ExactInputOnly.selector));
    }

    // ---------------------------------------------------------------- plain market

    function test_exactOutputIsAllowedOnAPlainMarketAndTheQuoterSaysSo() public {
        address token = _marketOf(QuoteKind.Native, 0, "PLAINX");
        assertTrue(d.quoter.exactOutputAllowed(token));
        vm.prank(alice);
        (uint256 spent, uint256 got) =
            d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, alice, vm.getBlockTimestamp(), address(0));
        assertEq(got, 1_000_000 ether);
        assertGt(spent, 0);
        _next();
        vm.prank(alice);
        (uint256 sold, uint256 quoteGot) = d.router.sellExactOutput(token, unit / 10, got, alice, vm.getBlockTimestamp());
        assertEq(quoteGot, unit / 10);
        assertGt(sold, 0);
        _next();
        _gswap(token, bob, true, int256(1_000_000 ether), unit * 10);
        _next();
        _gswap(token, bob, false, int256(unit / 100), 0);
    }

    function test_exactOutputIsAllowedOnAFeeMarketOfEveryQuoteKind() public {
        for (uint256 k; k < 3; ++k) {
            QuoteKind kind = QuoteKind(k);
            address token = _marketOf(kind, 200, string.concat("PLAINK", vm.toString(k)));
            assertTrue(d.quoter.exactOutputAllowed(token));
            uint256 maxIn = _unitOf(kind) * 10;
            uint256 value = _nativeFor(token, maxIn);
            vm.prank(alice);
            (, uint256 got) =
                d.router.buyExactOutput{value: value}(token, 1_000_000 ether, maxIn, alice, vm.getBlockTimestamp(), address(0));
            assertEq(got, 1_000_000 ether);
        }
    }

    function test_theQuoterReportsFalseForAnUnknownToken() public view {
        assertFalse(d.quoter.exactOutputAllowed(address(0xbeef)));
    }

    // ---------------------------------------------------------------- custom market hook

    function test_exactOutputIsRefusedOnACustomHookMarketAndTheQuoterSaysSo() public {
        (address token,) = _customMarket();
        assertFalse(d.quoter.exactOutputAllowed(token));
        bytes memory expected = _exactInputOnlyError();
        vm.prank(alice);
        vm.expectRevert(expected);
        d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, int256(1_000_000 ether), unit * 10);
        vm.expectRevert(expected);
        this._swapExternal(token, alice, false, int256(unit), 0);
    }

    function test_exactOutputStaysRefusedOnACustomHookMarketForever() public {
        (address token,) = _customMarket();
        _skip(30 days);
        bytes memory expected = _exactInputOnlyError();
        vm.prank(alice);
        vm.expectRevert(expected);
        d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(expected);
        this._swapExternal(token, alice, false, int256(unit), 0);
    }

    function test_exactOutputSellThroughTheRouterIsRefusedOnACustomHookMarket() public {
        (address token,) = _customMarket();
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: unit * 5}(token, unit * 5, 1, alice, vm.getBlockTimestamp(), address(0));
        _next();
        vm.prank(alice);
        vm.expectRevert(_exactInputOnlyError());
        d.router.sellExactOutput(token, unit, got, alice, vm.getBlockTimestamp());
    }

    function test_exactInputWorksOnACustomHookMarket() public {
        (address token,) = _customMarket();
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: unit * 5}(token, unit * 5, 1, alice, vm.getBlockTimestamp(), address(0));
        _next();
        vm.prank(alice);
        (uint256 sold,) = d.router.sellExactInput(token, got / 2, 1, alice, vm.getBlockTimestamp());
        assertEq(sold, got / 2);
    }

    function test_customHookSeesEveryExactInputTradeWithItsDirectionAndAmount() public {
        (address token, RecordingMarketHook hook_) = _customMarket();
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: unit * 5}(token, unit * 5, 1, bob, vm.getBlockTimestamp(), address(0));
        assertEq(hook_.calls(), 1);
        assertEq(hook_.lastCaller(), address(d.hook), "the market's hook calls it");
        assertEq(hook_.lastRouter(), address(d.router));
        assertEq(hook_.lastToken(), token);
        assertTrue(hook_.lastIsBuy());
        assertEq(hook_.lastAmountIn(), unit * 5, "a buy shows its quote input");
        assertEq(hook_.lastTrader(), alice, "msgSender is the caller during the trade");
        assertEq(hook_.lastHolder(), bob, "holder is the recipient during a buy");

        _next();
        vm.prank(bob);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(bob);
        d.router.sellExactInput(token, got / 2, 1, carol, vm.getBlockTimestamp());
        assertEq(hook_.calls(), 2);
        assertFalse(hook_.lastIsBuy());
        assertEq(hook_.lastAmountIn(), got / 2, "a sell shows its token input");
        assertEq(hook_.lastTrader(), bob);
        assertEq(hook_.lastHolder(), bob, "the seller is the holder");
        // Outside the trade the router reports nobody.
        assertEq(d.router.msgSender(), address(0));
        assertEq(d.router.holder(), address(0));
    }

    function test_customHookIsNotCalledByAnUnrelatedMarket() public {
        (, RecordingMarketHook hook_) = _customMarket();
        address plain = _marketOf(QuoteKind.Native, 0, "PLAINM");
        vm.prank(alice);
        d.router.buyExactInput{value: unit}(plain, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        assertEq(hook_.calls(), 0);
    }

    /// @dev External wrapper so `expectRevert` sees the revert of the generic swap instead of a helper's own calls.
    function _swapExternal(address token, address who, bool isBuy, int256 amountSpecified, uint256 value) external {
        require(msg.sender == address(this));
        _rawSwap(token, who, isBuy, amountSpecified, 0, value);
    }
}
