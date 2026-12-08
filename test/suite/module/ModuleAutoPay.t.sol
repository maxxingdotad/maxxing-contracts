// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PendingBase} from "./PendingBase.sol";
import {DebtWallet, HookQuote} from "./PayActors.sol";

/// @dev Automatic ERC-20 payments of the module go through `autoPay`, a call to itself that is undone when the receiver leaves a pool
///      manager debt open (a quote token that calls its receiver on transfer makes that possible). The payment then counts as failed:
///      it stays claimable, the wallet gets the cooldown, and the job, the trade and the module's other work are not undone.
contract ModuleAutoPayTest is PendingBase {
    uint256 internal constant VOLUME = 100 ether;
    uint256 internal constant INCOME = 200 ether;

    HookQuote internal hq;
    DebtWallet internal bad;
    address internal token;
    MarketModule internal m;

    function setUp() public override {
        super.setUp();
        hq = new HookQuote();
        bad = new DebtWallet(manager, address(hq));
        hq.setHooked(address(bad), true);
        hq.mint(alice, 1e30);
        hq.mint(bob, 1e30);
    }

    /// @dev A wallets-only market on the hook token: the bad wallet first, `wallet1` second, half each. Then a small buy so the pool
    ///      manager holds some of the quote, which the receiver's `take` needs, and fee income handed to the module.
    function _walletMarket() internal {
        (address[] memory r, uint16[] memory s) = _two(address(bad), 5_000, wallet1);
        token = _launch(creator, "APAY", _cfgFor(address(hq), 5_000 ether, 200, abi.encode(_wallets(10_000, 0, r, s))));
        _pastLaunchLimits();
        m = _module(token);
        _buy(token, alice, 5 ether);
        _next();
        hq.mint(address(m), INCOME);
        m.onProjectFeeReceived(address(hq), INCOME);
        assertEq(m.payoutOwed(address(bad)), INCOME / 2);
        assertEq(m.payoutOwed(wallet1), INCOME / 2);
    }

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

    /// @dev Pokes until one carries the failed payment of `account` (a poke may first hand fees over or pay the platform queue).
    function _pokeUntilPaymentFails(address account) internal returns (Vm.Log[] memory logs, bool worked) {
        for (uint256 i; i < 6; ++i) {
            _skip(1);
            vm.recordLogs();
            worked = d.hook.poke(token);
            logs = vm.getRecordedLogs();
            if (_failedPayments(logs, account) != 0) return (logs, worked);
        }
        revert("no poke carried the payment");
    }

    // ---------------------------------------------------------------- a wallet that opens a debt, on a poke

    function test_aWalletThatOpensADebtFailsItsPaymentAndTheJobIsNotUndone() public {
        _walletMarket();
        bad.setArmed(true);
        (Vm.Log[] memory logs, bool worked) = _pokeUntilPaymentFails(address(bad));
        assertTrue(worked, "the failed payment counts as the job's step");
        assertEq(_failedPayments(logs, address(bad)), 1);
        assertEq(_failedJobs(logs), 0, "the hook's job did not fail: only the payment did");
        // The event: token, account, asset (the quote), amount owed less the unit.
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore) || logs[i].topics[0] != MarketCore.AutoPayFailed.selector) continue;
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(token))));
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(address(bad)))));
            assertEq(logs[i].topics[3], bytes32(uint256(uint160(address(hq)))));
            assertEq(abi.decode(logs[i].data, (uint256)), INCOME / 2 - 1);
            seen = true;
        }
        assertTrue(seen);
        // The module's own step of the job stayed: the cooldown and the cursor were written, nothing was paid.
        assertEq(m.payoutRetryAfter(address(bad)), vm.getBlockTimestamp() + 1 hours);
        assertEq(_walletCursor(m), 1, "the cursor moved on to the next wallet");
        assertEq(hq.balanceOf(address(bad)), 0, "nothing was paid to the receiver");
        assertEq(m.payoutOwed(address(bad)), INCOME / 2, "the amount stays owed and claimable");
        // The receiver's callback and its debt were undone with the payment.
        assertTrue(bad.armed(), "the receiver's change of state was undone");
        assertEq(bad.received(), 0);
        assertEq(bad.debts(), 0);
        assertEq(_reserves(m).payout, INCOME);
        assertEq(hq.balanceOf(address(m)), INCOME);
        _assertQuoteExact(m);
    }

    function test_theNextJobPaysTheNextWalletNormallyAndTheBadOneWaitsItsCooldown() public {
        _walletMarket();
        bad.setArmed(true);
        _pokeUntilPaymentFails(address(bad));
        // The next poke pays the other wallet: exactly the owed amount less the unit, once.
        uint256 paidBefore = hq.balanceOf(wallet1);
        assertEq(paidBefore, 0);
        for (uint256 i; i < 4 && hq.balanceOf(wallet1) == 0; ++i) {
            _skip(1);
            d.hook.poke(token);
        }
        assertEq(hq.balanceOf(wallet1), INCOME / 2 - 1);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(hq.balanceOf(address(bad)), 0, "the bad receiver was not tried again inside its cooldown");
        assertEq(bad.received(), 0);
        assertEq(_walletCursor(m), 0);
        _assertQuoteExact(m);
        // After the cooldown, once the receiver stops opening debts, it is paid in full less the unit.
        bad.setArmed(false);
        _skip(1 hours + 1);
        for (uint256 i; i < 4 && hq.balanceOf(address(bad)) == 0; ++i) {
            _skip(1);
            d.hook.poke(token);
        }
        assertEq(hq.balanceOf(address(bad)), INCOME / 2 - 1);
        assertEq(m.payoutOwed(address(bad)), 1);
        assertEq(bad.received(), 1, "the callback ran once, in the payment that went through");
        assertEq(bad.debts(), 0);
        assertEq(hq.balanceOf(wallet1) + hq.balanceOf(address(bad)) + 2, INCOME, "paid plus kept units equals the income");
        _assertQuoteExact(m);
    }

    // ---------------------------------------------------------------- inside a trade

    function test_aTradeThatCarriesTheFailedPaymentSucceedsAndKeepsTheModulesStep() public {
        _walletMarket();
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token), "the module has a payout waiting");
        bad.setArmed(true);
        Vm.Log[] memory logs;
        uint256 got;
        for (uint256 i; i < 8; ++i) {
            vm.recordLogs();
            got = _buy(token, alice, VOLUME);
            logs = vm.getRecordedLogs();
            _next();
            assertGt(got, 0, "the trade succeeded");
            if (_failedPayments(logs, address(bad)) != 0) break;
        }
        assertEq(_failedPayments(logs, address(bad)), 1, "a trade carried the payment");
        assertEq(_failedJobs(logs), 0, "the job was not undone");
        assertEq(hq.balanceOf(address(bad)), 0);
        assertGe(m.payoutOwed(address(bad)), INCOME / 2);
        assertEq(m.payoutRetryAfter(address(bad)) > 0, true, "the cooldown stayed");
        assertEq(bad.debts(), 0);
        assertEq(bad.received(), 0);
    }

    // ---------------------------------------------------------------- a holder that opens a debt

    function test_aHolderWhoseCallbackOpensADebtIsRecordedAsFailedAndTheOtherHolderIsPaid() public {
        (address[] memory none, uint16[] memory noShares) = _none();
        token = _launch(creator, "APAYH", _cfgFor(address(hq), 5_000 ether, 200, abi.encode(_wallets(0, 10_000, none, noShares))));
        _pastLaunchLimits();
        m = _module(token);
        _buy(token, alice, 5 ether);
        _next();
        vm.prank(alice);
        d.router.buyExactInput(token, 5 ether, 1, address(bad), vm.getBlockTimestamp(), address(0));
        _next();
        assertEq(m.quote(), address(hq));
        _credit(token, 100 * m.minPayout());
        uint256 owedAlice = _owedStream0(alice);
        uint256 owedBad = _owedStream0(address(bad));
        assertGe(owedAlice, m.minPayout());
        assertGe(owedBad, m.minPayout());
        uint256 aliceBefore = hq.balanceOf(alice);

        bad.setArmed(true);
        vm.recordLogs();
        for (uint256 i; i < 6 && m.assetOwed(address(bad), address(hq)) == 0; ++i) {
            _skip(1);
            d.hook.poke(token);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_failedPayments(logs, address(bad)), 1);
        assertEq(_failedJobs(logs), 0);
        assertEq(m.assetOwed(address(bad), address(hq)), owedBad, "the failed payout stays claimable, in full");
        assertEq(hq.balanceOf(address(bad)), 0);
        assertEq(hq.balanceOf(alice) - aliceBefore, owedAlice, "the other holder was paid in the same round");
        Facts memory f = _facts(logs, token);
        assertEq(f.paid.length, 1, "only the paid holder is in the round's event");
        assertEq(f.paid[0], alice);
        assertEq(f.paidAmounts[0], owedAlice);
        assertEq(bad.debts(), 0);
        assertTrue(bad.armed());
        assertGe(_reserves(m).holder, owedBad, "the holder reserve keeps the failed payout");
        _assertQuoteExact(m);
        // The holder claims it by hand, to any address.
        vm.prank(address(bad));
        assertEq(m.claimAsset(address(hq), wallet3), owedBad);
        assertEq(hq.balanceOf(wallet3), owedBad);
        assertEq(m.assetOwed(address(bad), address(hq)), 0);
    }

    function _owedStream0(address who) internal view returns (uint256) {
        return RewardView(token).withdrawable(0, who);
    }

    // ---------------------------------------------------------------- a receiver that does not open a debt

    function test_aReceiverWithACallbackThatOpensNoDebtIsPaidNormally() public {
        _walletMarket();
        bad.setArmed(false);
        for (uint256 i; i < 4 && hq.balanceOf(address(bad)) == 0; ++i) {
            _skip(1);
            d.hook.poke(token);
        }
        assertEq(hq.balanceOf(address(bad)), INCOME / 2 - 1, "the owed amount less the unit");
        assertEq(bad.received(), 1, "its callback ran inside the payment");
        assertEq(bad.debts(), 0);
        assertEq(m.payoutOwed(address(bad)), 1);
        assertEq(m.payoutRetryAfter(address(bad)), 0, "no cooldown after a good payment");
    }

    // ---------------------------------------------------------------- autoPay is the module's own call

    function test_autoPayCalledByAnyoneButTheModuleReverts() public {
        _walletMarket();
        uint256 aliceBalance = hq.balanceOf(alice);
        address[5] memory callers = [alice, creator, address(d.hook), address(d.ledger), address(d.takeover)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(MarketModule.Unauthorized.selector);
            m.autoPay(address(hq), callers[i], 1);
        }
        // The module itself is the caller only when it pays from its own work; the implementation is no market's module.
        vm.prank(alice);
        vm.expectRevert(MarketModule.Unauthorized.selector);
        d.marketModule.autoPay(address(hq), alice, 1);
        vm.prank(address(d.marketModule));
        vm.expectRevert(MarketModule.Unauthorized.selector);
        m.autoPay(address(hq), alice, 1);
        assertEq(hq.balanceOf(address(m)), INCOME, "nothing moved");
        assertEq(hq.balanceOf(alice), aliceBalance, "no caller received anything");
    }
}

interface RewardView {
    function withdrawable(uint8 stream, address account) external view returns (uint256);
}
