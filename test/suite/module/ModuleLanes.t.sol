// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PendingBase} from "./PendingBase.sol";

/// @dev Each of the two lanes run by the hook's jobs with a known fee: the Creator Wallets payout (one wallet per job) and holder
///      rewards, on the three quote kinds.
contract ModuleLanesTest is PendingBase {
    bytes32 internal constant PAYOUT_PAID = keccak256("PayoutPaid(address,address,address,uint256)");

    // ---------------------------------------------------------------- Creator Wallets payout

    function _payoutRun(uint8 kind, string memory symbol) internal {
        (address token, MarketModule m) = _launchLaneMix(symbol, kind, 10_000, 0);
        uint256 income = _capOf(kind) / 50;
        assertGe(income, m.minPayout());
        _credit(token, income);
        address q = _quoteOf(kind);
        uint256 before = _quoteBalance(q, creatorWallet);
        vm.recordLogs();
        assertTrue(_job(token), "the job paid the wallet");
        assertEq(_quoteBalance(q, creatorWallet) - before, income - 1, "the wallet received the whole fee less one unit");
        assertEq(m.payoutOwed(creatorWallet), 1, "one unit stays owed so the balance stays in storage");
        assertEq(_reserves(m).payout, 1);
        assertEq(_quoteBalance(q, address(m)), 1);
        assertEq(_count(vm.getRecordedLogs(), PAYOUT_PAID, address(d.marketCore)), 1);
        // The next job finds nothing to pay and clears the market's busy mark; after that no job runs.
        assertTrue(d.hook.moduleBusy(token));
        _job(token);
        assertFalse(d.hook.moduleBusy(token));
        assertFalse(_job(token), "nothing left to do");
        _assertCovered(token, _accounts(creatorWallet, alice));
    }

    function test_payoutLanePaysTheWalletNative() public {
        _payoutRun(NATIVE, "PAYN");
    }

    function test_payoutLanePaysTheWallet18() public {
        _payoutRun(ERC18, "PAY18");
    }

    function test_payoutLanePaysTheWallet6() public {
        _payoutRun(ERC6, "PAY6");
    }

    function test_severalWalletsAreEachPaidTheirShareInTheirOwnJob() public {
        address[] memory r = new address[](3);
        uint16[] memory s = new uint16[](3);
        (r[0], r[1], r[2]) = (wallet1, wallet2, wallet3);
        (s[0], s[1], s[2]) = (5_000, 3_000, 2_000);
        (address token, MarketModule m) = _launchModule("SEVERAL", NATIVE, 200, _wallets(10_000, 0, r, s));
        _credit(token, 1 ether);
        assertTrue(_job(token));
        assertEq(wallet1.balance, 0.5 ether - 1, "the first job pays the first wallet, less its one unit");
        assertEq(wallet2.balance, 0, "and no other wallet");
        assertEq(wallet3.balance, 0);
        assertTrue(_job(token));
        assertEq(wallet2.balance, 0.3 ether - 1, "the second job pays the second wallet");
        assertEq(wallet3.balance, 0);
        assertTrue(_job(token));
        assertEq(wallet3.balance, 0.2 ether - 1, "the third job pays the third wallet");
        assertEq(m.payoutOwed(wallet1) + m.payoutOwed(wallet2) + m.payoutOwed(wallet3), 3, "one unit stays owed to each");
        assertEq(address(m).balance, 3);
        assertEq(wallet1.balance, 0.5 ether - 1, "no wallet was paid twice");
    }

    // ---------------------------------------------------------------- minimum payout

    function test_incomeBelowTheMinimumPayoutWaitsUntilItReachesIt() public {
        (address token, MarketModule m) = _launchLaneMix("MINP", NATIVE, 10_000, 0);
        uint256 minP = m.minPayout();
        _credit(token, minP - 1);
        assertFalse(_job(token), "nothing is due below the minimum");
        assertEq(creatorWallet.balance, 0);
        assertEq(m.payoutOwed(creatorWallet), minP - 1);
        assertFalse(m.hasReadyWork());
        _credit(token, 1);
        assertEq(m.payoutOwed(creatorWallet), minP);
        assertFalse(m.hasReadyWork(), "owed exactly the minimum is not yet due");
        assertFalse(_job(token));
        assertEq(creatorWallet.balance, 0);
        _credit(token, 1);
        assertTrue(m.hasReadyWork(), "one above the minimum is due");
        assertTrue(_job(token));
        assertEq(creatorWallet.balance, minP, "paid the minimum, one unit below what was owed");
        assertEq(_reserves(m).payout, 1, "one unit stays owed");
    }

    function test_theMinimumAppliesToEachWalletAlone() public {
        (address[] memory r, uint16[] memory s) = _two(wallet1, 9_000, wallet2);
        (address token, MarketModule m) = _launchModule("MINEACH", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 minP = m.minPayout();
        _credit(token, 2 * minP);
        assertEq(m.payoutOwed(wallet2), 2 * minP - 2 * minP * 9_000 / 10_000);
        assertLt(m.payoutOwed(wallet2), minP);
        assertTrue(_job(token));
        assertEq(wallet1.balance, 2 * minP * 9_000 / 10_000 - 1, "the large share was paid, less its one unit");
        assertEq(wallet2.balance, 0, "the small share waits");
        assertEq(_reserves(m).payout, m.payoutOwed(wallet2) + 1, "the small share and the large wallet's unit");
        _job(token); // finds nothing due, so it only clears the busy mark
        assertFalse(d.hook.moduleBusy(token));
        assertEq(wallet2.balance, 0, "the next job had nothing to pay");
        _assertCovered(token, _accounts(wallet1, wallet2));
        // More income lifts it over the minimum.
        uint256 firstShare = m.payoutOwed(wallet2);
        _credit(token, 10 * minP);
        uint256 secondShare = m.payoutOwed(wallet2) - firstShare;
        assertEq(secondShare, 10 * minP - 10 * minP * 9_000 / 10_000);
        assertTrue(_job(token));
        assertEq(wallet2.balance, firstShare + secondShare - 1, "the earlier share was paid together with the new one, less the unit");
        assertEq(m.payoutOwed(wallet2), 1);
    }

    function test_minPayoutScalesWithTheStartCap() public {
        (, MarketModule a) = _launchLaneMix("SCA", NATIVE, 10_000, 0);
        (, MarketModule b) = _launchLaneMix("SCB", ERC18, 10_000, 0);
        (, MarketModule c) = _launchLaneMix("SCC", ERC6, 10_000, 0);
        // The $5 payout minimum is converted at the launch price: START_CAP buys the 2,800 USD start cap.
        assertEq(a.minPayout(), START_CAP * 5 / 2_800);
        assertEq(b.minPayout(), START_CAP_18 * 5 / 2_800);
        assertEq(c.minPayout(), START_CAP_6 * 5 / 2_800);
    }

    // ---------------------------------------------------------------- holder rewards in the quote

    function _rewardsInQuote(uint8 kind, string memory symbol) internal {
        (address token, MarketModule m) = _launchLaneMix(symbol, kind, 0, 10_000);
        uint256 cap = _capOf(kind);
        _credit(token, cap / 50);
        assertEq(_reserves(m).rewardWaiting, cap / 50, "no holder yet: the reward waits");
        uint256 buyAmount = cap / 10;
        _buy(token, alice, buyAmount);
        uint256 protocol = d.marketCore.market(token).protocolFeeBps;
        uint256 bps = protocol + 200;
        uint256 total = (buyAmount * bps + 9_999) / 10_000;
        uint256 tradeIncome = total - total * protocol / bps;
        d.ledger.flushProjectFees(token);
        _credit(token, cap / 50);
        address q = _quoteOf(kind);
        uint256 before = _quoteBalance(q, alice);
        _jobsUntilIdle(token, 30);
        uint256 received = _quoteBalance(q, alice) - before;
        MarketModule.Reserves memory r = _reserves(m);
        uint256 credited = cap / 50 + tradeIncome + cap / 50;
        assertGt(received, 0, "the holder was paid");
        assertEq(received + r.holder + r.rewardWaiting, credited, "every credited unit is paid or still held for holders");
        assertLe(r.holder + r.rewardWaiting, 3, "only rounding dust is left");
        assertEq(_quoteBalance(q, address(m)), r.holder + r.rewardWaiting);
        _assertCovered(token, _noAccounts());
    }

    function test_rewardLanePaysTheHolderInNativeQuote() public {
        _rewardsInQuote(NATIVE, "RWN");
    }

    function test_rewardLanePaysTheHolderIn18DecimalQuote() public {
        _rewardsInQuote(ERC18, "RW18");
    }

    function test_rewardLanePaysTheHolderIn6DecimalQuote() public {
        _rewardsInQuote(ERC6, "RW6");
    }

    function test_rewardsAreSharedByBalance() public {
        (address token, MarketModule m) = _launchLaneMix("RWSHARE", NATIVE, 0, 10_000);
        _buy(token, alice, 1 ether);
        _next();
        _buy(token, bob, 3 ether);
        d.ledger.flushProjectFees(token);
        _jobsUntilIdle(token, 30);
        uint256 a0 = alice.balance;
        uint256 b0 = bob.balance;
        uint256 a1 = ERC20(token).balanceOf(alice);
        uint256 b1 = ERC20(token).balanceOf(bob);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 30);
        uint256 gotA = alice.balance - a0;
        uint256 gotB = bob.balance - b0;
        assertGt(gotA, 0);
        assertGt(gotB, 0);
        // Paid in proportion to balances: gotA / gotB == a1 / b1 within rounding of one unit each.
        assertApproxEqAbs(gotA * b1, gotB * a1, a1 + b1, "pro rata by balance");
        assertLe(gotA + gotB, 1 ether);
        assertGe(gotA + gotB, 1 ether - 2);
        assertEq(_quoteBalance(address(0), address(m)), _reserves(m).holder + _reserves(m).rewardWaiting);
    }

    // ---------------------------------------------------------------- both lanes together

    function _bothLanes(uint8 kind, string memory symbol) internal {
        (address token, MarketModule m) = _launchLaneMix(symbol, kind, 4_000, 6_000);
        uint256 cap = _capOf(kind);
        address q = _quoteOf(kind);
        _buy(token, alice, cap / 10);
        _next();
        _buy(token, bob, cap / 10);
        uint256 walletBefore = _quoteBalance(q, creatorWallet);
        d.ledger.flushProjectFees(token);
        _credit(token, cap / 2);
        _jobsUntilIdle(token, 80);
        MarketModule.Reserves memory r = _reserves(m);
        assertGt(_quoteBalance(q, creatorWallet), walletBefore, "the wallet was paid");
        assertEq(m.payoutOwed(creatorWallet), 1, "the wallet was paid in full but for the one unit that stays owed");
        assertGt(_quoteBalance(q, alice), 0, "a holder was paid");
        assertEq(_quoteBalance(q, address(m)), r.holder + r.payout + r.rewardWaiting, "no quote is unaccounted for");
        _assertCovered(token, _accounts(creatorWallet, alice));
    }

    function test_bothLanesTogetherNative() public {
        _bothLanes(NATIVE, "BOTHN");
    }

    function test_bothLanesTogether18() public {
        _bothLanes(ERC18, "BOTH18");
    }

    function test_bothLanesTogether6() public {
        _bothLanes(ERC6, "BOTH6");
    }

    // ---------------------------------------------------------------- the lanes take turns

    function test_workDoesOneLaneStepPerCallAndTheOtherLaneGoesFirstNextTime() public {
        (address token, MarketModule m) = _launchLaneMix("TURNS", NATIVE, 5_000, 5_000);
        _buy(token, alice, 1 ether);
        _next();
        d.ledger.flushProjectFees(token);
        _jobsUntilIdle(token, 40);
        _credit(token, 10 * m.minPayout());
        uint256 start = _nextLane(m);
        uint256 aliceBefore = alice.balance;
        uint256 walletBefore = creatorWallet.balance;
        // Both lanes have something to pay. Each call does one lane's step and leaves the other lane to go first next time.
        vm.prank(address(d.hook));
        assertTrue(m.work(), "the first call did one lane's step, so more may remain");
        assertEq(_nextLane(m), start ^ 1, "the next call starts with the other lane");
        assertEq(
            creatorWallet.balance > walletBefore, start == 0, "the wallet is paid by the first call only when the payout lane is first"
        );
        assertEq(alice.balance > aliceBefore, start == 1, "the holder is paid by the first call only when the reward lane is first");
        vm.prank(address(d.hook));
        m.work();
        assertEq(_nextLane(m), start, "the order flips back");
        assertGt(creatorWallet.balance, walletBefore, "after two calls the payout lane has run");
        assertGt(alice.balance, aliceBefore, "and so has the reward lane");
    }
}
