// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {TakeoverBase} from "./TakeoverBase.sol";

/// @dev Calls the takeover contract from inside a pool manager unlock, the way anyone can: it unlocks the manager itself.
contract UnlockedCaller is IUnlockCallback {
    enum Mode {
        Propose,
        Execute,
        TakeProposeSettle
    }

    IPoolManager public immutable manager;
    CommunityTakeover public immutable takeover;

    constructor(IPoolManager manager_, CommunityTakeover takeover_) {
        manager = manager_;
        takeover = takeover_;
    }

    function run(Mode mode, address token, address candidate, uint256 id, uint256 takeAmount) external {
        manager.unlock(abi.encode(mode, token, candidate, id, takeAmount));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (Mode mode, address token, address candidate, uint256 id, uint256 takeAmount) =
            abi.decode(data, (Mode, address, address, uint256, uint256));
        if (mode == Mode.Propose) {
            takeover.propose(token, candidate);
        } else if (mode == Mode.Execute) {
            takeover.execute(id);
        } else {
            // Borrow tokens from the pool manager, so the holders' supply is larger for a moment, propose, and pay them back.
            manager.take(Currency.wrap(token), address(this), takeAmount);
            takeover.propose(token, candidate);
            manager.sync(Currency.wrap(token));
            ERC20(token).transfer(address(manager), takeAmount);
            manager.settle();
        }
        return "";
    }
}

