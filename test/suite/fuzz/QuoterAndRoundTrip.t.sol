// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MarketQuoter} from "../../../src/lens/MarketQuoter.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {FuzzBase, Fill} from "./FuzzBase.sol";

/// @dev The quoter against real trades, and the rule that no sequence of trades by one wallet returns more quote than it cost.
contract QuoterAndRoundTripFuzzTest is FuzzBase {
    function _market(uint256 seed) internal returns (address token, uint8 kind, uint256 cap) {
        kind = uint8(seed % 3);
        cap = _startCapFor(seed >> 8, kind);
        token = _evenMarket(kind, cap, _creatorFee(seed >> 200));
    }

    /// @dev Up to three trades by bob, so the quotes are taken at a pool state other than the launch state.
    function _churn(address token, uint8 kind, uint256 cap, uint256 seed) internal {
        _fund(kind, bob, cap * 40);
        uint256 count = (seed >> 250) % 4;
        for (uint256 i; i < count; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 held = ERC20(token).balanceOf(bob);
            if (r % 3 != 0 || held == 0) {
                _tryBuyIn(token, bob, _scaled(r >> 8, cap * 4), 1);
            } else {
                _trySellIn(token, bob, _scaled(r >> 8, held), 1);
            }
            _next();
        }
    }

    function _assertFeesMatch(MarketQuoter.Quote memory q, Fill memory fill) internal pure {
        assertEq(q.platformFee, fill.platformFee, "quoted platform fee");
        assertEq(q.projectFee, fill.projectFee, "quoted creator fee");
    }

    function testFuzz_quoteBuyEqualsTrade(uint256 seed, uint256 rawAmount) public {
        (address token, uint8 kind, uint256 cap) = _market(seed);
        _churn(token, kind, cap, seed);
        uint256 amount = _scaled(rawAmount, cap * 8);
        _fund(kind, alice, amount);
        MarketQuoter.Quote memory q = d.quoter.quoteBuy(token, amount);
        vm.recordLogs();
        (bool ok,, uint256 spent, uint256 got) = _tryBuyIn(token, alice, amount, 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            assertTrue(q.amountOut == 0 || !q.complete, "refused although the quoter sees a full fill");
            return;
        }
        assertTrue(q.complete, "quote complete");
        assertEq(got, q.amountOut, "tokens");
        assertEq(spent, q.amountInUsed, "quote spent");
        _assertFeesMatch(q, _lastFill(logs));
    }

    function testFuzz_quoteSellEqualsTrade(uint256 seed, uint256 rawBuy, uint256 rawSell) public {
        (address token, uint8 kind, uint256 cap) = _market(seed);
        _churn(token, kind, cap, seed);
        uint256 buyIn = _scaled(rawBuy, cap * 8);
        _fund(kind, alice, buyIn);
        (bool bought,,,) = _tryBuyIn(token, alice, buyIn, 1);
        uint256 held = ERC20(token).balanceOf(alice);
        if (!bought || held == 0) return;
        _next();
        uint256 amount = _scaled(rawSell, held);
        uint256 quoteBefore = _bal(kind, alice);
        MarketQuoter.Quote memory q = d.quoter.quoteSell(token, amount);
        vm.recordLogs();
        (bool ok,, uint256 spent, uint256 got) = _trySellIn(token, alice, amount, 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            assertTrue(q.amountOut == 0 || !q.complete, "refused although the quoter sees a full fill");
            return;
        }
        assertTrue(q.complete, "quote complete");
        assertEq(got, q.amountOut, "quote received");
        assertEq(spent, q.amountInUsed, "tokens sold");
        assertEq(_bal(kind, alice) - quoteBefore, q.amountOut, "balance change");
        _assertFeesMatch(q, _lastFill(logs));
    }

    function testFuzz_quoteBuyExactOutputEqualsTrade(uint256 seed, uint256 rawOut) public {
        (address token, uint8 kind, uint256 cap) = _market(seed);
        _churn(token, kind, cap, seed);
        uint256 want = _scaled(rawOut, 0.95e27);
        MarketQuoter.Quote memory q = d.quoter.quoteBuyExactOutput(token, want);
        assertTrue(d.quoter.exactOutputAllowed(token), "exact output allowed on a market without limits");
        _fund(kind, alice, q.amountInUsed);
        vm.recordLogs();
        // The quote is also the exact maximum: the trade must fit it to the wei.
        (bool ok, bytes4 sel, uint256 spent, uint256 got) = _tryBuyOut(token, alice, want, q.amountInUsed);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!q.complete) {
            assertFalse(ok, "traded although the quote is incomplete");
            return;
        }
        if (!ok) {
            assertEq(sel, MaxxingRouter.BadAccounting.selector, "a complete quote may only be refused as a dust trade");
            assertEq(q.amountInUsed - q.platformFee - q.projectFee, 0, "dust trade has a zero pool input");
            return;
        }
        assertEq(got, want, "tokens");
        assertEq(spent, q.amountInUsed, "quote spent");
        _assertFeesMatch(q, _lastFill(logs));
    }

    function testFuzz_quoteSellExactOutputEqualsTrade(uint256 seed, uint256 rawBuy, uint256 rawOut) public {
        (address token, uint8 kind, uint256 cap) = _market(seed);
        _churn(token, kind, cap, seed);
        uint256 buyIn = _scaled(rawBuy, cap * 8);
        _fund(kind, alice, buyIn);
        (bool bought,,,) = _tryBuyIn(token, alice, buyIn, 1);
        uint256 held = ERC20(token).balanceOf(alice);
        if (!bought || held == 0) return;
        _next();
        uint256 most = d.quoter.quoteSell(token, held).amountOut;
        if (most == 0) return;
        uint256 want = _scaled(rawOut, most);
        MarketQuoter.Quote memory q = d.quoter.quoteSellExactOutput(token, want);
        if (!q.complete || q.amountInUsed > held) return;
        uint256 quoteBefore = _bal(kind, alice);
        vm.recordLogs();
        (bool ok, bytes4 sel, uint256 spent, uint256 got) = _trySellOut(token, alice, want, q.amountInUsed);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            assertEq(sel, MaxxingRouter.BadAccounting.selector, "a complete quote may only be refused as a dust trade");
            return;
        }
        assertEq(got, want, "quote received");
        assertEq(_bal(kind, alice) - quoteBefore, want, "balance change");
        assertEq(spent, q.amountInUsed, "tokens sold");
        _assertFeesMatch(q, _lastFill(logs));
    }

    // ---------------------------------------------------------------- no free money

    /// @dev Six random trades of any shape by one wallet, then a sale of what is left: the wallet never ends with more quote than it
    ///      started with. Fee rounding goes up, the pool rounds against the trader, and the module's jobs only spend fees the wallet paid.
    function testFuzz_roundTripNeverReturnsMoreQuote(uint256 seed) public {
        uint8 kind = uint8(seed % 3);
        uint256 cap = _startCapFor(seed >> 8, kind);
        address token = _evenMarket(kind, cap, _creatorFee(seed >> 200));
        _fund(kind, alice, cap * 60);
        uint256 start = _bal(kind, alice);
        for (uint256 i; i < 6; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 held = ERC20(token).balanceOf(alice);
            uint256 shape = r % 4;
            if (shape == 0 || held == 0) {
                if (shape == 1 || r % 2 == 0) {
                    uint256 want = _scaled(r >> 8, 0.5e27);
                    _tryBuyOut(token, alice, want, d.quoter.quoteBuyExactOutput(token, want).amountInUsed);
                } else {
                    _tryBuyIn(token, alice, _scaled(r >> 8, cap * 4), 1);
                }
            } else if (shape == 2) {
                _trySellIn(token, alice, _scaled(r >> 8, held), 1);
            } else {
                uint256 most = d.quoter.quoteSell(token, held).amountOut;
                if (most != 0) {
                    uint256 want = _scaled(r >> 8, most);
                    uint256 need = d.quoter.quoteSellExactOutput(token, want).amountInUsed;
                    if (need <= held) _trySellOut(token, alice, want, need);
                }
            }
            _next();
        }
        uint256 left = ERC20(token).balanceOf(alice);
        if (left != 0) _trySellIn(token, alice, left, 1);
        assertLe(_bal(kind, alice), start, "ended with more quote than it started with");
    }
}
