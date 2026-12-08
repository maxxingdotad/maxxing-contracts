// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {ModuleBase} from "./ModuleBase.sol";
import {RevertingWallet} from "./ModuleFailures.t.sol";

/// @dev The Social Handle payout lane: escrow before a verified claim, the claim with the verifier's signature, the claim window and
///      what happens to the escrow when it closes unclaimed.
contract ModuleSocialTest is ModuleBase {
    uint256 internal constant VERIFIER_KEY = uint256(keccak256("social verifier key"));
    bytes32 internal constant HANDLE = keccak256("@maxxing");

    address internal claimer = makeAddr("claimer");
    address internal token;
    MarketModule internal m;

    function setUp() public override {
        super.setUp();
        // The verifier is read from the implementation, so one change there covers every market.
        vm.prank(owner);
        d.marketModule.setVerifier(vm.addr(VERIFIER_KEY));
    }

    function _launchSocial(uint16 payout, uint16 reward) internal {
        (address[] memory r, uint16[] memory s) = _none();
        (token, m) = _launchModule("SOCIAL", NATIVE, 200, _cfgOf(payout, reward, HANDLE, r, s));
    }

    function _sign(address account, uint64 validUntil) internal view returns (bytes memory) {
        return _signWith(VERIFIER_KEY, m, account, validUntil);
    }

    function _signWith(uint256 key, MarketModule module, address account, uint64 validUntil) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, module.verificationDigest(account, validUntil));
        return abi.encodePacked(r, s, v);
    }

    function _until() internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp() + 1 days);
    }

    function _claim(address who, bytes memory sig, uint64 validUntil) internal {
        vm.prank(who);
        m.claimCreator(validUntil, sig);
    }

    // ---------------------------------------------------------------- state

    function test_aSocialHandleMarketHasNoManagerAndAClaimWindow() public {
        _launchSocial(10_000, 0);
        MarketModule.SocialState memory s = _socialOf(m);
        assertEq(s.identityHash, HANDLE);
        assertEq(s.claimDeadline, m.launchedAt() + 3 days);
        assertEq(s.payoutAccount, address(0));
        assertEq(s.verificationNonce, 0);
        assertEq(m.manager(), address(0));
        assertEq(m.recipientCount(), 0);
        assertTrue(_lanesOf(m).hasRewardToken);
        assertEq(RewardFeatures(token).features(), 1 | 4, "rewards and the escrow stream, no votes");
    }

    // ---------------------------------------------------------------- escrow before the claim

    function test_incomeWithNoHoldersWaitsAsEscrowWaiting() public {
        _launchSocial(10_000, 0);
        _credit(token, 1 ether);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.escrowWaiting, 1 ether);
        assertEq(r.escrowTotal, 0);
        assertEq(r.creatorOwed, 0);
    }

    function test_incomeWithHoldersIsHeldOnTheEscrowStream() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        MarketModule.Reserves memory r = _reserves(m);
        assertGe(r.escrowTotal, 1 ether, "the escrow includes this income and the creator part of the buy");
        assertEq(r.escrowWaiting, 0);
        assertEq(r.creatorOwed, 0);
        assertEq(r.holder, r.escrowTotal, "held inside the holder reserve until it is claimed or expires");
        // Holders cannot take it during the window.
        vm.prank(alice);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        m.claimAll(alice);
    }

    function test_theOtherLanesRunWhileTheHandleIsUnclaimed() public {
        _launchSocial(5_000, 5_000);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 2 ether);
        _jobsUntilIdle(token, 20);
        assertGt(alice.balance, 1_000_000 ether - 1 ether, "the reward half was paid to the holder");
        assertEq(_reserves(m).creatorOwed, 0);
    }

    // ---------------------------------------------------------------- the claim

    function test_aValidClaimMovesTheEscrowToTheAccountAndItIsPaid() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        uint256 escrow = _reserves(m).escrowTotal;
        uint256 holderBefore = _reserves(m).holder;
        uint64 validUntil = _until();
        _claim(claimer, _sign(claimer, validUntil), validUntil);
        MarketModule.SocialState memory s = _socialOf(m);
        assertEq(s.payoutAccount, claimer);
        assertEq(s.verificationNonce, 1);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.creatorOwed, escrow);
        assertEq(r.escrowTotal, 0);
        assertEq(r.holder, holderBefore - escrow);
        vm.expectEmit(true, true, false, true, address(d.marketCore));
        emit CreatorPaid(token, claimer, escrow);
        m.payCreator();
        assertEq(claimer.balance, escrow, "the whole escrow was paid to the verified account");
        assertEq(_reserves(m).creatorOwed, 0);
        _assertCovered(token, _noAccounts());
    }

    event CreatorPaid(address indexed token, address indexed payoutAccount, uint256 amount);

    function test_incomeAfterTheClaimGoesStraightToTheAccount() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        _claim(claimer, _sign(claimer, validUntil), validUntil);
        _credit(token, 1 ether);
        assertEq(_reserves(m).creatorOwed, 1 ether);
        assertTrue(_job(token));
        assertEq(claimer.balance, 1 ether, "the automatic lane paid the verified account");
    }

    function test_theClaimEscrowWaitingWithNoHoldersIsAlsoMoved() public {
        _launchSocial(10_000, 0);
        _credit(token, 1 ether);
        uint64 validUntil = _until();
        _claim(claimer, _sign(claimer, validUntil), validUntil);
        assertEq(_reserves(m).creatorOwed, 1 ether);
        assertEq(_reserves(m).escrowWaiting, 0);
    }

    function test_theAccountCanBeMovedWithANewSignatureAndTheBalanceFollows() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        _claim(claimer, _sign(claimer, validUntil), validUntil);
        _credit(token, 0.001 ether); // below the payout minimum: waits
        assertEq(_reserves(m).creatorOwed, 0.001 ether);
        // The old account's balance goes to the new account; later, even after the window.
        _skip(30 days);
        address second = makeAddr("second payout account");
        uint64 later = _until();
        _claim(second, _sign(second, later), later);
        assertEq(_socialOf(m).payoutAccount, second);
        assertEq(_socialOf(m).verificationNonce, 2);
        m.payCreator();
        assertEq(second.balance, 0.001 ether);
        assertEq(claimer.balance, 0);
    }

    function test_claimAllPaysTheVerifiedAccountItsBalance() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        _claim(claimer, _sign(claimer, validUntil), validUntil);
        _credit(token, 5);
        vm.prank(claimer);
        uint256 q = m.claimAll(claimer);
        assertEq(q, 5);
        assertEq(claimer.balance, 5);
    }

    // ---------------------------------------------------------------- refused claims

    function test_aSignatureFromAnotherSignerIsRefused() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        bytes memory sig = _signWith(uint256(keccak256("someone else")), m, claimer, validUntil);
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, sig);
    }

    function test_aSignatureForAnotherAccountIsRefused() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        bytes memory sig = _sign(alice, validUntil);
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, sig);
    }

    function test_aSignatureWithAnotherValidUntilIsRefused() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        bytes memory sig = _sign(claimer, validUntil);
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil + 1, sig);
    }

    function test_anExpiredSignatureIsRefused() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 100);
        bytes memory sig = _sign(claimer, validUntil);
        _skip(101);
        vm.prank(claimer);
        vm.expectRevert(MarketModule.VerificationExpired.selector);
        m.claimCreator(validUntil, sig);
    }

    function test_aSignatureIsAcceptedUpToItsLastSecond() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 100);
        bytes memory sig = _sign(claimer, validUntil);
        _skip(100);
        assertEq(vm.getBlockTimestamp(), validUntil);
        _claim(claimer, sig, validUntil);
        assertEq(_socialOf(m).payoutAccount, claimer);
    }

    function test_malformedSignaturesAreRefused() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        bytes32 digest = m.verificationDigest(claimer, validUntil);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(VERIFIER_KEY, digest);
        // Wrong length.
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, abi.encodePacked(r, s));
        // A recovery id other than 27 or 28.
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, abi.encodePacked(r, s, uint8(v - 27)));
        // The malleable twin (high s, flipped v) of a valid signature.
        bytes32 flippedS = bytes32(0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141 - uint256(s));
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, abi.encodePacked(r, flippedS, v == 27 ? uint8(28) : uint8(27)));
        // Empty.
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, "");
        // The genuine one still works.
        _claim(claimer, abi.encodePacked(r, s, v), validUntil);
    }

    function test_aUsedSignatureCannotBeReplayed() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        bytes memory sig = _sign(claimer, validUntil);
        _claim(claimer, sig, validUntil);
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, sig);
        // A signature made for the first account also stays dead after a move to a second account and back.
        address second = makeAddr("second");
        _claim(second, _sign(second, validUntil), validUntil);
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, sig);
    }

    function test_aSignatureOfAnotherMarketModuleIsRefused() public {
        _launchSocial(10_000, 0);
        MarketModule first = m;
        address firstToken = token;
        _launchSocial(10_000, 0);
        assertTrue(address(first) != address(m));
        uint64 validUntil = _until();
        bytes memory sig = _signWith(VERIFIER_KEY, first, claimer, validUntil);
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, sig);
        // It is good on the market it was made for.
        vm.prank(claimer);
        first.claimCreator(validUntil, sig);
        assertEq(_socialOfModule(first).payoutAccount, claimer);
        assertTrue(firstToken != token);
    }

    function _socialOfModule(MarketModule module) internal view returns (MarketModule.SocialState memory s) {
        (s.identityHash, s.claimDeadline, s.retryAfter, s.payoutAccount, s.verificationNonce) = module.social();
    }

    function test_aSignatureOfTheOldVerifierStopsWorkingWhenItChanges() public {
        _launchSocial(10_000, 0);
        uint64 validUntil = _until();
        bytes memory sig = _sign(claimer, validUntil);
        address next = vm.addr(uint256(keccak256("next verifier")));
        vm.prank(owner);
        d.marketModule.setVerifier(next);
        assertEq(m.verifier(), next, "a clone follows the implementation's verifier");
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidSignature.selector);
        m.claimCreator(validUntil, sig);
    }

    function test_theFirstClaimAfterTheWindowIsRefused() public {
        _launchSocial(10_000, 0);
        uint64 deadline = _socialOf(m).claimDeadline;
        _skip(3 days + 1);
        uint64 validUntil = _until();
        bytes memory sig = _sign(claimer, validUntil);
        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(MarketModule.ClaimWindowClosed.selector, deadline));
        m.claimCreator(validUntil, sig);
    }

    function test_theFirstClaimOnTheLastSecondOfTheWindowIsAccepted() public {
        _launchSocial(10_000, 0);
        uint64 deadline = _socialOf(m).claimDeadline;
        vm.warp(deadline);
        uint64 validUntil = _until();
        _claim(claimer, _sign(claimer, validUntil), validUntil);
        assertEq(_socialOf(m).payoutAccount, claimer);
    }

    function test_claimAndPayRevertOnAMarketWithoutAHandle() public {
        (address plainToken, MarketModule plain) = _launchLaneMix("NOHANDLE", NATIVE, 10_000, 0);
        assertTrue(plainToken != address(0));
        vm.prank(claimer);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        plain.claimCreator(uint64(vm.getBlockTimestamp() + 1), new bytes(65));
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        plain.payCreator();
    }

    function test_payCreatorBeforeAnyClaimIsRefused() public {
        _launchSocial(10_000, 0);
        _credit(token, 1 ether);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        m.payCreator();
    }

    // ---------------------------------------------------------------- an account that cannot receive

    function test_anAccountThatCannotReceiveStillKeepsItsClaim() public {
        _launchSocial(10_000, 0);
        RevertingWallet bad = new RevertingWallet();
        _credit(token, 1 ether);
        uint64 validUntil = _until();
        bytes memory sig = _sign(address(bad), validUntil);
        vm.prank(address(bad));
        m.claimCreator(validUntil, sig);
        assertEq(_socialOf(m).payoutAccount, address(bad), "the verification stands");
        assertEq(_reserves(m).creatorOwed, 1 ether);
        // Automatic payment fails quietly and backs off for an hour.
        _job(token);
        assertEq(_reserves(m).creatorOwed, 1 ether);
        assertEq(_socialOf(m).retryAfter, vm.getBlockTimestamp() + 1 hours);
        vm.expectRevert(MarketModule.TransferFailed.selector);
        m.payCreator();
        assertEq(_reserves(m).creatorOwed, 1 ether, "the failed payment changed nothing");
        // The account can still move to one that receives.
        _claim(claimer, _sign(claimer, validUntil), validUntil);
        m.payCreator();
        assertEq(claimer.balance, 1 ether);
    }

    // ---------------------------------------------------------------- the window closes unclaimed

    function test_escrowGoesToHoldersAfterTheWindowIfNobodyClaimed() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        _next();
        _buy(token, bob, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        uint256 escrow = _reserves(m).escrowTotal;
        assertGt(escrow, 1 ether);
        _skip(3 days + 1);
        uint256 a0 = alice.balance;
        uint256 b0 = bob.balance;
        vm.prank(alice);
        uint256 qa = m.claimAll(alice);
        vm.prank(bob);
        uint256 qb = m.claimAll(bob);
        assertEq(alice.balance - a0, qa);
        assertEq(bob.balance - b0, qb);
        assertGt(qa, 0);
        assertGt(qb, 0);
        assertApproxEqAbs(qa + qb, escrow, 2, "the holders together received the escrow");
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.creatorOwed, 0);
        _assertCovered(token, _noAccounts());
    }

    function test_theHookIsWokenWhenTheWindowClosesSoTheEscrowIsPaidOut() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 10);
        _skip(3 days + 1);
        uint256 a0 = alice.balance;
        // A trade after the deadline marks the module busy; the jobs then pay the holder the escrow it earned.
        _buy(token, bob, 1 ether);
        d.ledger.flushProjectFees(token);
        _jobsUntilIdle(token, 40);
        assertGt(alice.balance, a0, "the holder was paid the expired escrow automatically");
        _assertCovered(token, _noAccounts());
    }

    function test_incomeAfterTheWindowGoesToHolderRewards() public {
        _launchSocial(10_000, 0);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _skip(3 days + 1);
        _credit(token, 1 ether);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.creatorOwed, 0);
        assertEq(r.escrowTotal, 0);
        assertEq(r.escrowWaiting, 0);
        assertGe(r.holder + r.rewardWaiting, 1 ether, "the payout share became a holder reward");
    }

    // ---------------------------------------------------------------- verifier changes

    function test_setVerifierIsOnlyForTheGovernorsOwnerOnTheImplementation() public {
        _launchSocial(10_000, 0);
        address next = makeAddr("next verifier");
        vm.prank(alice);
        vm.expectRevert(MarketModule.Unauthorized.selector);
        d.marketModule.setVerifier(next);
        vm.prank(owner);
        vm.expectRevert(MarketModule.Unauthorized.selector);
        m.setVerifier(next);
        vm.prank(owner);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        d.marketModule.setVerifier(address(0));
        vm.prank(owner);
        vm.expectEmit(true, true, false, false, address(d.marketModule));
        emit MarketModule.VerifierUpdated(vm.addr(VERIFIER_KEY), next);
        d.marketModule.setVerifier(next);
        assertEq(d.marketModule.verifier(), next);
        assertEq(m.verifier(), next);
    }
}

interface RewardFeatures {
    function features() external view returns (uint8);
}
