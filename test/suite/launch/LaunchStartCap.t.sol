// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchCurve} from "../../../src/launch/LaunchCurve.sol";
import {LaunchMath} from "../../../src/launch/LaunchMath.sol";
import {PoolDiscoveryValuation} from "../../../src/launch/PoolDiscoveryValuation.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev How a launch fixes its start cap: stated directly, bounded by a pin, or neither; plus the curve and valuation contracts
///      as far as they can be read without live pools.
contract LaunchStartCapTest is LaunchBase {
    uint256 internal constant USD_CAP = 2_800 ether;

    function _statedConfig(uint256 startCap) internal pure returns (LaunchFactory.LaunchConfig memory) {
        return _cfgFor(address(0), startCap, 0, "");
    }

    function _pinnedConfig(address quote, uint256 expected, uint256 toleranceBps) internal pure returns (LaunchFactory.LaunchConfig memory config) {
        config = _cfgFor(quote, 0, 0, "");
        config.quotePrice = "";
        config.targetPin = abi.encode(expected, toleranceBps);
    }

    function _launchExpectingRevert(LaunchFactory.LaunchConfig memory config, bytes memory error) internal {
        vm.prank(creator);
        vm.expectRevert(error);
        d.factory.launch(_token("CAP"), config);
    }

    // ---------------------------------------------------------------- stated directly

    function test_statedStartCapIsUsedExactly() public {
        address token = _launch(creator, "STA", _statedConfig(123_456_789_012));
        assertEq(d.marketCore.market(token).startCap, 123_456_789_012);
        assertEq(d.marketCore.market(token).startingMarketCapUsd, USD_CAP);
    }

    function test_statedStartCapOfZeroIsRefused() public {
        _launchExpectingRevert(_statedConfig(0), abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
    }

    function test_statedStartCapBelowTheMinimumIsRefusedAndTheMinimumIsAccepted() public {
        uint256 minimum = d.curves.MIN_DIRECT_START_CAP();
        assertEq(minimum, 1_000);
        _launchExpectingRevert(_statedConfig(minimum - 1), abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
        address token = _launch(creator, "MIN", _statedConfig(minimum));
        assertEq(d.marketCore.market(token).startCap, minimum);
    }

    function test_statedStartCapAboveTheMaximumIsRefusedAndTheMaximumIsAccepted() public {
        uint256 maximum = d.curves.MAX_DIRECT_START_CAP();
        assertEq(maximum, type(uint112).max);
        _launchExpectingRevert(_statedConfig(maximum + 1), abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
        address token = _launch(creator, "MAX", _statedConfig(maximum));
        assertEq(d.marketCore.market(token).startCap, maximum);
    }

    function test_statedStartCapIgnoresThePoolsTheValuationReads() public {
        // The USD market cap says about 1.3 coin at the owner's rate; the stated cap is used as it is.
        (uint256 priced,) = d.curves.startCapForLaunch(USD_CAP, address(0));
        assertGt(priced, 1);
        assertTrue(priced != 7_000_000, "the stated cap is not the priced one");
        address token = _launch(creator, "FIX", _statedConfig(7_000_000));
        assertEq(d.marketCore.market(token).startCap, 7_000_000);
    }

    function test_startingMarketCapRangeIsTwoThousandToFiftyThousandDollars() public view {
        assertEq(d.curves.MIN_STARTING_MARKET_CAP_USD(), 2_000 ether);
        assertEq(d.curves.MAX_STARTING_MARKET_CAP_USD(), 50_000 ether);
        assertEq(d.curves.PVE_STARTING_MARKET_CAP_USD(), 1_500 ether);
    }

    function test_startingMarketCapRangeIsEnforcedAtBothEndsThroughALaunch() public {
        uint256 minimum = d.curves.MIN_STARTING_MARKET_CAP_USD();
        uint256 maximum = d.curves.MAX_STARTING_MARKET_CAP_USD();
        bytes memory refused = abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector);
        LaunchFactory.LaunchConfig memory config = _statedConfig(START_CAP);

        config.startingMarketCapUsd = minimum - 1;
        _launchExpectingRevert(config, refused);
        config.startingMarketCapUsd = minimum;
        address low = _launch(creator, "LOW", config);
        assertEq(d.marketCore.market(low).startingMarketCapUsd, minimum, "the minimum itself launches");

        config.startingMarketCapUsd = maximum;
        address high = _launch(creator, "HIG", config);
        assertEq(d.marketCore.market(high).startingMarketCapUsd, maximum, "the maximum itself launches");
        config.startingMarketCapUsd = maximum + 1;
        _launchExpectingRevert(config, refused);
    }

    function test_startingMarketCapOfOneDollarOrZeroIsRefusedForASingleChainLaunch() public {
        LaunchFactory.LaunchConfig memory config = _statedConfig(START_CAP);
        config.startingMarketCapUsd = 0;
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
        config.startingMarketCapUsd = 1 ether;
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
    }

    function test_startingMarketCapAboveNinetySixBitsIsRefusedByTheFactoryAndTheLargestOneByTheCurve() public {
        LaunchFactory.LaunchConfig memory config = _statedConfig(START_CAP);
        // One above 96 bits is refused by the factory before the curve is asked.
        config.startingMarketCapUsd = uint256(type(uint96).max) + 1;
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchFactory.InvalidLaunch.selector));
        // The largest value that still fits in 96 bits is far above the maximum, so the curve refuses it.
        config.startingMarketCapUsd = type(uint96).max;
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
    }

    // ---------------------------------------------------------------- neither stated nor pinned

    function test_neitherStatedNorPinnedIsRefused() public {
        LaunchFactory.LaunchConfig memory config = _statedConfig(START_CAP);
        config.quotePrice = "";
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchFactory.StartCapNotStated.selector));
    }

    function test_aRouteThatIsNotAStatedCapStillNeedsAPin() public {
        LaunchFactory.LaunchConfig memory config = _statedConfig(START_CAP);
        config.quotePrice = hex"01";
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchFactory.StartCapNotStated.selector));
        config.quotePrice = new bytes(64);
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchFactory.StartCapNotStated.selector));
    }

    // ---------------------------------------------------------------- bounded by a pin

    function test_pinnedStartCapPassesWhenTheValuationIsInsideTheTolerance() public {
        (uint256 priced,) = d.curves.startCapForLaunch(USD_CAP, address(0));
        assertGt(priced, 0);
        address token = _launch(creator, "PIN", _pinnedConfig(address(0), priced, 0));
        assertEq(d.marketCore.market(token).startCap, priced, "the priced cap is used");
    }

    function test_pinnedStartCapIsRefusedOutsideTheToleranceWithStartCapMoved() public {
        (uint256 priced,) = d.curves.startCapForLaunch(USD_CAP, address(0));
        bytes memory moved = abi.encodeWithSelector(LaunchFactory.StartCapMoved.selector);
        _launchExpectingRevert(_pinnedConfig(address(0), priced * 2, 100), moved);
        _launchExpectingRevert(_pinnedConfig(address(0), priced / 2, 100), moved);
        _launchExpectingRevert(_pinnedConfig(address(0), priced + 1, 0), moved);
        _launchExpectingRevert(_pinnedConfig(address(0), priced - 1, 0), moved);
        // Half the value either way is inside a 100% tolerance on the high side.
        _launch(creator, "TOL", _pinnedConfig(address(0), priced * 2, 10_000));
    }

    function test_pinWithZeroExpectedOrToleranceAboveOneHundredPercentIsRefused() public {
        (uint256 priced,) = d.curves.startCapForLaunch(USD_CAP, address(0));
        bytes memory moved = abi.encodeWithSelector(LaunchFactory.StartCapMoved.selector);
        _launchExpectingRevert(_pinnedConfig(address(0), 0, 100), moved);
        _launchExpectingRevert(_pinnedConfig(address(0), priced, 10_001), moved);
    }

    function test_pinBoundaryOnAStatedCapOneUnitInsideAndOutside() public {
        // Stated cap 10,100 against an expected 10,000 at 1%: a gap of exactly 1% passes, one more unit fails.
        LaunchFactory.LaunchConfig memory config = _statedConfig(10_100);
        config.targetPin = abi.encode(uint256(10_000), uint256(100));
        address token = _launch(creator, "BND", config);
        assertEq(d.marketCore.market(token).startCap, 10_100);
        config = _statedConfig(10_101);
        config.targetPin = abi.encode(uint256(10_000), uint256(100));
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchFactory.StartCapMoved.selector));
        config = _statedConfig(9_900);
        config.targetPin = abi.encode(uint256(10_000), uint256(100));
        _launch(creator, "BN2", config);
        config = _statedConfig(9_899);
        config.targetPin = abi.encode(uint256(10_000), uint256(100));
        _launchExpectingRevert(config, abi.encodeWithSelector(LaunchFactory.StartCapMoved.selector));
    }

    function test_pinOnAQuoteNoPoolPricesIsRefusedByTheCurve() public {
        _launchExpectingRevert(_pinnedConfig(address(quote18), 1e18, 10_000), abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
    }

    function test_pinOnTheChainDollarGivesTheDollarAmount() public {
        address usd = d.valuation.usdAsset();
        uint256 scale = d.valuation.usdScale();
        uint256 expected = 2_800 * scale;
        address token = _launch(creator, "USD", _pinnedConfig(usd, expected, 0));
        assertEq(d.marketCore.market(token).startCap, expected);
        assertEq(d.marketCore.market(token).quote, usd);
    }

    // ---------------------------------------------------------------- curve contract

    function test_curveEntryPointsRefuseBadMarketCaps() public {
        LaunchCurve curves = d.curves;
        uint256 minimum = curves.MIN_STARTING_MARKET_CAP_USD();
        uint256 maximum = curves.MAX_STARTING_MARKET_CAP_USD();
        bytes memory route = abi.encode(uint256(55_000));
        vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
        curves.startCapForLaunch(minimum - 1, address(0));
        vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
        curves.startCapForLaunch(maximum + 1, address(0));
        vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
        curves.startCapForLaunchVia(minimum - 1, address(0), route);
        vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
        curves.startCapForLaunchVia(maximum + 1, address(0), route);
        (uint256 lowCap, uint256 lowUsd) = curves.startCapForLaunchVia(minimum, address(0), route);
        assertEq(lowCap, 55_000);
        assertEq(lowUsd, minimum);
        (uint256 highCap, uint256 highUsd) = curves.startCapForLaunchVia(maximum, address(0), route);
        assertEq(highCap, 55_000);
        assertEq(highUsd, maximum);
        vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
        curves.startCapForPve(1_499 ether, address(0));
        vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
        curves.startCapForPve(1_501 ether, address(0));
        (uint256 cap, uint256 usd) = curves.startCapForPveVia(1_500 ether, address(0), abi.encode(uint256(55_000)));
        assertEq(cap, 55_000);
        assertEq(usd, 1_500 ether);
        assertTrue(curves.isAllowed(minimum));
        assertTrue(curves.isAllowed(maximum));
        assertFalse(curves.isAllowed(minimum - 1));
        assertFalse(curves.isAllowed(maximum + 1));
        assertFalse(curves.isAllowed(0));
        assertFalse(curves.isAllowed(1 ether));
    }

    /// @dev The omnichain start is fixed at $1,500, which is below the single-chain minimum on purpose.
    function test_omnichainStartingMarketCapIsBelowTheSingleChainMinimumAndStillWorks() public view {
        uint256 pve = d.curves.PVE_STARTING_MARKET_CAP_USD();
        assertLt(pve, d.curves.MIN_STARTING_MARKET_CAP_USD());
        assertFalse(d.curves.isAllowed(pve));
        (uint256 cap, uint256 usd) = d.curves.startCapForPveVia(pve, address(0), abi.encode(uint256(55_000)));
        assertEq(cap, 55_000);
        assertEq(usd, pve);
    }

    // ---------------------------------------------------------------- fuzz

    /// @dev `isAllowed` is exactly the inclusive range, for any number.
    function testFuzz_isAllowedIsExactlyTheInclusiveRange(uint256 x) public view {
        assertEq(d.curves.isAllowed(x), x >= d.curves.MIN_STARTING_MARKET_CAP_USD() && x <= d.curves.MAX_STARTING_MARKET_CAP_USD());
    }

    /// @dev A single-chain launch with any starting market cap up to 96 bits succeeds exactly inside the range and is otherwise refused.
    function testFuzz_singleChainLaunchSucceedsExactlyInsideTheRange(uint8 region, uint256 raw) public {
        uint256 minimum = d.curves.MIN_STARTING_MARKET_CAP_USD();
        uint256 maximum = d.curves.MAX_STARTING_MARKET_CAP_USD();
        uint256 usd;
        if (region % 3 == 0) usd = bound(raw, 0, minimum - 1);
        else if (region % 3 == 1) usd = bound(raw, minimum, maximum);
        else usd = bound(raw, maximum + 1, type(uint96).max);

        LaunchFactory.LaunchConfig memory config = _statedConfig(START_CAP);
        config.startingMarketCapUsd = usd;
        if (usd >= minimum && usd <= maximum) {
            address token = _launch(creator, "FZZ", config);
            assertEq(d.marketCore.market(token).startingMarketCapUsd, usd);
        } else {
            _launchExpectingRevert(config, abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector));
        }
    }

    /// @dev The omnichain entry points take exactly $1,500 and nothing else, whatever the single-chain range says.
    function testFuzz_omnichainStartingMarketCapIsExactlyFifteenHundredDollars(uint256 x) public {
        LaunchCurve curves = d.curves;
        bytes memory route = abi.encode(uint256(55_000));
        if (x == 1_500 ether) {
            (uint256 cap, uint256 usd) = curves.startCapForPveVia(x, address(0), route);
            assertEq(cap, 55_000);
            assertEq(usd, 1_500 ether);
        } else {
            vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
            curves.startCapForPveVia(x, address(0), route);
            vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
            curves.startCapForPve(x, address(0));
        }
        (uint256 exactCap, uint256 exactUsd) = curves.startCapForPveVia(1_500 ether, address(0), route);
        assertEq(exactCap, 55_000);
        assertEq(exactUsd, 1_500 ether);
    }

    function test_curveConstructorRefusesAValuationWithoutCode() public {
        vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
        new LaunchCurve(makeAddr("not a contract"));
    }

    function test_minimumsBasisUsesTheStartCapOrOneTenthOfTheReferenceWhicheverIsLarger() public view {
        uint256 referenceCap = d.valuation.referenceAmount(address(0), USD_CAP);
        assertGt(referenceCap, 0);
        (uint256 basis, uint256 usd) = d.curves.minimumsBasis(USD_CAP, address(0), 1_000);
        assertEq(usd, USD_CAP);
        assertEq(basis, referenceCap / 10, "a tiny start cap is lifted to a tenth of the reference");
        (basis,) = d.curves.minimumsBasis(USD_CAP, address(0), referenceCap);
        assertEq(basis, referenceCap, "a start cap above the floor is the basis");
        (basis,) = d.curves.minimumsBasis(USD_CAP, address(quote18), 5_000);
        assertEq(basis, 5_000, "a quote with no reference sets no floor");
    }

    function test_launchMathRefusesZeroInputsAndOutOfRangePrices() public {
        vm.expectRevert(LaunchMath.InvalidLaunchMath.selector);
        this.startRange(true, 0, 1_000, 60);
        vm.expectRevert(LaunchMath.InvalidLaunchMath.selector);
        this.startRange(true, 1e27, 0, 60);
        vm.expectRevert(LaunchMath.InvalidLaunchMath.selector);
        this.startRange(true, 1e27, 1_000, 0);
        // A price ratio of 2^128 or more is outside what the math supports.
        vm.expectRevert(LaunchMath.InvalidLaunchMath.selector);
        this.startRange(true, 1, type(uint256).max, 60);
    }

    function test_launchMathGivesTheSamePriceFromEitherSideOfTheTokenOrder() public pure {
        (int24 lower0, int24 upper0, uint160 price0) = LaunchMath.startRange(true, 1e27, 1.689 ether, 60);
        (int24 lower1, int24 upper1, uint160 price1) = LaunchMath.startRange(false, 1e27, 1.689 ether, 60);
        assertEq(upper0, 887_220, "token0 range ends at the highest usable tick");
        assertEq(lower1, -887_220, "token1 range starts at the lowest usable tick");
        // The token price is the pool price when the token is currency0 and its inverse otherwise: the two start ticks mirror.
        int24 mirrored = lower0 + upper1;
        assertLe(mirrored < 0 ? -mirrored : mirrored, 60, "start ticks mirror each other within one grid step");
        assertGt(price0, 0);
        assertGt(price1, 0);
    }

    function startRange(bool tokenIs0, uint256 supply, uint256 startCap, int24 spacing) external pure returns (int24, int24, uint160) {
        return LaunchMath.startRange(tokenIs0, supply, startCap, spacing);
    }

    // ---------------------------------------------------------------- valuation without live pools

    function test_valuationValuesTheChainDollarAtExactlyOneDollar() public view {
        address usd = d.valuation.usdAsset();
        uint256 scale = d.valuation.usdScale();
        assertEq(d.valuation.referenceAmount(usd, 100 ether), 100 * scale);
        assertEq(d.valuation.amountForUsd(usd, 100 ether), 100 * scale);
        (uint256 amount, PoolDiscoveryValuation.Source source,,) = d.valuation.priceInfoDetailed(usd, 100 ether);
        assertEq(amount, 100 * scale);
        assertEq(uint8(source), uint8(PoolDiscoveryValuation.Source.Stable));
    }

    function test_valuationReferenceForTheNativeCoinIsTheOwnersFallbackRate() public view {
        uint256 rate = d.valuation.fallbackQuotePerUsd(address(0));
        assertGt(rate, 0, "the deploy sets a rate for the native coin");
        assertEq(d.valuation.referenceAmount(address(0), 10 ether), rate * 10);
        assertEq(d.valuation.referenceAmount(address(quote18), 10 ether), 0, "no rate, no reference");
    }

    function test_valuationOfAnUnpricedQuoteIsNothingUntilTheOwnerSetsARate() public {
        (uint256 amount, PoolDiscoveryValuation.Source source,,) = d.valuation.priceInfoDetailed(address(quote18), 10 ether);
        assertEq(amount, 0);
        assertEq(uint8(source), uint8(PoolDiscoveryValuation.Source.None));

        vm.prank(owner);
        d.valuation.setFallbackRate(address(quote18), 3e18);
        bool qualified;
        (amount, source,, qualified) = d.valuation.priceInfoDetailed(address(quote18), 10 ether);
        assertEq(amount, 30e18);
        assertEq(uint8(source), uint8(PoolDiscoveryValuation.Source.Fallback));
        assertFalse(qualified, "a fallback rate never qualifies");
    }

    function test_valuationSettersAreOwnerOnly() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.valuation.setFallbackRate(address(0), 1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.valuation.setMinLiquidity(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.valuation.setMinDepthUsd(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.valuation.configureV3(address(d.factory), address(d.factory));
        vm.stopPrank();

        vm.startPrank(owner);
        d.valuation.setMinLiquidity(5);
        d.valuation.setMinDepthUsd(7 ether);
        vm.stopPrank();
        assertEq(d.valuation.minLiquidity(), 5);
        assertEq(d.valuation.minDepthUsd(), 7 ether);
    }

    function test_valuationV3CanBeConfiguredOnlyOnceAndOnlyWithContracts() public {
        vm.startPrank(owner);
        if (d.valuation.v3Factory() != address(0)) {
            vm.expectRevert(PoolDiscoveryValuation.AlreadyConfigured.selector);
            d.valuation.configureV3(address(d.factory), address(d.factory));
        } else {
            vm.expectRevert(PoolDiscoveryValuation.InvalidValuation.selector);
            d.valuation.configureV3(makeAddr("no code"), address(d.factory));
            vm.expectRevert(PoolDiscoveryValuation.InvalidValuation.selector);
            d.valuation.configureV3(address(d.factory), makeAddr("no code"));
            d.valuation.configureV3(address(d.factory), address(d.router));
            vm.expectRevert(PoolDiscoveryValuation.AlreadyConfigured.selector);
            d.valuation.configureV3(address(d.factory), address(d.router));
        }
        vm.stopPrank();
    }
}
