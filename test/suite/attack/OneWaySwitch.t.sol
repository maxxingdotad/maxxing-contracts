// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev The creator's one-way switch of the Creator Wallets share to holders: no undoing it, repeating it, or being paid twice.
contract OneWaySwitchTest is AttackBase {
    function _marketWithWallets() internal returns (address token) {
        // Half of the creator fee to the Creator Wallets (creatorWallet, manager: creator), half to holder rewards.
        token = _launchLanes("SWITCH", 5_000, 5_000);
    }

    function test_theSwitchCannotBeUndoneRepeatedOrBeatenByAProposal() public {
        address token = _marketWithWallets();
        MarketModule module = _module(token);
        vm.prank(creator);
        vm.expectRevert(MarketModule.StrategyLocked.selector);
        module.giveCreatorShareToHolders();
        _skip(24 hours + 1);
        vm.prank(attacker);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.giveCreatorShareToHolders();
        vm.prank(creator);
        module.giveCreatorShareToHolders();

        assertEq(module.manager(), address(0), "no manager is left");
        (,, bool hasRewardToken, uint8 target) = module.laneConfig();
        assertEq(target, 3, "the payout lane now points at holders");
        assertTrue(hasRewardToken);
        assertEq(module.recipientCount(), 0);
        vm.startPrank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.giveCreatorShareToHolders();
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setManager(creator);
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creator, 10_000);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setRecipients(wallets, shares);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.renounceManager();
        vm.stopPrank();
        // Not even the takeover contract can put a manager back, and no takeover can be proposed.
        vm.prank(address(d.takeover));
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setManagerFromTakeover(attacker);
        vm.prank(attacker);
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        d.takeover.propose(token, attacker);
    }

    function test_nobodyIsPaidTwiceAroundTheSwitch() public {
        address token = _marketWithWallets();
        MarketModule module = _module(token);
        _trade(token, 6, 0.5 ether);
        _skip(24 hours);
        _trade(token, 2, 0.5 ether);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        // Whatever the wallets earned before the switch (including fees still in the ledger, settled by the call itself) is theirs.
        uint256 owedAtSwitch = module.payoutOwed(creatorWallet);
        assertGt(owedAtSwitch, 0, "the wallet earned something before the switch");
        _trade(token, 6, 0.5 ether);
        for (uint256 i; i < 3; ++i) {
            d.hook.poke(token);
            _next();
        }
        assertEq(module.payoutOwed(creatorWallet), owedAtSwitch, "later fees add nothing to the old wallet");
        (, uint256 payoutReserve,,,,) = module.reserves();
        assertEq(payoutReserve, owedAtSwitch, "the payout reserve holds only what was earned before the switch");
        // The payout share of the later fees went to the holders instead: bob and alice traded and hold tokens.
        // The holder rounds that ran inside the trades and pokes have already paid bob automatically, so nothing is left to claim:
        // he earned the former creator share, and it was paid once.
        assertGt(RewardBase(token).accumulated(0, bob), 0, "holders earn the former creator share");
        assertEq(RewardBase(token).withdrawable(0, bob), 0, "and it was paid out automatically");
        vm.prank(bob);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        module.claimAll(bob);
        // The wallet claims what it was owed once; a second claim finds nothing.
        uint256 balanceBefore = creatorWallet.balance;
        vm.prank(creatorWallet);
        module.claimAll(creatorWallet);
        assertEq(creatorWallet.balance - balanceBefore, owedAtSwitch, "paid exactly what it was owed");
        vm.prank(creatorWallet);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        module.claimAll(creatorWallet);
        _assertModuleCovers(token);
    }

    function test_holdersFromBeforeTheSwitchEarnAfterItWithoutBeingListed() public {
        // Only a Creator Wallets share: the token launches without holder rewards and gets them at the switch.
        address token = _launchLanes("SWITCH2", 10_000, 0);
        MarketModule module = _module(token);
        assertFalse(RewardBase(token).rewardsOn());
        uint256 aliceTokens = _buy(token, alice, 2 ether);
        _next();
        vm.prank(attacker);
        vm.expectRevert(RewardBase.NotModule.selector);
        RewardBase(token).activateRewards();
        _skip(24 hours);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertTrue(RewardBase(token).rewardsOn(), "the switch turned rewards on");
        // Anyone may list holders; junk and duplicates change nothing.
        address[] memory list = new address[](5);
        list[0] = alice;
        list[1] = alice;
        list[2] = address(0);
        list[3] = token;
        list[4] = address(d.hook);
        RewardBase(token).indexHolders(list);
        assertEq(RewardBase(token).holderCount(), 1, "only alice is listed, once");
        // New fees after the switch go to the holders, Alice included.
        _trade(token, 4, 0.5 ether);
        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 paid = module.claimAll(alice);
        assertGt(paid, 0, "alice earns from fees after the switch");
        assertEq(alice.balance - before, paid);
        assertGt(aliceTokens, 0);
        _assertModuleCovers(token);
    }

    function test_marketWithoutCreatorWalletsCannotUseTheSwitch() public {
        address token = _launchLanes("SWITCH3", 0, 10_000);
        MarketModule module = _module(token);
        _skip(24 hours + 1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.giveCreatorShareToHolders();
        assertEq(module.manager(), address(0));
    }
}
