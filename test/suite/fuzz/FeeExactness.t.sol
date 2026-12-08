// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {FuzzBase, Fill} from "./FuzzBase.sol";

/// @dev Fee exactness of the four swap shapes, and the exact-output promises, for random sizes, creator fees, start caps and quote
///      kinds. Fees are read from the hook's own `Buy` and `Sell` events and checked against the formulas of the design.
contract FeeExactnessFuzzTest is FuzzBase {
    function _market(uint256 seed) internal returns (address token, uint8 kind, uint256 cap) {
        kind = uint8(seed % 3);
        cap = _startCapFor(seed >> 8, kind);
        token = _evenMarket(kind, cap, _creatorFee(seed >> 200));
    }

    function _refusalAllowed(bytes4 sel) internal pure returns (bool) {
        return sel == MaxxingRouter.MinimumOutput.selector || sel == MaxxingRouter.PartialFill.selector
            || sel == MaxxingRouter.BadAccounting.selector;
    }

    /// @dev Buys `amount` of the quote worth for `who`, to have tokens to sell.
    function _stock(address token, uint8 kind, address who, uint256 amount) internal returns (uint256 held) {
        _fund(kind, who, amount);
        (bool ok,,,) = _tryBuyIn(token, who, amount, 1);
        if (!ok) return 0;
        held = ERC20(token).balanceOf(who);
        _next();
    }

    // ---------------------------------------------------------------- the four shapes

    function testFuzz_exactInputBuyFee(uint256 seed, uint256 rawAmount) public {
        (address token, uint8 kind, uint256 cap) = _market(seed);
        uint256 amount = _scaled(rawAmount, cap * 8);
        _fund(kind, alice, amount);
        uint256 quoteBefore = _bal(kind, alice);
        vm.recordLogs();
        (bool ok, bytes4 sel, uint256 spent, uint256 got) = _tryBuyIn(token, alice, amount, 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            assertTrue(_refusalAllowed(sel), "refused for an unexpected reason");
            assertEq(d.quoter.quoteBuy(token, amount).amountOut, 0, "refused although the quoter sees tokens");
            return;
        }
        Fill memory fill = _lastFill(logs);
        assertTrue(fill.found && fill.isBuy, "one Buy event");
        assertEq(spent, amount, "whole input spent");
        assertEq(fill.volume, amount, "volume is the gross input");
        assertEq(fill.tokens, got, "event tokens");
        assertEq(ERC20(token).balanceOf(alice), got, "tokens received");
        assertEq(quoteBefore - _bal(kind, alice), amount, "trader paid exactly the input");
        _assertFees(token, fill, true);
    }

    function testFuzz_exactInputSellFee(uint256 seed, uint256 rawBuy, uint256 rawSell) public {
        (address token, uint8 kind, uint256 cap) = _market(seed);
        uint256 held = _stock(token, kind, alice, _scaled(rawBuy, cap * 8));
        if (held == 0) return;
        uint256 amount = _scaled(rawSell, held);
        uint256 quoteBefore = _bal(kind, alice);
        vm.recordLogs();
        (bool ok, bytes4 sel, uint256 spent, uint256 got) = _trySellIn(token, alice, amount, 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            assertTrue(_refusalAllowed(sel), "refused for an unexpected reason");
            return;
        }
        Fill memory fill = _lastFill(logs);
        assertTrue(fill.found && !fill.isBuy, "one Sell event");
        assertEq(spent, amount, "whole input sold");
        assertEq(fill.tokens, amount, "event tokens");
        assertEq(_bal(kind, alice) - quoteBefore, got, "trader received the return value");
        assertEq(got, fill.volume - fill.platformFee - fill.projectFee, "trader gets the pool's output less both fees");
        assertEq(ERC20(token).balanceOf(alice), held - amount, "tokens left");
        _assertFees(token, fill, true);
    }

    function testFuzz_exactOutputBuyFee(uint256 seed, uint256 rawOut, uint256 rawSlack) public {
        (address token, uint8 kind,) = _market(seed);
        uint256 want = _scaled(rawOut, 0.9e27);
        uint256 need = d.quoter.quoteBuyExactOutput(token, want).amountInUsed;
        uint256 maxIn = need + rawSlack % (need + 1);
        _fund(kind, alice, maxIn);
        uint256 quoteBefore = _bal(kind, alice);
        vm.recordLogs();
        (bool ok, bytes4 sel, uint256 spent, uint256 got) = _tryBuyOut(token, alice, want, maxIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            assertTrue(_refusalAllowed(sel), "refused for an unexpected reason");
            return;
        }
        Fill memory fill = _lastFill(logs);
        assertTrue(fill.found && fill.isBuy, "one Buy event");
        assertEq(got, want, "trader receives exactly the tokens asked for");
        assertEq(ERC20(token).balanceOf(alice), want, "token balance");
        assertEq(fill.tokens, want, "event tokens");
        assertLe(spent, maxIn, "pays no more than the stated maximum");
        assertEq(fill.volume, spent, "volume is what the buyer paid");
        assertEq(quoteBefore - _bal(kind, alice), spent, "unused quote came back");
        _assertFees(token, fill, false);
    }

    function testFuzz_exactOutputSellFee(uint256 seed, uint256 rawBuy, uint256 rawOut, uint256 rawSlack) public {
        (address token, uint8 kind, uint256 cap) = _market(seed);
        uint256 held = _stock(token, kind, alice, _scaled(rawBuy, cap * 8));
        if (held == 0) return;
        uint256 most = d.quoter.quoteSell(token, held).amountOut;
        if (most == 0) return;
        uint256 want = _scaled(rawOut, most);
        uint256 need = d.quoter.quoteSellExactOutput(token, want).amountInUsed;
        if (need > held) need = held;
        uint256 maxIn = need + rawSlack % (held - need + 1);
        uint256 quoteBefore = _bal(kind, alice);
        vm.recordLogs();
        (bool ok, bytes4 sel, uint256 spent, uint256 got) = _trySellOut(token, alice, want, maxIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            assertTrue(_refusalAllowed(sel), "refused for an unexpected reason");
            return;
        }
        Fill memory fill = _lastFill(logs);
        assertTrue(fill.found && !fill.isBuy, "one Sell event");
        assertEq(got, want, "trader receives exactly the quote asked for");
        assertEq(_bal(kind, alice) - quoteBefore, want, "quote balance");
        assertEq(fill.volume - fill.platformFee - fill.projectFee, want, "the pool paid the amount plus both fees");
        assertLe(spent, maxIn, "sells no more than the stated maximum");
        assertEq(fill.tokens, spent, "event tokens");
        assertEq(ERC20(token).balanceOf(alice), held - spent, "unused tokens came back");
        _assertFees(token, fill, false);
    }

    // ---------------------------------------------------------------- the same through the generic swap contract (native)

    function testFuzz_genericSwapFeesMatchTheShapes(uint256 seed, uint256 rawAmount) public {
        uint256 cap = _startCapFor(seed, NATIVE);
        address token = _evenMarket(NATIVE, cap, _creatorFee(seed >> 200));
        uint256 amount = _scaled(rawAmount, cap * 8);
        vm.deal(alice, alice.balance + amount);
        vm.recordLogs();
        try this.swapBuy(token, amount) {
            Fill memory fill = _lastFill(vm.getRecordedLogs());
            assertTrue(fill.found && fill.isBuy, "one Buy event");
            assertEq(fill.volume, amount, "volume is the gross input");
            _assertFees(token, fill, true);
        } catch {
            vm.getRecordedLogs();
            assertEq(d.quoter.quoteBuy(token, amount).amountOut, 0, "refused although the quoter sees tokens");
        }
    }

    function swapBuy(address token, uint256 amount) external {
        _swapBuy(token, alice, amount);
    }

    // ---------------------------------------------------------------- the fuzzed paths do trade

    function test_eachShapeTradesAtOrdinarySizes() public {
        for (uint8 kind; kind < 3; ++kind) {
            address token = _evenMarket(kind, kind == Q6 ? 5_000e6 : 5_000 ether, 200);
            uint256 unit = kind == Q6 ? 1e6 : 1 ether;
            _fund(kind, alice, 1_000 * unit);
            (bool ok,,, uint256 got) = _tryBuyIn(token, alice, 100 * unit, 1);
            assertTrue(ok && got != 0, "exact-input buy");
            _next();
            (ok,,,) = _trySellIn(token, alice, got / 3, 1);
            assertTrue(ok, "exact-input sell");
            _next();
            (ok,,,) = _tryBuyOut(token, alice, 1_000 ether, 200 * unit);
            assertTrue(ok, "exact-output buy");
            _next();
            (ok,,,) = _trySellOut(token, alice, unit / 10, ERC20(token).balanceOf(alice));
            assertTrue(ok, "exact-output sell");
        }
    }
}
