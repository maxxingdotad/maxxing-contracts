// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {IQuoteValuation, LaunchCurve} from "../../../src/launch/LaunchCurve.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev A valuation whose every answer is set by the test.
contract MockValuation is IQuoteValuation {
    uint256 public defaultAmount;
    bool public defaultQualified;
    bool public defaultReverts;
    uint256 public viaAmount;

    function set(uint256 defaultAmount_, bool qualified_, uint256 viaAmount_) external {
        (defaultAmount, defaultQualified, viaAmount) = (defaultAmount_, qualified_, viaAmount_);
    }

    function setDefaultReverts(bool value) external {
        defaultReverts = value;
    }

    function amountForUsd(address, uint256) external view returns (uint256) {
        return defaultAmount;
    }

    function amountForUsdVia(address, uint256, bytes calldata) external view returns (uint256) {
        return viaAmount;
    }

    function priceInfoDetailed(address, uint256) external view returns (uint256, uint8, uint256, bool) {
        if (defaultReverts) revert("no price info");
        return (defaultAmount, 1, 0, defaultQualified);
    }

    function referenceAmount(address, uint256) external pure returns (uint256) {
        return 0;
    }
}

/// @dev A start cap worked out by the valuation has the same ceiling as a stated one, `MAX_DIRECT_START_CAP` (2^112 - 1): the module's
///      batch amounts and the fee ledger's balances are stored in that many bits.
contract LaunchStartCapCeilingTest is LaunchBase {
    uint256 internal constant USD_CAP = 2_800 ether;
    uint256 internal constant PVE_USD_CAP = 1_500 ether;

    MockValuation internal mock;
    LaunchCurve internal curve;
    uint256 internal maxCap;

    function setUp() public override {
        super.setUp();
        mock = new MockValuation();
        curve = new LaunchCurve(address(mock));
        maxCap = curve.MAX_DIRECT_START_CAP();
    }

    function _revert() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(LaunchCurve.InvalidStartingMarketCap.selector);
    }

    // ---------------------------------------------------------------- a creator-supplied valuation route

    function test_aRouteThatPricesAboveTheCeilingIsRefused() public {
        mock.set(0, false, maxCap + 1);
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
    }

    function test_aRouteThatPricesAtTheCeilingIsAccepted() public {
        mock.set(0, false, maxCap);
        (uint256 startCap, uint256 usd) = curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
        assertEq(startCap, maxCap);
        assertEq(usd, USD_CAP);
    }

    function test_aRouteThatPricesOneBelowTheCeilingIsAccepted() public {
        mock.set(0, false, maxCap - 1);
        (uint256 startCap,) = curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
        assertEq(startCap, maxCap - 1);
    }

    function test_aRouteThatPricesAtTheLargestUint256IsRefused() public {
        mock.set(0, false, type(uint256).max);
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
    }

    function test_aRouteThatPricesZeroIsStillRefused() public {
        mock.set(0, false, 0);
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
    }

    function test_theLargerOfTheRouteAndTheUnqualifiedDefaultIsChecked() public {
        // The route alone is fine, the unqualified default above it is larger and over the ceiling.
        mock.set(maxCap + 1, false, 5_000 ether);
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
        // The default alone is over the ceiling and the route is above it: the larger one is refused.
        mock.set(maxCap, false, maxCap + 1);
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
        // Both inside: the larger is used.
        mock.set(maxCap - 5, false, maxCap - 2);
        (uint256 startCap,) = curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
        assertEq(startCap, maxCap - 2);
    }

    // ---------------------------------------------------------------- the default valuation

    function test_aQualifiedDefaultAboveTheCeilingIsRefused() public {
        mock.set(maxCap + 1, true, 0);
        vm.expectRevert(_revert());
        curve.startCapForLaunch(USD_CAP, address(quote18));
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), "");
        // A qualified default is used even when a route is given, so the route cannot lower it below the ceiling.
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), hex"01");
    }

    function test_aQualifiedDefaultAtTheCeilingIsAccepted() public {
        mock.set(maxCap, true, 0);
        (uint256 startCap,) = curve.startCapForLaunch(USD_CAP, address(quote18));
        assertEq(startCap, maxCap);
    }

    function test_anUnqualifiedDefaultAboveTheCeilingIsRefused() public {
        mock.set(maxCap + 1, false, 0);
        vm.expectRevert(_revert());
        curve.startCapForLaunch(USD_CAP, address(quote18));
    }

    function test_theDefaultReadThroughTheFallbackCallIsCheckedToo() public {
        // `priceInfoDetailed` reverts, so the plain `amountForUsd` answer is the default.
        mock.set(maxCap + 1, false, 0);
        mock.setDefaultReverts(true);
        vm.expectRevert(_revert());
        curve.startCapForLaunch(USD_CAP, address(quote18));
        mock.set(maxCap, false, 0);
        (uint256 startCap,) = curve.startCapForLaunch(USD_CAP, address(quote18));
        assertEq(startCap, maxCap);
    }

    function test_theOmnichainEntryPointsHaveTheSameCeiling() public {
        mock.set(maxCap + 1, true, 0);
        vm.expectRevert(_revert());
        curve.startCapForPve(PVE_USD_CAP, address(quote18));
        vm.expectRevert(_revert());
        curve.startCapForPveVia(PVE_USD_CAP, address(quote18), hex"01");
        mock.set(0, false, maxCap + 1);
        vm.expectRevert(_revert());
        curve.startCapForPveVia(PVE_USD_CAP, address(quote18), hex"01");

        mock.set(maxCap, true, 0);
        (uint256 startCap,) = curve.startCapForPve(PVE_USD_CAP, address(quote18));
        assertEq(startCap, maxCap);
        mock.set(0, false, maxCap);
        (startCap,) = curve.startCapForPveVia(PVE_USD_CAP, address(quote18), hex"01");
        assertEq(startCap, maxCap);
    }

    // ---------------------------------------------------------------- stated caps keep their rules

    function test_aStatedStartCapKeepsItsOwnBounds() public view {
        (uint256 startCap,) = curve.startCapForLaunchVia(USD_CAP, address(quote18), abi.encode(maxCap));
        assertEq(startCap, maxCap);
        (startCap,) = curve.startCapForLaunchVia(USD_CAP, address(quote18), abi.encode(uint256(1_000)));
        assertEq(startCap, 1_000);
    }

    function test_aStatedStartCapAboveTheCeilingIsStillRefused() public {
        vm.expectRevert(_revert());
        curve.startCapForLaunchVia(USD_CAP, address(quote18), abi.encode(maxCap + 1));
    }

    // ---------------------------------------------------------------- the real valuation and the real factory

    /// @dev The owner's fallback rate is the only price of an unpooled quote. A rate that puts the start cap above the ceiling stops
    ///      a launch priced by it; a rate just inside lets the same launch through.
    function test_aLaunchPricedByAFallbackRateAboveTheCeilingIsRefusedByTheFactory() public {
        // 2,800 USD at `rate` quote units per USD.
        uint256 tooHigh = (maxCap / 2_800) + 1_000_000_000;
        vm.prank(owner);
        d.valuation.setFallbackRate(address(quote18), tooHigh);
        vm.expectRevert(_revert());
        d.curves.startCapForLaunch(USD_CAP, address(quote18));

        LaunchFactory.LaunchConfig memory config = _cfgFor(address(quote18), 0, 0, "");
        config.quotePrice = "";
        config.targetPin = abi.encode(tooHigh * 2_800, 10_000);
        vm.prank(creator);
        vm.expectRevert(_revert());
        d.factory.launch(_token("CEIL"), config);

        // A rate inside the ceiling prices the launch as before.
        uint256 inside = (maxCap / 2_800) - 1_000_000_000;
        vm.prank(owner);
        d.valuation.setFallbackRate(address(quote18), inside);
        (uint256 startCap,) = d.curves.startCapForLaunch(USD_CAP, address(quote18));
        assertEq(startCap, inside * 2_800);
        assertLt(startCap, maxCap);
    }
}
