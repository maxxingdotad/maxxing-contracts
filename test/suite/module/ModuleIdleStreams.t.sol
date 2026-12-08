// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {PendingBase} from "./PendingBase.sol";

/// @dev After an unclaimed Social Handle's deadline, holder rounds alternate between the escrow stream (stream 1) and stream 0 only while
///      both still have holders to scan. A stream is idle once a full pass over the holder list found nobody payable on it, and an idle
///      stream is skipped. So a fully paid escrow stream costs one pass of rounds (here five trade-sized rounds of six entries over thirty
///      holders) and then never takes a round again, and with both streams idle nothing is scanned and `work` reports no more work.
///      The cursor and quiet count of a stream are private; they are read from storage, as in the holder round tests.
contract ModuleIdleStreamsTest is PendingBase {
    uint256 internal constant RICH = 1_000_000 ether;
    bytes32 internal constant HANDLE = keccak256("@maxxing");

    address internal token;
    MarketModule internal m;
    address[] internal list;

    function _community(string memory symbol) internal {
        (address[] memory none, uint16[] memory noShares) = _none();
        (token, m) = _launchModule(symbol, NATIVE, 200, _cfgOf(10_000, 0, HANDLE, none, noShares));
        list = _buildCommunity(token, 0, 29, RICH, RICH);
        d.ledger.flushProjectFees(token);
        _drainLedgerQueue(token);
    }

    /// @dev A Social Handle market (nobody claims it) with thirty equal holders, past its deadline, with the escrow stream fully paid. The
    ///      holder reserve is left with rounding dust, so no scan has run since the last escrow payment: the escrow stream has not had its
    ///      quiet pass yet.
    function _escrowPaidOut() internal {
        _community("IDLES");
        uint256 min = m.minPayout();
        _credit(token, 30 * 3 * min);
        assertGt(_reserves(m).escrowTotal, 30 * 3 * min, "income before the deadline is held on the escrow stream");
        vm.warp(_socialOf(m).claimDeadline + 1);
        vm.roll(vm.getBlockNumber() + 1);
        for (uint256 i; i < 15; ++i) {
            _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
        }
        for (uint256 j; j < 30; ++j) {
            assertEq(RewardBase(token).withdrawable(1, list[j]), 0, "everyone was paid its escrow share");
        }
        assertLt(_reserves(m).holder, min, "only rounding dust is left");
        assertEq(_quiet(m, 1), 0, "nothing has scanned the escrow stream since");
    }

    /// @dev Trade-sized jobs until a full pass of the escrow stream found nobody payable. Returns the jobs it took.
    function _untilEscrowIdle(uint256 max) internal returns (uint256 jobs) {
        while (_quiet(m, 1) < 30 && jobs < max) {
            _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
            ++jobs;
        }
        assertGe(_quiet(m, 1), 30, "the escrow stream is idle");
    }

    function test_onceTheEscrowStreamHasHadItsQuietPassEveryRoundIsAStreamZeroRound() public {
        _escrowPaidOut();
        uint256 min = m.minPayout();
        // Income after the deadline goes to the holders on stream 0.
        _credit(token, 30 * 3 * min);
        assertEq(_quiet(m, 0), 0, "new rewards restart the scan of stream 0");
        assertTrue(m.hasReadyWork());

        // The escrow stream takes rounds until one pass over the thirty holders found nobody: six entries a round, five rounds.
        uint256 jobs = _untilEscrowIdle(12);
        assertLe(jobs, 11, "stream 0 had the other rounds of that time");

        uint256 cursor1 = _cursor(m, 1);
        uint256 quiet1 = _quiet(m, 1);
        for (uint256 i; i < 8; ++i) {
            uint256 cursor0 = _cursor(m, 0);
            (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
            assertTrue(worked);
            assertEq(f.rounds, 1, "every round pays stream 0: none is spent on the idle escrow stream");
            assertEq(f.paid.length, 2, "two holders in a trade-sized round");
            assertEq(_cursor(m, 0), (cursor0 + 2) % 30, "stream 0 moves by the two holders it paid");
            assertEq(_cursor(m, 1), cursor1, "the escrow stream's cursor did not move");
            assertEq(_quiet(m, 1), quiet1, "its quiet count did not move");
        }
        _assertCovered(token, _noAccounts());
    }

    function test_theWholeNewIncomeIsPaidOutInTwentyTradeSizedJobsAtMost() public {
        _escrowPaidOut();
        uint256 min = m.minPayout();
        _credit(token, 30 * 3 * min);
        uint256 paidCount;
        uint256 jobs;
        bool[] memory seen = new bool[](30);
        for (; jobs < 22 && paidCount < 30; ++jobs) {
            (, Facts memory f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
            for (uint256 k; k < f.paid.length; ++k) {
                for (uint256 j; j < 30; ++j) {
                    if (list[j] != f.paid[k]) continue;
                    assertFalse(seen[j], "no holder is paid twice");
                    seen[j] = true;
                    ++paidCount;
                }
            }
        }
        assertEq(paidCount, 30, "all thirty holders were paid");
        assertLe(jobs, 20, "fifteen rounds of two holders on stream 0 and the five rounds of the escrow stream's one quiet pass");
        assertGe(_quiet(m, 1), 30);
    }

    function test_withBothStreamsIdleNothingIsScannedAndWorkReportsNone() public {
        _escrowPaidOut();
        uint256 min = m.minPayout();
        // Pay stream 0 out (large pokes also give the escrow stream its quiet pass), then share a little more than one minimum payout among
        // thirty holders: the reserve reaches the minimum, but nobody is owed enough, so a pass finds nobody on stream 0 as well.
        _credit(token, 30 * 3 * min);
        for (uint256 i; i < 8; ++i) {
            _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
        }
        assertGe(_quiet(m, 1), 30, "the escrow stream is idle");
        _credit(token, min);
        assertGe(_reserves(m).holder, min, "the holder reserve reaches the minimum, so the guard on it does not decide");
        assertEq(_quiet(m, 0), 0);
        for (uint256 i; i < 8 && _quiet(m, 0) < 30; ++i) {
            _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
        }
        assertGe(_quiet(m, 0), 30, "stream 0 is idle");
        assertGe(_quiet(m, 1), 30, "and so is the escrow stream");
        assertGe(_reserves(m).holder, min);
        assertFalse(m.hasReadyWork(), "nothing is ready");

        uint256[4] memory before = [_cursor(m, 0), _quiet(m, 0), _cursor(m, 1), _quiet(m, 1)];
        for (uint256 i; i < 3; ++i) {
            vm.prank(address(d.hook));
            assertFalse(m.work(), "work reports no more work");
            (bool worked,) = _runJobWithGas(token, GAS_OF_A_LARGE_POKE);
            assertFalse(worked, "a poke finds nothing to do");
        }
        assertEq(_cursor(m, 0), before[0], "no scan of stream 0");
        assertEq(_quiet(m, 0), before[1]);
        assertEq(_cursor(m, 1), before[2], "no scan of the escrow stream");
        assertEq(_quiet(m, 1), before[3]);
        assertFalse(d.hook.moduleBusy(token));
    }

    function test_whileBothStreamsStillHaveHoldersToScanTheRoundsAlternate() public {
        _community("IDLEA");
        uint256 min = m.minPayout();
        _credit(token, 30 * 3 * min);
        vm.warp(_socialOf(m).claimDeadline + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _credit(token, 30 * 3 * min);

        // Both streams are owed: one round on each in turn, and both cursors advance.
        uint256 cursor0 = _cursor(m, 0);
        uint256 cursor1 = _cursor(m, 1);
        uint256 rounds0;
        uint256 rounds1;
        for (uint256 i; i < 6; ++i) {
            uint256 b0 = _cursor(m, 0);
            uint256 b1 = _cursor(m, 1);
            (bool worked, Facts memory f) = _runJobWithGas(token, GAS_OF_A_TRADE_JOB);
            assertTrue(worked);
            assertEq(f.rounds, 1);
            bool moved0 = _cursor(m, 0) != b0;
            bool moved1 = _cursor(m, 1) != b1;
            assertTrue(moved0 != moved1, "one stream per round");
            if (moved0) ++rounds0;
            else ++rounds1;
        }
        assertEq(rounds0, 3, "stream 0 had every second round");
        assertEq(rounds1, 3, "and so did the escrow stream");
        assertEq(_cursor(m, 0), cursor0 + 6, "three rounds of two holders");
        assertEq(_cursor(m, 1), cursor1 + 6);
    }
}
