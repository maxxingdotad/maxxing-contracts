// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {PendingBase} from "./PendingBase.sol";

/// @dev The Creator Wallet payout leaves one base unit owed to each wallet it pays, so the balance stays in storage. These tests check
///      that nothing is lost or paid twice around that unit: exact books over many payout cycles with one, three and five wallets,
///      the strict payout threshold, the unit through `setRecipients`, the switch to holders and a won takeover.
contract ModuleLeftoversTest is PendingBase {
    bytes32 internal constant PAYOUT_PAID = keccak256("PayoutPaid(address,address,address,uint256)");

    function _walletsFor(uint256 n) internal returns (address[] memory r, uint16[] memory s) {
        r = new address[](n);
        s = new uint16[](n);
        uint16[5] memory five = [3_000, 2_500, 2_000, 1_500, 1_000];
        uint16[3] memory three = [5_000, 3_000, 2_000];
        for (uint256 i; i < n; ++i) {
            r[i] = makeAddr(string.concat("cycle wallet ", vm.toString(i)));
            s[i] = n == 1 ? 10_000 : (n == 3 ? three[i] : five[i]);
        }
    }

    function _paidEvents(Vm.Log[] memory logs) internal view returns (uint256 count, uint256 total) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.marketCore) && logs[i].topics[0] == PAYOUT_PAID) {
                ++count;
                total += abi.decode(logs[i].data, (uint256));
            }
        }
    }

    /// @dev Wallet balances plus what the module still owes the wallets equal everything credited; the payout reserve equals the
    ///      wallets' balances in the module; the module holds exactly its reserves, which here are only the payout reserve.
    function _assertBooks(MarketModule m, address[] memory r, uint256[] memory startBalances, uint256 credited) internal view {
        address q = m.quote();
        uint256 received;
        uint256 owed;
        for (uint256 i; i < r.length; ++i) {
            received += _quoteBalance(q, r[i]) - startBalances[i];
            owed += m.payoutOwed(r[i]);
        }
        assertEq(received + owed, credited, "paid plus still owed equals credited");
        assertEq(_reserves(m).payout, owed, "the payout reserve equals what the wallets are owed");
        assertEq(_quoteBalance(q, address(m)), owed, "the module holds exactly what it owes");
        assertEq(_sumReserves(m), owed, "no other reserve holds anything");
    }

    function _startBalances(MarketModule m, address[] memory r) internal view returns (uint256[] memory b) {
        b = new uint256[](r.length);
        for (uint256 i; i < r.length; ++i) {
            b[i] = _quoteBalance(m.quote(), r[i]);
        }
    }

    // ---------------------------------------------------------------- the unit

    function test_aWalletIsPaidOneUnitLessAndStaysOwedThatUnit() public {
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        (address token, MarketModule m) = _launchModule("LEFT1", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 start = wallet1.balance;
        uint256 income = m.minPayout() * 10;
        _credit(token, income);
        vm.recordLogs();
        assertTrue(_job(token), "the wallet was due");
        (uint256 count, uint256 total) = _paidEvents(vm.getRecordedLogs());
        assertEq(count, 1, "one payment");
        assertEq(total, income - 1, "the event carries the amount sent");
        assertEq(wallet1.balance - start, income - 1);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(_reserves(m).payout, 1);
        assertEq(address(m).balance, 1);
        _assertQuoteExact(m);
        // Only the unit is owed: no work is ready, and the job that finds nothing clears the busy mark.
        assertFalse(m.hasReadyWork(), "a single unit is not work");
        _job(token);
        assertFalse(d.hook.moduleBusy(token));
        assertFalse(_job(token), "nothing to do");
        assertEq(wallet1.balance - start, income - 1, "nothing was paid again");
        // The wallet can claim the unit.
        vm.prank(wallet1);
        uint256 q = m.claimAll(wallet1);
        assertEq(q, 1);
        assertEq(wallet1.balance - start, income, "the whole income reached the wallet");
        assertEq(m.payoutOwed(wallet1), 0);
        assertEq(_reserves(m).payout, 0);
        assertEq(address(m).balance, 0);
    }

    function test_thePayoutThresholdIsStrictAndAClaimStartsTheUnitOverAgain() public {
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        (address token, MarketModule m) = _launchModule("LEFTMIN", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 minP = m.minPayout();
        uint256 start = wallet1.balance;
        _credit(token, minP);
        assertEq(m.payoutOwed(wallet1), minP);
        assertFalse(m.hasReadyWork(), "owed exactly the minimum is not due");
        assertFalse(_job(token));
        assertEq(wallet1.balance, start, "nothing was paid at exactly the minimum");
        _credit(token, 1);
        assertTrue(m.hasReadyWork(), "one above the minimum is due");
        assertTrue(_job(token));
        assertEq(wallet1.balance - start, minP, "the wallet got the minimum, one below what was owed");
        assertEq(m.payoutOwed(wallet1), 1);
        _job(token); // the job that finds nothing more to pay clears the busy mark
        // The unit plus minP - 1 is exactly the minimum again.
        _credit(token, minP - 1);
        assertEq(m.payoutOwed(wallet1), minP);
        assertFalse(m.hasReadyWork());
        assertFalse(_job(token));
        _credit(token, 1);
        assertTrue(_job(token));
        assertEq(wallet1.balance - start, 2 * minP);
        assertEq(m.payoutOwed(wallet1), 1);
        // A claim takes the unit; the next credit is then paid in full less one again.
        vm.prank(wallet1);
        uint256 q = m.claimAll(wallet1);
        assertEq(q, 1);
        assertEq(m.payoutOwed(wallet1), 0);
        _credit(token, minP + 1);
        assertTrue(_job(token));
        assertEq(wallet1.balance - start, 2 * minP + 1 + minP, "everything but the new unit has been paid");
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(_reserves(m).payout, 1);
        assertEq(address(m).balance, 1);
    }

    // ---------------------------------------------------------------- many cycles

    function _cycles(uint8 kind, uint256 n, string memory symbol) internal {
        (address[] memory r, uint16[] memory s) = _walletsFor(n);
        (address token, MarketModule m) = _launchModule(symbol, kind, 200, _wallets(10_000, 0, r, s));
        uint256 minP = m.minPayout();
        uint256[] memory start = _startBalances(m, r);
        uint256[10] memory amounts = [minP * 20 + 7, minP, 1, minP * 3 + 1, minP * 60, 17, minP * 9 + 5, minP * 25 + 3, minP + 1, minP * 2];
        uint256 credited;
        for (uint256 i; i < amounts.length; ++i) {
            _credit(token, amounts[i]);
            credited += amounts[i];
            _jobsUntilIdle(token, 12);
            _assertBooks(m, r, start, credited);
            for (uint256 j; j < n; ++j) {
                assertLe(m.payoutOwed(r[j]), minP, "nothing payable is left owed after the jobs");
            }
            assertFalse(m.hasReadyWork(), "no work is reported with nothing payable");
            assertFalse(d.hook.moduleBusy(token), "the module is not kept busy");
        }
        // Every wallet takes what it is still owed; the module ends empty and the wallets hold everything credited.
        for (uint256 j; j < n; ++j) {
            if (m.payoutOwed(r[j]) == 0) continue;
            vm.prank(r[j]);
            m.claimAll(r[j]);
        }
        uint256 received;
        for (uint256 j; j < n; ++j) {
            received += _quoteBalance(_quoteOf(kind), r[j]) - start[j];
        }
        assertEq(received, credited, "every unit credited reached a wallet exactly once");
        assertEq(_quoteBalance(_quoteOf(kind), address(m)), 0);
        assertEq(_sumReserves(m), 0);
    }

    function test_payoutBooksStayExactOverManyCyclesWithOneWallet() public {
        _cycles(NATIVE, 1, "CYC1");
    }

    function test_payoutBooksStayExactOverManyCyclesWithThreeWallets() public {
        _cycles(NATIVE, 3, "CYC3");
    }

    function test_payoutBooksStayExactOverManyCyclesWithFiveWallets() public {
        _cycles(NATIVE, 5, "CYC5");
    }

    function test_payoutBooksStayExactOverManyCyclesWithFiveWalletsOnAnEighteenDecimalQuote() public {
        _cycles(ERC18, 5, "CYC5Q");
    }

    function test_payoutBooksStayExactOverManyCyclesWithThreeWalletsOnASixDecimalQuote() public {
        _cycles(ERC6, 3, "CYC3Q");
    }

    // ---------------------------------------------------------------- changing the wallets

    function _twoWalletsWithUnits() internal returns (address token, MarketModule m, uint256 minP) {
        (address[] memory r, uint16[] memory s) = _two(wallet1, 7_000, wallet2);
        (token, m) = _launchModule("LEFTSET", NATIVE, 200, _wallets(10_000, 0, r, s));
        minP = m.minPayout();
        _credit(token, minP * 10);
        _jobsUntilIdle(token, 5);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(m.payoutOwed(wallet2), 1);
        assertEq(_reserves(m).payout, 2);
        vm.warp(m.launchedAt() + 24 hours);
    }

    function test_replacedWalletsKeepTheirUnitAndCanClaimItAndTheNewWalletIsPaid() public {
        (address token, MarketModule m, uint256 minP) = _twoWalletsWithUnits();
        (address[] memory r, uint16[] memory s) = _one(wallet3);
        vm.prank(creator);
        m.setRecipients(r, s);
        assertEq(m.payoutOwed(wallet1), 1, "the unit of a replaced wallet is kept");
        assertEq(m.payoutOwed(wallet2), 1);
        assertEq(_reserves(m).payout, 2);
        _credit(token, 5 * minP);
        assertEq(m.payoutOwed(wallet3), 5 * minP);
        _jobsUntilIdle(token, 5);
        assertEq(wallet3.balance, 5 * minP - 1, "the new wallet is paid less its unit");
        assertEq(m.payoutOwed(wallet3), 1);
        assertEq(wallet1.balance, 7 * minP - 1, "the old wallet was not paid again");
        assertFalse(m.hasReadyWork(), "only units are owed");
        assertEq(_reserves(m).payout, 3, "one unit for each of the three wallets");
        _assertQuoteExact(m);
        // The replaced wallets claim their unit; no call reverts and nothing is stuck.
        vm.prank(wallet1);
        uint256 q1 = m.claimAll(wallet1);
        vm.prank(wallet2);
        uint256 q2 = m.claimAll(wallet2);
        assertEq(q1, 1);
        assertEq(q2, 1);
        assertEq(wallet1.balance, 7 * minP);
        assertEq(wallet2.balance, 3 * minP);
        assertEq(_reserves(m).payout, 1, "only the new wallet's unit is left");
        vm.prank(wallet3);
        m.claimAll(wallet3);
        assertEq(wallet3.balance, 5 * minP);
        assertEq(_reserves(m).payout, 0);
        assertEq(address(m).balance, 0);
    }

    function test_aWalletAddedBackKeepsItsUnitAndIsPaidWithItsNewShare() public {
        (address token, MarketModule m, uint256 minP) = _twoWalletsWithUnits();
        (address[] memory r, uint16[] memory s) = _two(wallet3, 5_000, wallet1);
        vm.prank(creator);
        m.setRecipients(r, s);
        _credit(token, 4 * minP);
        assertEq(m.payoutOwed(wallet1), 1 + 2 * minP, "the earlier unit and the new share");
        assertEq(m.payoutOwed(wallet3), 2 * minP);
        _jobsUntilIdle(token, 5);
        assertEq(wallet1.balance, 7 * minP - 1 + 2 * minP, "the earlier payment and the new one, less the unit");
        assertEq(wallet3.balance, 2 * minP - 1);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(m.payoutOwed(wallet3), 1);
        assertEq(m.payoutOwed(wallet2), 1, "the replaced wallet still holds its unit");
        assertEq(_reserves(m).payout, 3);
        assertEq(address(m).balance, 3);
    }

    // ---------------------------------------------------------------- the switch to holders and a takeover

    function test_theSwitchToHoldersLeavesTheUnitsClaimable() public {
        (address[] memory r, uint16[] memory s) = _two(wallet1, 6_000, wallet2);
        (address token, MarketModule m) = _launchModule("LEFTGIVE", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 minP = m.minPayout();
        uint256 start1 = wallet1.balance;
        uint256 start2 = wallet2.balance;
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, minP * 10);
        _jobsUntilIdle(token, 8);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(m.payoutOwed(wallet2), 1);
        vm.warp(m.launchedAt() + 24 hours);
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        assertEq(m.recipientCount(), 0);
        assertEq(m.payoutOwed(wallet1), 1, "the units stay with the old wallets");
        assertEq(m.payoutOwed(wallet2), 1);
        assertEq(_reserves(m).payout, 2);
        // Later fees go to holders; the payout reserve does not change and no wallet is credited.
        _credit(token, 4 * minP);
        assertEq(_reserves(m).payout, 2);
        assertEq(m.payoutOwed(wallet1), 1);
        _jobsUntilIdle(token, 6);
        // The old wallets still claim their unit.
        vm.prank(wallet1);
        uint256 q1 = m.claimAll(wallet1);
        vm.prank(wallet2);
        uint256 q2 = m.claimAll(wallet2);
        assertEq(q1, 1);
        assertEq(q2, 1);
        assertGt(wallet1.balance - start1, 0);
        assertGt(wallet2.balance - start2, 0);
        assertEq(_reserves(m).payout, 0);
        // A holder from before the switch claims its share; the module then holds exactly its remaining reserves.
        vm.prank(alice);
        uint256 qa = m.claimAll(alice);
        assertGt(qa, 0);
        _assertQuoteExact(m);
    }

    function test_aWonTakeoverLeavesTheOldWalletsTheirUnitAndPaysTheNewOnes() public {
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        (address token, MarketModule m) = _launchModule("LEFTTAKE", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 minP = m.minPayout();
        uint256 start1 = wallet1.balance;
        uint256 start2 = wallet2.balance;
        _buy(token, alice, 2 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, minP * 10);
        _jobsUntilIdle(token, 8);
        assertEq(m.payoutOwed(wallet1), 1);
        _skip(3 days);
        vm.prank(alice);
        uint256 id = d.takeover.propose(token, alice);
        uint256 power = ERC20(token).balanceOf(alice) - RewardBase(token).lockedOf(alice);
        vm.prank(alice);
        d.takeover.vote(id, true, power);
        _skip(3 days + 1);
        d.takeover.execute(id);
        assertEq(m.manager(), alice);
        assertEq(m.payoutOwed(wallet1), 1, "the takeover did not touch the old wallet's unit");
        (address[] memory nr, uint16[] memory ns) = _one(wallet2);
        vm.prank(alice);
        m.setRecipients(nr, ns);
        _credit(token, 6 * minP);
        _jobsUntilIdle(token, 5);
        assertEq(wallet2.balance - start2, 6 * minP - 1, "future fees go to the new wallet less its unit");
        assertEq(m.payoutOwed(wallet2), 1);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(_reserves(m).payout, 2);
        vm.prank(wallet1);
        m.claimAll(wallet1);
        vm.prank(wallet2);
        m.claimAll(wallet2);
        assertEq(wallet2.balance - start2, 6 * minP);
        assertGt(wallet1.balance - start1, 0);
        assertEq(_reserves(m).payout, 0);
        _assertQuoteExact(m);
    }
}
