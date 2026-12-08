// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MaxxingBase} from "../MaxxingBase.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {CreatorLockBox} from "../../../src/market/CreatorLock.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {Types} from "../../../src/libraries/Types.sol";

/// @dev Shared helpers of the takeover tests: a market with a Creator Wallets share, a community of holders, exact balances
///      and the clock of a proposal.
abstract contract TakeoverBase is MaxxingBase {
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    CommunityTakeover internal tk;
    address internal dave = makeAddr("dave");
    address internal erin = makeAddr("erin");
    address internal newWallet = makeAddr("new wallet");

    function setUp() public virtual override {
        super.setUp();
        tk = d.takeover;
        vm.deal(dave, 1_000_000 ether);
        vm.deal(erin, 1_000_000 ether);
    }

    // ---------------------------------------------------------------- markets

    /// @dev A 2% market whose whole creator fee goes to `creatorWallet`, managed by `creator`. Launch limits are over.
    function _walletMarket(string memory symbol) internal returns (address token) {
        token = _launchLanes(symbol, 10_000, 0);
    }

    /// @dev Buys until holders hold about half of the supply: alice most of it, bob and carol a little.
    function _community(address token) internal {
        _buy(token, alice, 1 ether);
        _next();
        _buy(token, bob, 0.1 ether);
        _next();
        _buy(token, carol, 0.1 ether);
        _next();
    }

    function _launchedAt(address token) internal view returns (uint256) {
        return d.marketCore.market(token).launchTimestamp;
    }

    /// @dev Moves to exactly `MIN_MARKET_AGE` after the launch, the first moment a proposal is allowed.
    function _toProposalAge(address token) internal {
        vm.warp(_launchedAt(token) + tk.MIN_MARKET_AGE());
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev A community-backed market at the first moment a proposal is allowed.
    function _readyMarket(string memory symbol) internal returns (address token) {
        token = _walletMarket(symbol);
        _community(token);
        _toProposalAge(token);
    }

    // ---------------------------------------------------------------- balances

    /// @dev The holders' supply as the takeover contract defines it: the token's eligible supply without the creator's principal
    ///      still locked in the lock box (`amount - claimed`, capped at the box's balance). Tokens in the box beyond that count.
    function _holders(address token) internal view returns (uint256) {
        return RewardBase(token).eligibleSupply() - _lockedPrincipal(token);
    }

    /// @dev The part of the lock box that is left out of the holders' supply.
    function _lockedPrincipal(address token) internal view returns (uint256 locked) {
        address box = d.creatorLock.boxFor(token);
        if (box.code.length == 0) return 0;
        locked = uint256(CreatorLockBox(payable(box)).amount()) - CreatorLockBox(payable(box)).claimed();
        uint256 boxBalance = ERC20(token).balanceOf(box);
        if (locked > boxBalance) locked = boxBalance;
    }

    /// @dev A 2% wallet-share market whose creator buys with `amountIn` in the launch and locks those tokens for `lockDuration`.
    function _launchLocked(string memory symbol, uint256 amountIn, uint32 lockDuration) internal returns (address token) {
        LaunchFactory.LaunchConfig memory config = _cfg(200, _lanes(10_000, 0));
        config.lockDuration = lockDuration;
        vm.prank(creator);
        (token,,) = d.router.launchAndBuy{value: amountIn}(_token(symbol), config, amountIn, 1, block.timestamp, address(0));
        _pastLaunchLimits();
    }

    function _threshold(address token) internal view returns (uint256) {
        return _holders(token) * tk.PROPOSAL_THRESHOLD_BPS() / Types.BPS;
    }

    /// @dev Makes `who` hold exactly `amount` by moving the difference to or from alice. Holders' supply does not change.
    function _setBalance(address token, address who, uint256 amount) internal {
        uint256 have = ERC20(token).balanceOf(who);
        if (have > amount) {
            vm.prank(who);
            ERC20(token).transfer(alice, have - amount);
        } else if (have < amount) {
            vm.prank(alice);
            ERC20(token).transfer(who, amount - have);
        }
        assertEq(ERC20(token).balanceOf(who), amount);
    }

    /// @dev Lowers the holders' supply to exactly `target` by sending the excess from alice to the dead address.
    function _setHolders(address token, uint256 target) internal {
        uint256 have = _holders(token);
        assertGe(have, target, "community too small for the target");
        if (have > target) {
            vm.prank(alice);
            ERC20(token).transfer(DEAD, have - target);
        }
        assertEq(_holders(token), target);
    }

    /// @dev Sends `amount` of alice's tokens to a fresh address and returns it.
    function _funded(address token, string memory name, uint256 amount) internal returns (address who) {
        who = makeAddr(name);
        vm.prank(alice);
        ERC20(token).transfer(who, amount);
    }

    // ---------------------------------------------------------------- proposals

    function _propose(address token, address proposer, address candidate) internal returns (uint256 id) {
        vm.prank(proposer);
        id = tk.propose(token, candidate);
    }

    function _vote(uint256 id, address voter, bool support, uint256 amount) internal {
        vm.prank(voter);
        tk.vote(id, support, amount);
    }

    function _proposal(uint256 id) internal view returns (CommunityTakeover.Proposal memory p) {
        (
            address token,
            address candidate,
            uint48 startTime,
            uint48 endTime,
            uint256 eligibleSupply,
            uint256 yesVotes,
            uint256 noVotes,
            bool accepted,
            bool executed,
            bool canceled,
            address proposer,
            uint8 slot
        ) = tk.proposals(id);
        p = CommunityTakeover.Proposal(
            token, candidate, startTime, endTime, eligibleSupply, yesVotes, noVotes, accepted, executed, canceled, proposer, slot
        );
    }

    function _toTime(uint256 time) internal {
        vm.warp(time);
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev Warps to the first second after voting ended.
    function _afterVoting(uint256 id) internal {
        _toTime(uint256(_proposal(id).endTime) + 1);
    }

    /// @dev Alice votes yes with just enough tokens for turnout to reach the quorum saved in the proposal.
    function _reachQuorum(uint256 id) internal {
        uint256 quorum = (_proposal(id).eligibleSupply * tk.QUORUM_BPS() + Types.BPS - 1) / Types.BPS;
        uint256 have = _proposal(id).yesVotes + _proposal(id).noVotes;
        if (quorum > have) _vote(id, alice, true, quorum - have);
    }

    /// @dev A passed proposal on `token`: alice proposes `newManager` (who accepts) and votes enough yes to reach quorum. Returns
    ///      its id, with the clock still inside voting.
    function _passingProposal(address token, address newManager) internal returns (uint256 id) {
        id = _propose(token, alice, newManager);
        uint256 quorum = (_proposal(id).eligibleSupply * tk.QUORUM_BPS() + Types.BPS - 1) / Types.BPS;
        uint256 have = _proposal(id).yesVotes;
        if (quorum > have) _vote(id, alice, true, quorum - have);
        if (newManager != alice) {
            vm.prank(newManager);
            tk.accept(id);
        }
    }

    // ---------------------------------------------------------------- fees

    /// @dev Collects whatever the module still owes `wallet` (a claim also flushes the fee ledger) and returns the wallet's native
    ///      balance gain since `startBalance`, which counts automatic payouts and the claim together.
    function _paidSince(address token, address wallet, uint256 startBalance) internal returns (uint256) {
        MarketModule module = _module(token);
        vm.prank(wallet);
        try module.claimAll(wallet) {} catch {}
        return wallet.balance - startBalance;
    }

    /// @dev Trades so that fees are earned: one buy of `amount` by `who`.
    function _earnFees(address token, address who, uint256 amount) internal {
        _buy(token, who, amount);
        _next();
    }
}
