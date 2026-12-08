// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The shape of the launch curve: the starting market cap, and how much of the supply a price multiple sells.
contract LaunchCurveTest is LaunchBase {
    uint256 internal constant WAD = 1e18;
    /// @dev The launch price is rounded to a 60-tick grid: at most 1.0001^31 (0.31%) away from the exact one.
    uint256 internal constant START_TOLERANCE = 0.0035e18;

    function _capFor(uint8 kind, uint256 whole) internal pure returns (uint256) {
        // `whole` is in whole coins with 18 decimals for the native coin and 18-decimal quotes, and with 6 decimals for kind 2.
        return kind == 2 ? whole / 1e12 : whole;
    }

    function _assertStartCap(uint8 kind, bool wantToken0, uint256 startCap, string memory symbol) internal {
        address quote = _quoteOf(kind);
        if (kind == 0 && wantToken0) return;
        address token = _launchOrdered(quote, wantToken0, startCap, symbol);
        uint256 ratio = _marketCapWad(token) / startCap;
        uint256 gap = ratio > WAD ? ratio - WAD : WAD - ratio;
        assertLe(gap, START_TOLERANCE, "market cap at the launch price is the start cap");
        assertEq(d.marketCore.market(token).startCap, startCap, "the record keeps the stated start cap");
    }

    function test_startMarketCapEqualsStartCapForEveryQuoteKindAndOrdering() public {
        for (uint8 kind; kind < 3; ++kind) {
            _assertStartCap(kind, false, _capFor(kind, START_CAP), "S1");
            _assertStartCap(kind, true, _capFor(kind, START_CAP), "S2");
            _assertStartCap(kind, false, _capFor(kind, 250 ether), "S3");
            _assertStartCap(kind, true, _capFor(kind, 250 ether), "S4");
        }
    }

    function test_startMarketCapAtTheAppsRangeOfStartCaps() public {
        uint256[6] memory caps = [uint256(0.05 ether), 0.4 ether, 1.689 ether, 12 ether, 400 ether, 20_000 ether];
        for (uint256 i; i < caps.length; ++i) {
            _assertStartCap(0, false, caps[i], "A0");
            _assertStartCap(1, i % 2 == 0, caps[i], "A1");
            _assertStartCap(2, i % 2 == 1, caps[i] / 1e12, "A2");
        }
    }

    function test_startMarketCapFarOutsideTheAppsRange() public {
        // The smallest and largest start caps the curve contract accepts, for the three quote kinds.
        uint256 smallest = d.curves.MIN_DIRECT_START_CAP();
        uint256 largest = d.curves.MAX_DIRECT_START_CAP();
        for (uint8 kind; kind < 3; ++kind) {
            _assertStartCap(kind, false, smallest, "TN1");
            _assertStartCap(kind, false, largest, "HG1");
            if (kind != 0) {
                _assertStartCap(kind, true, smallest, "TN0");
                _assertStartCap(kind, true, largest, "HG0");
            }
        }
        _assertStartCap(1, false, 1e30, "BIG");
        _assertStartCap(1, true, 1e27, "MID");
    }

    // ---------------------------------------------------------------- price multiples

    /// @dev Buys `soldBps` of the supply and checks the price multiple it took, from the pool's own prices: selling the share
    ///      `1 - 1/sqrt(m)` of the supply puts the price at `m` times the launch price.
    function _assertSold(address token, uint16 soldBps, uint256 expectedMultiple, uint256 toleranceBps) internal {
        _next();
        uint256 sold = TOTAL_SUPPLY * soldBps / 10_000;
        uint256 startSqrt = _sqrtPrice(token);
        bool tokenIs0 = _tokenIs0(token);
        uint256 before = ERC20(token).balanceOf(alice);
        _poolBuyExactOut(token, alice, sold);
        assertEq(ERC20(token).balanceOf(alice) - before, sold, "the buyer receives exactly what was asked");
        uint256 nowSqrt = _sqrtPrice(token);
        // Square root of the price multiple, as a fixed-point number: the token's price rises when the pool's sqrt price rises
        // (token is currency0) or falls (token is currency1).
        uint256 rootMultiple = tokenIs0 ? nowSqrt * WAD / startSqrt : startSqrt * WAD / nowSqrt;
        uint256 multiple = rootMultiple * rootMultiple / WAD;
        uint256 gap = multiple > expectedMultiple * WAD ? multiple - expectedMultiple * WAD : expectedMultiple * WAD - multiple;
        assertLe(gap * 10_000 / (expectedMultiple * WAD), toleranceBps, "price multiple after the buy");
        // Same relation the other way round: the share sold is 1 - 1/sqrt(m).
        uint256 soldWad = WAD - WAD * WAD / rootMultiple;
        uint256 expectedWad = uint256(soldBps) * WAD / 10_000;
        uint256 soldGap = soldWad > expectedWad ? soldWad - expectedWad : expectedWad - soldWad;
        assertLe(soldGap, WAD / 1e4 * toleranceBps / 100, "share sold against 1 - 1/sqrt(m)");
    }

    function _curveFor(uint8 kind, bool wantToken0, uint256 startCap, string memory symbol) internal {
        if (kind == 0 && wantToken0) return;
        // Quarter and four-fifths of the supply: 4x and 25x the launch price.
        _assertSold(_launchOrdered(_quoteOf(kind), wantToken0, startCap, symbol), 5_000, 4, 5);
        _assertSold(_launchOrdered(_quoteOf(kind), wantToken0, startCap, string.concat(symbol, "B")), 8_000, 25, 5);
    }

    function test_halfTheSupplySellsAtFourTimesThePriceAndFourFifthsAtTwentyFiveTimes() public {
        for (uint8 kind; kind < 3; ++kind) {
            _curveFor(kind, false, _capFor(kind, START_CAP), "C");
            _curveFor(kind, true, _capFor(kind, START_CAP), "D");
        }
    }

    function test_priceMultiplesAtTinyAndHugeStartCaps() public {
        quote18.mint(alice, 1e38);
        quote6.mint(alice, 1e38);
        uint256 smallest = d.curves.MIN_DIRECT_START_CAP();
        _curveFor(1, true, smallest, "T");
        _curveFor(1, false, smallest, "U");
        _curveFor(2, true, smallest, "V");
        _curveFor(1, false, 1e30, "H");
        _curveFor(1, true, 1e30, "I");
        _curveFor(2, false, 1e30, "J");
    }

    function test_almostTheWholeSupplyCanBeBoughtAtAMillionTimesThePrice() public {
        quote18.mint(alice, 1e38);
        address token = _launchOrdered(address(quote18), false, START_CAP, "ALL");
        // 99.9% of the supply: the price multiple is 1,000,000x, the quote paid about `1000 * startCap`.
        _assertSold(token, 9_990, 1_000_000, 5);
        assertEq(ERC20(token).balanceOf(address(manager)), TOTAL_SUPPLY - TOTAL_SUPPLY * 9_990 / 10_000 - ERC20(token).balanceOf(address(d.adapter)));
    }
}
