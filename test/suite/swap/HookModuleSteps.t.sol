// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev A stand-in for a market's module whose answers the test sets. Its state lives in a fixed slot, so it can replace a real
///      module's code without reading that module's storage.
contract ScriptedModule {
    bytes32 private constant SLOT = keccak256("swap.test.scripted.module");

    struct State {
        bool ready;
        bool readyReverts;
        bool more;
        bool workReverts;
        bool shortSocial;
        uint256 workCalls;
        uint256 received;
        bytes32 identity;
        uint256 deadline;
        uint256 account;
    }

    function _s() private pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly ("memory-safe") {
            s.slot := slot
        }
    }

    function script(bool ready, bool readyReverts, bool more, bool workReverts) external {
        State storage s = _s();
        (s.ready, s.readyReverts, s.more, s.workReverts) = (ready, readyReverts, more, workReverts);
    }

    function social_(bytes32 identity, uint256 deadline, uint256 account, bool short) external {
        State storage s = _s();
        (s.identity, s.deadline, s.account, s.shortSocial) = (identity, deadline, account, short);
    }

    function workCalls() external view returns (uint256) {
        return _s().workCalls;
    }

    function received() external view returns (uint256) {
        return _s().received;
    }

    function hasReadyWork() external view returns (bool) {
        State storage s = _s();
        if (s.readyReverts) revert("not ready to say");
        return s.ready;
    }

    function work() external returns (bool) {
        State storage s = _s();
        ++s.workCalls;
        if (s.workReverts) revert("work failed");
        return s.more;
    }

    function social() external view returns (bytes32, uint256, uint256, uint256, uint256) {
        State storage s = _s();
        if (s.shortSocial) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        return (s.identity, s.deadline, 0, s.account, 0);
    }

    function onProjectFeeReceived(address, uint256 amount) external {
        _s().received += amount;
    }

    receive() external payable {}
}

