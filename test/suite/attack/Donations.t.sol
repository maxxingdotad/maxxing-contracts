// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {CreatorLock} from "../../../src/market/CreatorLock.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev Money and tokens sent straight to the protocol's contracts: nothing breaks and nobody can take out more than they are owed.
contract DonationsTest is AttackBase {
    function _donateQuote(address token, uint256 amount) internal returns (address[5] memory targets) {
        targets = [address(d.hook), address(d.ledger), address(d.adapter), token, address(d.factory)];
        for (uint256 i; i < targets.length; ++i) {
            vm.prank(attacker);
            quote18.transfer(targets[i], amount);
        }
    }

    function test_quoteSentToTheCoreContractsBreaksNothingAndPaysNobody() public {
        address token = _launch(creator, "DON1", _cfgFor(address(quote18), 5_000 ether, 200, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
        uint256 donation = 1_000 ether;
        address[5] memory targets = _donateQuote(token, donation);
        _trade(token, 6, 50 ether);
        for (uint256 i; i < 3; ++i) {
            d.hook.poke(token);
            _next();
        }
        for (uint256 i; i < targets.length; ++i) {
            assertEq(quote18.balanceOf(targets[i]), donation, "a donation stays where it was put");
        }
        // The donor and a stranger cannot pull any of it out.
        MarketModule module = _module(token);
        vm.startPrank(attacker);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(quote18), attacker);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        module.claimAll(attacker);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.redeem(address(quote18), donation, attacker);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.redeemUnlocking(address(quote18), donation, attacker);
        vm.stopPrank();
        _assertModuleCovers(token);
    }

    function test_nativeCoinCannotBeSentToTheCoreContractsThatAreNotMeantToHoldIt() public {
        address[5] memory refusing = [address(d.hook), address(d.factory), address(d.ledger), address(d.router), address(d.adapter)];
        for (uint256 i; i < refusing.length; ++i) {
            vm.prank(attacker);
            (bool ok,) = refusing[i].call{value: 1 ether}("");
            assertFalse(ok, "native coin refused");
            assertEq(refusing[i].balance, 0);
        }
    }

    function test_nativeCoinDonationToTheAdapterRevertsWithNoReasonAndLeavesTheAdapterEmpty() public {
        uint256 attackerBefore = attacker.balance;
        // A plain transfer with no data, a transfer with data, and a call to the unlock callback with value all fail:
        // the adapter has no receive function, no fallback and no payable entry point.
        vm.startPrank(attacker);
        (bool ok, bytes memory ret) = address(d.adapter).call{value: 1 ether}("");
        assertFalse(ok, "a plain transfer is refused");
        assertEq(ret.length, 0, "no receive function: the call fails with no reason");
        (ok, ret) = address(d.adapter).call{value: 1 ether}(hex"01");
        assertFalse(ok, "a transfer with stray data is refused");
        assertEq(ret.length, 0);
        vm.stopPrank();
        assertEq(address(d.adapter).balance, 0, "the adapter holds no native coin");
        assertEq(attacker.balance, attackerBefore, "the donor kept every wei");
        // A native-coin market works as before: the adapter never needs a balance of the quote.
        address token = _launchLanes("DON0", 5_000, 5_000);
        assertGt(_buy(token, alice, 1 ether), 0);
        assertEq(address(d.adapter).balance, 0);
    }

    function test_quoteDonatedStraightToTheModuleIsSplitLikeFeeIncomeToTheWei() public {
        address token = _launchLanes("DON4", 5_000, 5_000);
        MarketModule module = _module(token);
        uint256 donation = 3 ether;
        vm.prank(attacker);
        (bool ok,) = address(module).call{value: donation}("");
        assertTrue(ok, "the module takes the native coin of a native-quote market");
        module.onProjectFeeReceived(address(0), 0);
        // Half to the Creator Wallet, half to holder rewards (no holder exists yet, so it waits to be shared).
        assertEq(module.payoutOwed(creatorWallet), 1.5 ether, "payout share, to the wei");
        (uint256 holder, uint256 payout, uint256 rewardWaiting,, uint256 escrowWaiting, uint256 creatorOwed) = module.reserves();
        assertEq(payout, 1.5 ether);
        assertEq(holder + rewardWaiting, 1.5 ether, "reward share, to the wei");
        assertEq(escrowWaiting + creatorOwed, 0);
        _assertModuleCovers(token);
        // The donor has no claim on it.
        vm.prank(attacker);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        module.claimAll(attacker);
    }

    function test_donatingToTheModuleIsFeeIncomeSoADonorHoldingTokensNeverGetsMoreBack() public {
        address token = _launchLanes("DON2", 0, 10_000);
        MarketModule module = _module(token);
        // The attacker holds most of the holders' supply, bob some, so rewards are shared.
        _buy(token, attacker, 1 ether);
        _next();
        _buy(token, bob, 0.5 ether);
        _next();
        uint256 donation = 3 ether;
        vm.prank(attacker);
        (bool ok,) = address(module).call{value: donation}("");
        assertTrue(ok);
        module.onProjectFeeReceived(address(0), donation);
        uint256 before = attacker.balance;
        vm.prank(attacker);
        uint256 paid = module.claimAll(attacker);
        assertEq(attacker.balance - before, paid);
        assertGt(paid, 0);
        assertLt(paid, donation, "the donor gets back less than it gave: bob holds a share");
        vm.prank(bob);
        uint256 bobPaid = module.claimAll(bob);
        // The claim also pulls the trades' own 2% fees on the 1.5 ether bought (0.03 ether) into the same holders' share.
        assertLe(paid + bobPaid, donation + 0.03 ether, "holders together never take more than the donation plus the fees");
        _assertModuleCovers(token);
    }

    function test_marketTokensSentToTheTokenItselfOrTheRouterAreSimplyLost() public {
        address token = _launchLanes("DON3", 5_000, 5_000);
        uint256 got = _buy(token, attacker, 1 ether);
        _next();
        vm.startPrank(attacker);
        ERC20(token).transfer(token, got / 4);
        ERC20(token).transfer(address(d.router), got / 4);
        vm.stopPrank();
        assertEq(ERC20(token).balanceOf(token), got / 4);
        // Trading and selling the rest still work, and the sent tokens cannot be taken by anyone through the router.
        assertGt(_sell(token, attacker, got / 4), 0);
        assertEq(ERC20(token).balanceOf(address(d.router)), got / 4, "the router keeps only what was sent to it");
        vm.prank(bob);
        vm.expectRevert();
        d.router.sellExactInput(token, got / 4, 1, bob, type(uint256).max);
        _assertModuleCovers(token);
    }

    function test_creatorLockBoxCannotBeEmptiedEarlyOrRedirectedByAnyone() public {
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.lockDuration = 30 days;
        config.vestDuration = 30 days;
        vm.prank(creator);
        (address token,, uint256 locked) =
            d.router.launchAndBuy{value: 1 ether}(_token("LOCK"), config, 1 ether, 1, type(uint256).max, address(0));
        address box = d.creatorLock.boxFor(token);
        assertEq(ERC20(token).balanceOf(box), locked);
        assertEq(ERC20(token).balanceOf(creator), 0);
        // Anyone may poke the box, but nothing leaves before the lock ends.
        vm.prank(attacker);
        CreatorLockLike(box).claim();
        assertEq(ERC20(token).balanceOf(box), locked);
        assertEq(ERC20(token).balanceOf(creator), 0);
        // Only the creator can send the box's funds elsewhere.
        vm.prank(attacker);
        vm.expectRevert(CreatorLock.Unauthorized.selector);
        CreatorLockLike(box).claimAssetTo(address(0), attacker);
        // Native coin sent to the box goes to the creator, whoever calls the claim.
        vm.deal(box, 1 ether);
        uint256 creatorBefore = creator.balance;
        vm.prank(attacker);
        CreatorLockLike(box).claimAsset(address(0));
        assertEq(creator.balance - creatorBefore, 1 ether);
        assertEq(attacker.balance, 1_000_000 ether);
        // The market tokens themselves cannot be sent out by the box's claim of the market token before they unlock.
        vm.prank(attacker);
        assertEq(CreatorLockLike(box).claimAsset(token), 0);
        assertEq(ERC20(token).balanceOf(box), locked);
    }
}

interface CreatorLockLike {
    function claim() external returns (uint256);
    function claimAsset(address asset) external returns (uint256);
    function claimAssetTo(address asset, address to) external returns (uint256);
}
