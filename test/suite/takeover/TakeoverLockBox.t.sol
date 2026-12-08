// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {CreatorLockBox} from "../../../src/market/CreatorLock.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {TakeoverBase} from "./TakeoverBase.sol";

/// @dev The holders' supply leaves out only the creator's principal still locked in the `CreatorLock` box (`amount - claimed`,
///      capped at the box's balance). Tokens that reach the box beyond that count as holders' supply, so nobody can lower the
///      quorum by sending tokens to the box.
contract TakeoverLockBoxTest is TakeoverBase {
    uint256 internal constant LOCK = 30 days;
    uint256 internal constant VEST = 30 days;

    /// @dev A market whose creator locked a launch buy that vests over `VEST` after `LOCK`, with a community on top, at the first
    ///      moment a proposal is allowed.
    function _vestingMarket(string memory symbol) internal returns (address token, CreatorLockBox box) {
        LaunchFactory.LaunchConfig memory config = _cfg(200, _lanes(10_000, 0));
        config.lockDuration = uint32(LOCK);
        config.vestDuration = uint32(VEST);
        vm.prank(creator);
        (token,,) = d.router.launchAndBuy{value: 0.5 ether}(_token(symbol), config, 0.5 ether, 1, block.timestamp, address(0));
        _pastLaunchLimits();
        box = CreatorLockBox(payable(d.creatorLock.boxFor(token)));
        _community(token);
        _buy(token, alice, 2 ether);
        _next();
        _toProposalAge(token);
    }

    /// @dev A proposal's saved supply, with a proposer who holds the threshold.
    function _proposeNow(address token) internal returns (uint256 id) {
        _setBalance(token, dave, _threshold(token));
        id = _propose(token, dave, bob);
    }

    function test_theWholeLockedPrincipalIsLeftOutAtTheStart() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB1");
        uint256 locked = uint256(box.amount()) - box.claimed();
        assertEq(box.claimed(), 0);
        assertEq(ERC20(token).balanceOf(address(box)), locked);
        assertEq(_holders(token), RewardBase(token).eligibleSupply() - locked);
        uint256 id = _proposeNow(token);
        assertEq(_proposal(id).eligibleSupply, RewardBase(token).eligibleSupply() - locked, "the saved supply leaves out the principal");
    }

    function test_onlyWhatIsStillLockedIsLeftOutAfterAPartialClaim() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB2");
        uint256 amount = box.amount();
        // Half way through the vesting, half of the principal can be claimed.
        _toTime(box.unlockAt() + VEST / 2);
        uint256 claimedNow = box.claim();
        assertApproxEqAbs(claimedNow, amount / 2, 1, "half of the principal vested");
        uint256 stillLocked = uint256(box.amount()) - box.claimed();
        assertEq(ERC20(token).balanceOf(address(box)), stillLocked, "the box holds exactly what is still locked");
        // The creator now holds the released half as an ordinary holder, so it counts.
        assertEq(ERC20(token).balanceOf(creator), claimedNow);
        assertEq(_holders(token), RewardBase(token).eligibleSupply() - stillLocked);
        uint256 id = _proposeNow(token);
        assertEq(_proposal(id).eligibleSupply, RewardBase(token).eligibleSupply() - stillLocked, "only the still-locked half is left out");
        assertGt(stillLocked, 0);
        assertLt(stillLocked, amount);
    }

    function test_nothingIsLeftOutOnceThePrincipalIsClaimed() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB3");
        _toTime(box.vestEnd());
        box.claimPrincipal();
        assertEq(box.claimed(), box.amount());
        assertEq(ERC20(token).balanceOf(address(box)), 0);
        assertEq(_holders(token), RewardBase(token).eligibleSupply(), "an empty box leaves nothing out");
    }

    function test_anOutsiderSendingTokensToTheBoxDoesNotLowerTheQuorum() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB4");
        uint256 holdersBefore = _holders(token);
        uint256 quorumBefore = holdersBefore * tk.QUORUM_BPS() / Types.BPS;
        uint256 sent = ERC20(token).balanceOf(alice) / 2;
        assertGt(sent, 0);
        // An outsider (alice, an ordinary holder) tries to shrink the electorate by parking half of her tokens in the box.
        vm.prank(alice);
        ERC20(token).transfer(address(box), sent);
        assertEq(ERC20(token).balanceOf(address(box)), uint256(box.amount()) - box.claimed() + sent, "the box holds the extra tokens");
        // The old rule (the box's whole balance is left out) would have lowered the supply by `sent`. The supply is unchanged.
        assertEq(_holders(token), holdersBefore, "tokens beyond the principal count as holders' supply");
        assertEq(holdersBefore * tk.QUORUM_BPS() / Types.BPS, quorumBefore);
        uint256 id = _proposeNow(token);
        assertEq(_proposal(id).eligibleSupply, holdersBefore, "the proposal saves the unchanged supply");
    }

    function test_theCreatorSendingTokensToTheBoxDoesNotLowerTheQuorum() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB5");
        // The creator buys tokens and parks them in the box.
        uint256 got = _buy(token, creator, 1 ether);
        _next();
        uint256 holdersBefore = _holders(token);
        vm.prank(creator);
        ERC20(token).transfer(address(box), got);
        assertEq(_holders(token), holdersBefore, "the creator moving tokens into the box leaves the holders' supply as it was");
        uint256 id = _proposeNow(token);
        assertEq(_proposal(id).eligibleSupply, holdersBefore);
        // Those tokens can be taken out by the creator at any time, which is why they count.
        uint256 before = ERC20(token).balanceOf(creator);
        box.claim();
        assertEq(ERC20(token).balanceOf(creator) - before, got, "the extra tokens leave the box on any claim");
    }

    function test_tokensSentToTheBoxAfterAPartialClaimStillCount() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB6");
        _toTime(box.unlockAt() + VEST / 2);
        box.claim();
        uint256 holdersBefore = _holders(token);
        uint256 sent = ERC20(token).balanceOf(alice) / 3;
        vm.prank(alice);
        ERC20(token).transfer(address(box), sent);
        assertEq(_holders(token), holdersBefore);
        assertEq(_holders(token), RewardBase(token).eligibleSupply() - (uint256(box.amount()) - box.claimed()));
    }

    function test_theLeftOutPartNeverExceedsTheBoxBalance() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB7");
        uint256 stillLocked = uint256(box.amount()) - box.claimed();
        // A box that somehow holds less than its principal (nothing in the contracts can do this; the balance is forced here)
        // leaves out only what it holds.
        uint256 half = stillLocked / 2;
        uint256 eligibleBefore = RewardBase(token).eligibleSupply();
        deal(token, address(box), half, false);
        assertEq(ERC20(token).balanceOf(address(box)), half);
        uint256 eligibleNow = RewardBase(token).eligibleSupply();
        assertEq(_holders(token), eligibleNow - half, "capped at the box's balance");
        assertGt(eligibleBefore, 0);
        uint256 id = _proposeNow(token);
        assertEq(_proposal(id).eligibleSupply, eligibleNow - half);
        // And an empty box leaves nothing out.
        deal(token, address(box), 0, false);
        assertEq(_holders(token), RewardBase(token).eligibleSupply());
    }

    function test_theLiveSupplyAtExecutionUsesTheSameRule() public {
        (address token, CreatorLockBox box) = _vestingMarket("LB8");
        uint256 id = _proposeNow(token);
        uint256 saved = _proposal(id).eligibleSupply;
        // During the vote an outsider parks tokens in the box. The live supply does not fall below the saved one, so the quorum
        // is still the saved one and the vote cannot be made to pass with less turnout.
        uint256 sent = ERC20(token).balanceOf(alice) / 2;
        vm.prank(alice);
        ERC20(token).transfer(address(box), sent);
        assertEq(_holders(token), saved);
        uint256 quorum = (saved * tk.QUORUM_BPS() + Types.BPS - 1) / Types.BPS;
        uint256 have = _proposal(id).yesVotes + _proposal(id).noVotes;
        if (quorum > have + 1) _vote(id, alice, true, quorum - have - 1);
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }
}
