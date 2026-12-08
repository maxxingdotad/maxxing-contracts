// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The payout minimum (a USD amount, $5 by default, converted to the quote at the launch price and fixed per market), the
///      job threshold floor that follows it, and the fact that the Block 0 Shield is the only limit on trading a new market.
contract LaunchPayoutMinimumTest is LaunchBase {
    uint256 internal constant HOOK_POOLS_SLOT = 7; // MaxxingHook._pools
    uint256 internal constant POOL_THRESHOLD_OFFSET = 5; // PoolData slot holding `threshold`

    /// @dev The market's job threshold, read from the hook's storage (there is no getter).
    function _threshold(address token) internal view returns (uint256) {
        bytes32 marketId = d.marketCore.market(token).marketId;
        bytes32 base = keccak256(abi.encode(marketId, HOOK_POOLS_SLOT));
        return uint128(uint256(vm.load(address(d.hook), bytes32(uint256(base) + POOL_THRESHOLD_OFFSET))));
    }

    function _unauthorized(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
    }

    function _launchWithFee(string memory symbol) internal returns (address token) {
        token = _launch(creator, symbol, _cfg(200, _lanes(5_000, 5_000)));
    }

    // ---------------------------------------------------------------- the default

    function test_theDefaultIsFiveDollarsOnEveryChain() public view {
        assertEq(Types.PAYOUT_MINIMUM_USD, 5 ether);
        assertEq(d.factory.holderPayoutMinimumUsd(), 5 ether);
    }

    function test_aMarketsMinimumIsTheDollarAmountAtTheLaunchPrice() public {
        address token = _launchWithFee("PM1");
        uint256 minPayout = _module(token).minPayout();
        // startCap quote per 2,800 USD of market cap, so 5 USD is startCap * 5 / 2,800 (the reference floor may only raise it).
        uint256 atStartCap = START_CAP * 5 ether / 2_800 ether;
        assertGe(minPayout, atStartCap);
        assertGt(minPayout, 0);
    }

    // ---------------------------------------------------------------- owner setter, later launches only

    function test_onlyTheOwnerSetsTheMinimum() public {
        vm.prank(alice);
        vm.expectRevert(_unauthorized(alice));
        d.factory.setHolderPayoutMinimumUsd(1 ether);
        vm.prank(creator);
        vm.expectRevert(_unauthorized(creator));
        d.factory.setHolderPayoutMinimumUsd(1 ether);
        assertEq(d.factory.holderPayoutMinimumUsd(), 5 ether);
    }

    function test_theOwnerSetsItAndItEmits() public {
        vm.expectEmit(false, false, false, true, address(d.factory));
        emit LaunchFactory.HolderPayoutMinimumSet(12 ether);
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(12 ether);
        assertEq(d.factory.holderPayoutMinimumUsd(), 12 ether);
    }

    function test_aChangeAppliesToLaterLaunchesOnly() public {
        address before = _launchWithFee("PMA");
        uint256 minBefore = _module(before).minPayout();
        uint256 thresholdBefore = _threshold(before);

        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(10 ether);

        address later = _launchWithFee("PMB");
        assertEq(_module(before).minPayout(), minBefore, "the earlier market keeps its minimum");
        assertEq(_threshold(before), thresholdBefore, "and its job threshold");
        assertApproxEqRel(_module(later).minPayout(), minBefore * 2, 1e12, "$10 is twice $5 at the same launch price");
    }

    function test_aZeroMinimumStillLeavesAtLeastOneBaseUnit() public {
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(0);
        address token = _launchWithFee("PM0");
        assertEq(_module(token).minPayout(), 1, "an empty balance never counts as a payout due");
        assertGt(_threshold(token), 0);
    }

    // ---------------------------------------------------------------- the job threshold floor

    function test_theDefaultThresholdIsTheShareOfTheStartCapWhenThatIsAboveTheMinimum() public {
        address token = _launchWithFee("PMT");
        uint256 byStartCap = START_CAP * Types.JOB_THRESHOLD_BPS / Types.BPS;
        assertGe(byStartCap, _module(token).minPayout(), "at $5 the share of the start cap is the larger");
        assertEq(_threshold(token), byStartCap);
    }

    function test_aMinimumAboveTheShareRaisesTheThresholdToTheMinimum() public {
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(20 ether);
        address token = _launchWithFee("PMF");
        uint256 minPayout = _module(token).minPayout();
        uint256 byStartCap = START_CAP * Types.JOB_THRESHOLD_BPS / Types.BPS;
        uint256 maxBatch = START_CAP * Types.JOB_MAX_BATCH_BPS / Types.BPS;
        assertGt(minPayout, byStartCap, "the setup puts the minimum above the share");
        assertLe(minPayout, maxBatch, "and still within the largest batch");
        assertEq(_threshold(token), minPayout, "the job threshold floor is the payout minimum");
    }

    function test_theLargestBatchStillCapsTheThreshold() public {
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(1_000 ether);
        address token = _launchWithFee("PMC");
        uint256 maxBatch = START_CAP * Types.JOB_MAX_BATCH_BPS / Types.BPS;
        assertEq(_threshold(token), maxBatch, "documented: the cap wins over the floor when the minimum is huge");
    }

    // ---------------------------------------------------------------- the Block 0 Shield is the only launch limit

    function test_aLargeBuyAndRepeatBuysByOneWalletAreAllowedOnceTheShieldOpens() public {
        address token = _launch(creator, "NOL", _cfg(0, ""));
        _skip(1);
        uint256 first = _buy(token, alice, 40 ether);
        assertGt(first, 0);
        assertGt(ERC20(token).balanceOf(alice) * 100 / ERC20(token).totalSupply(), 5, "no max-wallet limit: more than 5% of supply");
        _next();
        assertGt(_buy(token, alice, 1 ether), 0, "no cool-down or per-block limit on the same wallet");
        assertGt(_buy(token, alice, 1 ether), 0, "even in the same block");
    }

    function test_anInstantTradeRightAfterLaunchOnlyWaitsForTheNextSecond() public {
        address token = _launch(creator, "INS", _cfg(0, ""));
        (bool ok,) = _tryBuy(token, alice, 1 ether);
        assertFalse(ok, "the launch second is shielded");
        _skip(1);
        (ok,) = _tryBuy(token, alice, 1 ether);
        assertTrue(ok, "the next second trades with no other limit");
    }
}
