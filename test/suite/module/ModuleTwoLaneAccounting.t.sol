// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PendingBase} from "./PendingBase.sol";

/// @dev Fees through the whole chain on payout-only, reward-only and mixed markets, over several trades: the platform part and the
///      creator part of every trade (from the fee formulas), what the module books in each lane when the ledger hands the creator part
///      over, the rounding remainder (which stays in the payout lane), and the final books after the jobs ran. Exact to the wei.
contract ModuleTwoLaneAccountingTest is PendingBase {
    /// @dev Running totals of one market, in quote base units.
    struct Totals {
        uint256 platform;
        uint256 creator;
        uint256 payout;
        uint256 reward;
    }

    Totals internal t;
    address internal token;
    MarketModule internal m;

    function _treasuryOwed() internal view returns (uint256) {
        return d.ledger.quoteOwed(m.quote(), d.ledger.treasury());
    }

    /// @dev The fee of an exact-input buy of `amount`: ceil(amount * bps / 10,000), split with the platform part rounded down.
    function _buyFee(uint256 amount) internal view returns (uint256 platform, uint256 creator) {
        uint256 protocol = d.marketCore.market(token).protocolFeeBps;
        uint256 bps = protocol + 200;
        uint256 total = (amount * bps + 9_999) / 10_000;
        platform = total * protocol / bps;
        creator = total - platform;
    }

    /// @dev One trade by `who` (a buy of `amount` or, when `sellTokens` is set, a sale of that many tokens), then the hand-over of the
    ///      creator part to the module, with every number checked.
    function _trade(address who, uint256 amount, uint256 sellTokens) internal {
        uint16 payoutBps = _lanesOf(m).payoutBps;
        uint16 rewardBps = _lanesOf(m).rewardBps;
        uint256 treasuryBefore = _treasuryOwed();
        uint256 ledgerBefore = d.ledger.projectOwed(token);
        uint256 moduleBefore = _quoteBalance(m.quote(), address(m));
        if (sellTokens == 0) _buy(token, who, amount);
        else _sell(token, who, sellTokens);
        _next();
        uint256 platform = _treasuryOwed() - treasuryBefore;
        uint256 creator = d.ledger.projectOwed(token) - ledgerBefore;
        assertEq(_quoteBalance(m.quote(), address(m)), moduleBefore, "the trade carried no job: the module is untouched");
        if (sellTokens == 0) {
            (uint256 expectedPlatform, uint256 expectedCreator) = _buyFee(amount);
            assertEq(platform, expectedPlatform, "platform part = floor(ceil(A * bps / 1e4) * protocol / bps)");
            assertEq(creator, expectedCreator, "creator part is the rest of the fee");
        } else {
            uint256 protocol = d.marketCore.market(token).protocolFeeBps;
            assertEq(platform, (platform + creator) * protocol / (protocol + 200), "platform part of a sale rounds down");
        }
        t.platform += platform;
        t.creator += creator;

        // The hand-over: the module books the creator part across the lanes.
        MarketModule.Reserves memory before = _reserves(m);
        uint256 walletBefore = m.payoutOwed(creatorWallet);
        assertEq(d.ledger.flushProjectFees(token), creator, "the whole creator part was handed over");
        assertEq(d.ledger.projectOwed(token), 0);
        MarketModule.Reserves memory afterR = _reserves(m);
        uint256 reward = payoutBps == 0 ? creator : creator * rewardBps / 10_000;
        uint256 payout = payoutBps == 0 ? 0 : creator - reward;
        assertEq(afterR.payout - before.payout, payout, "payout lane = creator part less the reward lane");
        assertEq(m.payoutOwed(creatorWallet) - walletBefore, payout);
        assertEq(
            afterR.holder + afterR.rewardWaiting - before.holder - before.rewardWaiting, reward, "reward lane = floor(creator part * share)"
        );
        if (payoutBps != 0) {
            uint256 remainder = creator - creator * payoutBps / 10_000 - creator * rewardBps / 10_000;
            assertEq(payout, creator * payoutBps / 10_000 + remainder, "the rounding remainder stays in the payout lane");
            assertLe(remainder, 1);
        }
        t.payout += payout;
        t.reward += reward;
        _assertQuoteExact(m);
    }

    function _market(uint8 kind, string memory symbol, uint16 payout, uint16 reward) internal {
        (token, m) = _launchLaneMix(symbol, kind, payout, reward);
        delete t;
        uint256 cap = _capOf(kind);
        // Alice buys first so a holder exists and the reward lane can distribute.
        _trade(alice, cap / 1_000, 0);
        _trade(bob, cap / 700, 0);
        _trade(carol, cap / 1_500 + 1, 0);
        _trade(alice, cap / 900 + 3, 0);
        _trade(alice, 0, _tokensOf(alice) / 3);
        _trade(bob, cap / 1_100 + 7, 0);
        assertGt(t.platform + t.creator, 0);
        assertEq(t.payout + t.reward, t.creator, "lanes add up to the creator part, to the wei");
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.payout, t.payout);
        assertEq(r.holder + r.rewardWaiting, t.reward);
        assertEq(m.payoutOwed(creatorWallet), t.payout);

        // Run every job; add up what holders were paid from the round events.
        vm.recordLogs();
        _jobsUntilIdle(token, 60);
        Facts memory f = _facts(vm.getRecordedLogs(), token);
        uint256 paidToHolders;
        for (uint256 i; i < f.paidAmounts.length; ++i) {
            paidToHolders += f.paidAmounts[i];
        }
        r = _reserves(m);
        assertEq(paidToHolders + r.holder + r.rewardWaiting, t.reward, "reward lane: paid + still held for holders = booked");
        uint256 walletReceived = _quoteBalance(m.quote(), creatorWallet);
        assertEq(walletReceived + m.payoutOwed(creatorWallet), t.payout, "payout lane: paid + still owed = booked");
        assertEq(r.payout, m.payoutOwed(creatorWallet));
        assertEq(
            _quoteBalance(m.quote(), address(m)),
            r.holder + r.rewardWaiting + m.payoutOwed(creatorWallet),
            "the module holds exactly its reserves"
        );
        _assertQuoteExact(m);
        // Everything the fees were: platform + creator part. The creator part went to exactly the two lanes.
        assertEq(walletReceived + m.payoutOwed(creatorWallet) + paidToHolders + r.holder + r.rewardWaiting, t.creator);
    }

    function _tokensOf(address who) internal view returns (uint256) {
        return RewardTokens(token).balanceOf(who);
    }

    function test_payoutOnlyMarketBooksEveryFeeExactlyNative() public {
        _market(NATIVE, "ACCP", 10_000, 0);
        assertEq(t.reward, 0);
        assertEq(_reserves(m).rewardWaiting, 0);
        assertEq(t.payout, t.creator);
    }

    function test_rewardOnlyMarketBooksEveryFeeExactlyNative() public {
        _market(NATIVE, "ACCR", 0, 10_000);
        assertEq(t.payout, 0);
        assertEq(t.reward, t.creator);
    }

    function test_mixedThreeThousandSevenThousandMarketBooksEveryFeeExactlyNative() public {
        _market(NATIVE, "ACCM", 3_000, 7_000);
        assertGt(t.payout, 0);
        assertGt(t.reward, 0);
    }

    function test_mixedMarketBooksEveryFeeExactlyOn18DecimalQuote() public {
        _market(ERC18, "ACCM18", 3_000, 7_000);
    }

    function test_mixedMarketBooksEveryFeeExactlyOn6DecimalQuote() public {
        _market(ERC6, "ACCM6", 3_000, 7_000);
    }

    function test_payoutOnlyMarketBooksEveryFeeExactlyOn6DecimalQuote() public {
        _market(ERC6, "ACCP6", 10_000, 0);
    }

    function test_rewardOnlyMarketBooksEveryFeeExactlyOn18DecimalQuote() public {
        _market(ERC18, "ACCR18", 0, 10_000);
    }

    /// @dev The rounding remainder in numbers: 9,999 on a 3,000 / 7,000 split. Reward lane 6,999 (7,000 * 9,999 / 10,000 rounded down),
    ///      payout lane 3,000: the remainder of 1 is in the payout lane.
    function test_theRoundingRemainderOfAMixedSplitIsExactlyOneUnitInThePayoutLane() public {
        (token, m) = _launchLaneMix("ACCDUST", NATIVE, 3_000, 7_000);
        _credit(token, 9_999);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.rewardWaiting, 6_999, "floor(9,999 * 7,000 / 10,000)");
        assertEq(r.payout, 3_000, "9,999 - 6,999, which is 2,999 (its floor share) plus the remainder of one");
        uint256 floorShare = uint256(9_999) * 3_000 / 10_000;
        assertEq(floorShare, 2_999);
        assertEq(m.payoutOwed(creatorWallet), 3_000);
        _assertQuoteExact(m);
    }
}

interface RewardTokens {
    function balanceOf(address account) external view returns (uint256);
}
