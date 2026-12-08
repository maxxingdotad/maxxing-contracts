// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Vm} from "forge-std/Vm.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev The platform fee through the ledger: the split between the treasury and up to three referral levels at the configured
///      shares, claims, and the owner's setters with their bounds.
contract LedgerSplitTest is SwapBase {
    address internal token;
    address internal trader;
    address internal r1;
    address internal r2;
    address internal r3;
    // Small enough that no beneficiary reaches the payout minimum, so credits stay where they were put.
    uint256 internal constant AMOUNT = 0.4999 ether;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 0, "LEDGER");
        (trader, r1, r2, r3) = (makeAddr("trader"), makeAddr("level 1"), makeAddr("level 2"), makeAddr("level 3"));
        vm.deal(trader, 100 ether);
    }

    function _bindChain(uint256 levels) internal {
        address[4] memory chain = [trader, r1, r2, r3];
        for (uint256 i; i < levels; ++i) {
            vm.prank(chain[i]);
            d.referrals.bind(chain[i + 1]);
        }
    }

    function _owed(address who) internal view returns (uint256) {
        return d.ledger.quoteOwed(address(0), who);
    }

    /// @dev One router buy by `trader` of `amount`; returns the platform fee the Buy event reports.
    function _tradeAndPlatformFee(uint256 amount) internal returns (uint256 platform) {
        vm.recordLogs();
        vm.prank(trader);
        d.router.buyExactInput{value: amount}(token, amount, 1, trader, vm.getBlockTimestamp(), address(0));
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
        assertEq(e.projectFee, 0);
        return e.platformFee;
    }

    /// @dev What each level should get of a platform fee at the default split (50% to referrers: 60 / 25 / rest).
    function _shares(uint256 platform) internal pure returns (uint256 a1, uint256 a2, uint256 a3) {
        uint256 pool = platform * 5_000 / BPS;
        a1 = pool * 6_000 / BPS;
        a2 = pool * 2_500 / BPS;
        a3 = pool - a1 - a2;
    }

    function test_noReferrerSendsTheWholePlatformFeeToTheTreasury() public {
        address treasury_ = d.ledger.treasury();
        uint256 before = _owed(treasury_);
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        assertEq(platform, _feeWithin(AMOUNT, 10), "platform fee on a 0% creator-fee market is ceil(A * 0.1%)");
        assertEq(_owed(treasury_) - before, platform);
        assertEq(_owed(r1), 0);
    }

    function test_oneReferrerGetsLevelOneAndTheTreasuryKeepsTheRest() public {
        _bindChain(1);
        address treasury_ = d.ledger.treasury();
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        (uint256 a1,,) = _shares(platform);
        assertEq(_owed(r1), a1, "level 1 gets 60% of the half");
        assertEq(_owed(r2), 0);
        assertEq(_owed(treasury_), platform - a1, "the missing levels' shares stay with the treasury");
    }

    function test_twoReferrersGetLevelsOneAndTwo() public {
        _bindChain(2);
        address treasury_ = d.ledger.treasury();
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        (uint256 a1, uint256 a2,) = _shares(platform);
        assertEq(_owed(r1), a1);
        assertEq(_owed(r2), a2);
        assertEq(_owed(r3), 0);
        assertEq(_owed(treasury_), platform - a1 - a2, "level 3's share stays with the treasury");
    }

    function test_threeReferrersShareHalfTheFeeAndLevelThreeTakesTheRemainder() public {
        _bindChain(3);
        address treasury_ = d.ledger.treasury();
        Vm.Log[] memory logs = _tradeLogs(AMOUNT);
        TradeEvent memory e = _lastTradeEvent(logs);
        (uint256 a1, uint256 a2, uint256 a3) = _shares(e.platformFee);
        assertEq(_owed(r1), a1);
        assertEq(_owed(r2), a2);
        assertEq(_owed(r3), a3);
        assertEq(a1 + a2 + a3, e.platformFee * 5_000 / BPS, "the three shares add up to the referral pool");
        assertEq(_owed(treasury_), e.platformFee - e.platformFee * 5_000 / BPS, "the treasury keeps the other half");
        _assertCreditedEvent(logs, a1, a2, a3);
    }

    function _tradeLogs(uint256 amount) internal returns (Vm.Log[] memory) {
        vm.recordLogs();
        vm.prank(trader);
        d.router.buyExactInput{value: amount}(token, amount, 1, trader, vm.getBlockTimestamp(), address(0));
        return vm.getRecordedLogs();
    }

    function _assertCreditedEvent(Vm.Log[] memory logs, uint256 a1, uint256 a2, uint256 a3) internal view {
        bytes32 topic = FeeLedger.ReferralsCredited.selector;
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.ledger) || logs[i].topics[0] != topic) continue;
            found = true;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
            assertEq(address(uint160(uint256(logs[i].topics[2]))), trader);
            assertEq(address(uint160(uint256(logs[i].topics[3]))), r1);
            (address l2, address l3, address quote, uint256 x1, uint256 x2, uint256 x3) =
                abi.decode(logs[i].data, (address, address, address, uint256, uint256, uint256));
            assertEq(l2, r2);
            assertEq(l3, r3);
            assertEq(quote, address(0));
            assertEq(x1, a1);
            assertEq(x2, a2);
            assertEq(x3, a3);
        }
        assertTrue(found, "ReferralsCredited emitted");
    }

    function test_creditsAcrossSeveralTradesAddUpExactly() public {
        _bindChain(3);
        uint256 sum1;
        uint256 sum2;
        uint256 sum3;
        uint256 total;
        for (uint256 i; i < 3; ++i) {
            uint256 platform = _tradeAndPlatformFee(AMOUNT / (i + 1) + i);
            (uint256 a1, uint256 a2, uint256 a3) = _shares(platform);
            (sum1, sum2, sum3, total) = (sum1 + a1, sum2 + a2, sum3 + a3, total + platform);
            _next();
        }
        assertEq(_owed(r1), sum1);
        assertEq(_owed(r2), sum2);
        assertEq(_owed(r3), sum3);
        assertEq(_owed(d.ledger.treasury()), total - sum1 - sum2 - sum3);
    }

    function test_theHookHoldsAtLeastWhatTheLedgerOwes() public {
        _bindChain(3);
        _tradeAndPlatformFee(AMOUNT);
        uint256 owed = _owed(d.ledger.treasury()) + _owed(r1) + _owed(r2) + _owed(r3) + d.ledger.projectOwed(token);
        assertGe(manager.balanceOf(address(d.hook), 0), owed, "the hook's claims cover every credit");
    }

    // ---------------------------------------------------------------- owner setters

    function test_newSplitAppliesToLaterTradesOnly() public {
        _bindChain(3);
        uint256 first = _tradeAndPlatformFee(AMOUNT);
        (uint256 old1,,) = _shares(first);
        vm.expectEmit(false, false, false, true, address(d.ledger));
        emit FeeLedger.ReferralSplitSet(2_000, 5_000, 3_000);
        vm.prank(owner);
        d.ledger.setReferralSplit(2_000, 5_000, 3_000);
        assertEq(d.ledger.referralShareBps(), 2_000);
        assertEq(d.ledger.level1Bps(), 5_000);
        assertEq(d.ledger.level2Bps(), 3_000);
        _next();
        uint256 second = _tradeAndPlatformFee(AMOUNT);
        uint256 pool = second * 2_000 / BPS;
        uint256 a1 = pool * 5_000 / BPS;
        uint256 a2 = pool * 3_000 / BPS;
        assertEq(_owed(r1), old1 + a1);
        assertEq(_owed(r2) - _sharesTwo(first), a2);
        assertEq(_owed(r3) - _sharesThree(first), pool - a1 - a2);
    }

    function _sharesTwo(uint256 platform) internal pure returns (uint256 a2) {
        (, a2,) = _shares(platform);
    }

    function _sharesThree(uint256 platform) internal pure returns (uint256 a3) {
        (,, a3) = _shares(platform);
    }

    function test_zeroReferralShareSendsEverythingToTheTreasury() public {
        _bindChain(3);
        vm.prank(owner);
        d.ledger.setReferralSplit(0, 6_000, 2_500);
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(r1), 0);
        assertEq(_owed(d.ledger.treasury()), platform);
    }

    function test_referralSplitBounds() public {
        vm.startPrank(owner);
        // Accepted edges.
        d.ledger.setReferralSplit(5_000, 1, 0);
        d.ledger.setReferralSplit(5_000, 10_000, 0);
        d.ledger.setReferralSplit(0, 5_000, 5_000);
        d.ledger.setReferralSplit(5_000, 6_000, 4_000);
        // Refused: share above the cap, no level 1, levels 1 and 2 above 100%.
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.setReferralSplit(5_001, 6_000, 2_500);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.setReferralSplit(5_000, 0, 2_500);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.setReferralSplit(5_000, 6_000, 4_001);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.setReferralSplit(5_000, 10_001, 0);
        vm.stopPrank();
        assertEq(d.ledger.MAX_REFERRAL_SHARE_BPS(), 5_000);
    }

    function test_onlyTheOwnerSetsTheSplitAndTheTreasury() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.ledger.setReferralSplit(1_000, 5_000, 2_500);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.ledger.setTreasury(alice);
        vm.stopPrank();
    }

    function test_newTreasuryReceivesLaterFeesAndTheOldKeepsWhatItWasOwed() public {
        address oldTreasury = d.ledger.treasury();
        uint256 first = _tradeAndPlatformFee(AMOUNT);
        address fresh = makeAddr("new treasury");
        vm.expectEmit(true, false, false, true, address(d.ledger));
        emit FeeLedger.TreasurySet(fresh);
        vm.prank(owner);
        d.ledger.setTreasury(fresh);
        assertEq(d.ledger.treasury(), fresh);
        _next();
        uint256 second = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(oldTreasury), first, "what the old treasury was owed stays with it");
        assertEq(_owed(fresh), second);
    }

    function test_treasuryCannotBeZero() public {
        vm.prank(owner);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.setTreasury(address(0));
    }

    // ---------------------------------------------------------------- claims

    function test_aBeneficiaryClaimsItsWholeBalanceToAnyAddress() public {
        _bindChain(1);
        _tradeAndPlatformFee(AMOUNT);
        uint256 owed = _owed(r1);
        assertGt(owed, 0);
        address to = makeAddr("claim target");
        vm.expectEmit(true, true, true, true, address(d.ledger));
        emit FeeLedger.QuoteClaimed(address(0), r1, to, owed);
        vm.prank(r1);
        assertEq(d.ledger.claimQuote(address(0), to), owed);
        assertEq(to.balance, owed);
        assertEq(_owed(r1), 0);
        vm.prank(r1);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), to);
    }

    function test_claimRefusesAZeroReceiverAndNothingOwed() public {
        vm.prank(r1);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.claimQuote(address(0), address(0));
        vm.prank(r1);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), r1);
    }

    function test_claimQuotesPaysEachQuoteOnceAndSkipsEmptyOnes() public {
        _bindChain(1);
        _tradeAndPlatformFee(AMOUNT);
        uint256 owed = _owed(r1);
        address[] memory quotes = new address[](3);
        quotes[0] = address(quote18);
        quotes[1] = address(0);
        quotes[2] = address(0);
        address to = makeAddr("claim target");
        vm.prank(r1);
        uint256[] memory amounts = d.ledger.claimQuotes(quotes, to);
        assertEq(amounts[0], 0);
        assertEq(amounts[1], owed);
        assertEq(amounts[2], 0, "a repeated quote is paid once");
        assertEq(to.balance, owed);
    }

    function test_claimQuotesRefusesEmptyListsZeroReceiversAndNothingOwed() public {
        address[] memory none = new address[](0);
        address[] memory one = new address[](1);
        vm.startPrank(r1);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.claimQuotes(none, r1);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.claimQuotes(one, address(0));
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuotes(one, r1);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- hook-only entry points

    function test_ledgerEntryPointsAreForTheHookOnly() public {
        vm.startPrank(alice);
        vm.expectRevert(FeeLedger.NotHook.selector);
        d.ledger.record(token, address(0), alice, bob, 1, 1, 1);
        vm.expectRevert(FeeLedger.NotHook.selector);
        d.ledger.payModule(token, address(0), alice, 1);
        vm.stopPrank();
    }

    function test_ledgerTakesNoNativeCoinAtAll() public {
        // There is no `receive`: the claim-only ledger is never paid into.
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(d.ledger).call{value: 1}("");
        assertFalse(ok);
        assertEq(address(d.ledger).balance, 0);
    }

    function test_theRemovedPayoutQueueIsGone() public {
        for (uint256 i; i < 6; ++i) {
            string[6] memory sigs = ["payNext(address)", "payStep(address,address,uint256)", "requeue(address,address)", "PAY_GAS()", "PAY_COOLDOWN()", "credits(address,address)"];
            (bool ok,) = address(d.ledger).call(abi.encodeWithSignature(sigs[i]));
            assertFalse(ok, sigs[i]);
        }
    }

    function test_flushWithNothingOwedAndViews() public {
        assertEq(d.ledger.flushProjectFees(token), 0);
        assertEq(d.ledger.hook(), address(d.hook));
        assertEq(address(d.ledger.referrals()), address(d.referrals));
        assertFalse(d.ledger.overdue(token, address(0), 1));
        assertTrue(d.ledger.hasWork(token, address(0), 0), "a zero threshold counts as reached");
        assertFalse(d.ledger.hasWork(token, address(0), 1));
    }
}
