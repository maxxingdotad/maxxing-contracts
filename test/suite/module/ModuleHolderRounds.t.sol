// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {PendingBase} from "./PendingBase.sol";

/// @dev Holder reward rounds. A round inside a trade (a job with less than 1,500,000 gas left) looks at 6 holder-list entries and pays
///      2 holders at most; a round with 1,500,000 gas or more (a poke with a high gas limit) looks at 40 and pays 25. A stream whose
///      whole list was scanned with nobody payable stays idle until `minPayout` of new rewards was shared on it.
///      The module's cursor, quiet count and fresh-reward count are private; they are read from storage and each test also checks
///      them against who was paid.
contract ModuleHolderRoundsTest is PendingBase {
    uint256 internal constant RICH = 1_000_000 ether;
    bytes32 internal constant HANDLE = keccak256("@maxxing");
    /// @dev A holder scan that found nobody payable restarts after this many minimum payouts of fresh rewards on the stream.
    uint256 internal constant HOLDER_ROUND_RESTART = 10;

    address internal token;
    MarketModule internal m;
    address[] internal list;

    // ---------------------------------------------------------------- setup

    /// @dev Builds the community on `token_`, hands the fee of alice's buy to the module and empties the ledger queue, so the next
    ///      jobs have the module's step alone to run. The cursor and the quiet count are still zero.
    function _setup(address token_, MarketModule m_, uint256 dust, uint256 rich, uint256 aliceKeeps) internal {
        (token, m) = (token_, m_);
        list = _buildCommunity(token, dust, rich, RICH, aliceKeeps);
        d.ledger.flushProjectFees(token);
        _drainLedgerQueue(token);
        _resetScan(m, 0);
        assertEq(_cursor(m, 0), 0);
        assertEq(_quiet(m, 0), 0);
        assertFalse(d.hook.moduleBusy(token), "nothing is owed enough to be paid yet");
    }

    /// @dev A market whose whole fee goes to holders, with `dust` holders at the listing minimum, `rich` holders with one million
    ///      tokens and alice with `aliceKeeps`.
    function _market(uint8 kind, string memory symbol, uint256 dust, uint256 rich, uint256 aliceKeeps) internal {
        (address t, MarketModule mod) = _launchLaneMix(symbol, kind, 0, 10_000);
        _setup(t, mod, dust, rich, aliceKeeps);
    }

    /// @dev Thirty holders with equal balances: alice and 29 others.
    function _equal(uint8 kind, string memory symbol) internal {
        _market(kind, symbol, 0, 29, RICH);
    }

    function _owed(uint256 i) internal view returns (uint256) {
        return RewardBase(token).withdrawable(0, list[i]);
    }

    function _balanceOf(address who) internal view returns (uint256) {
        return _quoteBalance(m.quote(), who);
    }

    function _assertOwedAtLeast(uint256 from, uint256 to, uint256 minimum) internal view {
        for (uint256 i = from; i < to; ++i) {
            assertGe(_owed(i), minimum);
        }
    }

    // ---------------------------------------------------------------- inside a trade: two holders, six entries

    function _tradeSizedRounds(uint8 kind, string memory symbol) internal {
        _equal(kind, symbol);
        uint256 min = m.minPayout();
        _credit(token, 30 * 3 * min);
        _assertOwedAtLeast(0, 30, min);
        uint256 holderReserve = _reserves(m).holder;
        for (uint256 round; round < 15; ++round) {
            assertEq(_cursor(m, 0), round * 2, "the cursor is where the last round stopped");
            uint256 owed0 = _owed(2 * round);
            uint256 owed1 = _owed(2 * round + 1);
            uint256 before0 = _balanceOf(list[2 * round]);
            uint256 before1 = _balanceOf(list[2 * round + 1]);
            (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
            assertTrue(worked);
            assertEq(f.rounds, 1, "one round");
            assertEq(f.paid.length, 2, "two holders, however many are owed");
            assertEq(f.paid[0], list[2 * round]);
            assertEq(f.paid[1], list[2 * round + 1]);
            assertEq(f.paidAmounts[0], owed0, "each is paid what it is owed");
            assertEq(f.paidAmounts[1], owed1);
            assertEq(_balanceOf(list[2 * round]) - before0, owed0);
            assertEq(_balanceOf(list[2 * round + 1]) - before1, owed1);
            assertEq(_owed(2 * round), 0);
            assertEq(_owed(2 * round + 1), 0);
            assertEq(_cursor(m, 0), (round * 2 + 2) % 30, "the cursor moved by the two entries scanned");
            holderReserve -= owed0 + owed1;
            assertEq(_reserves(m).holder, holderReserve);
        }
        assertEq(_cursor(m, 0), 0, "fifteen rounds made one pass over thirty holders");
        _assertCovered(token, _noAccounts());
    }

    function test_aTradeSizedRoundPaysTwoHoldersAndMovesTheCursorByTwoNative() public {
        _tradeSizedRounds(NATIVE, "HRN");
    }

    function test_aTradeSizedRoundPaysTwoHoldersAndMovesTheCursorByTwo18() public {
        _tradeSizedRounds(ERC18, "HR18");
    }

    function test_aTradeSizedRoundPaysTwoHoldersAndMovesTheCursorByTwo6() public {
        _tradeSizedRounds(ERC6, "HR6");
    }

    function test_aRoundInsideARealTradePaysAtMostTwoHoldersAndScansAtMostSix() public {
        _equal(NATIVE, "HRTRADE");
        uint256 min = m.minPayout();
        _credit(token, 30 * 3 * min);
        // A buy of a quarter of the largest possible job threshold is enough to carry the job.
        uint256 volume = m.startCap() * 250 / 10_000 / 4 + 1;
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token));
        _skip(2);
        vm.recordLogs();
        _buy(token, alice, volume);
        Facts memory f = _facts(vm.getRecordedLogs(), token);
        assertEq(f.rounds, 1, "the trade carried a holder round");
        assertGe(f.paid.length, 1);
        assertLe(f.paid.length, 2, "at most two holders inside a trade");
        assertEq(f.paid[0], list[0]);
        uint256 moved = _cursor(m, 0);
        assertEq(moved, f.paid.length, "every entry looked at was payable, so the cursor moved by the holders paid");
        assertLe(moved, 6);
    }

    function test_aRoundLooksAtSixEntriesAndFindsNobodyWhenNoneIsPayable() public {
        // Holder list: alice and seven holders at the listing minimum (owed almost nothing), then 22 rich holders.
        (address t, MarketModule mod) = _launchLaneMix("HRSCAN", NATIVE, 0, 10_000);
        _setup(t, mod, 7, 22, 10_000 ether);
        uint256 min = m.minPayout();
        _credit(token, 60 * min);
        for (uint256 i; i < 8; ++i) {
            assertLt(_owed(i), min, "alice and the small holders are owed less than the minimum");
        }
        _assertOwedAtLeast(8, 30, min);
        uint256 reserve = _reserves(m).holder;

        // First job: entries 0 to 5 are all below the minimum. Six entries are looked at, nobody is paid, the quiet count grows.
        (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
        assertTrue(worked);
        assertEq(f.rounds, 0, "nobody was payable in the first six entries");
        assertEq(_cursor(m, 0), 6, "six entries looked at");
        assertEq(_quiet(m, 0), 6, "and counted as quiet");
        assertEq(_reserves(m).holder, reserve);

        // Second job: entries 6 and 7 are below the minimum, 8 and 9 are payable. Four entries looked at, two holders paid, the quiet
        // count starts again.
        (worked, f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
        assertTrue(worked);
        assertEq(f.rounds, 1);
        assertEq(f.paid.length, 2);
        assertEq(f.paid[0], list[8]);
        assertEq(f.paid[1], list[9]);
        assertEq(_cursor(m, 0), 10);
        assertEq(_quiet(m, 0), 0, "a round that finds a payable holder resets the quiet count");
    }

    function test_aRoundThatFindsOnlyOneHolderInSixEntriesPaysThatOne() public {
        // Holder list: alice (rich), eight holders at the listing minimum, then 21 rich holders.
        (address t, MarketModule mod) = _launchLaneMix("HRONE", NATIVE, 0, 10_000);
        _setup(t, mod, 8, 21, RICH);
        uint256 min = m.minPayout();
        _credit(token, 60 * min);
        assertGe(_owed(0), min);
        for (uint256 i = 1; i < 9; ++i) {
            assertLt(_owed(i), min);
        }
        _assertOwedAtLeast(9, 30, min);

        (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
        assertTrue(worked);
        assertEq(f.paid.length, 1, "only alice was payable among entries 0 to 5");
        assertEq(f.paid[0], list[0]);
        assertEq(_cursor(m, 0), 6, "six entries looked at");
        assertEq(_quiet(m, 0), 0);

        (worked, f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
        assertTrue(worked);
        assertEq(f.paid.length, 2, "entries 6 to 8 are small; 9 and 10 are paid");
        assertEq(f.paid[0], list[9]);
        assertEq(f.paid[1], list[10]);
        assertEq(_cursor(m, 0), 11);
    }

    // ---------------------------------------------------------------- a poke with a large gas limit: 25 holders, 40 entries

    function _largePoke(uint8 kind, string memory symbol) internal {
        _equal(kind, symbol);
        uint256 min = m.minPayout();
        _credit(token, 30 * 3 * min);
        uint256 total;
        for (uint256 i; i < 30; ++i) {
            total += _owed(i);
        }
        uint256 reserve = _reserves(m).holder;
        (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
        assertTrue(worked);
        assertEq(f.rounds, 1);
        assertEq(f.paid.length, 25, "25 holders in one call");
        uint256 paid;
        for (uint256 i; i < 25; ++i) {
            assertEq(f.paid[i], list[i]);
            assertEq(_owed(i), 0);
            paid += f.paidAmounts[i];
        }
        assertEq(_cursor(m, 0), 25, "25 entries looked at, then the round was full");
        assertEq(_reserves(m).holder, reserve - paid);

        // The next large poke pays the last five and looks at the whole list (30 entries, fewer than 40).
        (worked, f) = _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
        assertTrue(worked);
        assertEq(f.paid.length, 5);
        for (uint256 i; i < 5; ++i) {
            assertEq(f.paid[i], list[25 + i]);
            paid += f.paidAmounts[i];
        }
        assertEq(paid, total, "every holder was paid what it was owed");
        assertEq(_cursor(m, 0), 25, "30 entries looked at from 25 wraps to 25");
        _assertCovered(token, _noAccounts());
    }

    function test_aPokeWithMuchGasPaysTwentyFiveHoldersInOneCallNative() public {
        _largePoke(NATIVE, "HLN");
    }

    function test_aPokeWithMuchGasPaysTwentyFiveHoldersInOneCall18() public {
        _largePoke(ERC18, "HL18");
    }

    function test_aPokeWithMuchGasPaysTwentyFiveHoldersInOneCall6() public {
        _largePoke(ERC6, "HL6");
    }

    function test_aLargeRoundLooksAtFortyEntriesWhenThereAreMore() public {
        // 49 holders: alice, 8 at the listing minimum, 40 rich. With nobody payable in the first 40 entries a large round scans 40.
        (address t, MarketModule mod) = _launchLaneMix("HR40", ERC18, 0, 10_000);
        _setup(t, mod, 48, 0, 10_000 ether);
        uint256 min = m.minPayout();
        _credit(token, min * 10);
        for (uint256 i; i < 49; ++i) {
            assertLt(_owed(i), min);
        }
        (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
        assertTrue(worked);
        assertEq(f.rounds, 0);
        assertEq(_cursor(m, 0), 40, "a large round looks at 40 entries");
        assertEq(_quiet(m, 0), 40);
        // A round inside a trade looks at 6.
        (worked, f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
        assertEq(_cursor(m, 0), (40 + 6) % 49, "a trade-sized round looks at 6");
    }

    // ---------------------------------------------------------------- trades alone pay everyone

    function test_everyHolderOwedTheMinimumIsPaidByTradesAlone() public {
        _equal(NATIVE, "HRALONE");
        uint256 min = m.minPayout();
        _credit(token, 30 * 3 * min);
        uint256 owedTotal;
        for (uint256 i; i < 30; ++i) {
            owedTotal += _owed(i);
        }
        uint256 volume = m.startCap() * 250 / 10_000 / 4 + 1;
        d.hook.wakeModule(token);
        uint256 paidTotal;
        uint256 rounds;
        uint256 trades;
        bool[] memory seen = new bool[](30);
        for (; trades < 80 && d.hook.moduleBusy(token); ++trades) {
            _skip(2);
            vm.recordLogs();
            _buy(token, alice, volume);
            Facts memory f = _facts(vm.getRecordedLogs(), token);
            assertLe(f.rounds, 1);
            assertLe(f.paid.length, 2, "never more than two holders inside a trade");
            rounds += f.rounds;
            for (uint256 i; i < f.paid.length; ++i) {
                paidTotal += f.paidAmounts[i];
                for (uint256 j; j < 30; ++j) {
                    if (list[j] != f.paid[i]) continue;
                    assertFalse(seen[j], "no holder is paid twice");
                    seen[j] = true;
                }
            }
        }
        assertFalse(d.hook.moduleBusy(token), "the trades ran the work to its end");
        for (uint256 j; j < 30; ++j) {
            assertTrue(seen[j], "every holder was paid");
            assertLt(_owed(j), min);
        }
        assertEq(paidTotal, owedTotal, "each was paid exactly what it was owed");
        assertGe(rounds, 15, "at most two per round, so at least fifteen rounds");
        _assertCovered(token, _noAccounts());
    }

    // ---------------------------------------------------------------- the idle rule

    /// @dev Thirty equal holders, each owed just under the minimum, after a large poke scanned the whole list and found nobody
    ///      payable: the stream is idle.
    function _idle() internal returns (uint256 min) {
        _equal(NATIVE, "HRIDLE");
        min = m.minPayout();
        uint256 extra = _owed(0);
        assertLt(extra, min);
        _credit(token, 30 * (min - 1 - extra));
        for (uint256 i; i < 30; ++i) {
            assertLt(_owed(i), min, "everyone is just under the minimum");
            assertGe(_owed(i) + 3, min);
        }
        (bool worked, Facts memory f) = _runJob(token);
        assertTrue(worked);
        assertEq(f.rounds, 0);
        assertEq(_quiet(m, 0), 30, "a whole pass found nobody payable");
        assertEq(_cursor(m, 0), 0);
        assertFalse(m.hasReadyWork(), "so the stream is idle");
        (worked,) = _runJob(token);
        assertFalse(worked, "and no job runs");
    }

    function test_afterAQuietPassNoScanRunsUntilAMinimumOfNewRewardsWasShared() public {
        uint256 min = _idle();
        uint256 restart = min * HOLDER_ROUND_RESTART;
        uint256 reserve = _reserves(m).holder;
        uint256 balance0 = list[0].balance;

        // The counter restarts from one unit, not zero, so it holds 1 now. Rewards of two units less than ten minimums bring it to one
        // unit less than that: the scan still does not restart, although every holder is now owed more than the minimum.
        assertEq(_fresh(m, 0), 1, "the counter keeps one unit after the last restart");
        _credit(token, restart - 2);
        assertEq(_fresh(m, 0), restart - 1, "counted since the scan was restarted, plus the kept unit");
        assertEq(_quiet(m, 0), 30, "the quiet count was not reset");
        assertEq(_reserves(m).holder, reserve + restart - 2);
        for (uint256 i; i < 30; ++i) {
            assertGe(_owed(i), min, "every holder has now crossed the minimum");
        }
        assertFalse(m.hasReadyWork(), "but the stream stays idle");
        (bool worked, Facts memory f) = _runJob(token);
        assertFalse(worked, "no job runs");
        assertEq(f.rounds, 0);
        (worked, f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
        assertFalse(worked);
        vm.prank(address(d.hook));
        assertFalse(m.work(), "work does nothing and reports none left");
        assertEq(_cursor(m, 0), 0, "no entry was looked at");
        assertEq(_quiet(m, 0), 30);
        assertEq(_reserves(m).holder, reserve + restart - 2);
        assertEq(list[0].balance, balance0);

        // One more unit brings the counter to exactly ten minimums: the scan restarts and pays.
        _credit(token, 1);
        assertEq(_quiet(m, 0), 0, "scanning resumes");
        assertEq(_fresh(m, 0), 1, "and the count starts again from one unit");
        assertTrue(m.hasReadyWork());
        (worked, f) = _runJob(token);
        assertTrue(worked);
        assertEq(f.paid.length, 25, "a holder who crossed the minimum is paid");
        assertEq(f.paid[0], list[0]);
        (worked, f) = _runJob(token);
        assertEq(f.paid.length, 5);
        for (uint256 i; i < 30; ++i) {
            assertLt(_owed(i), min);
        }
    }

    function test_newRewardsAddUpAcrossDistributionsBeforeTheScanRestarts() public {
        uint256 min = _idle();
        uint256 restart = min * HOLDER_ROUND_RESTART;
        uint256 quarter = restart / 4;
        _credit(token, quarter);
        _credit(token, quarter);
        assertEq(_fresh(m, 0), 2 * quarter + 1, "two distributions, plus the unit the counter keeps");
        assertEq(_quiet(m, 0), 30, "still idle after two small distributions");
        assertFalse(m.hasReadyWork());
        _credit(token, restart - 2 * quarter - 2);
        assertEq(_fresh(m, 0), restart - 1, "the third brings the counter to one unit below ten minimums");
        assertEq(_quiet(m, 0), 30, "still idle");
        assertFalse(m.hasReadyWork());
        _credit(token, 1);
        assertEq(_fresh(m, 0), 1, "one more brings the counter to ten minimums and it restarts from one unit");
        assertEq(_quiet(m, 0), 0, "and the scan restarts");
        assertTrue(m.hasReadyWork());
        (bool worked, Facts memory f) = _runJob(token);
        assertTrue(worked);
        assertEq(f.paid.length, 25);
    }

    function test_aHolderBelowTheMinimumCanClaimAtAnyTimeIncludingWhileTheStreamIsIdle() public {
        uint256 min = _idle();
        uint256 owed = _owed(7);
        assertLt(owed, min, "below the minimum, so no automatic payment will ever come for it");
        uint256 reserve = _reserves(m).holder;
        uint256 before = list[7].balance;
        vm.prank(list[7]);
        uint256 paid = m.claimAll(list[7]);
        assertEq(paid, owed, "claims exactly what it earned");
        assertEq(list[7].balance - before, owed);
        assertEq(_reserves(m).holder, reserve - owed);
        assertEq(_owed(7), 0);
        assertEq(_quiet(m, 0), 30, "the claim did not restart the scan");
        assertFalse(m.hasReadyWork());

        // Rewards that arrive while idle, still short of a minimum in total: the holder can claim those too.
        _credit(token, min / 2);
        assertEq(_quiet(m, 0), 30);
        uint256 owedNow = _owed(7);
        assertGt(owedNow, 0);
        before = list[7].balance;
        vm.prank(list[7]);
        paid = m.claimAll(list[7]);
        assertEq(paid, owedNow);
        assertEq(list[7].balance - before, owedNow);
        _assertCovered(token, _noAccounts());
    }

    function test_noScanRunsWhileTheHolderReserveIsBelowOneMinimum() public {
        // One holder; the module's holder reserve is one unit short of a minimum payout, and no scan has run.
        (address t, MarketModule mod) = _launchLaneMix("HRRES", NATIVE, 0, 10_000);
        _setup(t, mod, 0, 0, RICH);
        uint256 min = m.minPayout();
        _credit(token, min - 1 - _reserves(m).holder);
        assertEq(_reserves(m).holder, min - 1);
        assertFalse(m.hasReadyWork());
        vm.prank(address(d.hook));
        assertFalse(m.work(), "nothing to do and nothing left");
        assertEq(_cursor(m, 0), 0, "the list was not scanned");
        assertEq(_quiet(m, 0), 0, "and nothing was counted as quiet");
        (bool worked, Facts memory f) = _runJob(token);
        assertFalse(worked);
        assertEq(f.rounds, 0);

        // Ten units more: the reserve reaches the minimum and alice, owed at least that, is paid.
        _credit(token, 10);
        assertTrue(m.hasReadyWork());
        uint256 owed = _owed(0);
        assertGe(owed, min);
        (worked, f) = _runJob(token);
        assertTrue(worked);
        assertEq(f.paid.length, 1);
        assertEq(f.paid[0], alice);
        assertEq(f.paidAmounts[0], owed);
    }

    // ---------------------------------------------------------------- the escrow stream

    function test_theEscrowStreamIsPaidOutWithTheTradeSizedLimits() public {
        (address[] memory none, uint16[] memory noShares) = _none();
        (address t, MarketModule mod) = _launchModule("HRESC", NATIVE, 200, _cfgOf(10_000, 0, HANDLE, none, noShares));
        _setup(t, mod, 0, 29, RICH);
        uint256 min = m.minPayout();
        // Income before the claim window closes is held for the Social Handle on the escrow stream: shared, not yet payable.
        _credit(token, 30 * 3 * min);
        assertEq(_reserves(m).escrowWaiting, 0);
        assertGt(_reserves(m).escrowTotal, 30 * 3 * min);
        vm.warp(_socialOf(m).claimDeadline + 1);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(m.hasReadyWork(), "the closed window makes it payable");

        uint256 owedTotal;
        for (uint256 i; i < 30; ++i) {
            uint256 escrowOwed = RewardBase(token).withdrawable(1, list[i]);
            assertGe(escrowOwed, 3 * min);
            owedTotal += escrowOwed;
        }
        uint256 paidTotal;
        uint256 paidCount;
        uint256 pokes;
        bool[] memory seen = new bool[](30);
        // Trade-sized jobs only, no more than 100 of them: fifteen rounds of two on the escrow stream, with the other stream's
        // empty rounds between them, are far fewer.
        for (; pokes < 100 && paidCount < 30; ++pokes) {
            (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
            assertTrue(worked);
            assertLe(f.paid.length, 2, "two holders at most per round on the escrow stream too");
            for (uint256 i; i < f.paid.length; ++i) {
                paidTotal += f.paidAmounts[i];
                for (uint256 j; j < 30; ++j) {
                    if (list[j] != f.paid[i]) continue;
                    assertFalse(seen[j], "no holder is paid twice");
                    seen[j] = true;
                    ++paidCount;
                }
            }
        }
        assertEq(paidCount, 30, "every holder was paid its escrow share");
        assertLt(pokes, 100);
        for (uint256 j; j < 30; ++j) {
            assertEq(RewardBase(token).withdrawable(1, list[j]), 0);
        }
        assertEq(paidTotal, owedTotal);
        _assertCovered(token, _noAccounts());
    }

    /// @dev Everything on the escrow stream was paid out and the holder reserve is left with rounding dust below one minimum
    ///      payout. Asserted: every holder's escrow balance is zero, `hasReadyWork` is false, and a further job finds nothing to
    ///      do, so the hook does not keep the market marked busy for work that cannot run.
    function test_noWorkIsReportedAfterTheWholeEscrowWasPaidOut() public {
        (address[] memory none, uint16[] memory noShares) = _none();
        (address t, MarketModule mod) = _launchModule("HRESD", NATIVE, 200, _cfgOf(10_000, 0, HANDLE, none, noShares));
        _setup(t, mod, 0, 29, RICH);
        _credit(token, 30 * 3 * m.minPayout());
        vm.warp(_socialOf(m).claimDeadline + 1);
        vm.roll(vm.getBlockNumber() + 1);
        for (uint256 i; i < 15; ++i) {
            _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
        }
        for (uint256 j; j < 30; ++j) {
            assertEq(RewardBase(token).withdrawable(1, list[j]), 0, "everyone was paid");
        }
        assertLt(_reserves(m).holder, m.minPayout(), "only rounding dust is left");
        (bool worked,) = _runJob(token);
        assertFalse(m.hasReadyWork(), "nothing is left to pay, so no work is ready");
        (worked,) = _runJob(token);
        assertFalse(worked, "and a poke finds nothing to do");
    }
}
