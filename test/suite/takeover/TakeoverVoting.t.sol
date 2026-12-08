// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TakeoverBase} from "./TakeoverBase.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";

/// @dev Voting weight, vote locks, the saved quorum base, accepting and canceling.
contract TakeoverVotingTest is TakeoverBase {
    address internal token;
    uint256 internal id;
    uint256 internal threshold;

    function setUp() public override {
        super.setUp();
        token = _readyMarket("VOTE");
        threshold = _threshold(token);
        _setBalance(token, dave, threshold);
        id =_propose(token, dave, erin);
    }

    // ---------------------------------------------------------------- weight

    function test_voteWeightIsTheWholeBalanceAndLocksIt() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance);
        assertEq(tk.yesLocked(id, bob), balance);
        assertEq(RewardBase(token).lockedOf(bob), balance);
        assertEq(_proposal(id).yesVotes, threshold + balance);
        assertEq(ERC20(token).balanceOf(bob), balance);
    }

    function test_voteAboveTheBalanceRefused() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(id, bob, true, balance + 1);
    }

    function test_zeroVoteRefused() public {
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(id, bob, true, 0);
    }

    function test_holderWithoutTokensCannotVote() public {
        assertEq(ERC20(token).balanceOf(erin), 0);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(id, erin, true, 1);
    }

    function test_votingTwiceAddsOnlyTheNewTokens() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance / 2);
        // What is locked no longer counts: the voter has exactly the other half left to vote with.
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(id, bob, true, balance - balance / 2 + 1);
        _vote(id, bob, true, balance - balance / 2);
        assertEq(tk.yesLocked(id, bob), balance);
        assertEq(_proposal(id).yesVotes, threshold + balance);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(id, bob, true, 1);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(id, bob, false, 1);
    }

    function test_oneHolderCanVoteYesWithSomeTokensAndNoWithOthers() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance / 4);
        _vote(id, bob, false, balance / 4);
        assertEq(tk.yesLocked(id, bob), balance / 4);
        assertEq(tk.noLocked(id, bob), balance / 4);
        assertEq(RewardBase(token).lockedOf(bob), 2 * (balance / 4));
        assertEq(_proposal(id).noVotes, balance / 4);
        assertEq(_proposal(id).yesVotes, threshold + balance / 4);
    }

    function test_tokensBoughtAfterTheProposalCanVote() public {
        // Buying in to vote is allowed by design: the weight is the balance at the moment of the vote.
        uint256 bought = _buy(token, erin, 0.05 ether);
        assertGt(bought, 0);
        _vote(id, erin, false, bought);
        assertEq(tk.noLocked(id, erin), bought);
        assertEq(_proposal(id).noVotes, bought);
    }

    function test_tokensReceivedByTransferAfterTheProposalCanVote() public {
        vm.prank(alice);
        ERC20(token).transfer(erin, 1_000 ether);
        _vote(id, erin, true, 1_000 ether);
        assertEq(tk.yesLocked(id, erin), 1_000 ether);
    }

    function test_excludedAddressHasNoVotingPower() public {
        address router = address(d.router);
        assertTrue(RewardBase(token).rewardExcluded(router));
        vm.prank(alice);
        ERC20(token).transfer(router, 1_000 ether);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(id, router, true, 1);
    }

    function test_voteOnMissingProposalRefused() public {
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        _vote(id + 1, bob, true, 1);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        _vote(0, bob, true, 1);
    }

    function test_voteInTheLastSecondOfVotingCountsAndTheNextRefused() public {
        _toTime(_proposal(id).endTime);
        _vote(id, bob, true, 1 ether);
        _toTime(vm.getBlockTimestamp() + 1);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        _vote(id, bob, true, 1 ether);
    }

    function test_voteEmitsTheVote() public {
        vm.expectEmit(true, true, false, true, address(tk));
        emit CommunityTakeover.Voted(id, bob, false, 5 ether);
        _vote(id, bob, false, 5 ether);
    }

    // ---------------------------------------------------------------- locks

    function test_lockedTokensCannotBeTransferredButTheFreePartCan() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance / 2);
        uint256 free = balance - balance / 2;
        vm.prank(bob);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        ERC20(token).transfer(carol, free + 1);
        vm.prank(bob);
        ERC20(token).transfer(carol, free);
        assertEq(ERC20(token).balanceOf(bob), balance / 2);
    }

    function test_lockedTokensCannotBeSold() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance);
        vm.prank(bob);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(bob);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        d.router.sellExactInput(token, balance, 1, bob, vm.getBlockTimestamp());
    }

    function test_lockedTokensCannotBeMovedByAnApprovedSpender() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance);
        vm.prank(bob);
        ERC20(token).approve(carol, balance);
        vm.prank(carol);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        ERC20(token).transferFrom(bob, carol, 1);
    }

    function test_proposerStakeIsLockedLikeAnyVote() public {
        vm.prank(dave);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        ERC20(token).transfer(bob, 1);
        assertEq(RewardBase(token).lockedOf(dave), threshold);
    }

    function test_lockedTokensCannotVoteOnASecondProposalOfTheSameToken() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance);
        uint256 second = _propose(token, carol, erin);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        _vote(second, bob, true, 1);
        // Tokens sent on to someone else cannot be moved while locked, so they cannot vote twice through a second wallet either.
        vm.prank(bob);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        ERC20(token).transfer(erin, balance);
    }

    function test_tokensMovedAfterVotingVoteOnlyOnceWhenTheyWereNotLocked() public {
        uint256 balance = ERC20(token).balanceOf(bob);
        _vote(id, bob, true, balance / 2);
        uint256 free = balance - balance / 2;
        vm.prank(bob);
        ERC20(token).transfer(erin, free);
        _vote(id, erin, true, free);
        assertEq(_proposal(id).yesVotes, threshold + balance);
        assertEq(RewardBase(token).lockedOf(bob) + RewardBase(token).lockedOf(erin), balance);
    }

    // ---------------------------------------------------------------- saved holders' supply

    function test_quorumBaseDoesNotMoveWhenSupplyMovesLater() public {
        uint256 saved = _proposal(id).eligibleSupply;
        assertEq(saved, _holders(token));
        // Tokens leave the holders' supply (to the dead address), and new tokens enter it (a buy from the pool).
        vm.prank(alice);
        ERC20(token).transfer(DEAD, 50_000_000 ether);
        _buy(token, erin, 0.2 ether);
        assertTrue(_holders(token) != saved);
        assertEq(_proposal(id).eligibleSupply, saved);
        // A proposal made later saves the new figure; the first one keeps its own.
        uint256 later = _propose(token, bob, erin);
        assertEq(_proposal(later).eligibleSupply, _holders(token));
        assertEq(_proposal(id).eligibleSupply, saved);
    }

    // ---------------------------------------------------------------- accepting

    function test_onlyTheCandidateCanAccept() public {
        assertFalse(_proposal(id).accepted);
        vm.prank(alice);
        vm.expectRevert(CommunityTakeover.NotCandidate.selector);
        tk.accept(id);
        vm.expectEmit(true, true, false, false, address(tk));
        emit CommunityTakeover.Accepted(id, erin);
        vm.prank(erin);
        tk.accept(id);
        assertTrue(_proposal(id).accepted);
    }

    function test_acceptingAfterVotingEndedRefused() public {
        _afterVoting(id);
        vm.prank(erin);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        tk.accept(id);
    }

    function test_acceptingInTheLastSecondOfVotingWorks() public {
        _toTime(_proposal(id).endTime);
        vm.prank(erin);
        tk.accept(id);
        assertTrue(_proposal(id).accepted);
    }

    // ---------------------------------------------------------------- canceling

    function test_proposerCanCancelWithinAnHourIfNobodyElseVoted() public {
        _toTime(_proposal(id).startTime + 1 hours);
        vm.expectEmit(true, false, false, false, address(tk));
        emit CommunityTakeover.Canceled(id);
        vm.prank(dave);
        tk.cancel(id);
        assertTrue(_proposal(id).canceled);
        assertEq(tk.activeProposalIds(token).length, 0);
        // The stake is free again at once.
        vm.prank(dave);
        assertEq(tk.withdraw(id), threshold);
        assertEq(RewardBase(token).lockedOf(dave), 0);
    }

    function test_cancelAfterTheWindowRefused() public {
        _toTime(_proposal(id).startTime + 1 hours + 1);
        vm.prank(dave);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        tk.cancel(id);
    }

    function test_cancelByAnotherAccountRefused() public {
        vm.prank(alice);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.cancel(id);
    }

    function test_cancelAfterSomeoneElseVotedRefused() public {
        _vote(id, bob, true, 1 ether);
        vm.prank(dave);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.cancel(id);
    }

    function test_cancelAfterANoVoteRefused() public {
        _vote(id, bob, false, 1 ether);
        vm.prank(dave);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.cancel(id);
    }

    function test_cancelAfterTheProposersOwnExtraVoteStillWorks() public {
        // More yes votes by the proposer himself are still "nobody else voted".
        vm.prank(alice);
        ERC20(token).transfer(dave, 10 ether);
        _vote(id, dave, true, 10 ether);
        vm.prank(dave);
        tk.cancel(id);
        assertTrue(_proposal(id).canceled);
        vm.prank(dave);
        assertEq(tk.withdraw(id), threshold + 10 ether);
    }

    function test_canceledProposalCannotBeVotedOnAcceptedOrExecuted() public {
        vm.prank(dave);
        tk.cancel(id);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        _vote(id, bob, true, 1 ether);
        vm.prank(erin);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        tk.accept(id);
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    function test_cancelTwiceRefused() public {
        vm.prank(dave);
        tk.cancel(id);
        vm.prank(dave);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.cancel(id);
    }
}
