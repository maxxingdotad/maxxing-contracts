// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FuzzBase, Fill} from "./FuzzBase.sol";

/// @dev The launch curve: the starting market cap, and how much of the supply a given price rise sells.
contract CurveFuzzTest is FuzzBase {
    uint256 private constant SUPPLY = 1_000_000_000 ether;

    /// @dev The market cap a pool price stands for: the whole supply valued at the price, in quote base units.
    function _impliedCap(address token, uint160 sqrtPrice) internal view returns (uint256) {
        if (_tokenIsCurrency0(token)) {
            return FullMath.mulDiv(FullMath.mulDiv(sqrtPrice, SUPPLY, 1 << 96), sqrtPrice, 1 << 96);
        }
        return FullMath.mulDiv(FullMath.mulDiv(SUPPLY, 1 << 96, sqrtPrice), 1 << 96, sqrtPrice);
    }

    /// @dev The launch price is the start cap within half a tick spacing plus one tick (see `LaunchMath.startRange`); the test
    ///      allows two more ticks for the rounding of the integer square roots.
    function testFuzz_startPriceMatchesStartCap(uint256 seed) public {
        uint8 kind = uint8(seed % 3);
        uint256 cap = _startCapFor(seed >> 8, kind);
        address token = _evenMarket(kind, cap, 0);
        uint256 implied = _impliedCap(token, _poolSqrtPrice(token));
        uint256 ticks = uint256(uint24(d.adapter.tickSpacing())) / 2 + 1 + 2;
        // 1.0001^ticks as a ratio, bounded by 1 + ticks * 1.0001e-4 (ticks is small, so the bound is tight enough).
        uint256 toleranceBps = ticks * 1_0001 / 10_000 + 1;
        uint256 gap = implied > cap ? implied - cap : cap - implied;
        // Two units of slack cover the integer rounding of the implied cap when the start cap itself is only a few thousand units.
        assertLe(gap, cap * toleranceBps / BPS + 2, "start price implies a different market cap");
    }

    /// @dev Buying `fraction` of the supply raises the price by the multiple `1 / (1 - fraction)^2`, which is the same as saying a
    ///      rise to a multiple `m` sells `1 - 1/sqrt(m)` of the supply. Checked from the price the hook reports right after the
    ///      trade (before any fee job moves it), against the price before, with a tolerance of 0.02% of the multiple.
    function testFuzz_curveSellsOneMinusInverseSqrtOfThePriceMultiple(uint256 seed, uint256 rawFraction) public {
        uint8 kind = uint8(seed % 3);
        uint256 cap = _startCapFor(seed >> 8, kind);
        address token = _evenMarket(kind, cap, _creatorFee(seed >> 200));
        // A fraction between 0.01% and 99% of the supply, in millionths.
        uint256 millionths = 100 + rawFraction % 989_900;
        uint256 tokens = SUPPLY * millionths / 1_000_000;
        uint160 before = _poolSqrtPrice(token);
        uint256 need = d.quoter.quoteBuyExactOutput(token, tokens).amountInUsed;
        _fund(kind, alice, need);
        vm.recordLogs();
        (bool ok,, uint256 spent, uint256 got) = _tryBuyOut(token, alice, tokens, need);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            // Only a purchase too small to cost a single unit of the pool's input may be refused.
            assertLe(need, 2, "a sizeable purchase was refused");
            return;
        }
        assertEq(got, tokens, "tokens");
        assertLe(spent, need, "cost");
        uint160 afterPrice = _lastFill(logs).sqrtPrice;
        // The price multiple in 1e18 units: ratio of square roots, squared. Buying raises the price of the token in quote.
        uint256 ratio = _tokenIsCurrency0(token)
            ? FullMath.mulDiv(afterPrice, 1e18, before)
            : FullMath.mulDiv(before, 1e18, afterPrice);
        uint256 multiple = FullMath.mulDiv(ratio, ratio, 1e18);
        uint256 expected = FullMath.mulDiv(1e30, 1, (1_000_000 - millionths) * (1_000_000 - millionths));
        uint256 gap = multiple > expected ? multiple - expected : expected - multiple;
        assertLe(gap * 10_000, expected * 2, "price multiple differs from 1 / (1 - fraction)^2 by more than 0.02%");
    }

    /// @dev The same curve read the other way, with the fixed examples of the design: 4x sells about half and 25x about 80%.
    function test_fourTimesSellsAboutHalfAndTwentyFiveTimesAboutEightyPercent() public {
        for (uint8 kind; kind < 3; ++kind) {
            uint256 cap = kind == Q6 ? 40_000e6 : 40_000 ether;
            address token = _evenMarket(kind, cap, 0);
            uint256[2] memory targets = [uint256(4), 25];
            uint256[2] memory sold = [uint256(500_000), 800_000];
            for (uint256 i; i < 2; ++i) {
                uint160 before = _poolSqrtPrice(token);
                uint256 tokens = SUPPLY * (sold[i] - (i == 0 ? 0 : 500_000)) / 1_000_000;
                uint256 need = d.quoter.quoteBuyExactOutput(token, tokens).amountInUsed;
                _fund(kind, alice, need);
                _tryBuyOut(token, alice, tokens, need);
                _next();
                uint256 ratio = _tokenIsCurrency0(token)
                    ? FullMath.mulDiv(_poolSqrtPrice(token), 1e18, before)
                    : FullMath.mulDiv(before, 1e18, _poolSqrtPrice(token));
                uint256 step = FullMath.mulDiv(ratio, ratio, 1e18);
                // Price multiple of this step; the first step starts at 1x and the second at 4x.
                uint256 total = i == 0 ? step : step * 4;
                assertApproxEqRel(total, targets[i] * 1e18, 2e14, "price multiple at the stated sold share");
            }
        }
    }
}
