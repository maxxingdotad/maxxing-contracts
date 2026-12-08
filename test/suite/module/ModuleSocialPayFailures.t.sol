// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PendingBase} from "./PendingBase.sol";
import {FalseQuote, ToggleWallet} from "./PayActors.sol";

/// @dev The verified Social Handle account is paid its whole balance, with no unit left behind, and the balance is zeroed only after the
///      payment went through. A refused payment (native coin or a quote that answers false) leaves the balance and the module's
///      holdings unchanged, sets the retry time, and the amount stays claimable.
contract ModuleSocialPayFailuresTest is PendingBase {
    uint256 internal constant VERIFIER_KEY = uint256(keccak256("social verifier key"));
    bytes32 internal constant HANDLE = keccak256("@maxxing");
    bytes32 internal constant AUTO_PAY_FAILED = keccak256("AutoPayFailed(address,address,address,uint256)");

    address internal claimer = makeAddr("claimer");
    address internal token;
    MarketModule internal m;

    function setUp() public override {
        super.setUp();
        vm.prank(owner);
        d.marketModule.setVerifier(vm.addr(VERIFIER_KEY));
    }

    function _social() internal pure returns (MarketModule.Config memory) {
        return _cfgOf(10_000, 0, HANDLE, new address[](0), new uint16[](0));
    }

    function _launchSocial() internal {
        (token, m) = _launchModule("SOCPAY", NATIVE, 200, _social());
    }

    function _signature(address account, uint64 validUntil) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(VERIFIER_KEY, m.verificationDigest(account, validUntil));
        return abi.encodePacked(r, s, v);
    }

    function _verify(address account) internal {
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        bytes memory signature = _signature(account, validUntil);
        vm.prank(account);
        m.claimCreator(validUntil, signature);
    }

    function _verifyContract(ToggleWallet wallet) internal {
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        wallet.claimCreator(m, validUntil, _signature(address(wallet), validUntil));
    }

    function _failedTotal(Vm.Log[] memory logs) internal view returns (uint256 count, uint256 total) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.marketCore) && logs[i].topics[0] == AUTO_PAY_FAILED) {
                ++count;
                total += abi.decode(logs[i].data, (uint256));
            }
        }
    }

    // ---------------------------------------------------------------- native coin

    function test_theSocialAccountIsPaidInFullWithNothingLeftBehind() public {
        _launchSocial();
        _verify(claimer);
        uint256 income = m.minPayout() * 10 + 3;
        _credit(token, income);
        assertTrue(_job(token));
        assertEq(claimer.balance, income, "the whole balance was paid");
        assertEq(_reserves(m).creatorOwed, 0);
        assertEq(address(m).balance, 0);
        _assertQuoteExact(m);
    }

    function test_theSocialPayoutThresholdStillPaysExactlyTheMinimum() public {
        _launchSocial();
        _verify(claimer);
        uint256 minP = m.minPayout();
        _credit(token, minP - 1);
        assertFalse(m.hasReadyWork(), "below the minimum nothing is due");
        assertFalse(_job(token));
        assertEq(claimer.balance, 0);
        _credit(token, 1);
        assertTrue(m.hasReadyWork(), "exactly the minimum is due");
        assertTrue(_job(token));
        assertEq(claimer.balance, minP);
        assertEq(_reserves(m).creatorOwed, 0);
    }

    function test_aRefusedSocialPaymentChangesNothingAndTheRetryPaysOnceAfterTheCooldown() public {
        _launchSocial();
        ToggleWallet wallet = new ToggleWallet();
        _verifyContract(wallet);
        uint256 income = m.minPayout() * 4;
        _credit(token, income);
        vm.recordLogs();
        _job(token);
        (uint256 count, uint256 attempted) = _failedTotal(vm.getRecordedLogs());
        assertEq(count, 1);
        assertEq(attempted, income, "the whole balance was attempted");
        assertEq(_reserves(m).creatorOwed, income, "the balance is untouched");
        assertEq(address(m).balance, income);
        assertEq(address(wallet).balance, 0);
        MarketModule.SocialState memory s = _socialOf(m);
        assertEq(s.retryAfter, vm.getBlockTimestamp() + 1 hours);
        assertFalse(m.hasReadyWork(), "waits out the cooldown");
        wallet.setAccepting(true);
        _skip(30 minutes);
        _job(token);
        assertEq(address(wallet).balance, 0, "not retried inside the hour");
        _skip(31 minutes);
        assertTrue(m.hasReadyWork());
        assertTrue(_job(token));
        assertEq(address(wallet).balance, income, "paid once, in full");
        assertEq(_reserves(m).creatorOwed, 0);
        assertEq(address(m).balance, 0);
    }

    function test_payCreatorToARefusingAccountRevertsAndChangesNothing() public {
        _launchSocial();
        ToggleWallet wallet = new ToggleWallet();
        _verifyContract(wallet);
        uint256 income = m.minPayout() * 4;
        _credit(token, income);
        vm.expectRevert(MarketModule.TransferFailed.selector);
        m.payCreator();
        assertEq(_reserves(m).creatorOwed, income, "the revert undid the zeroing");
        assertEq(address(m).balance, income);
    }

    function test_aRefusingSocialAccountCanClaimToAnotherAddress() public {
        _launchSocial();
        ToggleWallet wallet = new ToggleWallet();
        _verifyContract(wallet);
        uint256 income = m.minPayout() * 4;
        _credit(token, income);
        _job(token);
        uint256 q = wallet.claim(m, wallet3);
        assertEq(q, income);
        assertEq(wallet3.balance, income);
        assertEq(_reserves(m).creatorOwed, 0);
        assertEq(address(m).balance, 0);
        // A second claim has nothing to pay.
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        wallet.claim(m, wallet3);
    }

    // ---------------------------------------------------------------- a quote that answers false

    function test_aQuoteThatReturnsFalseLeavesTheSocialBalanceAndRetriesAfterTheCooldown() public {
        FalseQuote hq = new FalseQuote();
        vm.prank(creator);
        (token,) = d.factory.launch(_token("SOCQ"), _cfgFor(address(hq), 5_000 ether, 200, abi.encode(_social())));
        _pastLaunchLimits();
        m = _module(token);
        _verify(claimer);
        uint256 income = m.minPayout() * 4;
        _credit(token, income);
        hq.setRefusing(true);
        vm.recordLogs();
        _job(token);
        (uint256 count, uint256 attempted) = _failedTotal(vm.getRecordedLogs());
        assertEq(count, 1);
        assertEq(attempted, income);
        assertEq(_reserves(m).creatorOwed, income);
        assertEq(hq.balanceOf(address(m)), income);
        vm.expectRevert(MarketModule.TransferFailed.selector);
        m.payCreator();
        assertEq(_reserves(m).creatorOwed, income, "a refused payCreator changed nothing");
        hq.setRefusing(false);
        _skip(1 hours + 1);
        assertTrue(_job(token));
        assertEq(hq.balanceOf(claimer), income);
        assertEq(_reserves(m).creatorOwed, 0);
        assertEq(hq.balanceOf(address(m)), 0);
    }
}
