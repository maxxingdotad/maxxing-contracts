// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TakeoverBase} from "./TakeoverBase.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";

/// @dev When a proposal passes, fails, expires or is voided, and how votes come back. Holders' supply is trimmed to exactly 350
///      million tokens, so quorum is exactly 122.5 million and every boundary is a whole number.
contract TakeoverOutcomeTest is TakeoverBase {
    uint256 internal constant HOLDERS = 350_000_000 ether;
    uint256 internal constant QUORUM = 122_500_000 ether;

    address internal token;
    uint256 internal id;
    uint256 internal threshold;

    function setUp() public override {
        super.setUp();
        token = _readyMarket("OUT");
        _setHolders(token, HOLDERS);
        threshold = _threshold(token);
        assertEq(threshold, 7_000_000 ether);
        _setBalance(token, dave, threshold);
        id = _propose(token, dave, erin);
    }

    /// @dev Yes votes by alice that bring turnout to exactly `QUORUM` plus `extra`.
    function _voteToQuorum(uint256 extra) internal {
        _vote(id, alice, true, QUORUM - threshold + extra);
    }

    function _accept() internal {
        vm.prank(erin);
        tk.accept(id);
    }

    // ---------------------------------------------------------------- passing

    function test_proposalAtExactlyQuorumWithMoreYesThanNoPasses() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        assertEq(_proposal(id).yesVotes + _proposal(id).noVotes, QUORUM);
        vm.expectEmit(true, true, true, false, address(tk));
        emit CommunityTakeover.Executed(id, token, erin);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
        assertTrue(_proposal(id).executed);
        assertEq(tk.lastTakeover(token), vm.getBlockTimestamp());
    }

    function test_proposalOneUnitBelowQuorumFails() public {
        _vote(id, alice, true, QUORUM - threshold - 1);
        _accept();
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
        assertEq(_module(token).manager(), creator);
    }

    function test_noVotesCountTowardsQuorum() public {
        _vote(id, alice, true, 60_000_000 ether);
        _setBalance(token, bob, 55_500_000 ether);
        _vote(id, bob, false, 55_500_000 ether);
        // 7M + 60M + 55.5M is exactly the quorum, and yes (67M) beats no (55.5M).
        assertEq(_proposal(id).yesVotes + _proposal(id).noVotes, QUORUM);
        _accept();
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    function test_tieFailsAndOneMoreYesPasses() public {
        _vote(id, alice, true, 60_000_000 ether);
        _setBalance(token, bob, 67_000_000 ether);
        _vote(id, bob, false, 67_000_000 ether);
        assertEq(_proposal(id).yesVotes, _proposal(id).noVotes);
        _accept();
        _toTime(_proposal(id).endTime);
        _vote(id, alice, true, 1);
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    function test_tieAloneFails() public {
        _vote(id, alice, true, 60_000_000 ether);
        _setBalance(token, bob, 67_000_000 ether);
        _vote(id, bob, false, 67_000_000 ether);
        _accept();
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    function test_moreNoThanYesFailsEvenWithQuorum() public {
        _vote(id, alice, true, 20_000_000 ether);
        _setBalance(token, bob, 100_000_000 ether);
        _vote(id, bob, false, 100_000_000 ether);
        _accept();
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    function test_proposalWithQuorumButNoAcceptanceFails() public {
        _voteToQuorum(0);
        _afterVoting(id);
        assertFalse(_proposal(id).accepted);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    function test_candidateWhoProposedThemselvesNeedsNoSeparateAcceptance() public {
        _setBalance(token, erin, threshold);
        uint256 own = _propose(token, erin, erin);
        _vote(own, alice, true, QUORUM - threshold);
        _afterVoting(own);
        tk.execute(own);
        assertEq(_module(token).manager(), erin);
    }

    function test_anyoneCanExecuteAPassedProposal() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        vm.prank(makeAddr("stranger"));
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    // ---------------------------------------------------------------- execution window

    function test_executeNotBeforeVotingEnded() public {
        _voteToQuorum(0);
        _accept();
        _toTime(_proposal(id).endTime);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
        _toTime(vm.getBlockTimestamp() + 1);
        tk.execute(id);
    }

    function test_executeInTheLastSecondOfTheWindowWorksAndTheNextSecondIsTooLate() public {
        _voteToQuorum(0);
        _accept();
        uint256 end = _proposal(id).endTime;
        _toTime(end + 2 days + 1);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
        _toTime(end + 2 days);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    function test_executeTwiceRefused() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        tk.execute(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    function test_executeUnknownProposalRefused() public {
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id + 1);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(0);
    }

    function test_expiredPassedProposalCannotBeExecutedAndItsVotesComeBack() public {
        _voteToQuorum(0);
        _accept();
        _toTime(uint256(_proposal(id).endTime) + 2 days + 1);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
        vm.prank(alice);
        assertEq(tk.withdraw(id), QUORUM - threshold);
        assertEq(_module(token).manager(), creator);
    }

    // ---------------------------------------------------------------- an executed takeover ends the other proposals

    function test_executedTakeoverVoidsEarlierProposalsOnTheToken() public {
        _voteToQuorum(0);
        _accept();
        // A second proposal made two days later is still in voting when the first one is executed.
        _toTime(vm.getBlockTimestamp() + 2 days);
        _setBalance(token, bob, threshold);
        uint256 other = _propose(token, bob, carol);
        _afterVoting(id);
        assertGt(_proposal(other).endTime, vm.getBlockTimestamp());
        assertEq(tk.activeProposalIds(token).length, 1);
        tk.execute(id);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        _vote(other, alice, true, 1 ether);
        vm.prank(carol);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        tk.accept(other);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(other);
        assertEq(tk.activeProposalIds(token).length, 0);
        // Its votes are free at once.
        vm.prank(bob);
        assertEq(tk.withdraw(other), threshold);
    }

    function test_proposalInTheSecondOfATakeoverRefusedAndTheNextSecondAllowed() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        tk.execute(id);
        _setBalance(token, bob, threshold);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        _propose(token, bob, carol);
        _toTime(vm.getBlockTimestamp() + 1);
        assertGt(_propose(token, bob, carol), id);
    }

    function test_newProposalAgainstTheNewManagerCannotNameHimAgain() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        tk.execute(id);
        _toTime(vm.getBlockTimestamp() + 1);
        _setBalance(token, bob, threshold);
        vm.expectRevert(CommunityTakeover.NotCandidate.selector);
        _propose(token, bob, erin);
    }

    // ---------------------------------------------------------------- votes come back whatever the outcome

    function test_everyVoterWithdrawsAfterAFailedVote() public {
        _setBalance(token, bob, 10_000_000 ether);
        _vote(id, alice, true, 5_000_000 ether);
        _vote(id, bob, false, 10_000_000 ether);
        vm.prank(bob);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.withdraw(id);
        _afterVoting(id);
        vm.expectEmit(true, true, false, true, address(tk));
        emit CommunityTakeover.Withdrawn(id, bob, 10_000_000 ether);
        vm.prank(bob);
        assertEq(tk.withdraw(id), 10_000_000 ether);
        vm.prank(alice);
        assertEq(tk.withdraw(id), 5_000_000 ether);
        vm.prank(dave);
        assertEq(tk.withdraw(id), threshold);
        assertEq(RewardBase(token).lockedOf(bob), 0);
        assertEq(RewardBase(token).lockedOf(alice), 0);
        assertEq(RewardBase(token).lockedOf(dave), 0);
        // The tokens move and sell again.
        vm.prank(bob);
        ERC20(token).transfer(carol, 10_000_000 ether);
    }

    function test_votesStayLockedWhileAPassedProposalCanStillBeExecuted() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        vm.prank(alice);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.withdraw(id);
        tk.execute(id);
        vm.prank(alice);
        assertEq(tk.withdraw(id), QUORUM - threshold);
    }

    function test_withdrawTwiceOrWithoutVotesRefused() public {
        _afterVoting(id);
        vm.prank(dave);
        tk.withdraw(id);
        vm.prank(dave);
        vm.expectRevert(CommunityTakeover.NothingToWithdraw.selector);
        tk.withdraw(id);
        vm.prank(carol);
        vm.expectRevert(CommunityTakeover.NothingToWithdraw.selector);
        tk.withdraw(id);
    }

    function test_withdrawFromMissingProposalRefused() public {
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.withdraw(id + 1);
    }

    function test_withdrawManyUnlocksSeveralProposalsInOneCall() public {
        _setBalance(token, bob, threshold);
        uint256 second = _propose(token, bob, carol);
        _vote(id, alice, true, 1 ether);
        _vote(second, alice, true, 2 ether);
        _afterVoting(second);
        uint256[] memory ids = new uint256[](2);
        ids[0] = id;
        ids[1] = second;
        vm.prank(alice);
        assertEq(tk.withdrawMany(ids), 3 ether);
        assertEq(RewardBase(token).lockedOf(alice), 0);
    }

    function test_withdrawManyRevertsWhenOneIsNotFinished() public {
        _vote(id, alice, true, 1 ether);
        _toTime(vm.getBlockTimestamp() + 1 hours);
        _setBalance(token, bob, threshold);
        uint256 second = _propose(token, bob, carol);
        _vote(second, alice, true, 1 ether);
        // The first proposal ends before the second does; between the two ends only the first can be withdrawn from.
        _afterVoting(id);
        uint256[] memory ids = new uint256[](2);
        ids[0] = id;
        ids[1] = second;
        vm.prank(alice);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.withdrawMany(ids);
    }

    function test_votesOfACanceledProposalCanBeWithdrawnAtOnce() public {
        vm.prank(dave);
        tk.cancel(id);
        vm.prank(dave);
        assertEq(tk.withdraw(id), threshold);
    }

    // ---------------------------------------------------------------- pending flag

    function test_takeoverPendingFollowsTheLifeOfAProposal() public {
        assertTrue(tk.takeoverPending(token), "in voting");
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        assertTrue(tk.takeoverPending(token), "passed, not executed");
        _toTime(uint256(_proposal(id).endTime) + 2 days + 1);
        assertFalse(tk.takeoverPending(token), "window over");
    }

    function test_takeoverPendingEndsWithAFailedVoteAnExecutionAndACancel() public {
        _afterVoting(id);
        assertFalse(tk.takeoverPending(token), "failed vote");

        address other = _readyMarketAgain("PEND");
        _setBalance(other, dave, _threshold(other));
        uint256 canceled = _propose(other, dave, erin);
        assertTrue(tk.takeoverPending(other));
        vm.prank(dave);
        tk.cancel(canceled);
        assertFalse(tk.takeoverPending(other), "canceled");
    }

    function test_takeoverPendingEndsOnceTheTakeoverIsExecuted() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        tk.execute(id);
        assertFalse(tk.takeoverPending(token));
    }

    function test_unknownTokenHasNothingPending() public view {
        assertFalse(tk.takeoverPending(address(0xBEEF)));
    }

    // ---------------------------------------------------------------- the module side of a win

    function test_onlyTheTakeoverContractCanReplaceTheManagerThroughTheModule() public {
        MarketModule module = _module(token);
        address[3] memory callers = [creator, alice, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(MarketModule.NotManager.selector);
            module.setManagerFromTakeover(erin);
        }
        assertEq(module.manager(), creator);
        assertEq(module.takeover(), address(tk));
    }

    function test_winEmitsTheManagerChangeThroughTheMarketRegistry() public {
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        vm.expectEmit(true, true, true, false, address(d.marketCore));
        emit MarketCore.ManagerChanged(token, creator, erin);
        tk.execute(id);
    }

    function test_executeWhenTheManagerRoleWasHandedOnStillSetsTheCandidate() public {
        // The manager may hand the role to someone else during the vote; the vote's winner still replaces whoever holds it.
        MarketModule module = _module(token);
        vm.prank(creator);
        module.setManager(bob);
        _voteToQuorum(0);
        _accept();
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    // ---------------------------------------------------------------- helpers

    function _readyMarketAgain(string memory symbol) internal returns (address other) {
        other = _walletMarket(symbol);
        _community(other);
        _toTime(_launchedAt(other) + 3 days);
        _setHolders(other, HOLDERS);
    }
}
