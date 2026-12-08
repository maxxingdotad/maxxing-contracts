// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev Borrows tokens from a holder, votes with them, and tries to hand them back inside one transaction.
contract FlashVoter {
    function run(address token, address lender, CommunityTakeover takeover, uint256 id, uint256 amount) external {
        ERC20(token).transferFrom(lender, address(this), amount);
        takeover.vote(id, true, amount);
        ERC20(token).transfer(lender, amount);
    }
}

/// @dev Game plans around the community takeover that need no more than buying and holding tokens: re-using votes, borrowed votes,
///      proposal spam, blocking the creator, executing twice, a manager acting while losing.
contract TakeoverGamesTest is AttackBase {
    uint256 internal constant ELECTORATE = 400_000_000 ether;

    address internal token;
    MarketModule internal module;
    RewardBase internal rewardToken;
    address internal whale = makeAddr("whale");
    address internal proposer = makeAddr("proposer");
    address internal second = makeAddr("second proposer");
    address internal newWallet = makeAddr("new wallet");

    function setUp() public override {
        super.setUp();
        for (uint256 i; i < 3; ++i) {
            address who = i == 0 ? whale : i == 1 ? proposer : second;
            vm.deal(who, 1_000_000 ether);
        }
        token = _launchLanes("TAKE", 5_000, 5_000);
        module = _module(token);
        rewardToken = RewardBase(token);
        // A community: a whale with most of the votes, and two accounts holding well over the 2% needed to propose.
        _stack(whale, 220_000_000 ether);
        _stack(proposer, 90_000_000 ether);
        _stack(second, 90_000_000 ether);
        _stack(bob, 10_000_000 ether);
        _skip(3 days + 1);
    }

    function _stack(address who, uint256 target) internal {
        uint256 guard;
        while (ERC20(token).balanceOf(who) < target && guard++ < 200) {
            _buy(token, who, 0.4 ether);
            _next();
        }
        assertGe(ERC20(token).balanceOf(who), target, "could not stack the position");
    }

    function _propose(address who) internal returns (uint256 id) {
        vm.prank(who);
        id = d.takeover.propose(token, who);
    }

    function _vote(address who, uint256 id, bool support, uint256 amount) internal {
        vm.prank(who);
        d.takeover.vote(id, support, amount);
    }

    function _endVoting(uint256 id) internal {
        (,,, uint48 endTime,,,,,,,,) = d.takeover.proposals(id);
        vm.warp(uint256(endTime) + 1);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function test_votesCannotBeSpentTwiceMovedOrSold() public {
        uint256 eligible = rewardToken.eligibleSupply();
        assertGe(eligible, 350_000_000 ether);
        uint256 id = _propose(proposer);
        assertEq(
            rewardToken.lockedOf(proposer),
            eligible * d.takeover.PROPOSAL_THRESHOLD_BPS() / 10_000,
            "the proposer's 2% is locked as a yes vote"
        );
        // The whale votes with everything: it cannot vote again with the same tokens, on this proposal or another.
        uint256 whaleBalance = ERC20(token).balanceOf(whale);
        _vote(whale, id, true, whaleBalance);
        vm.prank(whale);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        d.takeover.vote(id, true, 1);
        // The locked tokens cannot be sent on, sold or moved to a second account that would vote again.
        vm.startPrank(whale);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        ERC20(token).transfer(newWallet, 1);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        d.router.sellExactInput(token, whaleBalance / 2, 1, whale, type(uint256).max);
        vm.stopPrank();
        assertEq(ERC20(token).balanceOf(newWallet), 0);
        vm.prank(newWallet);
        vm.expectRevert(CommunityTakeover.NotEnoughVotes.selector);
        d.takeover.vote(id, true, 1);
    }

    function test_borrowedTokensCannotVoteAndBeReturnedInOneTransaction() public {
        uint256 id = _propose(proposer);
        FlashVoter voter = new FlashVoter();
        uint256 amount = ERC20(token).balanceOf(whale);
        vm.prank(whale);
        ERC20(token).approve(address(voter), amount);
        (,,,,, uint256 yesBefore,,,,,,) = d.takeover.proposals(id);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        voter.run(token, whale, d.takeover, id, amount);
        (,,,,, uint256 yesAfter,,,,,,) = d.takeover.proposals(id);
        assertEq(yesAfter, yesBefore, "the borrowed vote left no trace");
        assertEq(rewardToken.lockedOf(address(voter)), 0);
        assertEq(ERC20(token).balanceOf(whale), amount, "the lender never lost the tokens");
    }

    function test_proposalSpamIsBoundedBySlotsAndTheProposerCooldown() public {
        uint256 first = _propose(proposer);
        // The same account cannot propose again within its cooldown (the stake is also locked behind the first proposal).
        vm.prank(proposer);
        vm.expectRevert(CommunityTakeover.ProposerCooldown.selector);
        d.takeover.propose(token, proposer);
        // Cancelling is only possible in the first hour and only while nobody else has voted.
        _vote(bob, first, true, 1 ether);
        vm.prank(proposer);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        d.takeover.cancel(first);
        // Five proposals fill the token's slots; a sixth is refused until one ends.
        uint256 count = 1;
        address[] memory others = new address[](4);
        for (uint256 i; i < others.length; ++i) {
            others[i] = makeAddr(string.concat("spammer ", vm.toString(i)));
            vm.deal(others[i], 1_000_000 ether);
            _stack(others[i], 9_000_000 ether);
            _propose(others[i]);
            ++count;
        }
        assertEq(count, d.takeover.MAX_ACTIVE_PROPOSALS());
        assertEq(d.takeover.activeProposalIds(token).length, 5);
        vm.prank(second);
        vm.expectRevert(CommunityTakeover.TooManyProposals.selector);
        d.takeover.propose(token, second);
        // Once voting ends the slots are free again and the stakes can be taken back.
        _endVoting(d.takeover.proposalCount());
        assertEq(d.takeover.activeProposalIds(token).length, 0);
        vm.prank(proposer);
        d.takeover.withdraw(first);
        assertEq(rewardToken.lockedOf(proposer), 0);
    }

    function test_aLiveProposalBlocksTheSwitchAndRenounceUntilItFails() public {
        // The creator wants to hand the share to holders; any holder with 2% can hold that up for the length of one vote.
        uint256 id = _propose(proposer);
        MarketModule m = module;
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        m.giveCreatorShareToHolders();
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        m.renounceManager();
        // The proposal fails for want of a quorum: right after voting ends, the creator can switch.
        _endVoting(id);
        assertFalse(d.takeover.takeoverPending(token));
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        assertEq(m.manager(), address(0));
        // The switch ended management, so nobody can propose any more.
        vm.prank(second);
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        d.takeover.propose(token, second);
    }

    function test_proposerCanTakeTheirProposalBackOnlyInTheFirstHourAndOnlyAlone() public {
        uint256 id = _propose(proposer);
        _skip(2 hours);
        vm.prank(proposer);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        d.takeover.cancel(id);
        uint256 fresh;
        {
            _endVoting(id);
            vm.prank(proposer);
            d.takeover.withdraw(id);
            fresh = d.takeover.proposalCount();
        }
        assertEq(fresh, id);
        // A cancel inside the hour frees the stake and the slot at once.
        _skip(7 days);
        uint256 next = _propose(proposer);
        vm.prank(proposer);
        d.takeover.cancel(next);
        vm.prank(proposer);
        d.takeover.withdraw(next);
        assertEq(rewardToken.lockedOf(proposer), 0);
        vm.prank(whale);
        vm.expectRevert(CommunityTakeover.VotingClosed.selector);
        d.takeover.vote(next, true, 1 ether);
    }

    function test_executionHappensOnceAndTheOldManagerCannotDodgeIt() public {
        uint256 id = _propose(proposer);
        _vote(whale, id, true, ERC20(token).balanceOf(whale));
        _endVoting(id);
        // A second proposal made earlier by another holder would also pass, but only one takeover can happen.
        // While the passed proposal waits, the old manager acts: new wallets, then a hand-over to a puppet.
        address puppet = makeAddr("puppet");
        address[] memory r = new address[](1);
        uint16[] memory s = new uint16[](1);
        (r[0], s[0]) = (creator, 10_000);
        vm.startPrank(creator);
        module.setRecipients(r, s);
        module.setManager(puppet);
        // Renouncing and handing the share to holders stay blocked while the passed proposal can still be executed.
        vm.stopPrank();
        vm.prank(puppet);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        module.renounceManager();
        d.takeover.execute(id);
        assertEq(module.manager(), proposer, "the vote's candidate replaced whoever was manager");
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        d.takeover.execute(id);
        // The old manager and the puppet have no say any more.
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setRecipients(r, s);
        vm.prank(puppet);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setManager(creator);
        // The new manager points the creator fee at a new wallet; only fees earned from now on go there.
        address[] memory nr = new address[](1);
        (nr[0]) = newWallet;
        vm.prank(proposer);
        module.setRecipients(nr, s);
        assertEq(module.recipientAt(0), newWallet);
        _assertModuleCovers(token);
    }

    function test_aSecondProposalIsVoidedByAnExecutedTakeover() public {
        uint256 first = _propose(proposer);
        _skip(1);
        vm.prank(second);
        uint256 other = d.takeover.propose(token, second);
        _vote(whale, first, true, 200_000_000 ether);
        _vote(whale, other, true, 20_000_000 ether);
        _endVoting(first);
        d.takeover.execute(first);
        // The other proposal started before the takeover, so it is void: it cannot be executed and its votes can be withdrawn.
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        d.takeover.execute(other);
        vm.prank(whale);
        assertGt(d.takeover.withdraw(other), 0);
        assertFalse(d.takeover.takeoverPending(token));
    }

    function test_everyoneGetsTheirTokensBackAfterTheVoteWhateverTheOutcome() public {
        uint256 id = _propose(proposer);
        _vote(bob, id, false, 5_000_000 ether);
        _vote(whale, id, false, 100_000_000 ether);
        vm.prank(bob);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        d.takeover.withdraw(id);
        _endVoting(id);
        // The proposal fails: more no than yes. Everyone unlocks, including the proposer.
        vm.prank(bob);
        d.takeover.withdraw(id);
        vm.prank(whale);
        d.takeover.withdraw(id);
        vm.prank(proposer);
        d.takeover.withdraw(id);
        assertEq(rewardToken.lockedOf(bob) + rewardToken.lockedOf(whale) + rewardToken.lockedOf(proposer), 0);
        vm.prank(whale);
        ERC20(token).transfer(newWallet, 1 ether);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        d.takeover.execute(id);
    }
}
