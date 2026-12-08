// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev The claim-only FeeLedger end to end: platform fees (treasury) and referrer shares accrue per quote and per beneficiary
///      on buys and sells alike, nothing is paid inside a trade, and `claimQuote` / `claimQuotes` pay whole balances in the native
///      coin and in ERC-20 quotes. Referrals are bound on chain, three levels deep, and claimable at any time.
contract ClaimOnlyLedgerTest is SwapBase {
    address internal trader;
    address internal r1;
    address internal r2;
    address internal r3;
    address internal r4;
    address internal nativeMarket;
    address internal erc20Market;

    function setUp() public override {
        super.setUp();
        trader = alice;
        (r1, r2, r3, r4) = (makeAddr("level 1"), makeAddr("level 2"), makeAddr("level 3"), makeAddr("level 4"));
        nativeMarket = _marketOf(QuoteKind.Native, 0, "CLAIMN");
        erc20Market = _marketOf(QuoteKind.Dec18, 0, "CLAIME");
    }

    function _bindChain(uint256 levels) internal {
        address[5] memory chain = [trader, r1, r2, r3, r4];
        for (uint256 i; i < levels; ++i) {
            vm.prank(chain[i]);
            d.referrals.bind(chain[i + 1]);
        }
    }

    function _owed(address quote, address who) internal view returns (uint256) {
        return d.ledger.quoteOwed(quote, who);
    }

    function _shares(uint256 platform) internal pure returns (uint256 a1, uint256 a2, uint256 a3) {
        uint256 pool = platform * 5_000 / BPS;
        a1 = pool * 6_000 / BPS;
        a2 = pool * 2_500 / BPS;
        a3 = pool - a1 - a2;
    }

    /// @dev A router buy by the trader. Returns the platform fee of the trade.
    function _tradeBuy(address market, uint256 amount) internal returns (uint256 platform) {
        vm.recordLogs();
        _buy(market, trader, amount);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
        assertTrue(e.found && e.isBuy);
        return e.platformFee;
    }

    /// @dev A router sell by the trader. Returns the platform fee of the trade.
    function _tradeSell(address market, uint256 tokens) internal returns (uint256 platform) {
        vm.recordLogs();
        _sell(market, trader, tokens);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
        assertTrue(e.found && !e.isBuy);
        return e.platformFee;
    }

    // ---------------------------------------------------------------- accrual

    function test_aBuyAccruesTheTreasuryAndReferrersAndPaysNobody() public {
        _bindChain(3);
        uint256 treasuryBalance = treasury.balance;
        uint256 r1Balance = r1.balance;
        uint256 platform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        (uint256 a1, uint256 a2, uint256 a3) = _shares(platform);
        assertEq(_owed(address(0), r1), a1);
        assertEq(_owed(address(0), r2), a2);
        assertEq(_owed(address(0), r3), a3);
        assertEq(_owed(address(0), treasury), platform - a1 - a2 - a3);
        assertEq(treasury.balance, treasuryBalance, "the treasury was not paid in the trade");
        assertEq(r1.balance, r1Balance, "nor the referrer");
        assertEq(address(d.ledger).balance, 0, "the ledger holds no funds; the hook holds claims");
    }

    function test_aSellCreditsReferralsExactlyLikeABuy() public {
        _bindChain(3);
        uint256 buyPlatform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        (uint256 b1,,) = _shares(buyPlatform);
        uint256 r1After = _owed(address(0), r1);
        uint256 r2After = _owed(address(0), r2);
        uint256 r3After = _owed(address(0), r3);
        uint256 treasuryAfter = _owed(address(0), treasury);
        assertEq(r1After, b1);
        _next();
        uint256 sellPlatform = _tradeSell(nativeMarket, ERC20(nativeMarket).balanceOf(trader) / 2);
        assertGt(sellPlatform, 0);
        (uint256 s1, uint256 s2, uint256 s3) = _shares(sellPlatform);
        assertEq(_owed(address(0), r1) - r1After, s1, "level 1 earns on a sell");
        assertEq(_owed(address(0), r2) - r2After, s2, "level 2 earns on a sell");
        assertEq(_owed(address(0), r3) - r3After, s3, "level 3 earns on a sell");
        assertEq(_owed(address(0), treasury) - treasuryAfter, sellPlatform - s1 - s2 - s3, "the treasury keeps the rest");
    }

    function test_referralsReachThreeLevelsAndNoFurther() public {
        _bindChain(4);
        (address l1, address l2, address l3) = d.referrals.resolveLevels(trader, address(0));
        assertEq(l1, r1);
        assertEq(l2, r2);
        assertEq(l3, r3);
        uint256 platform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        assertEq(_owed(address(0), r4), 0, "a fourth level earns nothing");
        (uint256 a1, uint256 a2, uint256 a3) = _shares(platform);
        assertEq(_owed(address(0), r1) + _owed(address(0), r2) + _owed(address(0), r3), a1 + a2 + a3);
    }

    function test_accrualIsPerQuoteAndPerBeneficiary() public {
        _bindChain(1);
        uint256 nativePlatform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        _next();
        uint256 erc20Platform = _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        (uint256 n1,,) = _shares(nativePlatform);
        (uint256 e1,,) = _shares(erc20Platform);
        assertEq(_owed(address(0), r1), n1, "native balance");
        assertEq(_owed(address(quote18), r1), e1, "ERC-20 balance");
        assertEq(_owed(address(0), treasury), nativePlatform - n1);
        assertEq(_owed(address(quote18), treasury), erc20Platform - e1);
        assertEq(_owed(address(quote6), r1), 0, "no balance in a quote nobody traded");
        assertEq(d.ledger.nativeOwed(r1), n1, "the native view agrees");
        assertEq(quote18.balanceOf(address(d.ledger)), 0, "the ledger holds no tokens");
    }

    function test_theHooksClaimsCoverEverythingTheLedgerOwes() public {
        _bindChain(3);
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 owed = _owed(address(quote18), treasury) + _owed(address(quote18), r1) + _owed(address(quote18), r2)
            + _owed(address(quote18), r3);
        assertGe(manager.balanceOf(address(d.hook), uint256(uint160(address(quote18)))), owed);
    }

    // ---------------------------------------------------------------- claims

    function test_claimQuotePaysTheWholeErc20BalanceAtAnyTimeLater() public {
        _bindChain(1);
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 owed = _owed(address(quote18), r1);
        assertGt(owed, 0);
        // Later trades and a long wait change nothing about the right to claim.
        for (uint256 i; i < 3; ++i) {
            _next();
            _tradeSell(erc20Market, ERC20(erc20Market).balanceOf(trader) / 4);
        }
        _skip(30 days);
        uint256 owedNow = _owed(address(quote18), r1);
        assertGt(owedNow, owed, "the balance grew with later sells");
        address to = makeAddr("erc20 target");
        vm.expectEmit(true, true, true, true, address(d.ledger));
        emit FeeLedger.QuoteClaimed(address(quote18), r1, to, owedNow);
        vm.prank(r1);
        assertEq(d.ledger.claimQuote(address(quote18), to), owedNow);
        assertEq(quote18.balanceOf(to), owedNow, "the whole balance, no minimum");
        assertEq(_owed(address(quote18), r1), 0);
    }

    function test_aTinyBalanceIsClaimableToo() public {
        _bindChain(1);
        _tradeBuy(nativeMarket, 1_000);
        uint256 owed = _owed(address(0), treasury);
        assertGt(owed, 0);
        assertLt(owed, 100, "far below any payout minimum");
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), owed);
    }

    function test_claimQuotesPaysNativeAndErc20InOneCallAndSkipsRepeatsAndEmptyOnes() public {
        _bindChain(1);
        _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        _next();
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 nativeOwed = _owed(address(0), r1);
        uint256 erc20Owed = _owed(address(quote18), r1);
        address[] memory quotes = new address[](5);
        quotes[0] = address(quote18);
        quotes[1] = address(quote6); // nothing owed
        quotes[2] = address(0);
        quotes[3] = address(quote18); // a repeat
        quotes[4] = address(0); // a repeat
        address to = makeAddr("multi target");
        vm.prank(r1);
        uint256[] memory amounts = d.ledger.claimQuotes(quotes, to);
        assertEq(amounts[0], erc20Owed);
        assertEq(amounts[1], 0);
        assertEq(amounts[2], nativeOwed);
        assertEq(amounts[3], 0, "a repeated quote is paid once");
        assertEq(amounts[4], 0);
        assertEq(quote18.balanceOf(to), erc20Owed);
        assertEq(to.balance, nativeOwed);
        assertEq(_owed(address(0), r1), 0);
        assertEq(_owed(address(quote18), r1), 0);
    }

    function test_claimQuotesRevertsWhenNothingIsOwedInAnyOfThem() public {
        address[] memory quotes = new address[](2);
        quotes[0] = address(quote18);
        quotes[1] = address(0);
        vm.prank(r1);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuotes(quotes, r1);
    }

    function test_claimQuoteRevertsOnAZeroReceiverAndOnNothingOwedAndAfterAClaim() public {
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        vm.startPrank(treasury);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.claimQuote(address(quote18), address(0));
        d.ledger.claimQuote(address(quote18), treasury);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(quote18), treasury);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), treasury);
        vm.stopPrank();
    }

    function test_aBeneficiaryClaimsOnlyItsOwnBalance() public {
        _bindChain(1);
        _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        uint256 r1Owed = _owed(address(0), r1);
        uint256 treasuryOwed = _owed(address(0), treasury);
        vm.prank(bob);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), bob);
        vm.prank(r1);
        d.ledger.claimQuote(address(0), r1);
        assertEq(_owed(address(0), treasury), treasuryOwed, "the treasury's balance is untouched");
        assertEq(r1.balance, r1Owed);
    }

    function test_theTreasuryAChangeMovesLaterFeesAndTheOldBalanceStaysClaimable() public {
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 oldOwed = _owed(address(quote18), treasury);
        address fresh = makeAddr("fresh treasury");
        vm.prank(owner);
        d.ledger.setTreasury(fresh);
        _next();
        uint256 platform = _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        assertEq(_owed(address(quote18), fresh), platform);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(quote18), treasury), oldOwed);
        assertEq(quote18.balanceOf(treasury), oldOwed);
    }

    // ---------------------------------------------------------------- the market's pending creator fees

    function test_hasWorkAndOverdueReadTheMarketsPendingCreatorFees() public {
        address withFee = _marketOf(QuoteKind.Native, 200, "CLAIMPF");
        assertFalse(d.ledger.hasWork(withFee, address(0), 1));
        assertFalse(d.ledger.overdue(withFee, address(0), 1));
        uint256 threshold = _jobThreshold(withFee);
        // A small trade: the creator fee accrues, below the threshold, and no job runs.
        _buy(withFee, alice, _unitOf(QuoteKind.Native) * 5);
        uint256 pending = d.ledger.projectOwed(withFee);
        assertGt(pending, 0);
        assertLt(pending, threshold);
        assertTrue(d.ledger.hasWork(withFee, address(0), pending));
        assertFalse(d.ledger.hasWork(withFee, address(0), pending + 1));
        assertTrue(d.ledger.overdue(withFee, address(0), pending));
        assertFalse(d.ledger.overdue(withFee, address(0), pending + 1));
        assertTrue(d.ledger.hasWork(withFee, address(0), 0), "a zero threshold counts as reached");
    }

    function test_recordReportsWorkWaitingOnlyAtANonZeroThreshold() public {
        address hook = address(d.hook);
        vm.startPrank(hook);
        assertFalse(d.ledger.record(nativeMarket, address(0), address(0), address(0), 0, 5, 0), "a zero threshold never says waiting");
        assertFalse(d.ledger.record(nativeMarket, address(0), address(0), address(0), 0, 4, 10));
        assertTrue(d.ledger.record(nativeMarket, address(0), address(0), address(0), 0, 1, 10), "5 + 4 + 1 reaches the threshold");
        vm.stopPrank();
        assertEq(d.ledger.projectOwed(nativeMarket), 10);
    }
}