/// @dev Quorum is measured against the holders' supply at proposal time and again at execution, against the larger of the two. Proposing
///      and executing are refused while the pool manager is unlocked, because inside an unlock anyone can move tokens in and out of it.
contract TakeoverLiveSupplyTest is TakeoverBase {
    using StateLibrary for IPoolManager;

    uint256 internal constant HOLDERS = 500_000_000 ether;
    uint256 internal constant MIN = 350_000_000 ether;

    PoolModifyLiquidityTest internal liquidity;
    UnlockedCaller internal caller;

    function setUp() public override {
        super.setUp();
        liquidity = new PoolModifyLiquidityTest(manager);
        caller = new UnlockedCaller(manager, tk);
    }

    // ---------------------------------------------------------------- markets of both token orders

    /// @dev A wallet-share market whose token is currency0 (an 18-decimal quote with a token address below it) or currency1 (the native
    ///      coin, where the token is always currency1), with a community of exactly `HOLDERS` tokens, launch limits over and the age
    ///      needed to propose reached.
    function _market(bool tokenIs0) internal returns (address token) {
        if (!tokenIs0) {
            token = _walletMarket("LIVE1");
        } else {
            LaunchFactory.LaunchConfig memory config = _cfgFor(address(quote18), 5_000 ether, 200, _lanes(10_000, 0));
            bool found;
            for (uint256 i = 1; i <= 256 && !found; ++i) {
                config.salt = bytes32(i);
                if (d.factory.predictToken(creator, _token("LIVE0"), config) < address(quote18)) found = true;
            }
            require(found, "no salt puts the token below the quote");
            token = _launch(creator, "LIVE0", config);
            _pastLaunchLimits();
        }
        uint256 cap = d.marketCore.market(token).startCap;
        _buy(token, alice, cap);
        _next();
        _buy(token, bob, cap / 10);
        _next();
        _buy(token, carol, cap / 10);
        _next();
        _toProposalAge(token);
        _setHolders(token, HOLDERS);
        assertEq(d.adapter.marketLiquidity(token).tokenIsCurrency0, tokenIs0);
    }

    /// @dev `who` puts about `tokens` of the token into a position that is out of range, so they all move into the pool manager.
    ///      Returns the position so it can be removed.
    function _park(address who, address token, uint256 tokens) internal returns (ModifyLiquidityParams memory position) {
        PoolKey memory key = d.adapter.poolKey(token);
        (, int24 tick,,) = manager.getSlot0(PoolIdLibrary.toId(key));
        int24 spacing = key.tickSpacing;
        int24 lower;
        int24 upper;
        uint128 liq;
        if (Currency.unwrap(key.currency0) == token) {
            // Above the price the range holds currency0, the token.
            lower = (tick / spacing + 10) * spacing;
            upper = lower + 200 * spacing;
            liq = LiquidityAmounts.getLiquidityForAmount0(TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), tokens);
        } else {
            // Below the price the range holds currency1, the token.
            upper = (tick / spacing - 10) * spacing;
            lower = upper - 200 * spacing;
            liq = LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), tokens);
        }
        position = ModifyLiquidityParams(lower, upper, int256(uint256(liq)), bytes32(uint256(1)));
        vm.startPrank(who);
        ERC20(token).approve(address(liquidity), type(uint256).max);
        liquidity.modifyLiquidity(key, position, "");
        vm.stopPrank();
    }

    function _unpark(address who, address token, ModifyLiquidityParams memory position) internal {
        position.liquidityDelta = -position.liquidityDelta;
        vm.prank(who);
        liquidity.modifyLiquidity(d.adapter.poolKey(token), position, "");
    }

    function _quorumOf(uint256 supply) internal view returns (uint256) {
        return (supply * tk.QUORUM_BPS() + Types.BPS - 1) / Types.BPS;
    }

    /// @dev Votes yes from alice until the turnout is `target`.
    function _turnoutTo(uint256 id, uint256 target) internal {
        CommunityTakeover.Proposal memory p = _proposal(id);
        uint256 have = p.yesVotes + p.noVotes;
        if (target > have) _vote(id, alice, true, target - have);
        p = _proposal(id);
        assertEq(p.yesVotes + p.noVotes, target);
    }

    /// @dev Alice proposes `erin` and `erin` accepts; the clock stays inside voting.
    function _proposeErin(address token) internal returns (uint256 id) {
        id = _propose(token, alice, erin);
        vm.prank(erin);
        tk.accept(id);
    }

    /// @dev The liquidity-position attack up to the vote: alice parks tokens so the holders' supply at proposal time is just above the
    ///      minimum, proposes `erin`, takes the tokens back out, and `erin` accepts. Returns the proposal and the holders' supply
    ///      after the tokens are back.
    function _attack(address token) internal returns (uint256 id, uint256 live) {
        assertEq(_holders(token), HOLDERS);
        ModifyLiquidityParams memory position = _park(alice, token, HOLDERS - MIN);
        uint256 saved = _holders(token);
        assertGe(saved, MIN, "the holders' supply while the tokens are parked is not below the minimum");
        assertLt(saved, HOLDERS - (HOLDERS - MIN) / 2, "the parked tokens left the holders' supply");

        id = _propose(token, alice, erin);
        assertEq(_proposal(id).eligibleSupply, saved, "the proposal saved the lowered supply");
        _unpark(alice, token, position);
        live = _holders(token);
        assertApproxEqAbs(live, HOLDERS, 10, "the tokens are back, less rounding dust");
        vm.prank(erin);
        tk.accept(id);
    }

    function _attackLowTurnoutFails(bool tokenIs0) internal {
        address token = _market(tokenIs0);
        (uint256 id, uint256 live) = _attack(token);
        uint256 saved = _proposal(id).eligibleSupply;
        // The quorum saved in the proposal is met, which is all the old check asked for.
        _turnoutTo(id, _quorumOf(saved));
        assertLt(_quorumOf(saved), _quorumOf(live), "the live supply needs a bigger turnout");
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
        assertEq(_module(token).manager(), creator, "the manager did not change");
        assertEq(tk.lastTakeover(token), 0);
    }

    function test_theLiquidityPositionAttackFailsOnTurnoutBelowTheLiveQuorumTokenAbove() public {
        _attackLowTurnoutFails(true);
    }

    function test_theLiquidityPositionAttackFailsOnTurnoutBelowTheLiveQuorumTokenBelow() public {
        _attackLowTurnoutFails(false);
    }

    function _attackHighTurnoutPasses(bool tokenIs0) internal {
        address token = _market(tokenIs0);
        (uint256 id, uint256 live) = _attack(token);
        _turnoutTo(id, _quorumOf(live));
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin, "with 35% of the live supply the takeover passes");
        assertEq(tk.lastTakeover(token), vm.getBlockTimestamp());
    }

    function test_theLiquidityPositionAttackPassesWhenTurnoutReachesTheLiveQuorumTokenAbove() public {
        _attackHighTurnoutPasses(true);
    }

    function test_theLiquidityPositionAttackPassesWhenTurnoutReachesTheLiveQuorumTokenBelow() public {
        _attackHighTurnoutPasses(false);
    }

    function test_oneUnitBelowTheLiveQuorumFails() public {
        address token = _market(false);
        (uint256 id, uint256 live) = _attack(token);
        uint256 liveQuorum = _quorumOf(live);
        _turnoutTo(id, liveQuorum - 1);
        assertLt((liveQuorum - 1) * Types.BPS, live * tk.QUORUM_BPS());
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    // ---------------------------------------------------------------- honest takeovers and a changing supply

    function test_anHonestTakeoverWithTheSavedQuorumStillPasses() public {
        address token = _market(false);
        uint256 id = _passingProposal(token, erin);
        assertEq(_proposal(id).eligibleSupply, HOLDERS);
        assertEq(_proposal(id).yesVotes + _proposal(id).noVotes, _quorumOf(HOLDERS));
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    function _growDuringVote(address token) internal returns (uint256 id, uint256 live) {
        id = _proposeErin(token);
        _buy(token, dave, d.marketCore.market(token).startCap / 4);
        _next();
        live = _holders(token);
        assertGt(live, HOLDERS, "the holders' supply grew");
        assertEq(_proposal(id).eligibleSupply, HOLDERS, "the proposal keeps the old figure");
    }

    function test_holdersSupplyGrowingDuringTheVoteRaisesTheBar() public {
        address token = _market(false);
        (uint256 id, uint256 live) = _growDuringVote(token);
        // The saved quorum is not enough any more.
        _turnoutTo(id, _quorumOf(HOLDERS));
        assertLt(_quorumOf(HOLDERS), _quorumOf(live));
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
        assertEq(_module(token).manager(), creator);
    }

    function test_holdersSupplyGrowingDuringTheVoteFailsOneUnitUnderTheLiveQuorum() public {
        address token = _market(false);
        (uint256 id, uint256 live) = _growDuringVote(token);
        _turnoutTo(id, _quorumOf(live) - 1);
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    function test_holdersSupplyGrowingDuringTheVotePassesWhenTurnoutReachesTheLiveQuorum() public {
        address token = _market(false);
        (uint256 id, uint256 live) = _growDuringVote(token);
        _turnoutTo(id, _quorumOf(live));
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    function _shrinkDuringVote(address token) internal returns (uint256 id) {
        id = _proposeErin(token);
        // Tokens leave the holders' supply during the vote.
        uint256 bobBalance = ERC20(token).balanceOf(bob);
        vm.prank(bob);
        ERC20(token).transfer(DEAD, bobBalance);
        assertLt(_holders(token), HOLDERS);
    }

    function test_aShrinkingHoldersSupplyNeverLowersTheSavedQuorum() public {
        address token = _market(false);
        uint256 id = _shrinkDuringVote(token);
        _turnoutTo(id, _quorumOf(HOLDERS) - 1);
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
    }

    function test_aShrinkingHoldersSupplyPassesAtTheSavedQuorum() public {
        address token = _market(false);
        uint256 id = _shrinkDuringVote(token);
        _turnoutTo(id, _quorumOf(HOLDERS));
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    // ---------------------------------------------------------------- the creator's lock box stays out at execution

    function test_theLockBoxIsStillExcludedFromTheLiveSupplyAtExecution() public {
        address token = _launchLocked("LIVEBOX", 0.5 ether, 30 days);
        _buy(token, alice, 2.5 ether);
        _next();
        _buy(token, bob, 0.1 ether);
        _next();
        _toProposalAge(token);
        address box = d.creatorLock.boxFor(token);
        uint256 boxBalance = ERC20(token).balanceOf(box);
        assertGt(boxBalance, 0, "the creator's tokens sit in the lock box");
        assertEq(_holders(token), RewardBase(token).eligibleSupply() - boxBalance);

        uint256 id = _proposeErin(token);
        uint256 saved = _proposal(id).eligibleSupply;
        assertEq(saved, _holders(token));
        _buy(token, dave, 0.3 ether);
        _next();
        uint256 live = _holders(token);
        assertGt(live, saved, "the holders' supply grew during the vote");
        uint256 withBox = RewardBase(token).eligibleSupply();
        assertEq(withBox, live + boxBalance);

        // 35% of the holders' supply without the box is enough; 35% of the supply with the box would be more.
        uint256 target = _quorumOf(live);
        assertLt(target, _quorumOf(withBox), "the box would have raised the bar");
        _turnoutTo(id, target - 1);
        uint256 snap = vm.snapshotState();
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        tk.execute(id);
        vm.revertToState(snap);

        _vote(id, alice, true, 1);
        _afterVoting(id);
        tk.execute(id);
        assertEq(_module(token).manager(), erin);
    }

    // ---------------------------------------------------------------- no proposing or executing inside an unlock

    function test_proposingInsideAPoolManagerUnlockIsRefused() public {
        address token = _market(false);
        uint256 stake = _threshold(token);
        vm.prank(alice);
        ERC20(token).transfer(address(caller), stake);
        vm.expectRevert(CommunityTakeover.PoolManagerUnlocked.selector);
        caller.run(UnlockedCaller.Mode.Propose, token, erin, 0, 0);
        assertEq(tk.proposalCount(), 0, "no proposal was made");
    }

    function test_proposingWithTokensBorrowedFromThePoolManagerIsRefused() public {
        address token = _market(false);
        assertGe(ERC20(token).balanceOf(address(manager)), MIN, "the pool manager holds the tokens to borrow");
        vm.expectRevert(CommunityTakeover.PoolManagerUnlocked.selector);
        caller.run(UnlockedCaller.Mode.TakeProposeSettle, token, erin, 0, MIN);
        assertEq(tk.proposalCount(), 0);
    }

    function test_borrowingTokensCannotMakeAnElectorateThatIsTooSmallBigEnough() public {
        address token = _market(false);
        // Holders hold far less than the minimum, as when most of the supply sits in the pool.
        _setHolders(token, 100_000_000 ether);
        vm.prank(alice);
        vm.expectRevert(CommunityTakeover.ElectorateTooSmall.selector);
        tk.propose(token, erin);
        vm.expectRevert(CommunityTakeover.PoolManagerUnlocked.selector);
        caller.run(UnlockedCaller.Mode.TakeProposeSettle, token, erin, 0, MIN);
    }

    function test_executingInsideAPoolManagerUnlockIsRefusedAndWorksAfterwards() public {
        address token = _market(false);
        uint256 id = _passingProposal(token, erin);
        _afterVoting(id);
        vm.expectRevert(CommunityTakeover.PoolManagerUnlocked.selector);
        caller.run(UnlockedCaller.Mode.Execute, token, address(0), id, 0);
        assertEq(_module(token).manager(), creator);
        assertFalse(_proposal(id).executed);
        tk.execute(id);
        assertEq(_module(token).manager(), erin, "the same proposal executes outside an unlock");
    }

    function test_theUnlockCheckComesAfterTheOtherChecksOfExecute() public {
        address token = _market(false);
        uint256 id = _propose(token, alice, erin);
        // Not accepted and voting still open: the earlier checks refuse first, with their own error.
        vm.expectRevert(CommunityTakeover.NotReady.selector);
        caller.run(UnlockedCaller.Mode.Execute, token, address(0), id, 0);
        assertEq(_module(token).manager(), creator);
    }
}
