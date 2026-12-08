// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {PendingBase} from "./PendingBase.sol";
import {HookQuote, ReenteringWallet} from "./PayActors.sol";

/// @dev A Creator Wallet paid in a quote token with a receive hook gets control while the module is paying it. With the balance written
///      after the payment, every way back into the module from that callback must be refused and no balance may change under it.
///      (A native payment gives the wallet only the 2,300 gas stipend, so it cannot call anything; that is covered by the attack tests.)
contract ModulePayReentryTest is PendingBase {
    /// @dev `ReentrancyGuardReentrantCall()` of the reentrancy guard the module inherits.
    bytes4 internal constant GUARD = 0x3ee5aeb5;

    address internal attackerWallet = makeAddr("attacker wallet");

    /// @dev A market on a hook token whose Creator Wallets are `w` and `wallet1`, half each. `launcher` launches it and so is the manager.
    function _market(ReenteringWallet w, address launcher) internal returns (HookQuote hq, address token, MarketModule m, uint256 income) {
        hq = new HookQuote();
        hq.setHooked(address(w), true);
        (address[] memory r, uint16[] memory s) = _two(address(w), 5_000, wallet1);
        vm.prank(launcher);
        (token,) = d.factory.launch(_token("REN"), _cfgFor(address(hq), 5_000 ether, 200, abi.encode(_wallets(10_000, 0, r, s))));
        _pastLaunchLimits();
        m = _module(token);
        w.configure(m, token, address(hq), attackerWallet);
        income = m.minPayout() * 10;
        _credit(token, income);
    }

    function _assertEveryEntryWasRefused(ReenteringWallet w) internal view {
        assertTrue(w.ran(), "the callback ran to the end");
        assertEq(w.succeeded(), 1 << 5, "only the fee notification, which does nothing while the module is busy, went through");
        for (uint256 i; i < 5; ++i) {
            assertEq(w.failureOf(i), GUARD, "refused by the reentrancy guard");
        }
        assertEq(w.failureOf(6), MarketModule.NotHook.selector, "work is for the hook only");
    }

    function test_aWalletCannotReachTheModuleDuringItsAutomaticPayment() public {
        ReenteringWallet w = new ReenteringWallet();
        (HookQuote hq, address token, MarketModule m, uint256 income) = _market(w, creator);
        w.arm();
        assertTrue(_job(token));
        _assertEveryEntryWasRefused(w);
        assertEq(hq.balanceOf(address(w)), income / 2 - 1, "paid once, less the unit");
        assertEq(m.payoutOwed(address(w)), 1);
        assertEq(hq.balanceOf(wallet1), 0, "the other wallet is paid by the next job");
        assertTrue(_job(token));
        assertEq(hq.balanceOf(wallet1), income / 2 - 1);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(hq.balanceOf(attackerWallet), 0);
        assertEq(_reserves(m).payout, 2);
        assertEq(hq.balanceOf(address(m)), 2, "the module holds exactly what it still owes");
        _assertQuoteExact(m);
    }

    function test_aManagerThatIsAlsoAWalletCannotChangeTheLaneInsideItsOwnPayment() public {
        ReenteringWallet w = new ReenteringWallet();
        (, address token, MarketModule m,) = _market(w, address(w));
        assertEq(m.manager(), address(w), "the wallet launched the market and manages it");
        // Past the 24 hours, so only the reentrancy guard, not the lock or the manager check, stands in the way.
        vm.warp(m.launchedAt() + 24 hours);
        w.arm();
        assertTrue(_job(token));
        _assertEveryEntryWasRefused(w);
        assertEq(m.recipientCount(), 2, "the wallets were not replaced");
        assertEq(m.recipientAt(0), address(w));
        assertEq(m.payoutShare(attackerWallet), 0);
        assertEq(m.manager(), address(w));
        assertFalse(RewardBase(token).rewardsOn(), "the lane was not given to holders");
        assertEq(_lanesOf(m).creatorTarget, 0);
        _assertQuoteExact(m);
    }

    function test_aClaimPaidToAHookTokenCannotBeRepeatedInsideTheClaim() public {
        ReenteringWallet w = new ReenteringWallet();
        (HookQuote hq, address token, MarketModule m, uint256 income) = _market(w, creator);
        w.arm();
        uint256 q = w.claimTo(m, address(w));
        assertEq(q, income / 2);
        _assertEveryEntryWasRefused(w);
        assertEq(hq.balanceOf(address(w)), income / 2, "paid once");
        assertEq(m.payoutOwed(address(w)), 0);
        assertEq(m.payoutOwed(wallet1), income / 2, "the other wallet's share is untouched");
        assertEq(_reserves(m).payout, income / 2);
        _assertQuoteExact(m);
        // The retry by the automatic lane pays the other wallet once.
        _jobsUntilIdle(token, 4);
        assertEq(hq.balanceOf(wallet1), income / 2 - 1);
        assertEq(m.payoutOwed(wallet1), 1);
        _assertQuoteExact(m);
    }
}
