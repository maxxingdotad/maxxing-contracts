// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {ModuleBase} from "./ModuleBase.sol";

/// @dev Behaviour of the module that the other module files do not pin down: the 3-day Social Handle window, the escrow
///      left out of the holder reserve while that window is open, `claimCreator` waking the hook, and the per-market payout minimum.
contract ModuleBehaviourTest is ModuleBase {
    uint256 internal constant VERIFIER_KEY = uint256(keccak256("verifier key"));
    bytes32 internal constant HANDLE = keccak256("@maxxing");

    address internal claimer = makeAddr("claimer");
    address internal token;
    MarketModule internal m;

    function setUp() public override {
        super.setUp();
        vm.prank(owner);
        d.marketModule.setVerifier(vm.addr(VERIFIER_KEY));
    }

    function _launchSocial(uint16 payout, uint16 reward) internal {
        (address[] memory r, uint16[] memory s) = _none();
        (token, m) = _launchModule("BSOC", NATIVE, 200, _cfgOf(payout, reward, HANDLE, r, s));
    }

    function _claim(address who) internal {
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(VERIFIER_KEY, m.verificationDigest(who, validUntil));
        vm.prank(who);
        m.claimCreator(validUntil, abi.encodePacked(r, s, v));
    }

    // ---------------------------------------------------------------- the 3-day window

    function test_theSocialHandleWindowIsThreeDaysFromLaunch() public {
        _launchSocial(10_000, 0);
        assertEq(m.claimWindow(), 3 days);
        (,,, uint64 deadline,,) = _socialFields();
        assertEq(deadline, m.launchedAt() + 3 days);
    }

    function _socialFields()
        internal
        view
        returns (bytes32 identity, address account, uint256 nonce, uint64 deadline, uint64 retryAfter, uint256 spare)
    {
        MarketModule.SocialState memory s = _socialOf(m);
        return (s.identityHash, s.payoutAccount, s.verificationNonce, s.claimDeadline, s.retryAfter, 0);
    }

    function test_aFirstClaimBetweenDayThreeAndDaySevenIsRefused() public {
        _launchSocial(10_000, 0);
        _skip(3 days + 1);
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(VERIFIER_KEY, m.verificationDigest(claimer, validUntil));
        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(MarketModule.ClaimWindowClosed.selector, m.launchedAt() + 3 days));
        m.claimCreator(validUntil, abi.encodePacked(r, s, v));
    }

    // ---------------------------------------------------------------- claimCreator wakes the hook

    function test_claimCreatorWakesTheHookSoTheNextJobPaysTheAccount() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 20);
        assertFalse(d.hook.moduleBusy(token), "idle before the claim: the escrow waits for its owner");
        uint256 escrow = _reserves(m).escrowTotal;
        assertGt(escrow, 0);
        _claim(claimer);
        assertTrue(d.hook.moduleBusy(token), "the claim marked the module busy");
        assertEq(claimer.balance, 0, "the claim itself pays nothing");
        assertTrue(_job(token));
        assertEq(claimer.balance, escrow, "the next job paid the escrow, now the account's balance");
        _assertCovered(token, _noAccounts());
    }

    // ---------------------------------------------------------------- escrow and the holder reserve

    function test_escrowIsNotHolderMoneyForJobsWhileTheWindowIsOpen() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 20);
        MarketModule.Reserves memory r = _reserves(m);
        assertGt(r.escrowTotal, m.minPayout(), "plenty of escrow, far above the minimum");
        assertEq(r.holder, r.escrowTotal, "it is all the holder reserve holds");
        assertFalse(m.hasReadyWork(), "an open window leaves the escrow out: nothing to pay holders yet");
        uint256 before = alice.balance;
        assertFalse(_job(token));
        assertEq(alice.balance, before, "no holder was paid from the escrow");
    }

    function test_theSameEscrowBecomesHolderWorkOnceTheWindowClosesUnclaimed() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 20);
        assertFalse(m.hasReadyWork());
        _skip(3 days + 1);
        assertTrue(m.hasReadyWork(), "after the deadline the escrow is the holders'");
        uint256 before = alice.balance;
        _jobsUntilIdle(token, 40);
        assertGt(alice.balance, before, "the holder was paid the unclaimed escrow");
        _assertCovered(token, _noAccounts());
    }

    function test_aVerifiedClaimDuringTheWindowKeepsTheEscrowFromHolders() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        uint256 escrow = _reserves(m).escrowTotal;
        _claim(claimer);
        _skip(3 days + 1);
        _jobsUntilIdle(token, 20);
        assertEq(claimer.balance, escrow, "the account was paid, not the holders");
        vm.prank(alice);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        m.claimAll(alice);
    }

    // ---------------------------------------------------------------- the payout minimum is fixed per market

    function test_aLaterMinimumChangeOnlyAffectsLaterLaunches() public {
        (, MarketModule first) = _launchLaneMix("MINA", NATIVE, 10_000, 0);
        uint256 before = first.minPayout();
        assertEq(before, START_CAP * 5 / 2_800, "$5 at the launch price");
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(10 ether);
        (, MarketModule second) = _launchLaneMix("MINB", NATIVE, 10_000, 0);
        assertEq(second.minPayout(), START_CAP * 10 / 2_800, "a later launch uses the new minimum");
        assertEq(first.minPayout(), before, "the first market keeps the amount fixed at its launch");
    }

    function test_onlyTheFactoryOwnerChangesTheMinimum() public {
        vm.prank(alice);
        vm.expectRevert();
        d.factory.setHolderPayoutMinimumUsd(1 ether);
    }
}
