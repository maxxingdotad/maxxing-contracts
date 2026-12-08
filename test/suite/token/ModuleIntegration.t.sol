// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev The token working with the real fee module, hook and takeover contract of a deployed protocol.
contract TokenModuleIntegrationTest is MaxxingBase {
    bytes32 private constant DISTRIBUTED = keccak256("RewardsDistributed(uint8,uint256,uint256)");

    /// @dev Trades that send fees to the module and let the hook run its jobs.
    function _churn(address token, uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            _buy(token, carol, 1 ether);
            _next();
            _sell(token, carol, MarketToken(token).balanceOf(carol) / 3);
            _next();
        }
        for (uint256 i; i < 6; ++i) {
            if (!d.hook.poke(token)) break;
            _next();
        }
    }

    function _distributedSince(address token, Vm.Log[] memory logs) internal pure returns (uint256 total) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == token && logs[i].topics[0] == DISTRIBUTED) {
                (uint256 amount,) = abi.decode(logs[i].data, (uint256, uint256));
                total += amount;
            }
        }
    }

    function _earned(MarketToken token) internal view returns (uint256) {
        return token.accumulated(0, alice) + token.accumulated(0, bob) + token.accumulated(0, carol) + token.accumulated(0, creator);
    }

    function test_holdersEarnFromTheRealModuleAndNeverMoreThanWasSharedOut() public {
        MarketToken token = MarketToken(_launchLanes("RWD", 0, 10_000));
        vm.recordLogs();
        _buy(address(token), alice, 1 ether);
        _next();
        _buy(address(token), bob, 2 ether);
        _next();
        _churn(address(token), 3);
        uint256 shared = _distributedSince(address(token), vm.getRecordedLogs());
        assertGt(shared, 0, "the module shared fees with holders");
        assertLe(_earned(token), shared, "holders are owed at most what was shared");
        assertGt(token.accumulated(0, alice), 0);
        assertGt(token.accumulated(0, bob), 0);
        assertEq(token.accumulated(0, creator), 0, "the creator holds nothing and earns nothing");
        assertEq(token.accumulated(0, address(d.router)), 0);
    }

    function test_aClaimPaysExactlyWhatTheTokenRecordsAndLeavesNothingWithdrawable() public {
        MarketToken token = MarketToken(_launchLanes("CLM", 0, 10_000));
        MarketModule module = _module(address(token));
        _buy(address(token), alice, 1 ether);
        _next();
        _churn(address(token), 4);
        uint256 recordedBefore = token.accumulated(0, alice) - token.withdrawable(0, alice);
        uint256 balanceBefore = alice.balance;
        uint256 quotePaid;
        vm.prank(alice);
        try module.claimAll(alice) returns (uint256 paid) {
            quotePaid = paid;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), MarketModule.NothingToClaim.selector, "only 'nothing to claim' may stop a claim");
        }
        assertEq(alice.balance - balanceBefore, quotePaid, "what was paid arrived");
        assertEq(token.withdrawable(0, alice), 0);
        assertEq(token.accumulated(0, alice), recordedBefore + quotePaid, "every unit earned is either paid before or paid now");
        assertGt(token.accumulated(0, alice), 0);
    }

    function test_theModuleHoldsAtLeastWhatHoldersCanStillWithdraw() public {
        MarketToken token = MarketToken(_launchLanes("COV", 0, 10_000));
        _buy(address(token), alice, 1 ether);
        _next();
        _buy(address(token), bob, 1 ether);
        _next();
        _churn(address(token), 3);
        address module = d.marketCore.market(address(token)).module;
        uint256 owed = token.withdrawable(0, alice) + token.withdrawable(0, bob) + token.withdrawable(0, carol);
        assertGe(module.balance, owed, "the module's quote covers every holder's withdrawable reward");
    }

    function test_eligibleSupplyStaysEqualToTheEarningHoldersBalancesAfterFeeRounds() public {
        MarketToken token = MarketToken(_launchLanes("ELIG", 0, 10_000));
        _buy(address(token), alice, 1 ether);
        _next();
        _buy(address(token), bob, 1 ether);
        _next();
        _churn(address(token), 4);
        uint256 holders = token.balanceOf(alice) + token.balanceOf(bob) + token.balanceOf(carol) + token.balanceOf(creator);
        assertEq(token.eligibleSupply(), holders, "the eligible supply is what the earning holders hold");
        assertEq(token.totalSupply(), TOTAL_SUPPLY);
    }

    function test_tokensLockedByTheTakeoverContractCannotBeSold() public {
        MarketToken token = MarketToken(_launchLanes("LCK", 10_000, 0));
        uint256 got = _buy(address(token), alice, 1 ether);
        _next();
        vm.prank(address(d.takeover));
        token.lock(alice, got);
        vm.prank(alice);
        token.approve(address(d.router), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        d.router.sellExactInput(address(token), got / 2, 1, alice, block.timestamp);
        vm.prank(alice);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.transfer(bob, 1);
        vm.prank(address(d.takeover));
        token.unlock(alice, got);
        assertGt(_sell(address(token), alice, got / 2), 0);
    }

    function test_theSwitchToHoldersTurnsRewardsOnForTheTokenAndEarlierHoldersEarn() public {
        MarketToken token = MarketToken(_launchLanes("SW", 10_000, 0));
        MarketModule module = _module(address(token));
        assertFalse(token.rewardsOn());
        _buy(address(token), alice, 1 ether);
        _next();
        uint256 eligibleBefore = token.eligibleSupply();
        assertEq(eligibleBefore, token.balanceOf(alice));
        _skip(1 days + 1);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertTrue(token.rewardsOn());
        assertEq(token.streams(), 1);
        assertEq(token.features(), 2, "the launch feature set stays votes only");
        assertEq(token.eligibleSupply(), eligibleBefore, "the stored figure starts at the computed one");
        assertEq(token.holderCount(), 0, "earlier holders are not listed yet");
        address[] memory accounts = new address[](1);
        accounts[0] = alice;
        token.indexHolders(accounts);
        assertEq(token.holderIndexPlusOne(alice), 1);
        _buy(address(token), bob, 1 ether);
        _next();
        _churn(address(token), 3);
        assertGt(token.accumulated(0, alice), 0, "alice earns from fees after the switch on tokens she held before");
        assertGt(token.accumulated(0, bob), 0);
    }

    function test_noFurtherSwitchCanReachTheTokenOnceRewardsAreOn() public {
        MarketToken token = MarketToken(_launchLanes("SW2", 10_000, 0));
        MarketModule module = _module(address(token));
        _skip(1 days + 1);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.giveCreatorShareToHolders();
        vm.prank(address(module));
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        token.activateRewards();
    }
}
