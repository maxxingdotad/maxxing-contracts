// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {stdError} from "forge-std/StdError.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {TokenBase} from "./TokenBase.sol";

/// @dev Turning rewards on after launch, listing earlier holders, and the vote locks.
contract TokenActivationTest is TokenBase {
    event RewardsActivated(uint256 eligibleSupply);
    event HolderIndexed(address indexed account, uint256 indexed index);

    MarketToken internal token;

    function _activate() internal {
        vm.prank(tModule);
        token.activateRewards();
    }

    /// @dev A votes-only token with alice, bob and carol holding UNIT, UNIT and 2 UNIT, rewards off.
    function _votesToken() internal {
        token = _market(VOTES);
        _give(token, alice, UNIT);
        _give(token, bob, UNIT);
        _give(token, carol, 2 * UNIT);
        _later();
    }

    // ---------------------------------------------------------------- activateRewards

    function test_onlyTheModuleActivates() public {
        _votesToken();
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
        vm.prank(tTakeover);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
    }

    function test_nobodyActivatesBeforeAModuleIsSet() public {
        token = _deploy(VOTES, tAdapter);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
    }

    function test_aTokenWithoutTheVotesBitCanNeverGetRewards() public {
        token = _market(0);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsNotAvailable.selector);
        token.activateRewards();
        assertFalse(token.rewardsOn());
    }

    function test_aTokenWithRewardsAlreadyRefusesActivation() public {
        token = _market(REWARDS | VOTES);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        token.activateRewards();
        token = _market(REWARDS);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        token.activateRewards();
    }

    function test_activationIsOneWay() public {
        _votesToken();
        assertFalse(token.rewardsOn());
        assertEq(token.streams(), 0);
        vm.expectEmit(false, false, false, true, address(token));
        emit RewardsActivated(4 * UNIT);
        _activate();
        assertTrue(token.rewardsOn());
        assertEq(token.streams(), 1);
        assertEq(token.features(), VOTES, "the launch feature set does not show it");
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        token.activateRewards();
        assertTrue(token.rewardsOn());
    }

    function test_theEligibleSupplyIsTheSameBeforeAndAfterActivation() public {
        _votesToken();
        vm.prank(alice);
        token.transfer(tPoolManager, UNIT / 2);
        uint256 before = token.eligibleSupply();
        assertEq(before, 4 * UNIT - UNIT / 2);
        _activate();
        assertEq(token.eligibleSupply(), before);
        vm.prank(bob);
        token.transfer(tHook, UNIT / 4);
        assertEq(token.eligibleSupply(), before - UNIT / 4, "stored from now on, and kept in step");
    }

    function test_beforeActivationAnOwnerOfTokensIsNotListedAndEarnsNothing() public {
        _votesToken();
        assertEq(token.holderCount(), 0);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.distribute(0, 1);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.withdrawable(0, alice);
    }

    function test_holdersFromBeforeActivationEarnWithoutBeingListed() public {
        _votesToken();
        _activate();
        assertEq(token.holderCount(), 0, "nobody is listed until they move or are indexed");
        assertTrue(_distribute(token, 0, 4_000_000));
        assertEq(token.accumulated(0, alice), 1_000_000);
        assertEq(token.accumulated(0, carol), 2_000_000);
        assertEq(token.withdrawable(0, carol), 2_000_000);
        vm.prank(tModule);
        token.recordPayout(0, carol, 2_000_000);
        assertEq(token.withdrawable(0, carol), 0);
    }

    function test_anEarlyHolderWhoMovesIsListedAndKeepsWhatTheirTokensEarn() public {
        _votesToken();
        _activate();
        _distribute(token, 0, 4_000_000);
        _later();
        vm.prank(carol);
        token.transfer(dave, UNIT);
        // Dave joined (UNIT is above the minimum); carol still holds UNIT, so she is listed as a recipient only when she receives.
        assertEq(token.holderCount(), 1);
        assertEq(token.holderAt(0), dave);
        assertEq(token.accumulated(0, carol), 2_000_000, "what carol earned before moving stays hers");
        assertEq(token.accumulated(0, dave), 0);
    }

    function test_activationDoesNotChangeTheLocksOrTheModule() public {
        _votesToken();
        vm.prank(tTakeover);
        token.lock(alice, UNIT / 2);
        _activate();
        assertEq(token.lockedOf(alice), UNIT / 2);
        assertEq(token.module(), tModule);
        vm.prank(alice);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.transfer(bob, UNIT / 2 + 1);
    }

    // ---------------------------------------------------------------- indexHolders

    function test_indexHoldersListsEarlyHoldersOnce() public {
        _votesToken();
        _activate();
        address[] memory accounts = new address[](3);
        (accounts[0], accounts[1], accounts[2]) = (alice, bob, carol);
        vm.expectEmit(true, true, false, false, address(token));
        emit HolderIndexed(alice, 0);
        vm.prank(dave);
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 3);
        assertEq(token.holderAt(0), alice);
        assertEq(token.holderAt(1), bob);
        assertEq(token.holderAt(2), carol);
        vm.prank(dave);
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 3, "a second call changes nothing");
    }

    function test_indexHoldersSkipsDuplicatesNonHoldersExcludedAndSmallBalances() public {
        _votesToken();
        _give(token, dave, MIN_INDEX - 1);
        _activate();
        address[] memory accounts = new address[](9);
        accounts[0] = alice;
        accounts[1] = alice;
        accounts[2] = makeAddr("never held");
        accounts[3] = tPoolManager;
        accounts[4] = address(token);
        accounts[5] = DEAD;
        accounts[6] = dave;
        accounts[7] = address(0);
        accounts[8] = tModule;
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 1);
        assertEq(token.holderAt(0), alice);
    }

    function test_indexHoldersAcceptsTheMinimumBalanceExactly() public {
        _votesToken();
        _give(token, dave, MIN_INDEX);
        _activate();
        address[] memory accounts = new address[](1);
        accounts[0] = dave;
        token.indexHolders(accounts);
        assertEq(token.holderIndexPlusOne(dave), 1);
    }

    function test_indexHoldersDoesNothingWhileRewardsAreOffOrBeforeAModule() public {
        _votesToken();
        address[] memory accounts = new address[](1);
        accounts[0] = alice;
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 0, "rewards are off");
        MarketToken noModule = _deploy(REWARDS, alice);
        noModule.indexHolders(accounts);
        assertEq(noModule.holderCount(), 0, "no module yet");
    }

    function test_anEmptyListIsHarmless() public {
        _votesToken();
        _activate();
        token.indexHolders(new address[](0));
        assertEq(token.holderCount(), 0);
    }

    // ---------------------------------------------------------------- vote locks

    function test_onlyTheTakeoverContractLocksAndUnlocks() public {
        _votesToken();
        address[4] memory others = [alice, tModule, address(this), address(0)];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(RewardBase.NotTakeover.selector);
            token.lock(alice, 1);
            vm.prank(others[i]);
            vm.expectRevert(RewardBase.NotTakeover.selector);
            token.unlock(alice, 1);
        }
    }

    function test_noOneLocksATokenWithoutTheVotesBit() public {
        MarketToken plain = _market(REWARDS);
        vm.prank(tTakeover);
        vm.expectRevert(RewardBase.NotTakeover.selector);
        plain.lock(alice, 0);
        vm.prank(tTakeover);
        vm.expectRevert(RewardBase.NotTakeover.selector);
        plain.unlock(alice, 0);
    }

    function test_lockAddsUpAndIsCappedByTheBalance() public {
        _votesToken();
        vm.startPrank(tTakeover);
        token.lock(alice, UNIT / 2);
        token.lock(alice, UNIT / 4);
        assertEq(token.lockedOf(alice), UNIT / 2 + UNIT / 4);
        token.lock(alice, UNIT / 4);
        assertEq(token.lockedOf(alice), UNIT, "the whole balance can be locked");
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.lock(alice, 1);
        vm.stopPrank();
        assertEq(token.lockedOf(alice), UNIT);
    }

    function test_lockedTokensCannotBeTransferred() public {
        _votesToken();
        vm.prank(tTakeover);
        token.lock(alice, UNIT - 100);
        vm.prank(alice);
        token.transfer(bob, 100);
        vm.prank(alice);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.transfer(bob, 1);
        assertEq(token.balanceOf(alice), UNIT - 100);
    }

    function test_lockedTokensCannotBeSpentByASpenderOrBurned() public {
        _votesToken();
        vm.prank(alice);
        token.approve(bob, type(uint256).max);
        vm.prank(tTakeover);
        token.lock(alice, UNIT);
        vm.prank(bob);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.transferFrom(alice, bob, 1);
        vm.prank(alice);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.burn(1);
        vm.prank(bob);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.burnFrom(alice, 1);
    }

    function test_lockedTokensCanStillBeReceivedIntoAndUnlockedOnes() public {
        _votesToken();
        vm.prank(tTakeover);
        token.lock(alice, UNIT);
        vm.prank(bob);
        token.transfer(alice, UNIT);
        assertEq(token.balanceOf(alice), 2 * UNIT);
        vm.prank(alice);
        token.transfer(carol, UNIT);
        assertEq(token.lockedOf(alice), UNIT);
    }

    function test_unlockFreesTheTokens() public {
        _votesToken();
        vm.prank(tTakeover);
        token.lock(alice, UNIT);
        vm.prank(tTakeover);
        token.unlock(alice, UNIT / 2);
        assertEq(token.lockedOf(alice), UNIT / 2);
        vm.prank(alice);
        token.transfer(bob, UNIT / 2);
        vm.prank(tTakeover);
        token.unlock(alice, UNIT / 2);
        assertEq(token.lockedOf(alice), 0);
        vm.prank(alice);
        token.transfer(bob, UNIT / 2);
        assertEq(token.balanceOf(alice), 0);
    }

    function test_unlockingMoreThanLockedReverts() public {
        _votesToken();
        vm.prank(tTakeover);
        token.lock(alice, 10);
        vm.prank(tTakeover);
        vm.expectRevert(stdError.arithmeticError);
        token.unlock(alice, 11);
    }

    function test_locksAreIndependentPerHolderAndPerToken() public {
        _votesToken();
        MarketToken other = _market(VOTES);
        _give(other, alice, UNIT);
        vm.prank(tTakeover);
        token.lock(alice, UNIT);
        assertEq(other.lockedOf(alice), 0);
        assertEq(token.lockedOf(bob), 0);
        vm.prank(alice);
        other.transfer(bob, UNIT);
    }

    function test_locksWorkTogetherWithRewardsAndTheHolderList() public {
        token = _market(REWARDS | VOTES);
        _give(token, alice, 2 * MIN_INDEX);
        vm.prank(tTakeover);
        token.lock(alice, 2 * MIN_INDEX);
        vm.prank(alice);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.transfer(bob, 1);
        assertEq(token.holderCount(), 1, "a refused transfer leaves the list as it was");
        assertEq(token.eligibleSupply(), 2 * MIN_INDEX);
        vm.prank(tTakeover);
        token.unlock(alice, 2 * MIN_INDEX);
        vm.prank(alice);
        token.transfer(bob, 2 * MIN_INDEX);
        assertEq(token.holderAt(0), bob);
    }

    function test_aTransferTooLargeForTheBalanceStillSaysSoWhenLocked() public {
        _votesToken();
        vm.prank(tTakeover);
        token.lock(alice, 10);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, UNIT, UNIT + 1));
        token.transfer(bob, UNIT + 1);
    }
}