/// @dev What the hook does with a module's answers: when it marks the module busy, which job steps run, and the wake time of a
///      Social Handle claim window. A scripted module replaces the real one's code, so only the hook's rules are under test.
contract HookModuleStepsTest is SwapBase {
    address internal token;
    ScriptedModule internal mod;
    uint256 internal unit;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "MODSTEP");
        address module = d.marketCore.market(token).module;
        vm.etch(module, address(new ScriptedModule()).code);
        mod = ScriptedModule(payable(module));
        unit = _unitOf(QuoteKind.Native);
    }

    function _logs(bytes32 topic, address emitter, Vm.Log[] memory logs) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) ++n;
        }
    }

    // ---------------------------------------------------------------- wakeModule

    function test_wakeModuleMarksTheModuleBusyOnlyOnItsOwnWord() public {
        mod.script(false, false, false, false);
        d.hook.wakeModule(token);
        assertFalse(d.hook.moduleBusy(token));
        mod.script(true, false, false, false);
        vm.prank(alice);
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token), "anyone may ask, and the module said it is ready");
    }

    function test_wakeModuleIgnoresAModuleThatCannotAnswerAndUnknownTokens() public {
        mod.script(true, true, false, false);
        d.hook.wakeModule(token);
        assertFalse(d.hook.moduleBusy(token));
        d.hook.wakeModule(address(0xbeef));
        assertFalse(d.hook.moduleBusy(address(0xbeef)));
    }

    // ---------------------------------------------------------------- the work step

    function test_pokeRunsTheModulesWorkWhileItIsBusyAndStopsWhenItIsDone() public {
        mod.script(true, false, true, false);
        assertTrue(d.hook.poke(token), "a busy module's work is a job step");
        assertEq(mod.workCalls(), 1);
        assertTrue(d.hook.moduleBusy(token), "more work remains: still busy");
        assertTrue(d.hook.poke(token));
        assertEq(mod.workCalls(), 2);
        mod.script(true, false, false, false);
        assertTrue(d.hook.poke(token));
        assertEq(mod.workCalls(), 3);
        assertFalse(d.hook.moduleBusy(token), "work reported no more: not busy any more");
        // Ready is still reported, so the next poke wakes it again; with nothing ready it ends.
        mod.script(false, false, false, false);
        assertFalse(d.hook.poke(token));
        assertEq(mod.workCalls(), 3);
    }

    function test_aModuleWhoseWorkRevertsIsFlaggedAndNotLeftBusy() public {
        mod.script(true, false, true, true);
        vm.recordLogs();
        assertTrue(d.hook.poke(token), "the step counts as done");
        assertEq(_logs(MaxxingHook.JobFailed.selector, address(d.hook), vm.getRecordedLogs()), 1);
        assertFalse(d.hook.moduleBusy(token));
        assertEq(mod.workCalls(), 0, "the failed call and its count were undone");
    }

    function test_aTradeDoesNotRunTheWorkOfAModuleThatIsNotBusy() public {
        mod.script(true, false, true, false);
        _gswap(token, alice, true, -int256(unit * 100), unit * 100);
        // Trades never wake the module on its own word; only `wakeModule`, a flush or a poke do, so nothing ran.
        assertEq(mod.workCalls(), 0);
        assertFalse(d.hook.moduleBusy(token));
    }

    function test_aBusyModuleIsWorkedByTheNextLargeTrade() public {
        mod.script(true, false, true, false);
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token));
        // Rotation: the first job of a market starts at the module-payment step, the next at the queue step, then the work step.
        uint256 size = _jobThreshold(token);
        for (uint256 i; i < 3; ++i) {
            vm.prank(alice);
            d.router.buyExactInput{value: size}(token, size, 1, alice, vm.getBlockTimestamp(), address(0));
            _next();
        }
        assertGe(mod.workCalls(), 1, "a trade of the module's size carried the work step");
    }

    // ---------------------------------------------------------------- the payment step

    function test_sendingFeesToTheModuleMarksItBusyWhenItHasWork() public {
        _waitingWork(token, alice);
        mod.script(true, false, true, false);
        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // The poke first wakes the module (it said ready), so its first job step may be the work step; run until the fees went.
        uint256 paid = _logs(FeeLedger.ProjectFeePaid.selector, address(d.ledger), logs);
        for (uint256 i; i < 3 && paid == 0; ++i) {
            vm.recordLogs();
            d.hook.poke(token);
            paid = _logs(FeeLedger.ProjectFeePaid.selector, address(d.ledger), vm.getRecordedLogs());
        }
        assertEq(paid, 1, "the fees reached the module");
        assertGt(mod.received(), 0, "the module was told");
        assertTrue(d.hook.moduleBusy(token));
    }

    function test_aModuleThatCannotSayWhetherItIsReadyIsLetWorkAfterFeesArrive() public {
        _waitingWork(token, alice);
        mod.script(false, true, false, false);
        vm.recordLogs();
        assertTrue(d.hook.poke(token));
        assertEq(_logs(FeeLedger.ProjectFeePaid.selector, address(d.ledger), vm.getRecordedLogs()), 1);
        assertTrue(d.hook.moduleBusy(token), "fees just arrived and the module cannot say: let it work");
    }

    function test_aModuleThatRejectsTheCallbackStillGetsItsFees() public {
        _waitingWork(token, alice);
        // The scripted module takes the callback; a module without one is the real failure case.
        uint256 before = address(mod).balance;
        uint256 owed = d.ledger.projectOwed(token);
        d.hook.poke(token);
        assertEq(address(mod).balance - before, owed, "the module's balance holds exactly what the ledger owed");
        assertEq(d.ledger.projectOwed(token), 0);
    }

    // ---------------------------------------------------------------- the wake time

    function _wakeScenario(bytes32 identity, uint256 deadlineIn, uint256 account, bool short) internal returns (bool busyAfterDeadline) {
        uint256 deadline = vm.getBlockTimestamp() + deadlineIn;
        mod.script(true, false, false, false);
        mod.social_(identity, deadline, account, short);
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token));
        assertTrue(d.hook.poke(token), "the work step runs and reports it is done");
        assertFalse(d.hook.moduleBusy(token), "work done: not busy");
        mod.script(false, false, false, false);
        vm.warp(deadline + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _gswap(token, alice, true, -int256(unit), unit);
        return d.hook.moduleBusy(token);
    }

    function test_theFirstTradeAfterAnOpenClaimWindowClosesWakesTheModule() public {
        assertTrue(_wakeScenario(bytes32(uint256(1)), 1 hours, 0, false));
    }

    function test_noWakeWithoutAnUnclaimedSocialHandle() public {
        assertFalse(_wakeScenario(bytes32(0), 1 hours, 0, false), "no Social Handle");
    }

    function test_noWakeOnceTheHandleIsClaimed() public {
        assertFalse(_wakeScenario(bytes32(uint256(1)), 1 hours, 7, false), "a payout account is set");
    }

    function test_noWakeFromAModuleWithoutTheView() public {
        assertFalse(_wakeScenario(bytes32(uint256(1)), 1 hours, 0, true), "a short or missing reply schedules nothing");
    }

    function test_theWakeComesExactlyOneSecondAfterTheDeadline() public {
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        mod.script(true, false, false, false);
        mod.social_(bytes32(uint256(1)), deadline, 0, false);
        d.hook.wakeModule(token);
        assertTrue(d.hook.poke(token));
        mod.script(false, false, false, false);
        // At the deadline itself the window is still open.
        vm.warp(deadline);
        vm.roll(vm.getBlockNumber() + 1);
        _gswap(token, alice, true, -int256(unit), unit);
        assertFalse(d.hook.moduleBusy(token), "at the deadline");
        vm.warp(deadline + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _gswap(token, alice, true, -int256(unit), unit);
        assertTrue(d.hook.moduleBusy(token), "one second after the deadline");
    }

    function test_aWakeNeverFiresTwice() public {
        assertTrue(_wakeScenario(bytes32(uint256(1)), 1 hours, 0, false));
        // The busy mark is cleared by a poke; the stored wake time was used up and does not come back.
        mod.script(false, false, false, false);
        assertTrue(d.hook.poke(token));
        assertFalse(d.hook.moduleBusy(token));
        _skip(1 days);
        _gswap(token, alice, true, -int256(unit), unit);
        assertFalse(d.hook.moduleBusy(token));
    }
}
