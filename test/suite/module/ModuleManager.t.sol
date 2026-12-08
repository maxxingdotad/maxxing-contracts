// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {ModuleBase} from "./ModuleBase.sol";

/// @dev The manager's powers over the Creator Wallets lane: `setRecipients`, `setManager`, `renounceManager` and the one-way
///      `giveCreatorShareToHolders`, with the takeover contract's hooks on the module.
contract ModuleManagerTest is ModuleBase {
    bytes32 internal constant CREATOR_TARGET_CHANGED = keccak256("CreatorTargetChanged(address,uint8,address[],uint16[])");
    bytes32 internal constant MANAGER_CHANGED = keccak256("ManagerChanged(address,address,address)");

    address internal token;
    MarketModule internal m;

    function _launchWalletMarket(uint8 kind) internal {
        (token, m) = _launchLaneMix("MGR", kind, 10_000, 0);
    }

    function _afterDelay() internal {
        vm.warp(m.launchedAt() + 24 hours);
    }

    function _creatorPart(uint256 amountIn) internal view returns (uint256) {
        uint256 protocol = d.marketCore.market(token).protocolFeeBps;
        uint256 bps = protocol + 200;
        uint256 total = (amountIn * bps + 9_999) / 10_000;
        return total - total * protocol / bps;
    }

    // ---------------------------------------------------------------- setRecipients

    function test_setRecipientsIsRefusedBeforeTwentyFourHoursAndAllowedFromThen() public {
        _launchWalletMarket(NATIVE);
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.warp(m.launchedAt() + 24 hours - 1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.StrategyLocked.selector);
        m.setRecipients(r, s);
        vm.warp(m.launchedAt() + 24 hours);
        vm.prank(creator);
        m.setRecipients(r, s);
        assertEq(m.recipientAt(0), wallet1);
    }

    function test_setRecipientsIsForTheManagerOnly() public {
        _launchWalletMarket(NATIVE);
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.prank(alice);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setRecipients(r, s);
        vm.prank(creatorWallet);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setRecipients(r, s);
        // The check of who calls comes before the time lock.
        vm.warp(m.launchedAt() + 1 hours);
        vm.prank(alice);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setRecipients(r, s);
    }

    function test_setRecipientsValidatesTheList() public {
        _launchWalletMarket(NATIVE);
        _afterDelay();
        (address[] memory none, uint16[] memory noShares) = _none();
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setRecipients(none, noShares);
        (address[] memory dup, uint16[] memory dupShares) = _two(wallet1, 5_000, wallet1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setRecipients(dup, dupShares);
        (address[] memory z, uint16[] memory zs) = _two(wallet1, 5_000, address(0));
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setRecipients(z, zs);
        (address[] memory lo, uint16[] memory los) = _two(wallet1, 5_000, wallet2);
        los[0] = 4_999;
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setRecipients(lo, los);
        address[] memory six = new address[](6);
        uint16[] memory sixShares = new uint16[](6);
        for (uint256 i; i < 6; ++i) {
            six[i] = makeAddr(string.concat("six", vm.toString(i)));
            sixShares[i] = i == 5 ? 10_000 - 5 * 1_666 : 1_666;
        }
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setRecipients(six, sixShares);
        // A refused change leaves the wallets as they were.
        assertEq(m.recipientCount(), 1);
        assertEq(m.recipientAt(0), creatorWallet);
        assertEq(m.payoutShare(creatorWallet), 10_000);
    }

    function test_setRecipientsReplacesTheWalletsAndTheirShares() public {
        _launchWalletMarket(NATIVE);
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _two(wallet1, 7_000, wallet2);
        vm.recordLogs();
        vm.prank(creator);
        m.setRecipients(r, s);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, CREATOR_TARGET_CHANGED, address(d.marketCore)), 1);
        assertEq(m.recipientCount(), 2);
        assertEq(m.payoutShare(wallet1), 7_000);
        assertEq(m.payoutShare(wallet2), 3_000);
        assertEq(m.payoutShare(creatorWallet), 0, "the old wallet has no share any more");
        assertEq(m.manager(), creator, "the manager stays");
        _credit(token, 1 ether);
        assertEq(m.payoutOwed(wallet1), 0.7 ether);
        assertEq(m.payoutOwed(wallet2), 0.3 ether);
        assertEq(m.payoutOwed(creatorWallet), 0);
    }

    function test_anOldWalletCanComeBackWithANewShare() public {
        _launchWalletMarket(NATIVE);
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _two(creatorWallet, 2_500, wallet1);
        vm.prank(creator);
        m.setRecipients(r, s);
        assertEq(m.payoutShare(creatorWallet), 2_500);
        assertEq(m.payoutShare(wallet1), 7_500);
    }

    function test_feesEarnedBeforeTheChangeArePaidToTheOldWalletsIncludingThoseInTheLedger() public {
        _launchWalletMarket(NATIVE);
        _credit(token, 1 ether); // already in the module
        uint256 amountIn = 0.001 ether;
        _buy(token, alice, amountIn); // small: its creator part stays in the ledger
        uint256 inLedger = d.ledger.projectOwed(token);
        assertEq(inLedger, _creatorPart(amountIn));
        assertGt(inLedger, 0);
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.prank(creator);
        m.setRecipients(r, s);
        assertEq(d.ledger.projectOwed(token), 0, "the ledger was flushed first");
        assertEq(m.payoutOwed(creatorWallet), 1 ether + inLedger, "everything earned so far belongs to the old wallet");
        assertEq(m.payoutOwed(wallet1), 0);
        _credit(token, 1 ether);
        assertEq(m.payoutOwed(wallet1), 1 ether);
        assertEq(m.payoutOwed(creatorWallet), 1 ether + inLedger);
    }

    function test_aReplacedWalletIsNotPaidAutomaticallyButCanClaim() public {
        _launchWalletMarket(NATIVE);
        _credit(token, 1 ether);
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.prank(creator);
        m.setRecipients(r, s);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 5);
        assertEq(wallet1.balance, 1 ether - 1, "the new wallet is paid by the lane, less its one unit");
        assertEq(creatorWallet.balance, 0, "the old wallet is no longer paid automatically");
        assertEq(m.payoutOwed(creatorWallet), 1 ether);
        vm.prank(creatorWallet);
        uint256 q = m.claimAll(creatorWallet);
        assertEq(q, 1 ether);
        assertEq(creatorWallet.balance, 1 ether);
        _assertCovered(token, _accounts(creatorWallet, wallet1));
    }

    function test_setRecipientsWorksOnAnErc20Quote() public {
        _launchWalletMarket(ERC6);
        _credit(token, 100e6);
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.prank(creator);
        m.setRecipients(r, s);
        assertEq(m.payoutOwed(creatorWallet), 100e6);
    }

    // ---------------------------------------------------------------- manager role

    function test_setManagerHandsOverTheRole() public {
        _launchWalletMarket(NATIVE);
        vm.recordLogs();
        vm.prank(creator);
        m.setManager(newManager);
        assertEq(_count(vm.getRecordedLogs(), MANAGER_CHANGED, address(d.marketCore)), 1);
        assertEq(m.manager(), newManager);
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setRecipients(r, s);
        vm.prank(newManager);
        m.setRecipients(r, s);
    }

    function test_setManagerRefusesNonManagersZeroAndTheToken() public {
        _launchWalletMarket(NATIVE);
        vm.prank(alice);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setManager(alice);
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setManager(address(0));
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setManager(token);
        assertEq(m.manager(), creator);
    }

    function test_renounceEndsTheManagementForGood() public {
        _launchWalletMarket(NATIVE);
        vm.prank(alice);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.renounceManager();
        vm.prank(creator);
        m.renounceManager();
        assertEq(m.manager(), address(0));
        _afterDelay();
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setRecipients(r, s);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.renounceManager();
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setManager(creator);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.giveCreatorShareToHolders();
        // The wallets keep being paid.
        _credit(token, 1 ether);
        assertEq(m.payoutOwed(creatorWallet), 1 ether);
    }

    function test_onlyTheTakeoverContractMayReplaceTheManager() public {
        _launchWalletMarket(NATIVE);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setManagerFromTakeover(newManager);
        vm.prank(alice);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setManagerFromTakeover(newManager);
        vm.prank(address(d.takeover));
        m.setManagerFromTakeover(newManager);
        assertEq(m.manager(), newManager);
        vm.prank(address(d.takeover));
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setManagerFromTakeover(address(0));
        vm.prank(address(d.takeover));
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.setManagerFromTakeover(token);
    }

    function test_theTakeoverContractCannotAppointAManagerOnALaneWithNone() public {
        _launchWalletMarket(NATIVE);
        vm.prank(creator);
        m.renounceManager();
        vm.prank(address(d.takeover));
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setManagerFromTakeover(newManager);
        (address plainToken, MarketModule plain) = _launchLaneMix("NOMGR", NATIVE, 0, 10_000);
        assertTrue(plainToken != address(0));
        vm.prank(address(d.takeover));
        vm.expectRevert(MarketModule.NotManager.selector);
        plain.setManagerFromTakeover(newManager);
    }

    // ---------------------------------------------------------------- giveCreatorShareToHolders

    function test_giveIsRefusedBeforeTwentyFourHoursAndForNonManagers() public {
        _launchWalletMarket(NATIVE);
        vm.warp(m.launchedAt() + 24 hours - 1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.StrategyLocked.selector);
        m.giveCreatorShareToHolders();
        vm.warp(m.launchedAt() + 24 hours);
        vm.prank(alice);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.giveCreatorShareToHolders();
        vm.prank(creatorWallet);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.giveCreatorShareToHolders();
        assertFalse(RewardBase(token).rewardsOn(), "refused calls changed nothing");
        assertEq(m.manager(), creator);
    }

    function test_giveSwitchesTheLaneToHoldersForGood() public {
        _launchWalletMarket(NATIVE);
        assertFalse(RewardBase(token).rewardsOn(), "a wallets-only token starts with rewards off");
        assertEq(RewardBase(token).features(), 2);
        _afterDelay();
        vm.recordLogs();
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, CREATOR_TARGET_CHANGED, address(d.marketCore)), 1);
        assertEq(_count(logs, MANAGER_CHANGED, address(d.marketCore)), 1);
        assertTrue(RewardBase(token).rewardsOn(), "the token's rewards were turned on");
        assertEq(RewardBase(token).streams(), 1);
        MarketModule.LaneConfig memory l = _lanesOf(m);
        assertEq(l.creatorTarget, 3);
        assertTrue(l.hasRewardToken);
        assertEq(m.recipientCount(), 0, "the wallets were cleared");
        assertEq(m.payoutShare(creatorWallet), 0);
        assertEq(m.manager(), address(0), "the manager was cleared");
    }

    function test_giveCannotBeCalledAgainOrUndone() public {
        _launchWalletMarket(NATIVE);
        _afterDelay();
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.startPrank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.giveCreatorShareToHolders();
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setRecipients(r, s);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setManager(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.renounceManager();
        vm.stopPrank();
        vm.prank(address(d.takeover));
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setManagerFromTakeover(creator);
        assertEq(_lanesOf(m).creatorTarget, 3);
    }

    function test_afterTheSwitchTheCreatorShareOfEveryFeeGoesToHolders() public {
        _launchWalletMarket(NATIVE);
        _buy(token, alice, 1 ether);
        _afterDelay();
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        uint256 before = _creatorPart(1 ether);
        assertEq(_reserves(m).payout, before, "the creator part of the earlier buy went to the old wallet");
        _credit(token, 1 ether);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.payout, before, "no wallet is credited any more");
        assertEq(m.payoutOwed(creatorWallet), before, "only what was earned before the switch is the wallet's");
        assertEq(r.holder + r.rewardWaiting, 1 ether, "the whole income went to the holder lane");
    }

    function test_holdersFromBeforeTheSwitchEarnAfterwardsAndCanClaimBeforeBeingListed() public {
        _launchWalletMarket(NATIVE);
        _buy(token, alice, 1 ether);
        _next();
        _buy(token, bob, 1 ether);
        _afterDelay();
        d.ledger.flushProjectFees(token);
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        RewardBase t = RewardBase(token);
        assertEq(t.holderCount(), 0, "nobody is listed yet: nobody moved tokens since the switch");
        uint256 income = 1 ether;
        _credit(token, income);
        uint256 owedAlice = t.withdrawable(0, alice);
        uint256 owedBob = t.withdrawable(0, bob);
        assertGt(owedAlice, 0, "earning started at the switch");
        assertEq(owedAlice * t.balanceOf(bob) / t.balanceOf(alice) / 1e6, owedBob / 1e6, "pro rata to the balances");
        assertApproxEqAbs(owedAlice + owedBob, income, 2);
        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 q = m.claimAll(alice);
        assertEq(q, owedAlice);
        assertEq(alice.balance - before, owedAlice);
    }

    function test_indexingHoldersAfterTheSwitchLetsTheJobsPayThemAndIsHarmlessOtherwise() public {
        _launchWalletMarket(NATIVE);
        _buy(token, alice, 1 ether);
        _afterDelay();
        d.ledger.flushProjectFees(token);
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        RewardBase t = RewardBase(token);
        address[] memory list = new address[](5);
        (list[0], list[1], list[2], list[3], list[4]) = (alice, alice, bob, address(0), address(d.adapter));
        vm.prank(carol);
        t.indexHolders(list);
        assertEq(t.holderCount(), 1, "only the holder is listed, once");
        assertEq(t.holderAt(0), alice);
        _credit(token, m.minPayout() * 4);
        uint256 before = alice.balance;
        _jobsUntilIdle(token, 20);
        assertGt(alice.balance, before, "the job pays the listed holder");
        _assertCovered(token, _accounts(creatorWallet, alice));
    }

    function test_giveOnATokenThatAlreadyHasRewardsKeepsThemOn() public {
        (token, m) = _launchLaneMix("BOTH", NATIVE, 5_000, 5_000);
        RewardBase t = RewardBase(token);
        assertEq(t.features(), 3);
        assertTrue(t.rewardsOn());
        _buy(token, alice, 1 ether);
        _afterDelay();
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        assertEq(_lanesOf(m).creatorTarget, 3);
        uint256 part = _creatorPart(1 ether);
        uint256 rewardBefore = part * 5_000 / 10_000;
        _credit(token, 1 ether);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.payout, part - rewardBefore, "only the earlier buy's payout share is still the wallet's");
        assertEq(r.holder + r.rewardWaiting, rewardBefore + 1 ether, "the reward share and the creator share both went to holders");
    }

    function test_giveOnAnErc20QuoteMarketPaysHoldersInTheQuote() public {
        _launchWalletMarket(ERC18);
        _buy(token, alice, 100 ether);
        _afterDelay();
        d.ledger.flushProjectFees(token);
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        RewardBase(token).indexHolders(_accounts(alice, bob));
        uint256 before = quote18.balanceOf(alice);
        _credit(token, m.minPayout() * 4);
        _jobsUntilIdle(token, 20);
        assertGt(quote18.balanceOf(alice), before);
    }

    function test_giveIsNotPossibleOnMarketsWithoutACreatorWalletsLane() public {
        (address rewardToken, MarketModule rewardMod) = _launchLaneMix("GREW", NATIVE, 0, 10_000);
        (address[] memory none, uint16[] memory noShares) = _none();
        (address socialToken, MarketModule socialMod) =
            _launchModule("GSOC", NATIVE, 200, _cfgOf(10_000, 0, keccak256("h"), none, noShares));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        MarketModule[2] memory mods = [rewardMod, socialMod];
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        for (uint256 i; i < 2; ++i) {
            assertEq(mods[i].manager(), address(0));
            vm.prank(creator);
            vm.expectRevert(MarketModule.NotManager.selector);
            mods[i].giveCreatorShareToHolders();
            vm.prank(creator);
            vm.expectRevert(MarketModule.NotManager.selector);
            mods[i].setRecipients(r, s);
        }
        assertTrue(RewardBase(rewardToken).rewardsOn());
        assertTrue(RewardBase(socialToken).rewardsOn());
    }

    // ---------------------------------------------------------------- takeover in progress

    function test_aPendingTakeoverBlocksTheSwitchAndRenouncingAndNothingChanges() public {
        _launchWalletMarket(NATIVE);
        _afterDelay();
        vm.mockCall(address(d.takeover), abi.encodeCall(CommunityTakeover.takeoverPending, (token)), abi.encode(true));
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        m.giveCreatorShareToHolders();
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        m.renounceManager();
        assertEq(m.manager(), creator);
        assertFalse(RewardBase(token).rewardsOn(), "the whole switch was undone, including turning rewards on");
        assertEq(_lanesOf(m).creatorTarget, 0);
        assertEq(m.recipientCount(), 1);
        vm.clearMockedCalls();
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        assertEq(m.manager(), address(0));
    }

    function test_aRealProposalBlocksTheSwitchUntilItsVoteAndExecutionWindowAreOver() public {
        _launchWalletMarket(NATIVE);
        _buy(token, alice, 2 ether);
        _skip(3 days);
        vm.prank(alice);
        uint256 id = d.takeover.propose(token, bob);
        assertTrue(d.takeover.takeoverPending(token));
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        m.giveCreatorShareToHolders();
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        m.renounceManager();
        // The proposal never reached quorum: when the vote is over it stops blocking.
        _skip(3 days + 1);
        assertFalse(d.takeover.takeoverPending(token));
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        assertEq(m.manager(), address(0));
        assertTrue(id != 0);
    }

    function test_aWonTakeoverMakesTheCandidateTheManagerAndFeesBeforeItWentToTheOldWallets() public {
        _launchWalletMarket(NATIVE);
        _buy(token, alice, 2 ether);
        d.ledger.flushProjectFees(token);
        _credit(token, 1 ether);
        _skip(3 days);
        // The proposer is also the candidate, so the proposal counts as accepted. Everything else she holds is a yes vote.
        vm.prank(alice);
        uint256 id = d.takeover.propose(token, alice);
        uint256 power = ERC20(token).balanceOf(alice) - RewardBase(token).lockedOf(alice);
        vm.prank(alice);
        d.takeover.vote(id, true, power);
        _skip(3 days + 1);
        d.takeover.execute(id);
        assertEq(m.manager(), alice, "the winner is the manager");
        uint256 before = 1 ether + _creatorPart(2 ether);
        assertEq(m.payoutOwed(creatorWallet), before, "fees from before the change belong to the old wallets");
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        m.setRecipients(r, s);
        vm.prank(alice);
        m.setRecipients(r, s);
        assertEq(m.payoutOwed(creatorWallet), before, "changing the wallets did not move earlier fees");
        _credit(token, 1 ether);
        assertEq(m.payoutOwed(wallet1), 1 ether, "future creator fees follow the new manager's wallets");
        assertEq(m.payoutOwed(creatorWallet), before);
        // The other lanes are untouched.
        assertEq(_lanesOf(m).payoutBps, 10_000);
    }
}
