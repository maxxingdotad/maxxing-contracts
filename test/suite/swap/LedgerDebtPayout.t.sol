// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {MaxxingBase} from "../MaxxingBase.sol";
import {DebtHookQuote, DebtReceiver} from "./DebtActors.sol";

/// @dev A claim from the fee ledger runs inside a pool manager unlock. A quote token that calls its receiver on transfer lets the
///      receiver open a debt there, which the pool manager refuses when the unlock ends. Nothing is paid inside a trade any more,
///      so such a receiver can only hurt its own claim: that claim reverts whole and the balance stays owed; claiming to another
///      address works.
contract LedgerDebtPayoutTest is MaxxingBase {
    uint256 internal constant VOLUME = 3_000 ether;

    DebtHookQuote internal hq;
    DebtReceiver internal receiver;
    address internal token;
    address internal trader = makeAddr("trader");

    function setUp() public override {
        super.setUp();
        hq = new DebtHookQuote();
        receiver = new DebtReceiver(manager, address(hq));
        hq.setHooked(address(receiver), true);
        hq.mint(trader, 1e30);
        hq.mint(bob, 1e30);
        token = _launch(creator, "DEBT", _cfgFor(address(hq), 5_000 ether, 0, ""));
        _pastLaunchLimits();
        vm.prank(trader);
        d.referrals.bind(address(receiver));
    }

    function _trade(address who) internal returns (uint256 got) {
        got = _buy(token, who, VOLUME);
        _next();
    }

    function _owedByReceiver() internal view returns (uint256) {
        return d.ledger.quoteOwed(address(hq), address(receiver));
    }

    function test_aTradeNeverCallsTheReceiverAndTheBalanceAccrues() public {
        receiver.setArmed(true);
        for (uint256 i; i < 3; ++i) {
            assertGt(_trade(trader), 0, "the trade went through");
        }
        assertGt(_owedByReceiver(), 0, "the referral share accrued");
        assertEq(hq.balanceOf(address(receiver)), 0, "nothing was paid");
        assertEq(receiver.received(), 0, "the receiver was never called inside a trade");
        assertEq(receiver.debts(), 0);
    }

    function test_aClaimToAReceiverThatOpensADebtRevertsAndKeepsTheBalance() public {
        receiver.setArmed(true);
        _trade(trader);
        uint256 owed = _owedByReceiver();
        assertGt(owed, 0);
        address[] memory quotes = new address[](1);
        quotes[0] = address(hq);
        vm.expectRevert();
        receiver.claimQuotes(d.ledger, quotes, address(receiver));
        assertEq(_owedByReceiver(), owed, "the whole balance stays owed");
        assertEq(hq.balanceOf(address(receiver)), 0, "nothing was paid");
        assertEq(receiver.debts(), 0, "the debt the callback opened was undone with the claim");
        assertTrue(receiver.armed(), "so was its change of state");
    }

    function test_claimQuotesPaysTheBalanceOfAReceiverToAnotherAddress() public {
        receiver.setArmed(true);
        _trade(trader);
        _trade(trader);
        uint256 owed = _owedByReceiver();
        address to = makeAddr("claim target");
        address[] memory quotes = new address[](2);
        (quotes[0], quotes[1]) = (address(hq), address(0));
        uint256[] memory amounts = receiver.claimQuotes(d.ledger, quotes, to);
        assertEq(amounts.length, 2);
        assertEq(amounts[0], owed, "the whole balance");
        assertEq(amounts[1], 0, "nothing owed in the native coin");
        assertEq(hq.balanceOf(to), owed);
        assertEq(_owedByReceiver(), 0);
        assertEq(receiver.debts(), 0, "the claim went to another address, so the receiver was not called");
    }

    function test_aReceiverThatNeverOpensADebtIsPaidToItselfWhenItClaims() public {
        _trade(trader);
        uint256 owed = _owedByReceiver();
        address[] memory quotes = new address[](1);
        quotes[0] = address(hq);
        uint256[] memory amounts = receiver.claimQuotes(d.ledger, quotes, address(receiver));
        assertEq(amounts[0], owed);
        assertEq(hq.balanceOf(address(receiver)), owed);
        assertEq(receiver.received(), 1, "called back once, opened nothing");
        assertEq(_owedByReceiver(), 0);
    }

    function test_otherBeneficiariesClaimWhileTheReceiverIsRefused() public {
        receiver.setArmed(true);
        _trade(trader);
        for (uint256 i; i < 3; ++i) {
            _trade(bob);
        }
        uint256 treasuryOwed = d.ledger.quoteOwed(address(hq), treasury);
        assertGt(treasuryOwed, 0);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(hq), treasury), treasuryOwed);
        assertEq(hq.balanceOf(treasury), treasuryOwed);
        assertEq(hq.balanceOf(address(receiver)), 0);
    }

    function test_claimQuotesRefusesWhenNothingIsOwed() public {
        address to = makeAddr("claim target");
        address[] memory quotes = new address[](1);
        quotes[0] = address(hq);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        receiver.claimQuotes(d.ledger, quotes, to);
    }

    function test_theHookIsTheOnlyCallerOfRecord() public {
        vm.expectRevert(FeeLedger.NotHook.selector);
        d.ledger.record(token, address(hq), address(0), address(0), 1, 0, 1);
    }

    function test_theHookIsTheOnlyCallerOfPayModule() public {
        vm.expectRevert(FeeLedger.NotHook.selector);
        d.ledger.payModule(token, address(hq), address(0), 1);
    }
}
