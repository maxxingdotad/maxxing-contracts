// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev Fee jobs inside trades: no job on a small trade, a job on a larger one, `poke`, and the gas rules.
contract FeeJobsTest is SwapBase {
    address internal token;
    uint256 internal threshold;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "JOBS");
        threshold = _jobThreshold(token);
    }

    /// @dev A big first trade that puts the market's project fees above its threshold but skips the job for lack of gas.
    function _makeWorkWait() internal {
        _waitingWork(token, alice);
        assertGe(d.ledger.projectOwed(token), threshold, "project fees wait above the threshold");
        assertTrue(d.ledger.hasWork(token, address(0), threshold));
    }

    function _tradeWithLittleGas(uint256 amount) internal {
        _tradeWithLittleGas(token, alice, amount);
    }

    function _paidEvents(Vm.Log[] memory logs) internal view returns (uint256 count, uint256 amount) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.ledger) && logs[i].topics[0] == FeeLedger.ProjectFeePaid.selector) {
                ++count;
                amount += abi.decode(logs[i].data, (uint256));
            }
        }
    }

    // ---------------------------------------------------------------- the volume threshold

    function test_thresholdOfTheMarketIsASmallShareOfItsStartCap() public view {
        uint256 startCap = d.marketCore.market(token).startCap;
        assertGe(threshold, startCap * 65 / BPS);
        assertLe(threshold, startCap * 250 / BPS);
        assertEq(d.hook.JOB_TRADE_DIVISOR(), 4);
    }

    function test_aTradeBelowAQuarterOfTheThresholdRunsNoJob() public {
        _makeWorkWait();
        uint256 owedBefore = d.ledger.projectOwed(token);
        uint256 volume = threshold / 4 - 1;
        vm.recordLogs();
        vm.prank(bob);
        d.router.buyExactInput{value: volume}(token, volume, 1, bob, vm.getBlockTimestamp(), address(0));
        (uint256 paid,) = _paidEvents(vm.getRecordedLogs());
        assertEq(paid, 0, "no job on a trade of threshold / 4 - 1");
        assertGt(d.ledger.projectOwed(token), owedBefore, "the creator fee still accrues");
    }

    function test_aTradeOfAQuarterOfTheThresholdRunsTheWaitingJob() public {
        _makeWorkWait();
        uint256 owedBefore = d.ledger.projectOwed(token);
        uint256 volume = threshold / 4;
        vm.recordLogs();
        vm.prank(bob);
        d.router.buyExactInput{value: volume}(token, volume, 1, bob, vm.getBlockTimestamp(), address(0));
        (uint256 paid, uint256 amount) = _paidEvents(vm.getRecordedLogs());
        assertEq(paid, 1, "a job on a trade of threshold / 4");
        assertEq(amount, owedBefore + _creatorPart(volume), "the module gets everything accrued, this trade's creator part included");
        assertEq(d.ledger.projectOwed(token), 0);
    }

    function test_theSameThresholdAppliesToSellsByTheirQuoteOutput() public {
        _makeWorkWait();
        // A sell whose pool output is below a quarter of the threshold carries no job.
        uint256 tokens = ERC20Like(token).balanceOf(alice);
        vm.recordLogs();
        _gswap(token, alice, false, -int256(tokens / 10_000), 0);
        (uint256 paid,) = _paidEvents(vm.getRecordedLogs());
        assertEq(paid, 0);
        // A sell whose output is above it does, when the sender has the gas.
        _next();
        vm.recordLogs();
        _gswap(token, alice, false, -int256(tokens / 4), 0);
        (paid,) = _paidEvents(vm.getRecordedLogs());
        assertEq(paid, 1);
    }

    function test_noWorkWaitingMeansNoJobWhateverTheSize() public {
        // Fees below the threshold and nothing queued: a large trade finds nothing to run (its own fees go over the line and
        // are paid, so the trade is sized to stay under).
        uint256 volume = threshold * 20;
        vm.recordLogs();
        vm.prank(bob);
        d.router.buyExactInput{value: volume}(token, volume, 1, bob, vm.getBlockTimestamp(), address(0));
        (uint256 paid,) = _paidEvents(vm.getRecordedLogs());
        // 2% of 20x the threshold is 0.4 of the threshold: below it.
        assertEq(paid, 0);
        assertEq(d.ledger.projectOwed(token), _creatorPart(volume));
    }

    // ---------------------------------------------------------------- poke

    function test_pokeRunsTheWaitingJobWhateverTheVolume() public {
        _makeWorkWait();
        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        (uint256 paid, uint256 amount) = _paidEvents(vm.getRecordedLogs());
        assertEq(paid, 1);
        assertGe(amount, threshold);
        assertEq(d.ledger.projectOwed(token), 0);
    }

    function test_pokeReturnsFalseWhenNothingWaitsAndNeverReverts() public {
        assertFalse(d.hook.poke(token));
        assertFalse(d.hook.poke(token));
    }

    function test_pokeKeepsGoingUntilTheMarketsWorkIsDone() public {
        _makeWorkWait();
        uint256 paid;
        for (uint256 i; i < 12; ++i) {
            if (!d.hook.poke(token)) break;
            ++paid;
        }
        assertGe(paid, 1);
        assertFalse(d.hook.poke(token), "the work ends");
        assertFalse(d.hook.moduleBusy(token));
        assertEq(d.ledger.projectOwed(token), 0);
    }

    function test_pokeWithTooLittleGasRefusesWhileWorkWaits() public {
        _makeWorkWait();
        vm.expectRevert(MaxxingHook.GasLimitTooLow.selector);
        d.hook.poke{gas: 700_000}(token);
        // And with enough gas it runs.
        assertTrue(d.hook.poke(token));
    }

    function test_pokeWithLittleGasIsFineWhenNothingWaits() public {
        assertFalse(d.hook.poke{gas: 700_000}(token));
    }

    // ---------------------------------------------------------------- gas rules for trades

    function test_aTrustedRouterTradeWithTooLittleGasRevertsWhileAJobWaits() public {
        _makeWorkWait();
        uint256 volume = threshold;
        bytes memory expected = _wrapped(IHooks.afterSwap.selector, abi.encodeWithSelector(MaxxingHook.GasLimitTooLow.selector));
        vm.prank(bob);
        vm.expectRevert(expected);
        d.router.buyExactInput{value: volume, gas: 700_000}(token, volume, 1, bob, vm.getBlockTimestamp(), address(0));
        // With the gas the same trade runs the job.
        vm.prank(bob);
        d.router.buyExactInput{value: volume}(token, volume, 1, bob, vm.getBlockTimestamp(), address(0));
        assertEq(d.ledger.projectOwed(token), 0);
    }

    function test_aSmallTrustedRouterTradeWithLittleGasStillWorks() public {
        _makeWorkWait();
        // Below a quarter of the threshold no job would run, so the gas check does not apply.
        uint256 volume = threshold / 4 - 1;
        vm.prank(bob);
        (uint256 spent,) = d.router.buyExactInput{value: volume, gas: 700_000}(token, volume, 1, bob, vm.getBlockTimestamp(), address(0));
        assertEq(spent, volume);
    }

    function test_anUntrustedSenderWithLittleGasSkipsTheJobAndKeepsTheTrade() public {
        _makeWorkWait();
        uint256 owedBefore = d.ledger.projectOwed(token);
        _tradeWithLittleGas(threshold);
        assertGt(d.ledger.projectOwed(token), owedBefore, "the job was skipped and fees kept accruing");
    }

    function test_jobsGasConstantsAreTheDeployedOnes() public view {
        assertEq(d.hook.JOB_GAS(), 550_000);
        assertEq(d.hook.TRADE_GAS_RESERVE(), 250_000);
    }
}

interface ERC20Like {
    function balanceOf(address) external view returns (uint256);
}
