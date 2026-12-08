// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PendingBase} from "./PendingBase.sol";
import {FalseQuote, ToggleWallet} from "./PayActors.sol";

/// @dev Failed Creator Wallet payments: the balance is written only on success. A wallet that refuses native coin or a quote that
///      answers false changes nothing but the wallet's retry time, the amount stays owed in full and claimable, the failed payment is
///      the job's step (the next job moves on to the next wallet), the retry after the cooldown pays it once.
contract ModulePayFailuresTest is PendingBase {
    bytes32 internal constant AUTO_PAY_FAILED = keccak256("AutoPayFailed(address,address,address,uint256)");

    function _failed(Vm.Log[] memory logs) internal view returns (uint256 count, uint256 total) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.marketCore) && logs[i].topics[0] == AUTO_PAY_FAILED) {
                ++count;
                total += abi.decode(logs[i].data, (uint256));
            }
        }
    }

    /// @dev Wallets in order: the toggling wallet `bad` first (half), `wallet1` second (half).
    function _badAndGood(ToggleWallet bad) internal returns (address token, MarketModule m, uint256 income) {
        (address[] memory r, uint16[] memory s) = _two(address(bad), 5_000, wallet1);
        (token, m) = _launchModule("PF", NATIVE, 200, _wallets(10_000, 0, r, s));
        income = m.minPayout() * 10;
        _credit(token, income);
    }

    function test_aFailedPaymentChangesNothingButTheRetryTimeAndTheNextJobPaysTheOtherWallet() public {
        ToggleWallet bad = new ToggleWallet();
        (address token, MarketModule m, uint256 income) = _badAndGood(bad);
        vm.recordLogs();
        assertTrue(_job(token), "the failed payment is the job's step");
        (uint256 count, uint256 attempted) = _failed(vm.getRecordedLogs());
        assertEq(count, 1, "one failure is reported");
        assertEq(attempted, income / 2 - 1, "the failed attempt was for the owed amount less the unit");
        assertEq(m.payoutOwed(address(bad)), income / 2, "the failed wallet is still owed all of it");
        assertEq(address(bad).balance, 0);
        assertEq(wallet1.balance, 0, "the other wallet is not paid in the same job");
        assertEq(m.payoutRetryAfter(address(bad)), vm.getBlockTimestamp() + 1 hours);
        assertEq(address(m).balance, income, "nothing left the module");
        _assertQuoteExact(m);
        assertTrue(m.hasReadyWork(), "the other wallet is still due");

        assertTrue(_job(token), "the next job moves on to the other wallet");
        assertEq(wallet1.balance, income / 2 - 1, "the other wallet was paid less its unit");
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(_reserves(m).payout, income / 2 + 1);
        assertEq(address(m).balance, income / 2 + 1, "nothing left the module for the failed wallet");
        _assertQuoteExact(m);
        assertFalse(m.hasReadyWork(), "the failed wallet waits out its cooldown, so nothing is ready");
    }

    function test_theStuckAmountIsClaimableInFullToAnyAddress() public {
        ToggleWallet bad = new ToggleWallet();
        (address token, MarketModule m, uint256 income) = _badAndGood(bad);
        _jobsUntilIdle(token, 5);
        uint256 q = bad.claim(m, wallet3);
        assertEq(q, income / 2, "the claim pays everything owed, the unit included");
        assertEq(wallet3.balance, income / 2);
        assertEq(m.payoutOwed(address(bad)), 0);
        assertEq(_reserves(m).payout, 1, "only the other wallet's unit is left");
        _assertQuoteExact(m);
    }

    function test_theRetryAfterTheCooldownPaysTheWholeOwedAmountOnceMoreIncomeIncluded() public {
        ToggleWallet bad = new ToggleWallet();
        (address token, MarketModule m, uint256 income) = _badAndGood(bad);
        _job(token);
        bad.setAccepting(true);
        // More income arrives during the cooldown and is added to what the wallet is owed.
        _credit(token, income);
        _skip(30 minutes);
        _job(token);
        assertEq(address(bad).balance, 0, "still inside the hour: not retried");
        assertEq(m.payoutOwed(address(bad)), income, "the wallet is owed both shares");
        _skip(31 minutes);
        assertTrue(m.hasReadyWork(), "due again after the cooldown");
        _jobsUntilIdle(token, 5);
        assertEq(address(bad).balance, income - 1, "paid once, less the unit");
        assertEq(m.payoutOwed(address(bad)), 1);
        assertEq(
            wallet1.balance + address(bad).balance + m.payoutOwed(address(bad)) + m.payoutOwed(wallet1),
            2 * income,
            "nothing lost, nothing twice"
        );
        assertEq(_reserves(m).payout, 2);
        _assertQuoteExact(m);
        assertFalse(d.hook.moduleBusy(token));
    }

    function test_aWalletThatFailsAgainAfterTheRetryWaitsAnotherHourAndKeepsItsBalance() public {
        ToggleWallet bad = new ToggleWallet();
        (address token, MarketModule m, uint256 income) = _badAndGood(bad);
        _job(token); // the bad wallet fails
        _job(token); // the other wallet is paid
        assertEq(wallet1.balance, income / 2 - 1);
        _skip(1 hours + 1);
        vm.recordLogs();
        assertTrue(_job(token), "the cooldown is over, so the bad wallet is tried again");
        (uint256 count,) = _failed(vm.getRecordedLogs());
        assertEq(count, 1, "the second attempt fails and is reported again");
        assertEq(m.payoutOwed(address(bad)), income / 2);
        assertEq(m.payoutRetryAfter(address(bad)), vm.getBlockTimestamp() + 1 hours);
        _assertQuoteExact(m);
    }

    function test_threeWalletsOneFailingTheOthersAreExactAndTheBooksBalance() public {
        ToggleWallet bad = new ToggleWallet();
        address[] memory r = new address[](3);
        uint16[] memory s = new uint16[](3);
        (r[0], r[1], r[2]) = (wallet1, address(bad), wallet2);
        (s[0], s[1], s[2]) = (5_000, 3_000, 2_000);
        (address token, MarketModule m) = _launchModule("PF3", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 income = m.minPayout() * 10;
        _credit(token, income);
        _jobsUntilIdle(token, 5);
        assertEq(wallet1.balance, income / 2 - 1);
        assertEq(wallet2.balance, income / 5 - 1);
        assertEq(m.payoutOwed(address(bad)), income * 3 / 10);
        assertEq(wallet1.balance + wallet2.balance + m.payoutOwed(wallet1) + m.payoutOwed(wallet2) + m.payoutOwed(address(bad)), income);
        _assertQuoteExact(m);
    }

    // ---------------------------------------------------------------- a quote that answers false

    function _falseQuoteMarket() internal returns (FalseQuote fq, address token, MarketModule m, uint256 income) {
        fq = new FalseQuote();
        (address[] memory r, uint16[] memory s) = _two(wallet2, 5_000, wallet1);
        vm.prank(creator);
        (token,) = d.factory.launch(_token("PFQ"), _cfgFor(address(fq), 5_000 ether, 200, abi.encode(_wallets(10_000, 0, r, s))));
        _pastLaunchLimits();
        m = _module(token);
        income = m.minPayout() * 10;
        _credit(token, income);
        fq.setRefusing(true);
    }

    function test_aQuoteThatReturnsFalseLeavesEveryBalanceAndReserveUnchanged() public {
        (FalseQuote fq, address token, MarketModule m, uint256 income) = _falseQuoteMarket();
        vm.recordLogs();
        _jobsUntilIdle(token, 4);
        (uint256 count, uint256 attempted) = _failed(vm.getRecordedLogs());
        assertEq(count, 2, "both wallets failed once, one per job");
        assertEq(attempted, income - 2);
        assertEq(m.payoutOwed(wallet1), income / 2);
        assertEq(m.payoutOwed(wallet2), income / 2);
        assertEq(_reserves(m).payout, income);
        assertEq(fq.balanceOf(address(m)), income);
        // A claim whose transfer is refused reverts and changes nothing.
        vm.prank(wallet1);
        vm.expectRevert(MarketModule.TransferFailed.selector);
        m.claimAll(wallet1);
        assertEq(m.payoutOwed(wallet1), income / 2);
        assertEq(_reserves(m).payout, income);
        assertEq(fq.balanceOf(wallet1), 0);
    }

    function test_afterTheQuoteWorksAgainTheRetryAndTheClaimPayEverythingOnce() public {
        (FalseQuote fq, address token, MarketModule m, uint256 income) = _falseQuoteMarket();
        _jobsUntilIdle(token, 4);
        fq.setRefusing(false);
        _skip(1 hours + 1);
        _jobsUntilIdle(token, 4);
        assertEq(fq.balanceOf(wallet1), income / 2 - 1);
        assertEq(fq.balanceOf(wallet2), income / 2 - 1);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(m.payoutOwed(wallet2), 1);
        vm.prank(wallet1);
        m.claimAll(wallet1);
        vm.prank(wallet2);
        m.claimAll(wallet2);
        assertEq(fq.balanceOf(wallet1) + fq.balanceOf(wallet2), income, "everything credited was paid exactly once");
        assertEq(fq.balanceOf(address(m)), 0);
        assertEq(_reserves(m).payout, 0);
    }
}
