// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MaxxingBase} from "../MaxxingBase.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {DebtHookQuote, DebtOpeningModule, DebtReceiver} from "./DebtActors.sol";

/// @dev A job pays people while the pool manager is unlocked. A receiver of the quote that opens a debt in the pool manager (a quote
///      token that calls its receiver can cause it) is stopped by the module itself: its automatic payment is undone and counts as a
///      failed payment, the amount stays owed, and the job and the trade go on. The hook's own job-level check (`JobLeftDebt`) is the
///      backstop for work that leaves a debt in any other way; the real module can no longer reach it, so it is tested with a stand-in
///      module on a hand-registered pool.
contract HookJobDebtTest is MaxxingBase {
    uint256 internal constant VOLUME = 100 ether;
    uint256 internal constant INCOME = 200 ether;

    DebtHookQuote internal hq;
    DebtReceiver internal bad;
    address internal wallet1 = makeAddr("wallet 1");
    address internal token;
    MarketModule internal m;

    function setUp() public override {
        super.setUp();
        hq = new DebtHookQuote();
        bad = new DebtReceiver(manager, address(hq));
        hq.setHooked(address(bad), true);
        hq.mint(alice, 1e30);
        hq.mint(bob, 1e30);
        address[] memory r = new address[](2);
        uint16[] memory s = new uint16[](2);
        (r[0], s[0]) = (address(bad), 5_000);
        (r[1], s[1]) = (wallet1, 5_000);
        bytes memory moduleConfig = abi.encode(MarketModule.Config(10_000, 0, bytes32(0), r, s));
        token = _launch(creator, "HDEBT", _cfgFor(address(hq), 5_000 ether, 200, moduleConfig));
        _pastLaunchLimits();
        m = _module(token);
        // A small trade, below the size that carries a job: the pool manager then holds some of the quote, which a receiver's `take`
        // needs.
        _buy(token, alice, 5 ether);
        _next();
        // Fee income handed to the module: both wallets are owed half of it.
        hq.mint(address(m), INCOME);
        m.onProjectFeeReceived(address(hq), INCOME);
        assertEq(m.payoutOwed(address(bad)), INCOME / 2);
        assertEq(m.payoutOwed(wallet1), INCOME / 2);
    }

    // ---------------------------------------------------------------- helpers

    function _count(Vm.Log[] memory logs, address emitter, bytes32 topic0, address account) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter || logs[i].topics[0] != topic0) continue;
            if (account != address(0) && logs[i].topics[2] != bytes32(uint256(uint160(account)))) continue;
            ++n;
        }
    }

    function _failedPayments(Vm.Log[] memory logs, address account) internal view returns (uint256) {
        return _count(logs, address(d.marketCore), MarketCore.AutoPayFailed.selector, account);
    }

    function _failedJobs(Vm.Log[] memory logs) internal view returns (uint256) {
        return _count(logs, address(d.hook), MaxxingHook.JobFailed.selector, address(0));
    }

    /// @dev A router buy that carries a job. Returns what the buy did.
    function _trade() internal returns (Vm.Log[] memory logs, uint256 got) {
        vm.recordLogs();
        got = _buy(token, alice, VOLUME);
        logs = vm.getRecordedLogs();
        _next();
    }

    /// @dev Trades until a trade carries the failed payment of `account`; returns that trade's logs.
    function _tradeUntilPaymentFails(address account) internal returns (Vm.Log[] memory logs) {
        for (uint256 i; i < 8; ++i) {
            uint256 got;
            (logs, got) = _trade();
            assertGt(got, 0, "the trade succeeded");
            if (_failedPayments(logs, account) != 0) return logs;
        }
        revert("no trade carried the payment");
    }

    /// @dev The module's quote balance covers everything it still owes, to the unit.
    function _assertModuleCoversItsReserves() internal view {
        (uint256 holder, uint256 payout, uint256 rewardWaiting,, uint256 escrowWaiting, uint256 creatorOwed) = m.reserves();
        assertEq(hq.balanceOf(address(m)), holder + payout + rewardWaiting + escrowWaiting + creatorOwed, "module covers its reserves");
    }

    // ---------------------------------------------------------------- the module stops a debt-opening receiver in a trade

    function test_aWalletThatOpensADebtFailsItsPaymentAndNotTheTradeOrTheJob() public {
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token), "the module has a payout waiting");
        bad.setArmed(true);
        Vm.Log[] memory logs = _tradeUntilPaymentFails(address(bad));
        assertEq(_failedPayments(logs, address(bad)), 1);
        assertEq(_failedJobs(logs), 0, "the failed payment is the module's own step: the hook's job did not fail");
        assertEq(hq.balanceOf(address(bad)), 0, "nothing was paid to the bad receiver");
        assertGe(m.payoutOwed(address(bad)), INCOME / 2, "the amount stays owed and claimable");
        assertTrue(bad.armed(), "the receiver's change of state was undone with the payment");
        assertEq(bad.debts(), 0);
        assertEq(bad.received(), 0);
        _assertModuleCoversItsReserves();
    }

    function test_afterTheFailedPaymentTheOtherWalletIsPaidAndTheBadOneWaitsOutItsCooldown() public {
        d.hook.wakeModule(token);
        bad.setArmed(true);
        _tradeUntilPaymentFails(address(bad));
        // The wallet cursor moved on: the next payment attempts go to the other wallet, and the bad receiver is not tried again
        // inside its cooldown.
        uint256 retries;
        for (uint256 i; i < 6 && hq.balanceOf(wallet1) == 0; ++i) {
            (Vm.Log[] memory logs,) = _trade();
            retries += _failedPayments(logs, address(bad));
        }
        assertEq(retries, 0, "no second attempt on the bad receiver inside the cooldown");
        assertGt(hq.balanceOf(wallet1), 0, "the other wallet was paid");
        assertEq(m.payoutOwed(wallet1), 1, "its payment leaves one unit owed");
        assertEq(hq.balanceOf(address(bad)), 0);
        _assertModuleCoversItsReserves();
    }

    function test_afterTheCooldownTheReceiverIsPaidOnceItStopsOpeningDebts() public {
        d.hook.wakeModule(token);
        bad.setArmed(true);
        _tradeUntilPaymentFails(address(bad));
        bad.setArmed(false);
        _skip(1 hours + 1);
        uint256 owedBad = m.payoutOwed(address(bad));
        for (uint256 i; i < 8 && hq.balanceOf(address(bad)) == 0; ++i) {
            // A trade can add module income that is credited to both wallets, so the amount owed is read right before each trade.
            owedBad = m.payoutOwed(address(bad));
            (Vm.Log[] memory logs,) = _trade();
            assertEq(_failedJobs(logs), 0);
        }
        assertGt(hq.balanceOf(address(bad)), 0, "the bad receiver was paid");
        assertGe(hq.balanceOf(address(bad)), owedBad - 1, "the amount owed at the time, less one unit");
        assertEq(m.payoutOwed(address(bad)), 1);
        assertEq(bad.received(), 1);
        assertEq(bad.debts(), 0);
    }

    // ---------------------------------------------------------------- on a poke

    function test_aPokeCountsTheFailedPaymentAsItsStepAndTheNextPokePaysTheOtherWallet() public {
        bad.setArmed(true);
        _skip(1);
        vm.recordLogs();
        bool worked = d.hook.poke(token);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // The job's first step may hand fees over or pay the platform queue; the module's own step then comes on a later poke.
        for (uint256 i; i < 4 && _failedPayments(logs, address(bad)) == 0; ++i) {
            _skip(1);
            vm.recordLogs();
            worked = d.hook.poke(token);
            logs = vm.getRecordedLogs();
        }
        assertTrue(worked, "a failed payment still counts as the job's step");
        assertEq(_failedPayments(logs, address(bad)), 1);
        assertEq(_failedJobs(logs), 0);
        assertEq(hq.balanceOf(address(bad)), 0);
        assertEq(m.payoutOwed(address(bad)), INCOME / 2);
        for (uint256 i; i < 4 && hq.balanceOf(wallet1) == 0; ++i) {
            _skip(1);
            d.hook.poke(token);
        }
        assertEq(hq.balanceOf(wallet1), INCOME / 2 - 1, "the other wallet is paid by a later poke");
        assertEq(m.payoutOwed(wallet1), 1);
        _assertModuleCoversItsReserves();
    }

    function test_theManagerCanTakeTheBadReceiverOffTheListAndTheOtherWalletIsPaid() public {
        bad.setArmed(true);
        d.hook.wakeModule(token);
        _tradeUntilPaymentFails(address(bad));
        _skip(1 days);
        address[] memory r = new address[](1);
        uint16[] memory s = new uint16[](1);
        (r[0], s[0]) = (wallet1, 10_000);
        vm.prank(creator);
        m.setRecipients(r, s);
        uint256 owedBad = m.payoutOwed(address(bad));
        assertGt(owedBad, 0, "what the bad receiver was owed stays claimable by it");
        for (uint256 i; i < 4 && hq.balanceOf(wallet1) == 0; ++i) {
            _skip(1);
            d.hook.poke(token);
        }
        assertGt(hq.balanceOf(wallet1), INCOME / 2 - 1, "the poke pays the one wallet that is left");
        assertEq(hq.balanceOf(address(bad)), 0);
        assertEq(m.payoutOwed(address(bad)), owedBad);
    }

    // ---------------------------------------------------------------- the hook's own job-level check

    /// @dev Registers a pool for a made-up token on the real hook the way the adapter and a launch factory would, with a stand-in
    ///      module whose work opens a debt, and returns the token.
    function _poolWithDebtOpeningModule() internal returns (address fake, DebtOpeningModule module_) {
        fake = makeAddr("made-up market token");
        module_ = new DebtOpeningModule(manager);
        // The pool manager needs a native balance for the stand-in's `take`.
        vm.deal(address(manager), address(manager).balance + 1 ether);
        PoolKey memory key = PoolKey(Currency.wrap(address(0)), Currency.wrap(fake), 0, 60, IHooks(address(d.hook)));
        vm.startPrank(address(d.adapter));
        bytes32 marketId = d.hook.registerOfficialPool(fake, address(0), key);
        manager.initialize(key, 79_228_162_514_264_337_593_543_950_336);
        vm.stopPrank();
        assertEq(marketId, PoolId.unwrap(PoolIdLibrary.toId(key)), "the hook registered the pool the manager initialized");
        assertTrue(d.marketCore.isRegistrar(address(d.factory)));
        vm.prank(address(d.factory));
        d.hook.configurePool(fake, marketId, address(module_), address(0), 0, 0, uint40(vm.getBlockTimestamp()), 1 ether, false);
    }

    function test_aJobThatLeavesADebtIsUndoneAndThePokeGoesOnWithoutIt() public {
        (address fake, DebtOpeningModule module_) = _poolWithDebtOpeningModule();
        _skip(1);
        vm.recordLogs();
        bool worked = d.hook.poke(fake);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(worked, "a failed job made no progress");
        assertEq(_failedJobs(logs), 1, "JobFailed was emitted");
        assertEq(module_.workCalls(), 0, "the module's own change of state was undone with the job");
        assertFalse(d.hook.moduleBusy(fake), "the busy flag is cleared");
    }

    function test_theJobLevelCheckFailsEveryPokeWhileTheModuleKeepsOpeningDebts() public {
        (address fake, DebtOpeningModule module_) = _poolWithDebtOpeningModule();
        for (uint256 i; i < 3; ++i) {
            _skip(1);
            vm.recordLogs();
            assertFalse(d.hook.poke(fake));
            assertEq(_failedJobs(vm.getRecordedLogs()), 1);
            // A poke marks the module busy again (it always reports work), so the job is tried again each time.
            assertFalse(d.hook.moduleBusy(fake));
        }
        assertEq(module_.workCalls(), 0);
    }
}
