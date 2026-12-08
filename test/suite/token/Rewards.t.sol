// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {TokenBase} from "./TokenBase.sol";

/// @dev Reward accounting of a token with the rewards bit, driven by a stand-in module. Holder balances are powers of two, so the
///      reward shares divide exactly and the tests can assert whole amounts.
contract TokenRewardsTest is TokenBase {
    event HolderIndexed(address indexed account, uint256 indexed index);
    event HolderRemoved(address indexed account, uint256 indexed index);
    event RewardsDistributed(uint8 indexed stream, uint256 amount, uint256 eligibleSupply);
    event PayoutRecorded(uint8 indexed stream, address indexed account, uint256 amount);
    event ModuleSet(address indexed module);

    MarketToken internal token;

    /// @dev alice and bob hold UNIT, carol 2 UNIT; the eligible supply is 2^76. Time has moved on, so nothing is fresh.
    function _threeHolders(uint8 features) internal {
        token = _market(features);
        _give(token, alice, UNIT);
        _give(token, bob, UNIT);
        _give(token, carol, 2 * UNIT);
        _later();
    }

    // ---------------------------------------------------------------- module

    function test_onlyTheFactorySetsTheModuleOnce() public {
        token = _deploy(REWARDS, tAdapter);
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotFactory.selector);
        token.setModule(tModule);
        vm.expectRevert(RewardBase.InvalidValue.selector);
        token.setModule(address(0));
        vm.expectEmit(true, false, false, false, address(token));
        emit ModuleSet(tModule);
        token.setModule(tModule);
        assertEq(token.module(), tModule);
        vm.expectRevert(RewardBase.ModuleAlreadySet.selector);
        token.setModule(bob);
    }

    function test_aModuleThatAlreadyHoldsTokensLeavesTheEligibleSupply() public {
        token = _deploy(REWARDS, bob);
        assertEq(token.eligibleSupply(), TOTAL_SUPPLY, "the mint recipient earns");
        token.setModule(bob);
        assertEq(token.eligibleSupply(), 0, "a module's own balance earns nothing");
        assertTrue(token.rewardExcluded(bob));
    }

    function test_everyTokenFeatureSetAcceptsAModule() public {
        uint8[6] memory sets = [0, 1, 2, 3, 5, 7];
        for (uint256 i; i < sets.length; ++i) {
            MarketToken t = _deploy(sets[i], tAdapter);
            t.setModule(tModule);
            assertEq(t.module(), tModule);
        }
    }

    function test_withoutAModuleNothingIsTracked() public {
        token = _deploy(REWARDS, tAdapter);
        _give(token, alice, 2 * MIN_INDEX);
        assertEq(token.holderCount(), 0);
        assertEq(token.eligibleSupply(), 2 * MIN_INDEX);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.distribute(0, 1);
    }

    // ---------------------------------------------------------------- exclusions

    function test_excludedAddressesAreExactlyTheProtocolOnes() public {
        token = _market(REWARDS);
        address[11] memory excluded =
            [address(0), address(token), DEAD, address(this), tAdapter, tPoolManager, tHook, tLedger, tRouter, tModule, address(0)];
        for (uint256 i; i < excluded.length; ++i) {
            assertTrue(token.rewardExcluded(excluded[i]));
        }
        address[5] memory earning = [alice, bob, tTakeover, address(tokens), creator];
        for (uint256 i; i < earning.length; ++i) {
            assertFalse(token.rewardExcluded(earning[i]));
        }
    }

    function test_tokensSentToAnExcludedAddressLeaveTheEligibleSupplyAndTheList() public {
        token = _market(REWARDS);
        _give(token, alice, 3 * MIN_INDEX);
        address[7] memory excluded = [address(token), DEAD, address(this), tPoolManager, tHook, tLedger, tModule];
        uint256 eligible = 3 * MIN_INDEX;
        for (uint256 i; i < excluded.length; ++i) {
            vm.prank(alice);
            token.transfer(excluded[i], MIN_INDEX / 10);
            eligible -= MIN_INDEX / 10;
            assertEq(token.eligibleSupply(), eligible);
            assertEq(token.balanceOf(excluded[i]), MIN_INDEX / 10);
            assertEq(token.holderIndexPlusOne(excluded[i]), 0, "an excluded address is never listed");
        }
        assertEq(token.holderCount(), 1);
    }

    function test_tokensComingBackFromAnExcludedAddressEarnAgain() public {
        token = _market(REWARDS);
        _give(token, alice, 3 * MIN_INDEX);
        vm.prank(alice);
        token.transfer(tHook, MIN_INDEX);
        assertEq(token.eligibleSupply(), 2 * MIN_INDEX);
        vm.prank(tHook);
        token.transfer(bob, MIN_INDEX);
        assertEq(token.eligibleSupply(), 3 * MIN_INDEX);
        assertEq(token.holderIndexPlusOne(bob), 2);
    }

    function test_theModuleSendingTokensToHoldersRaisesTheEligibleSupply() public {
        token = _market(REWARDS);
        _give(token, alice, 3 * MIN_INDEX);
        vm.prank(alice);
        token.transfer(tModule, MIN_INDEX);
        assertEq(token.eligibleSupply(), 2 * MIN_INDEX);
        vm.prank(tModule);
        token.transfer(bob, MIN_INDEX / 2);
        assertEq(token.eligibleSupply(), 2 * MIN_INDEX + MIN_INDEX / 2);
    }

    function test_theTakeoverContractIsNotExcluded() public {
        // Votes lock tokens where they are, so the takeover contract never holds any and needs no exclusion.
        token = _market(REWARDS | VOTES);
        assertFalse(token.rewardExcluded(tTakeover));
    }

    function test_anExcludedAddressHasNothingAccumulated() public {
        _threeHolders(REWARDS);
        vm.prank(carol);
        token.transfer(tModule, UNIT);
        _distribute(token, 0, 4_000_000);
        assertEq(token.accumulated(0, tModule), 0);
        assertEq(token.withdrawable(0, tModule), 0);
        assertEq(token.accumulated(0, tHook), 0);
    }

    // ---------------------------------------------------------------- holder list

    function test_holdersEnterTheListAtTheMinimumBalance() public {
        token = _market(REWARDS);
        _give(token, alice, MIN_INDEX - 1);
        assertEq(token.holderCount(), 0, "one wei below the minimum is not listed");
        vm.expectEmit(true, true, false, false, address(token));
        emit HolderIndexed(alice, 0);
        _give(token, alice, 1);
        assertEq(token.holderCount(), 1);
        assertEq(token.holderAt(0), alice);
        assertEq(token.holderIndexPlusOne(alice), 1);
    }

    function test_holdersLeaveTheListBelowTheMinimumAndTheLastTakesTheirPlace() public {
        _threeHolders(REWARDS);
        assertEq(token.holderAt(0), alice);
        assertEq(token.holderAt(1), bob);
        assertEq(token.holderAt(2), carol);
        _give(token, dave, MIN_INDEX);
        assertEq(token.holderAt(3), dave);
        // Alice drops to exactly the minimum: still listed.
        vm.prank(alice);
        token.transfer(bob, UNIT - MIN_INDEX);
        assertEq(token.balanceOf(alice), MIN_INDEX);
        assertEq(token.holderCount(), 4);
        // One wei less: she leaves, and the last holder (dave) takes her place.
        vm.expectEmit(true, true, false, false, address(token));
        emit HolderRemoved(alice, 0);
        vm.prank(alice);
        token.transfer(bob, 1);
        assertEq(token.holderCount(), 3);
        assertEq(token.holderIndexPlusOne(alice), 0);
        assertEq(token.holderAt(0), dave);
        assertEq(token.holderIndexPlusOne(dave), 1);
        assertEq(token.holderAt(1), bob);
        assertEq(token.holderAt(2), carol);
    }

    function test_aHolderWhoSpendsEverythingIsRemoved() public {
        token = _market(REWARDS);
        _give(token, alice, 2 * MIN_INDEX);
        _give(token, bob, 2 * MIN_INDEX);
        vm.prank(bob);
        token.transfer(alice, 2 * MIN_INDEX);
        assertEq(token.holderCount(), 1);
        assertEq(token.holderAt(0), alice);
        assertEq(token.holderIndexPlusOne(bob), 0);
    }

    function test_burningAllTokensRemovesTheHolder() public {
        token = _market(REWARDS);
        _give(token, alice, 2 * MIN_INDEX);
        vm.prank(alice);
        token.burn(2 * MIN_INDEX);
        assertEq(token.holderCount(), 0);
        assertEq(token.eligibleSupply(), 0);
    }

    function test_holderAtPastTheEndReverts() public {
        token = _market(REWARDS);
        vm.expectRevert();
        token.holderAt(0);
    }

    // ---------------------------------------------------------------- accrual

    function test_rewardsAreSharedByBalance() public {
        _threeHolders(REWARDS);
        assertEq(token.eligibleSupply(), 4 * UNIT);
        vm.expectEmit(true, false, false, true, address(token));
        emit RewardsDistributed(0, 4_000_000, 4 * UNIT);
        assertTrue(_distribute(token, 0, 4_000_000));
        assertEq(token.accumulated(0, alice), 1_000_000);
        assertEq(token.accumulated(0, bob), 1_000_000);
        assertEq(token.accumulated(0, carol), 2_000_000);
        assertEq(token.withdrawable(0, carol), 2_000_000);
    }

    function test_aRewardIsOnlyForTokensHeldWhenItWasShared() public {
        _threeHolders(REWARDS);
        _distribute(token, 0, 4_000_000);
        _later();
        _give(token, dave, 4 * UNIT);
        assertEq(token.accumulated(0, dave), 0, "tokens bought after a distribution earn none of it");
        _later();
        _distribute(token, 0, 8_000_000);
        // Eligible supply is now 8 UNIT: the new 8,000,000 gives 1,000,000 per UNIT.
        assertEq(token.accumulated(0, dave), 4_000_000);
        assertEq(token.accumulated(0, alice), 1_000_000 + 1_000_000);
        assertEq(token.accumulated(0, carol), 2_000_000 + 2_000_000);
    }

    function test_transfersBetweenHoldersDoNotChangeWhatWasAlreadyEarned() public {
        _threeHolders(REWARDS);
        _distribute(token, 0, 4_000_000);
        _later();
        vm.prank(alice);
        token.transfer(bob, UNIT / 2);
        vm.prank(carol);
        token.transfer(alice, UNIT);
        assertEq(token.accumulated(0, alice), 1_000_000);
        assertEq(token.accumulated(0, bob), 1_000_000);
        assertEq(token.accumulated(0, carol), 2_000_000);
        // The next share follows the new balances: alice UNIT/2 + UNIT, bob 1.5 UNIT, carol UNIT.
        _later();
        _distribute(token, 0, 4_000_000);
        // 4,000,000 over 4 UNIT is 1,000,000 per UNIT.
        assertEq(token.accumulated(0, alice), 1_000_000 + 1_500_000);
        assertEq(token.accumulated(0, bob), 1_000_000 + 1_500_000);
        assertEq(token.accumulated(0, carol), 2_000_000 + 1_000_000);
    }

    function test_theSumOfEarningsNeverPassesWhatWasPaidIn() public {
        _threeHolders(REWARDS);
        // An amount that does not divide evenly: a few units are lost to rounding, none is invented.
        _distribute(token, 0, 1_000_003);
        uint256 total = token.accumulated(0, alice) + token.accumulated(0, bob) + token.accumulated(0, carol);
        assertLe(total, 1_000_003);
        assertGe(total, 1_000_003 - 3, "rounding loses less than one unit per holder");
    }

    function test_burnedTokensStopEarningAndLeaveTheEligibleSupply() public {
        _threeHolders(REWARDS);
        vm.prank(carol);
        token.burn(2 * UNIT);
        assertEq(token.eligibleSupply(), 2 * UNIT);
        _later();
        _distribute(token, 0, 2_000_000);
        assertEq(token.accumulated(0, alice), 1_000_000);
        assertEq(token.accumulated(0, carol), 0);
    }

    // ---------------------------------------------------------------- fresh tokens

    function test_tokensReceivedInTheSecondOfADistributionAreNotWithdrawableYet() public {
        _threeHolders(REWARDS);
        _distribute(token, 0, 4_000_000);
        _later();
        vm.prank(carol);
        token.transfer(dave, UNIT);
        _distribute(token, 0, 4_000_000);
        // Dave holds UNIT of 4 UNIT eligible: 1,000,000 of the new share is his, but his tokens arrived this second.
        assertEq(token.accumulated(0, dave), 1_000_000);
        assertEq(token.withdrawable(0, dave), 0);
        _later();
        assertEq(token.withdrawable(0, dave), 1_000_000, "a second later it can be taken");
    }

    function test_aFlashHolderEarnsNothingAndTheShareGoesToTheRealHolders() public {
        token = _market(REWARDS);
        _give(token, alice, UNIT);
        _give(token, bob, UNIT);
        _later();
        _distribute(token, 0, 2_000_000);
        _later();
        // Bob's tokens move to carol, a distribution happens, and carol sends them on in the same second.
        vm.prank(bob);
        token.transfer(carol, UNIT);
        _distribute(token, 0, 2_000_000);
        assertEq(token.withdrawable(0, carol), 0);
        vm.prank(carol);
        token.transfer(dave, UNIT);
        assertEq(token.accumulated(0, carol), 0, "the forfeit takes back what the tokens gained on arrival");
        _later();
        _distribute(token, 0, 2_000_000);
        // Alice (UNIT) and dave (UNIT) share the new 2,000,000 and the 1,000,000 carol forfeited: 3,000,000 over 2 UNIT.
        assertEq(token.accumulated(0, alice), 1_000_000 + 1_000_000 + 1_000_000 + 500_000);
        assertEq(token.accumulated(0, dave), 1_500_000);
        assertEq(token.accumulated(0, bob), 1_000_000);
        uint256 total = token.accumulated(0, alice) + token.accumulated(0, bob) + token.accumulated(0, carol) + token.accumulated(0, dave);
        assertEq(total, 6_000_000, "everything paid in is owed to someone; the forfeited share was reused");
    }

    // ---------------------------------------------------------------- distribute and recordPayout

    function test_onlyTheModuleDistributesAndRecords() public {
        _threeHolders(REWARDS);
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.distribute(0, 1);
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.recordPayout(0, alice, 0);
    }

    function test_unknownStreamsRevert() public {
        _threeHolders(REWARDS);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.distribute(1, 1);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.withdrawable(1, alice);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.accumulated(1, alice);
    }

    function test_aTokenWithoutRewardsHasNoStreams() public {
        token = _market(VOTES);
        assertEq(token.streams(), 0);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.distribute(0, 1);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.withdrawable(0, alice);
    }

    function test_distributeReturnsFalseAndChangesNothingWhenItCannotShare() public {
        token = _market(REWARDS);
        vm.prank(tModule);
        assertFalse(token.distribute(0, 100), "nobody holds anything");
        _give(token, alice, 1e18 - 1);
        _later();
        vm.prank(tModule);
        assertFalse(token.distribute(0, 100), "an eligible supply under one token is not shared");
        _give(token, alice, 1);
        _later();
        vm.prank(tModule);
        assertFalse(token.distribute(0, 0), "a zero amount");
        vm.prank(tModule);
        assertFalse(token.distribute(0, uint256(type(uint128).max) + 1), "above 128 bits");
        vm.prank(tModule);
        assertFalse(token.distribute(0, 2 ** 127), "the reward per token would pass its ceiling");
        assertEq(token.accumulated(0, alice), 0);
        vm.prank(tModule);
        assertTrue(token.distribute(0, 100), "exactly one whole token is enough");
        assertEq(token.accumulated(0, alice), 99, "one token earns the whole amount less the rounding");
    }

    function test_recordPayoutLowersWithdrawableButNotAccumulated() public {
        _threeHolders(REWARDS);
        _distribute(token, 0, 4_000_000);
        vm.expectEmit(true, true, false, true, address(token));
        emit PayoutRecorded(0, carol, 500_000);
        vm.prank(tModule);
        token.recordPayout(0, carol, 500_000);
        assertEq(token.withdrawable(0, carol), 1_500_000);
        assertEq(token.accumulated(0, carol), 2_000_000);
        vm.prank(tModule);
        token.recordPayout(0, carol, 1_500_000);
        assertEq(token.withdrawable(0, carol), 0);
    }

    function test_aPayoutAboveWhatIsWithdrawableIsRefused() public {
        _threeHolders(REWARDS);
        _distribute(token, 0, 4_000_000);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.PayoutTooLarge.selector);
        token.recordPayout(0, alice, 1_000_001);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.PayoutTooLarge.selector);
        token.recordPayout(0, dave, 1);
        vm.prank(tModule);
        token.recordPayout(0, alice, 1_000_000);
    }

    function test_aPayoutAlreadyRecordedStaysAfterTheHolderSellsEverything() public {
        _threeHolders(REWARDS);
        _distribute(token, 0, 4_000_000);
        vm.prank(tModule);
        token.recordPayout(0, alice, 400_000);
        vm.prank(alice);
        token.transfer(bob, UNIT);
        assertEq(token.withdrawable(0, alice), 600_000, "earnings stay with the seller");
    }

    // ---------------------------------------------------------------- escrow stream

    function test_theEscrowStreamIsSeparateFromTheOrdinaryOne() public {
        _threeHolders(REWARDS | ESCROW);
        assertEq(token.streams(), 2);
        _distribute(token, 0, 4_000_000);
        _distribute(token, 1, 8_000_000);
        assertEq(token.accumulated(0, alice), 1_000_000);
        assertEq(token.accumulated(1, alice), 2_000_000);
        assertEq(token.accumulated(1, carol), 4_000_000);
        _later();
        vm.prank(carol);
        token.transfer(dave, UNIT);
        assertEq(token.accumulated(0, carol), 2_000_000, "both streams keep what was earned");
        assertEq(token.accumulated(1, carol), 4_000_000);
        assertEq(token.accumulated(1, dave), 0);
        vm.prank(tModule);
        token.recordPayout(1, carol, 1_000_000);
        assertEq(token.withdrawable(1, carol), 3_000_000);
        assertEq(token.withdrawable(0, carol), 2_000_000, "a payout on one stream leaves the other");
    }
}
