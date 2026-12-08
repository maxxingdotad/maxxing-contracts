// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {SwapBase} from "./SwapBase.sol";
import {ScriptedModule} from "./HookModuleSteps.t.sol";

/// @dev The hook's two-step fee job with a scripted module: step 0 is `FeeLedger.payModule` (the market's creator fees to its
///      module), step 1 is the module's `work`. The two alternate, one step per trade or poke, and a step that finds nothing to
///      do falls through to the other. A module with no work left, or whose work failed, schedules a wake for an open Social
///      Handle claim window, as does `wakeModule`.
contract TwoStepJobsTest is SwapBase {
    address internal token;
    ScriptedModule internal mod;
    uint256 internal unit;
    uint256 internal threshold;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "TWOSTEP");
        address module = d.marketCore.market(token).module;
        vm.etch(module, address(new ScriptedModule()).code);
        mod = ScriptedModule(payable(module));
        unit = _unitOf(QuoteKind.Native);
        threshold = _jobThreshold(token);
    }

    function _count(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) ++n;
        }
    }

    /// @dev One router buy of `volume`; returns (module payments, hook job failures) among the logs.
    function _tradeOf(uint256 volume) internal returns (uint256 paid, uint256 failed) {
        vm.recordLogs();
        vm.prank(bob);
        d.router.buyExactInput{value: volume}(token, volume, 1, bob, vm.getBlockTimestamp(), address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        paid = _count(logs, address(d.ledger), FeeLedger.ProjectFeePaid.selector);
        failed = _count(logs, address(d.hook), MaxxingHook.JobFailed.selector);
        _next();
    }

    // ---------------------------------------------------------------- alternation

    function test_trades_alternateBetweenPayingTheModuleAndItsWork() public {
        _waitingWork(token, alice);
        mod.script(true, false, true, false);
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token));

        // First job of a market starts at step 0: the fees go to the module, and the job stops there.
        (uint256 paid,) = _tradeOf(threshold);
        assertEq(paid, 1, "trade 1: step 0 paid the module");
        assertEq(mod.workCalls(), 0, "and only that step ran");
        assertEq(d.ledger.projectOwed(token), 0);

        // Second job starts at step 1: the module's work, nothing paid.
        (paid,) = _tradeOf(threshold);
        assertEq(paid, 0, "trade 2: no payment");
        assertEq(mod.workCalls(), 1, "trade 2: step 1 worked the module");

        // Third job starts at step 0 again; the market's own fees are below the threshold, so it is not ready and falls through to
        // the work step.
        (paid,) = _tradeOf(threshold);
        assertEq(paid, 0, "trade 3: the fees were not ready");
        assertEq(mod.workCalls(), 2, "trade 3: the work step ran in its place");
    }

    function test_pokesAlternateTheSameWay() public {
        _waitingWork(token, alice);
        mod.script(true, false, true, false);

        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        assertEq(_count(vm.getRecordedLogs(), address(d.ledger), FeeLedger.ProjectFeePaid.selector), 1, "poke 1 pays the module");
        assertEq(mod.workCalls(), 0);

        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        assertEq(_count(vm.getRecordedLogs(), address(d.ledger), FeeLedger.ProjectFeePaid.selector), 0, "poke 2 pays nothing");
        assertEq(mod.workCalls(), 1, "poke 2 works the module");

        assertTrue(d.hook.poke(token));
        assertEq(mod.workCalls(), 2, "poke 3: payment not ready, work runs instead");
    }

    function test_aStepThatIsNotReadyDoesNotUseUpTheJob() public {
        // Nothing owed, module busy: the payment step has nothing to do, so the work step runs in the same job.
        mod.script(true, false, true, false);
        d.hook.wakeModule(token);
        assertTrue(d.hook.poke(token));
        assertEq(mod.workCalls(), 1);
    }

    function test_noStepRunsWhenNothingIsWaiting() public {
        mod.script(false, false, false, false);
        assertFalse(d.hook.poke(token), "no fees waiting and the module has no work");
        assertEq(mod.workCalls(), 0);
    }

    function test_theModulePaymentIsTheFullPendingAmountAndTellsTheModule() public {
        _waitingWork(token, alice);
        mod.script(true, false, true, false);
        uint256 owed = d.ledger.projectOwed(token);
        uint256 before = address(mod).balance;
        d.hook.poke(token);
        assertEq(address(mod).balance - before, owed, "the module got what the ledger owed");
        assertEq(mod.received(), owed, "and was told");
        assertEq(d.ledger.projectOwed(token), 0);
    }

    // ---------------------------------------------------------------- wakes

    function _openClaimWindow(uint256 deadlineIn) internal returns (uint256 deadline) {
        deadline = vm.getBlockTimestamp() + deadlineIn;
        mod.social_(bytes32(uint256(1)), deadline, 0, false);
    }

    function _smallBuyAt(uint256 timestamp) internal {
        vm.warp(timestamp);
        vm.roll(vm.getBlockNumber() + 1);
        _gswap(token, alice, true, -int256(unit), unit);
    }

    function test_wakeModuleSchedulesAWakeWhenTheModuleHasNoWorkButAnOpenClaimWindow() public {
        mod.script(false, false, false, false);
        uint256 deadline = _openClaimWindow(1 hours);
        d.hook.wakeModule(token);
        assertFalse(d.hook.moduleBusy(token), "no work yet");
        _smallBuyAt(deadline);
        assertFalse(d.hook.moduleBusy(token), "the window is open until the deadline itself");
        _smallBuyAt(deadline + 1);
        assertTrue(d.hook.moduleBusy(token), "the first trade after the window wakes the module");
    }

    function test_wakeModuleSchedulesNothingWithoutAClaimWindow() public {
        mod.script(false, false, false, false);
        mod.social_(bytes32(0), vm.getBlockTimestamp() + 1 hours, 0, false);
        d.hook.wakeModule(token);
        _smallBuyAt(vm.getBlockTimestamp() + 2 hours);
        assertFalse(d.hook.moduleBusy(token));
    }

    function test_aPaymentStepThatLeavesTheModuleWithNoWorkSchedulesAWake() public {
        _waitingWork(token, alice);
        uint256 deadline = _openClaimWindow(1 hours);
        mod.script(false, false, false, false);
        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        assertEq(_count(vm.getRecordedLogs(), address(d.ledger), FeeLedger.ProjectFeePaid.selector), 1);
        assertFalse(d.hook.moduleBusy(token), "the module said it has no work");
        _smallBuyAt(deadline + 1);
        assertTrue(d.hook.moduleBusy(token), "but the claim deadline wakes it");
    }

    function test_aWorkStepThatRunsOutSchedulesAWake() public {
        uint256 deadline = _openClaimWindow(1 hours);
        mod.script(true, false, false, false);
        d.hook.wakeModule(token);
        assertTrue(d.hook.poke(token), "the work step ran and reported it was done");
        assertFalse(d.hook.moduleBusy(token));
        mod.script(false, false, false, false);
        _smallBuyAt(deadline + 1);
        assertTrue(d.hook.moduleBusy(token));
    }

    function test_aWorkStepThatRevertsSchedulesAWakeAndReportsTheFailure() public {
        uint256 deadline = _openClaimWindow(1 hours);
        mod.script(true, false, true, true);
        d.hook.wakeModule(token);
        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        assertEq(_count(vm.getRecordedLogs(), address(d.hook), MaxxingHook.JobFailed.selector), 1);
        assertFalse(d.hook.moduleBusy(token));
        mod.script(false, false, false, false);
        _smallBuyAt(deadline + 1);
        assertTrue(d.hook.moduleBusy(token), "the wake still comes");
    }

    function test_aModuleAlreadyMarkedBusyIsLeftAloneByWakeModule() public {
        mod.script(true, false, true, false);
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token));
        // A second call neither reverts nor changes the flag, even if the module now says it has nothing.
        mod.script(false, false, false, false);
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token));
    }

    function test_wakeModuleOnAMarketWithoutAModuleDoesNothing() public {
        address plain = _marketOf(QuoteKind.Native, 0, "TWOPLAIN");
        d.hook.wakeModule(plain);
        assertFalse(d.hook.moduleBusy(plain));
    }
}
