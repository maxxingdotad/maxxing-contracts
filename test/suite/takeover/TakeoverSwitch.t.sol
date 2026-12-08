// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TakeoverBase} from "./TakeoverBase.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {CreatorLock} from "../../../src/market/CreatorLock.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";

/// @dev The module's one-way switches while a takeover may be decided, and the contract's constructor and events.
contract TakeoverSwitchTest is TakeoverBase {
    address internal token;
    MarketModule internal module;
    uint256 internal id;

    function setUp() public override {
        super.setUp();
        token = _readyMarket("SWITCH");
        module = _module(token);
        _setBalance(token, dave, _threshold(token));
        id = _propose(token, dave, erin);
    }

    // ---------------------------------------------------------------- while a vote is open

    function test_managerCannotGiveTheShareToHoldersWhileAVoteIsOpen() public {
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        module.giveCreatorShareToHolders();
        // The call changed nothing: rewards are still off and the creator is still the manager.
        assertFalse(RewardBase(token).rewardsOn());
        assertEq(module.manager(), creator);
        assertEq(module.recipientCount(), 1);
    }

    function test_managerCannotRenounceWhileAVoteIsOpen() public {
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        module.renounceManager();
        assertEq(module.manager(), creator);
    }

    function test_managerCannotEscapeAPassedProposalThatIsNotExecutedYet() public {
        _reachQuorum(id);
        vm.prank(erin);
        tk.accept(id);
        _afterVoting(id);
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        module.giveCreatorShareToHolders();
        vm.prank(creator);
        vm.expectRevert(MarketModule.TakeoverPending.selector);
        module.renounceManager();
    }

    function test_managerCanGiveTheShareToHoldersAfterAFailedVote() public {
        _afterVoting(id);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertEq(module.manager(), address(0));
        assertTrue(RewardBase(token).rewardsOn());
        // The one-way switch also ends takeover: nothing can be proposed any more.
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        _propose(token, alice, bob);
    }

    function test_managerCanGiveTheShareToHoldersAfterTheExecutionWindowOfAPassedVote() public {
        _reachQuorum(id);
        vm.prank(erin);
        tk.accept(id);
        _toTime(uint256(_proposal(id).endTime) + tk.executionWindow() + 1);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertEq(module.manager(), address(0));
    }

    function test_onlyTheProposerCanCancelAndThenTheManagerCanSwitch() public {
        // Only the proposer can cancel; the manager has no way to end a vote early.
        vm.prank(creator);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.cancel(id);
        vm.prank(dave);
        tk.cancel(id);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertEq(module.manager(), address(0));
    }

    function test_proposerCancelingAndProposingAgainCannotHoldTheSwitchBackForever() public {
        // The pending flag ignores canceled proposals, so propose-and-cancel cycles do not block the manager.
        vm.prank(dave);
        tk.cancel(id);
        assertFalse(tk.takeoverPending(token));
        _setBalance(token, bob, _threshold(token));
        uint256 second = _propose(token, bob, erin);
        vm.prank(bob);
        tk.cancel(second);
        assertFalse(tk.takeoverPending(token));
        vm.prank(creator);
        module.renounceManager();
        assertEq(module.manager(), address(0));
    }

    function test_managerMayStillChangeWalletsWhileAVoteIsOpen() public {
        // Only the two one-way switches wait for the vote; the wallets stay the manager's to set until a takeover executes.
        address[] memory recipients = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (recipients[0], shares[0]) = (newWallet, 10_000);
        vm.prank(creator);
        module.setRecipients(recipients, shares);
        assertEq(module.recipientAt(0), newWallet);
    }

    function test_removedManagerOfALostVoteCannotRedirectAfterTheTakeover() public {
        _reachQuorum(id);
        vm.prank(erin);
        tk.accept(id);
        _afterVoting(id);
        tk.execute(id);
        address[] memory recipients = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (recipients[0], shares[0]) = (creator, 10_000);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setRecipients(recipients, shares);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.giveCreatorShareToHolders();
    }

    function test_theNewManagerCanGiveTheShareToHoldersOnceNoVoteIsOpen() public {
        _reachQuorum(id);
        vm.prank(erin);
        tk.accept(id);
        _afterVoting(id);
        tk.execute(id);
        vm.prank(erin);
        module.giveCreatorShareToHolders();
        assertEq(module.manager(), address(0));
        assertTrue(RewardBase(token).rewardsOn());
    }

    // ---------------------------------------------------------------- constructor and constants

    function test_constructorValuesAreTheDeployedOnes() public view {
        assertEq(address(tk.marketCore()), address(d.marketCore));
        assertEq(address(tk.creatorLock()), address(d.creatorLock));
        assertEq(tk.votingPeriod(), 3 days);
        assertEq(tk.executionWindow(), 2 days);
        assertEq(tk.proposerCooldown(), 7 days);
        assertEq(tk.MIN_MARKET_AGE(), 3 days);
        assertEq(tk.MIN_ELIGIBLE_SUPPLY(), 350_000_000 ether);
        assertEq(tk.PROPOSAL_THRESHOLD_BPS(), 200);
        assertEq(tk.QUORUM_BPS(), 3_500);
        assertEq(tk.MAX_ACTIVE_PROPOSALS(), 5);
        assertEq(tk.CANCEL_WINDOW(), 1 hours);
    }

    function test_zeroVotingPeriodOrExecutionWindowRefused() public {
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        new CommunityTakeover(d.marketCore, d.creatorLock, 0, 1 days, 0);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        new CommunityTakeover(d.marketCore, d.creatorLock, 1 days, 0, 0);
    }

    function test_zeroCooldownAndNoCreatorLockAreAllowed() public {
        CommunityTakeover other = new CommunityTakeover(d.marketCore, d.creatorLock, 1 days, 1 days, 0);
        assertEq(other.proposerCooldown(), 0);
        CommunityTakeover noLock = new CommunityTakeover(d.marketCore, CreatorLock(address(0)), 1 days, 1 days, 7 days);
        assertEq(address(noLock.creatorLock()), address(0));
    }

    function test_aTakeoverContractThatIsNotTheTokensOwnIsRefused() public {
        // A second deployment is not the contract the token names, so it cannot propose on the market.
        CommunityTakeover other = new CommunityTakeover(d.marketCore, d.creatorLock, 3 days, 2 days, 7 days);
        vm.prank(alice);
        vm.expectRevert(CommunityTakeover.NotTakeoverMarket.selector);
        other.propose(token, bob);
    }

    function test_noOutsiderCanLockOrUnlockTokens() public {
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotTakeover.selector);
        RewardBase(token).lock(alice, 1);
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotTakeover.selector);
        RewardBase(token).unlock(dave, 1);
    }

    // ---------------------------------------------------------------- events

    function test_proposeEmitsProposedAndTheProposersYesVote() public {
        _setBalance(token, bob, _threshold(token));
        uint256 next = tk.proposalCount() + 1;
        uint48 start = uint48(vm.getBlockTimestamp());
        vm.expectEmit(true, true, true, true, address(tk));
        emit CommunityTakeover.Proposed(next, token, carol, bob, start, start + 3 days);
        vm.expectEmit(true, false, false, true, address(tk));
        emit CommunityTakeover.Voted(next, bob, true, _threshold(token));
        _propose(token, bob, carol);
    }

    function test_proposingYourselfEmitsAccepted() public {
        _setBalance(token, bob, _threshold(token));
        uint256 next = tk.proposalCount() + 1;
        vm.expectEmit(true, true, false, false, address(tk));
        emit CommunityTakeover.Accepted(next, bob);
        _propose(token, bob, bob);
    }
}
