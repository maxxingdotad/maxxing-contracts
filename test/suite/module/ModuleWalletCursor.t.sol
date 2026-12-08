// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PendingBase} from "./PendingBase.sol";
import {ToggleWallet} from "./PayActors.sol";

/// @dev The Creator Wallet lane pays one wallet per job, in rotation from `_walletCursor`. A payment that fails counts as the job's
///      step: the wallet gets a cooldown of one hour and the cursor moves on. A wallet is paid only while owed strictly more than the
///      payout minimum, and gets `owed - 1` (one unit stays owed). Every number below is exact.
contract ModuleWalletCursorTest is PendingBase {
    bytes32 internal constant PAYOUT_PAID = keccak256("PayoutPaid(address,address,address,uint256)");
    bytes32 internal constant AUTO_PAY_FAILED = keccak256("AutoPayFailed(address,address,address,uint256)");

    /// @dev One `PayoutPaid` or `AutoPayFailed` event of the market core.
    struct Entry {
        address account;
        address to;
        uint256 amount;
    }

    function _five() internal returns (address[] memory r, uint16[] memory s) {
        r = new address[](5);
        s = new uint16[](5);
        uint16[5] memory shares = [3_000, 2_500, 2_000, 1_500, 1_000];
        for (uint256 i; i < 5; ++i) {
            r[i] = makeAddr(string.concat("cursor wallet ", vm.toString(i)));
            s[i] = shares[i];
        }
    }

    /// @dev What `_creditRecipients` gives wallet `i` of an income: its share, the last wallet takes the remainder.
    function _owedOf(uint256 income, uint16[] memory s, uint256 i) internal pure returns (uint256) {
        if (i + 1 < s.length) return income * s[i] / 10_000;
        uint256 assigned;
        for (uint256 j; j < i; ++j) {
            assigned += income * s[j] / 10_000;
        }
        return income - assigned;
    }

    function _entries(Vm.Log[] memory logs, bytes32 topic0, address token) internal view returns (Entry[] memory out) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.marketCore) && logs[i].topics[0] == topic0) ++n;
        }
        out = new Entry[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore) || logs[i].topics[0] != topic0) continue;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), token, "the event is for this market");
            out[n].account = address(uint160(uint256(logs[i].topics[2])));
            // `PayoutPaid` carries the receiver as the third topic; `AutoPayFailed` carries the asset there.
            out[n].to = address(uint160(uint256(logs[i].topics[3])));
            out[n].amount = abi.decode(logs[i].data, (uint256));
            ++n;
        }
    }

    // ---------------------------------------------------------------- five wallets, five jobs

    function _fiveWalletsFiveJobs(uint8 kind, string memory symbol) internal {
        (address[] memory r, uint16[] memory s) = _five();
        (address token, MarketModule m) = _launchModule(symbol, kind, 200, _wallets(10_000, 0, r, s));
        address q = _quoteOf(kind);
        uint256 income = 100 * m.minPayout() + 37;
        _credit(token, income);
        uint256[5] memory owed;
        for (uint256 i; i < 5; ++i) {
            owed[i] = _owedOf(income, s, i);
            assertEq(m.payoutOwed(r[i]), owed[i], "credited by share, the last wallet takes the remainder");
            assertGt(owed[i], m.minPayout(), "every wallet is due");
        }
        assertEq(_walletCursor(m), 0, "the rotation starts at the first wallet");

        for (uint256 job; job < 5; ++job) {
            vm.recordLogs();
            assertTrue(_job(token));
            Entry[] memory paid = _entries(vm.getRecordedLogs(), PAYOUT_PAID, token);
            assertEq(paid.length, 1, "each job pays exactly one wallet");
            assertEq(paid[0].account, r[job], "in rotation order");
            assertEq(paid[0].to, r[job]);
            assertEq(paid[0].amount, owed[job] - 1, "the owed amount less the unit that stays");
            for (uint256 j; j < 5; ++j) {
                assertEq(_quoteBalance(q, r[j]), j <= job ? owed[j] - 1 : 0, "wallets later in the rotation are not paid yet");
            }
            assertEq(m.payoutOwed(r[job]), 1);
            assertEq(_walletCursor(m), (job + 1) % 5, "the cursor moves to the wallet after the one paid");
        }

        // A sixth job finds every wallet owed one unit, which is not above the minimum: nothing is paid.
        vm.recordLogs();
        _job(token);
        assertEq(_entries(vm.getRecordedLogs(), PAYOUT_PAID, token).length, 0, "nothing is paid twice");
        assertEq(_walletCursor(m), 0);
        assertFalse(_job(token));

        // Exact books: paid + kept equals the income; the module holds exactly the five kept units.
        uint256 received;
        for (uint256 j; j < 5; ++j) {
            received += _quoteBalance(q, r[j]);
        }
        assertEq(received, income - 5, "paid out is the income less one unit per wallet");
        assertEq(_reserves(m).payout, 5);
        assertEq(_quoteBalance(q, address(m)), 5);
        _assertQuoteExact(m);
        // Claiming takes the kept units: the wallets hold the whole income, the module nothing.
        for (uint256 j; j < 5; ++j) {
            vm.prank(r[j]);
            assertEq(m.claimAll(r[j]), 1);
        }
        received = 0;
        for (uint256 j; j < 5; ++j) {
            received += _quoteBalance(q, r[j]);
        }
        assertEq(received, income, "paid + kept + claimed equals fees credited, to the wei");
        assertEq(_quoteBalance(q, address(m)), 0);
        assertEq(_reserves(m).payout, 0);
    }

    function test_fiveWalletsOwedFiveJobsEachPayingOneWalletNative() public {
        _fiveWalletsFiveJobs(NATIVE, "CUR5N");
    }

    function test_fiveWalletsOwedFiveJobsEachPayingOneWallet18() public {
        _fiveWalletsFiveJobs(ERC18, "CUR518");
    }

    function test_fiveWalletsOwedFiveJobsEachPayingOneWallet6() public {
        _fiveWalletsFiveJobs(ERC6, "CUR56");
    }

    // ---------------------------------------------------------------- wallets that are not due are skipped

    function test_theCursorSkipsWalletsThatAreNotDueAndStartsAfterTheOneItPaid() public {
        address[] memory r = new address[](3);
        uint16[] memory s = new uint16[](3);
        (r[0], r[1], r[2]) = (wallet1, wallet2, wallet3);
        (s[0], s[1], s[2]) = (1_000, 1_000, 8_000);
        (address token, MarketModule m) = _launchModule("CURSKIP", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 minP = m.minPayout();
        uint256 first = 5 * minP;
        _credit(token, first);
        // Wallets one and two are owed half the minimum: not due. The third is.
        assertLt(m.payoutOwed(wallet1), minP);
        assertLt(m.payoutOwed(wallet2), minP);
        uint256 owed3 = _owedOf(first, s, 2);
        assertGt(owed3, minP);
        vm.recordLogs();
        assertTrue(_job(token));
        Entry[] memory paid = _entries(vm.getRecordedLogs(), PAYOUT_PAID, token);
        assertEq(paid.length, 1);
        assertEq(paid[0].account, wallet3, "the first wallet that is due, skipping the two that are not");
        assertEq(paid[0].amount, owed3 - 1);
        assertEq(_walletCursor(m), 0, "after the last wallet the rotation wraps to the first");

        // More income makes all three due. Rotation order from the cursor: one, two, three.
        uint256 second = 20 * minP;
        _credit(token, second);
        uint256[3] memory owed = [m.payoutOwed(wallet1), m.payoutOwed(wallet2), m.payoutOwed(wallet3)];
        assertEq(owed[0], first * 1_000 / 10_000 + second * 1_000 / 10_000);
        assertEq(owed[2], 1 + _owedOf(second, s, 2));
        for (uint256 job; job < 3; ++job) {
            vm.recordLogs();
            assertTrue(_job(token));
            paid = _entries(vm.getRecordedLogs(), PAYOUT_PAID, token);
            assertEq(paid.length, 1);
            assertEq(paid[0].account, r[job], "wallets are paid in rotation order");
            assertEq(paid[0].amount, owed[job] - 1);
        }
        assertEq(_walletCursor(m), 0);
        _assertQuoteExact(m);
        assertEq(_reserves(m).payout, 3, "one unit stays owed to each wallet");
    }

    function test_theStrictMinimumDecidesWhoIsPaidAndTheCursorFollows() public {
        (address[] memory r, uint16[] memory s) = _two(wallet1, 5_000, wallet2);
        (address token, MarketModule m) = _launchModule("CURSTRICT", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 minP = m.minPayout();
        _credit(token, 2 * minP);
        assertEq(m.payoutOwed(wallet1), minP);
        assertEq(m.payoutOwed(wallet2), minP);
        assertFalse(m.hasReadyWork(), "owed exactly the minimum is not due");
        _job(token);
        assertEq(wallet1.balance + wallet2.balance, 0);
        assertEq(_walletCursor(m), 0, "no payment, so the cursor stays");
        _credit(token, 2);
        assertEq(m.payoutOwed(wallet1), minP + 1);
        assertEq(m.payoutOwed(wallet2), minP + 1);
        assertTrue(_job(token));
        assertEq(wallet1.balance, minP, "the first wallet is paid the minimum, one below what it was owed");
        assertEq(wallet2.balance, 0);
        assertEq(_walletCursor(m), 1);
        assertTrue(_job(token));
        assertEq(wallet2.balance, minP);
        assertEq(_walletCursor(m), 0);
        _assertQuoteExact(m);
    }

    // ---------------------------------------------------------------- a wallet whose payment fails

    function test_aFailedPaymentIsTheJobsStepGetsTheCooldownAndTheCursorMovesOn() public {
        ToggleWallet bad = new ToggleWallet();
        address[] memory r = new address[](3);
        uint16[] memory s = new uint16[](3);
        (r[0], r[1], r[2]) = (address(bad), wallet1, wallet2);
        (s[0], s[1], s[2]) = (3_000, 4_000, 3_000);
        (address token, MarketModule m) = _launchModule("CURFAIL", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 income = 100 * m.minPayout();
        _credit(token, income);
        uint256 owedBad = _owedOf(income, s, 0);

        // Job 1: the bad wallet is tried first and refuses.
        vm.recordLogs();
        assertTrue(_job(token), "the failed payment counts as the job's step");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_entries(logs, PAYOUT_PAID, token).length, 0);
        Entry[] memory failed = _entries(logs, AUTO_PAY_FAILED, token);
        assertEq(failed.length, 1);
        assertEq(failed[0].account, address(bad));
        assertEq(failed[0].to, address(0), "the asset is the native coin");
        assertEq(failed[0].amount, owedBad - 1, "the failed attempt was for the owed amount less the unit");
        uint256 retryAt = vm.getBlockTimestamp() + 1 hours;
        assertEq(m.payoutRetryAfter(address(bad)), retryAt, "the cooldown is one hour");
        assertEq(m.payoutOwed(address(bad)), owedBad, "nothing changed in what the wallet is owed");
        assertEq(_walletCursor(m), 1, "the cursor moved on");
        assertEq(_reserves(m).payout, income);
        assertEq(address(m).balance, income);

        // Jobs 2 and 3 pay the next wallets, one each.
        vm.recordLogs();
        assertTrue(_job(token));
        Entry[] memory paid = _entries(vm.getRecordedLogs(), PAYOUT_PAID, token);
        assertEq(paid.length, 1);
        assertEq(paid[0].account, wallet1);
        assertEq(paid[0].amount, _owedOf(income, s, 1) - 1);
        vm.recordLogs();
        assertTrue(_job(token));
        paid = _entries(vm.getRecordedLogs(), PAYOUT_PAID, token);
        assertEq(paid.length, 1);
        assertEq(paid[0].account, wallet2);
        assertEq(paid[0].amount, _owedOf(income, s, 2) - 1);
        assertEq(_walletCursor(m), 0);
        _job(token); // finds nothing due (the bad wallet is cooling down) and clears the busy mark
        assertFalse(d.hook.moduleBusy(token));

        // Inside the cooldown the bad wallet is not tried again, even once it would accept.
        bad.setAccepting(true);
        vm.warp(retryAt - 1);
        vm.roll(vm.getBlockNumber() + 1);
        assertFalse(m.hasReadyWork());
        assertFalse(d.hook.poke(token), "one second before the cooldown ends nothing is due");
        assertEq(address(bad).balance, 0);
        // At the cooldown's last second it is tried, and paid.
        vm.warp(retryAt);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(m.hasReadyWork());
        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        paid = _entries(vm.getRecordedLogs(), PAYOUT_PAID, token);
        assertEq(paid.length, 1);
        assertEq(paid[0].account, address(bad));
        assertEq(address(bad).balance, owedBad - 1);
        assertEq(m.payoutOwed(address(bad)), 1);
        assertEq(_walletCursor(m), 1);

        // Exact books: every wallet holds its share less one unit, the module the three units.
        assertEq(wallet1.balance, _owedOf(income, s, 1) - 1);
        assertEq(wallet2.balance, _owedOf(income, s, 2) - 1);
        assertEq(address(bad).balance + wallet1.balance + wallet2.balance + 3, income);
        _assertQuoteExact(m);
        assertEq(address(m).balance, 3);
    }

    // ---------------------------------------------------------------- books over many credits

    function _manyCredits(uint8 kind, string memory symbol) internal {
        (address[] memory r, uint16[] memory s) = _five();
        (address token, MarketModule m) = _launchModule(symbol, kind, 200, _wallets(10_000, 0, r, s));
        address q = _quoteOf(kind);
        uint256 minP = m.minPayout();
        uint256[8] memory amounts = [minP * 30 + 3, 7, minP * 4, 1, minP * 55 + 11, 99, minP * 12 + 1, minP * 2];
        uint256 credited;
        for (uint256 i; i < amounts.length; ++i) {
            _credit(token, amounts[i]);
            credited += amounts[i];
            vm.recordLogs();
            _jobsUntilIdle(token, 12);
            Entry[] memory paid = _entries(vm.getRecordedLogs(), PAYOUT_PAID, token);
            uint256 paidNow;
            uint256 received;
            uint256 owed;
            for (uint256 j; j < paid.length; ++j) {
                paidNow += paid[j].amount;
            }
            for (uint256 j; j < 5; ++j) {
                received += _quoteBalance(q, r[j]);
                owed += m.payoutOwed(r[j]);
            }
            assertLe(paid.length, 5, "at most one payment per wallet per round of jobs");
            assertEq(received + owed, credited, "paid plus still owed equals credited, to the wei");
            assertEq(_reserves(m).payout, owed);
            assertEq(_quoteBalance(q, address(m)), owed, "the module holds exactly what it owes");
            assertGe(received, paidNow);
        }
    }

    function test_booksStayExactOverManyCreditsAndRotationsNative() public {
        _manyCredits(NATIVE, "CURBN");
    }

    function test_booksStayExactOverManyCreditsAndRotations6() public {
        _manyCredits(ERC6, "CURB6");
    }
}
