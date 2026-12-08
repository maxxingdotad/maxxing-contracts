// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TakeoverBase} from "./TakeoverBase.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";

/// @dev Which markets can be taken over, and the gates of a proposal, each at its boundary.
contract TakeoverGatesTest is TakeoverBase {
    uint256 internal constant MIN_HOLDERS = 350_000_000 ether;

    // ---------------------------------------------------------------- which markets

    function test_unknownTokenRefused() public {
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        tk.propose(makeAddr("not a token"), alice);
    }

    function test_plainMarketWithoutCreatorFeeRefused() public {
        address token = _launchPlain("PLAIN");
        _community(token);
        _toProposalAge(token);
        assertEq(RewardBase(token).takeover(), address(0));
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        _propose(token, alice, bob);
    }

    function test_marketWithoutCreatorWalletsShareRefused() public {
        // Holder rewards only has no Creator Wallets share, so no manager and no vote locks.
        address rewards = _launchLanes("REW", 0, 10_000);
        _community(rewards);
        _toProposalAge(rewards);
        assertEq(RewardBase(rewards).takeover(), address(0));
        assertEq(_module(rewards).manager(), address(0));
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        _propose(rewards, alice, bob);
    }

    function test_socialHandleMarketRefused() public {
        MarketModule.Config memory social = MarketModule.Config(10_000, 0, keccak256("handle"), new address[](0), new uint16[](0));
        address token = _launch(creator, "SOCIAL", _cfg(200, abi.encode(social)));
        _pastLaunchLimits();
        _community(token);
        _toProposalAge(token);
        assertEq(_module(token).manager(), address(0));
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        _propose(token, alice, bob);
    }

    function test_marketWithCreatorWalletsAndHolderRewardsCanBeTakenOver() public {
        address token = _launchLanes("MIX", 5_000, 5_000);
        _community(token);
        _toProposalAge(token);
        assertEq(RewardBase(token).takeover(), address(tk));
        assertEq(_module(token).manager(), creator);
        uint256 id = _propose(token, alice, bob);
        assertEq(_proposal(id).token, token);
    }

    function test_marketWhoseManagerRenouncedRefused() public {
        address token = _readyMarket("RENOUNCED");
        MarketModule module = _module(token);
        vm.prank(creator);
        module.renounceManager();
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        _propose(token, alice, bob);
    }

    function test_marketAfterCreatorShareGivenToHoldersRefused() public {
        address token = _launchLanes("GIVEN", 10_000, 0);
        _community(token);
        _toProposalAge(token);
        MarketModule module = _module(token);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertEq(module.manager(), address(0));
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        _propose(token, alice, bob);
    }

    // ---------------------------------------------------------------- candidate

    function test_candidateCannotBeZeroTheTokenOrTheCurrentManager() public {
        address token = _readyMarket("CAND");
        vm.expectRevert(CommunityTakeover.NotCandidate.selector);
        _propose(token, alice, address(0));
        vm.expectRevert(CommunityTakeover.NotCandidate.selector);
        _propose(token, alice, token);
        vm.expectRevert(CommunityTakeover.NotCandidate.selector);
        _propose(token, alice, creator);
    }

    function test_proposingYourselfCountsAsAcceptance() public {
        address token = _readyMarket("SELF");
        uint256 id = _propose(token, alice, alice);
        assertTrue(_proposal(id).accepted);
        id = _propose(token, bob, alice);
        assertFalse(_proposal(id).accepted);
    }

    // ---------------------------------------------------------------- age

    function test_marketTooYoungOneSecondBeforeThreeDays() public {
        address token = _walletMarket("YOUNG");
        _community(token);
        _toTime(_launchedAt(token) + 3 days - 1);
        vm.expectRevert(CommunityTakeover.MarketTooYoung.selector);
        _propose(token, alice, bob);
    }

    function test_marketOfExactlyThreeDaysCanBeProposedOn() public {
        address token = _walletMarket("AGE");
        _community(token);
        _toProposalAge(token);
        assertEq(tk.MIN_MARKET_AGE(), 3 days);
        assertEq(vm.getBlockTimestamp(), _launchedAt(token) + 3 days);
        assertGt(_propose(token, alice, bob), 0);
    }

    // ---------------------------------------------------------------- holders' supply

    function test_holdersSupplyOneUnitBelow350MillionRefused() public {
        address token = _readyMarket("SMALL");
        _setHolders(token, MIN_HOLDERS - 1);
        _setBalance(token, dave, _threshold(token));
        vm.expectRevert(CommunityTakeover.ElectorateTooSmall.selector);
        _propose(token, dave, bob);
    }

    function test_holdersSupplyOf350MillionPasses() public {
        address token = _readyMarket("EXACT");
        _setHolders(token, MIN_HOLDERS);
        assertEq(tk.MIN_ELIGIBLE_SUPPLY(), MIN_HOLDERS);
        _setBalance(token, dave, _threshold(token));
        uint256 id = _propose(token, dave, bob);
        assertEq(_proposal(id).eligibleSupply, MIN_HOLDERS);
    }

    function test_poolAndDeadAddressesAreNotHolders() public {
        address token = _readyMarket("POOL");
        uint256 held = ERC20(token).balanceOf(alice) + ERC20(token).balanceOf(bob) + ERC20(token).balanceOf(carol);
        // Only alice, bob and carol hold tokens outside the protocol's own addresses, so the holders' supply is what they hold.
        assertEq(_holders(token), held);
        assertGt(ERC20(token).balanceOf(address(manager)), 0);
        assertTrue(RewardBase(token).rewardExcluded(address(manager)));
        assertTrue(RewardBase(token).rewardExcluded(DEAD));
        assertTrue(RewardBase(token).rewardExcluded(address(d.hook)));
        assertTrue(RewardBase(token).rewardExcluded(address(d.adapter)));
        vm.prank(alice);
        ERC20(token).transfer(DEAD, 1 ether);
        assertEq(_holders(token), held - 1 ether);
    }

    // ---------------------------------------------------------------- proposer stake

    function test_proposerOneUnitBelowTwoPercentRefused() public {
        address token = _readyMarket("STAKE");
        uint256 threshold = _threshold(token);
        _setBalance(token, dave, threshold - 1);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _propose(token, dave, bob);
    }

    function test_proposerAtTwoPercentPassesAndThatStakeIsLockedAsYes() public {
        address token = _readyMarket("STAKE2");
        uint256 holders = _holders(token);
        uint256 threshold = _threshold(token);
        assertEq(threshold, holders * 200 / 10_000);
        _setBalance(token, dave, threshold);
        uint256 id = _propose(token, dave, bob);
        CommunityTakeover.Proposal memory p = _proposal(id);
        assertEq(p.yesVotes, threshold);
        assertEq(p.noVotes, 0);
        assertEq(p.eligibleSupply, holders);
        assertEq(p.proposer, dave);
        assertEq(p.candidate, bob);
        assertEq(p.startTime, vm.getBlockTimestamp());
        assertEq(p.endTime, vm.getBlockTimestamp() + 3 days);
        assertEq(tk.yesLocked(id, dave), threshold);
        assertEq(RewardBase(token).lockedOf(dave), threshold);
        assertEq(ERC20(token).balanceOf(dave), threshold);
    }

    function test_proposerStakeAboveTheThresholdLocksOnlyTheThreshold() public {
        address token = _readyMarket("STAKE3");
        uint256 threshold = _threshold(token);
        _setBalance(token, dave, threshold * 3);
        uint256 id = _propose(token, dave, bob);
        assertEq(_proposal(id).yesVotes, threshold);
        assertEq(RewardBase(token).lockedOf(dave), threshold);
    }

    function test_lockedTokensDoNotCountTowardsAnotherProposalsThreshold() public {
        address token = _readyMarket("TWICE");
        uint256 threshold = _threshold(token);
        // Dave holds one and a half thresholds: after the first proposal locks one, only half is free.
        _setBalance(token, dave, threshold + threshold / 2);
        _propose(token, dave, bob);
        _toTime(vm.getBlockTimestamp() + 7 days);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _propose(token, dave, carol);
    }

    /// @dev A market whose creator locked a launch buy, with a community of holders on top. The box counts in the token's eligible
    ///      supply but is not part of the holders' supply.
    function _lockedMarket(string memory symbol) internal returns (address token, uint256 boxBalance) {
        token = _launchLocked(symbol, 0.5 ether, 30 days);
        boxBalance = ERC20(token).balanceOf(d.creatorLock.boxFor(token));
        assertGt(boxBalance, 0);
        _community(token);
        _buy(token, alice, 2 ether);
        _next();
        _toProposalAge(token);
        assertEq(RewardBase(token).eligibleSupply(), _holders(token) + boxBalance);
    }

    function test_creatorLockBoxIsLeftOutOfTheHoldersSupply() public {
        (address token, uint256 boxBalance) = _lockedMarket("BOX");
        _setHolders(token, MIN_HOLDERS);
        assertEq(RewardBase(token).eligibleSupply(), MIN_HOLDERS + boxBalance);
        _setBalance(token, dave, _threshold(token));
        uint256 id = _propose(token, dave, bob);
        assertEq(_proposal(id).eligibleSupply, MIN_HOLDERS);
        assertEq(_proposal(id).yesVotes, MIN_HOLDERS * 200 / 10_000);
    }

    function test_creatorLockBoxDoesNotMakeUpAShortHoldersSupply() public {
        (address token, uint256 boxBalance) = _lockedMarket("BOX2");
        _setHolders(token, MIN_HOLDERS - 1);
        // Counting the box the supply would be far above 350 million.
        assertGt(RewardBase(token).eligibleSupply(), MIN_HOLDERS);
        assertEq(RewardBase(token).eligibleSupply(), MIN_HOLDERS - 1 + boxBalance);
        _setBalance(token, dave, _threshold(token));
        vm.expectRevert(CommunityTakeover.ElectorateTooSmall.selector);
        _propose(token, dave, bob);
    }

    // ---------------------------------------------------------------- cooldown and slots

    function test_proposerCooldownBlocksASecondProposalOnTheSameToken() public {
        address token = _readyMarket("COOL");
        _propose(token, alice, bob);
        vm.expectRevert(CommunityTakeover.ProposerCooldown.selector);
        _propose(token, alice, carol);
    }

    function test_proposerCooldownEndsExactlyAtNextProposalAt() public {
        address token = _readyMarket("COOL2");
        _propose(token, alice, bob);
        uint256 next = tk.nextProposalAt(token, alice);
        assertEq(next, vm.getBlockTimestamp() + 7 days);
        _toTime(next - 1);
        vm.expectRevert(CommunityTakeover.ProposerCooldown.selector);
        _propose(token, alice, carol);
        _toTime(next);
        assertGt(_propose(token, alice, carol), 0);
    }

    function test_cooldownIsPerProposerAndPerToken() public {
        address token = _readyMarket("COOL3");
        address other = _readyMarketAgain("COOL4");
        _propose(token, alice, bob);
        // Another proposer on the same token, and the same proposer on another token, are not held back.
        assertGt(_propose(token, bob, carol), 0);
        assertGt(_propose(other, alice, bob), 0);
    }

    function test_sixthLiveProposalOnATokenRefusedUntilOneEnds() public {
        address token = _readyMarket("SLOTS");
        uint256 threshold = _threshold(token);
        uint256[] memory ids = new uint256[](5);
        for (uint256 i; i < 5; ++i) {
            address proposer = _funded(token, string.concat("proposer", vm.toString(i)), threshold);
            ids[i] = _propose(token, proposer, bob);
            _next();
        }
        assertEq(tk.activeProposalIds(token).length, 5);
        address sixth = _funded(token, "proposer six", threshold);
        vm.expectRevert(CommunityTakeover.TooManyProposals.selector);
        _propose(token, sixth, bob);
        // Voting on the first proposal ends before the others; its slot is then free.
        _toTime(uint256(_proposal(ids[0]).endTime) + 1);
        uint256 id = _propose(token, sixth, bob);
        assertEq(_proposal(id).slot, _proposal(ids[0]).slot);
    }

    function test_canceledProposalFreesItsSlot() public {
        address token = _readyMarket("SLOTS2");
        uint256 threshold = _threshold(token);
        uint256[] memory ids = new uint256[](5);
        for (uint256 i; i < 5; ++i) {
            address proposer = _funded(token, string.concat("proposer", vm.toString(i)), threshold);
            ids[i] = _propose(token, proposer, bob);
        }
        vm.prank(_proposal(ids[2]).proposer);
        tk.cancel(ids[2]);
        address sixth = _funded(token, "proposer six", threshold);
        uint256 id = _propose(token, sixth, bob);
        assertEq(_proposal(id).slot, _proposal(ids[2]).slot);
    }

    function test_proposalIdsCountUpFromOneAndAreListedPerToken() public {
        address token = _readyMarket("IDS");
        address other = _readyMarketAgain("IDS2");
        assertEq(tk.proposalCount(), 0);
        uint256 first = _propose(token, alice, bob);
        uint256 second = _propose(other, alice, bob);
        uint256 third = _propose(token, bob, carol);
        assertEq(first, 1);
        assertEq(second, 2);
        assertEq(third, 3);
        assertEq(tk.proposalCount(), 3);
        assertEq(tk.tokenProposalCount(token), 2);
        assertEq(tk.tokenProposalAt(token, 0), 1);
        assertEq(tk.tokenProposalAt(token, 1), 3);
        assertEq(tk.tokenProposalCount(other), 1);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev A second market ready for a proposal, launched after the first, with its own community. The clock moves on to its age.
    function _readyMarketAgain(string memory symbol) internal returns (address token) {
        token = _walletMarket(symbol);
        _community(token);
        _toTime(_launchedAt(token) + 3 days);
    }
}
