// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {ProfileLens} from "../../../src/lens/ProfileLens.sol";
import {CreatorLockBox} from "../../../src/market/CreatorLock.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase, TokenFeatures} from "../../../src/tokens/RewardBase.sol";
import {LensBase} from "./LensBase.sol";

/// @dev Every field of `ProfileLens` after a scripted history: lanes, wallets, a creator lock, a takeover proposal.
contract ProfileLensTest is LensBase {
    using StateLibrary for IPoolManager;

    ProfileLens internal lens;
    address internal tokenA; // both lanes, one Creator Wallet
    address internal tokenP; // no creator fee, no module
    address internal tokenL; // launched with a locked and vesting first buy
    address internal tokenS; // Social Handle payout lane with holder rewards

    function setUp() public override {
        super.setUp();
        lens = d.profileLens;
        tokenA = _launchLanes("PROFA", 5_000, 5_000);
        tokenP = _launchPlain("PROFP");
        tokenL = _launchLocked();
        MarketModule.Config memory social = _social();
        tokenS = _launch(creator, "PROFS", _cfg(300, abi.encode(social)));
        _pastLaunchLimits();
        _buyIn(tokenA, alice, 3 ether);
        _next();
        _buyIn(tokenA, bob, 1 ether);
        _next();
        _buyIn(tokenA, carol, 1 ether);
        _next();
        _buyIn(tokenS, alice, 2 ether);
        _next();
        _buyIn(tokenP, carol, 1 ether);
    }

    function _social() internal pure returns (MarketModule.Config memory cfg) {
        cfg.payoutBps = 5_000;
        cfg.rewardBps = 5_000;
        cfg.identityHash = keccak256("@someone");
        cfg.recipients = new address[](0);
        cfg.shares = new uint16[](0);
    }

    function _launchLocked() internal returns (address token) {
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.lockDuration = 1 days;
        config.vestDuration = 2 days;
        vm.prank(creator);
        (token,,) = d.router.launchAndBuy{value: 1 ether}(_token("PROFL"), config, 1 ether, 1, vm.getBlockTimestamp(), address(0));
        _pastLaunchLimits();
    }

    // ---------------------------------------------------------------- market profile

    function _assertProfile(address token) internal view {
        ProfileLens.MarketProfile memory p = lens.marketProfile(token);
        Types.Market memory m = d.marketCore.market(token);
        assertEq(p.token, token);
        assertEq(p.quote, m.quote);
        assertEq(p.creator, m.creator);
        assertEq(p.module, m.module);
        assertEq(p.launchTimestamp, m.launchTimestamp);
        assertEq(p.startCap, m.startCap);
        assertEq(p.features, RewardBase(token).features());
        assertEq(p.typeId, m.typeId);
        assertEq(p.protocolFeeBps, m.protocolFeeBps);
        assertEq(p.projectFeeBps, m.projectFeeBps);
        assertEq(p.marketHook, m.marketHook);
        assertTrue(p.metadataImmutable);
        assertEq(p.unsweptProjectFees, d.ledger.projectOwed(token));
        if (m.module != address(0)) {
            MarketModule mod = MarketModule(payable(m.module));
            (uint16 pay, uint16 reward,, uint8 target) = mod.laneConfig();
            assertEq(p.payoutBps, pay);
            assertEq(p.rewardBps, reward);
            assertEq(p.creatorTarget, target);
            assertEq(p.manager, mod.manager());
            (bytes32 idHash, uint64 deadline,, address account,) = mod.social();
            assertEq(p.identityHash, idHash);
            assertEq(p.claimDeadline, deadline);
            assertEq(p.payoutAccount, account);
            (uint256 holder, uint256 payoutR, uint256 rewardWaiting, uint256 escrow,, uint256 creatorOwed) = mod.reserves();
            assertEq(p.holderReserve, holder);
            assertEq(p.payoutReserve, payoutR);
            assertEq(p.rewardWaiting, rewardWaiting);
            assertEq(p.escrowTotal, escrow);
            assertEq(p.creatorOwed, creatorOwed);
            assertEq(p.recipients.length, mod.recipientCount());
            assertEq(p.recipientShares.length, mod.recipientCount());
            for (uint256 i; i < p.recipients.length; ++i) {
                assertEq(p.recipients[i], mod.recipientAt(i));
                assertEq(p.recipientShares[i], mod.payoutShare(p.recipients[i]));
            }
        } else {
            assertEq(p.payoutBps + p.rewardBps, 0, "no module, no lanes");
            assertEq(p.manager, address(0));
            assertEq(p.recipients.length, 0);
            assertEq(p.holderReserve + p.payoutReserve + p.rewardWaiting + p.escrowTotal, 0);
        }
        assertEq(p.isFullyImmutable, m.module == address(0) || p.manager == address(0));
        assertEq(p.takeoverActive, RewardBase(token).takeover() != address(0) && p.manager != address(0));

        UniswapV4Adapter adapter = UniswapV4Adapter(payable(m.adapter));
        UniswapV4Adapter.MarketLiquidity memory ml = adapter.marketLiquidity(token);
        assertEq(p.launchLiquidity, ml.launch.liquidity);
        (uint160 sqrtPrice,,,) = manager.getSlot0(PoolId.wrap(m.marketId));
        assertEq(p.activeLockedLiquidity, adapter.lockedLiquidityAt(token, sqrtPrice));
        assertGt(p.launchLiquidity, 0, "the launch position holds the supply");

        address box = d.creatorLock.boxFor(token);
        if (box.code.length != 0) {
            CreatorLockBox b = CreatorLockBox(payable(box));
            assertEq(p.lockBox, box);
            assertEq(p.lockedAmount, b.amount());
            assertEq(p.lockedClaimed, b.claimed());
            assertEq(p.unlockAt, b.unlockAt());
            assertEq(p.vestEnd, b.vestEnd());
        } else {
            assertEq(p.lockBox, address(0));
            assertEq(p.lockedAmount + p.lockedClaimed + p.unlockAt + p.vestEnd, 0);
        }
    }

    function test_profileOfATwoLaneMarketHasExactValues() public view {
        _assertProfile(tokenA);
        ProfileLens.MarketProfile memory p = lens.marketProfile(tokenA);
        Types.Market memory m = d.marketCore.market(tokenA);
        assertEq(p.token, tokenA);
        assertEq(p.quote, address(0));
        assertEq(p.creator, creator);
        assertEq(p.module, m.module);
        assertEq(p.startCap, START_CAP);
        assertEq(p.protocolFeeBps, 100);
        assertEq(p.projectFeeBps, 200);
        assertEq(p.marketHook, address(0));
        assertEq(p.payoutBps, 5_000);
        assertEq(p.rewardBps, 5_000);
        assertEq(p.identityHash, bytes32(0));
        assertEq(p.claimDeadline, 0);
        assertEq(p.payoutAccount, address(0));
        assertEq(p.escrowTotal, 0);
        assertEq(p.launchLiquidity, d.adapter.marketLiquidity(tokenA).launch.liquidity);
        assertEq(p.manager, creator, "the creator manages the Creator Wallet lane");
        assertEq(p.recipients.length, 1);
        assertEq(p.recipients[0], creatorWallet);
        assertEq(p.recipientShares[0], 10_000);
        assertEq(p.creatorTarget, 0);
        assertFalse(p.isFullyImmutable);
        assertTrue(p.takeoverActive);
        assertEq(p.lockBox, address(0), "no creator lock");
    }

    function test_profileOfAMarketWithNoModule() public view {
        _assertProfile(tokenP);
        ProfileLens.MarketProfile memory p = lens.marketProfile(tokenP);
        assertTrue(p.isFullyImmutable, "nothing to change");
        assertFalse(p.takeoverActive);
        assertEq(p.module, address(0));
        assertEq(p.projectFeeBps, 0);
    }

    function test_profileOfASocialHandleMarket() public view {
        _assertProfile(tokenS);
        ProfileLens.MarketProfile memory p = lens.marketProfile(tokenS);
        assertEq(p.identityHash, keccak256("@someone"));
        assertEq(p.claimDeadline, d.marketCore.market(tokenS).launchTimestamp + 3 days);
        assertEq(p.payoutAccount, address(0), "nobody has claimed yet");
        assertEq(p.manager, address(0), "a Social Handle lane has no Creator Wallet manager");
        assertTrue(p.isFullyImmutable);
        assertFalse(p.takeoverActive);
        assertEq(p.recipients.length, 0);
    }

    function test_profileOfAMarketWithACreatorLock() public view {
        _assertProfile(tokenL);
        ProfileLens.MarketProfile memory p = lens.marketProfile(tokenL);
        uint256 launched = d.marketCore.market(tokenL).launchTimestamp;
        assertTrue(p.lockBox != address(0));
        assertGt(p.lockedAmount, 0);
        assertEq(p.lockedClaimed, 0);
        assertEq(p.unlockAt, launched + 1 days);
        assertEq(p.vestEnd, launched + 3 days);
        assertEq(RewardBase(tokenL).balanceOf(p.lockBox), p.lockedAmount, "the box holds the creator's first buy");
    }

    function test_profileFollowsTheLockAfterAClaim() public {
        _skip(2 days);
        CreatorLockBox box = CreatorLockBox(payable(d.creatorLock.boxFor(tokenL)));
        vm.prank(creator);
        box.claim();
        _assertProfile(tokenL);
        ProfileLens.MarketProfile memory p = lens.marketProfile(tokenL);
        assertGt(p.lockedClaimed, 0, "part of the vest was claimed");
        assertLt(p.lockedClaimed, p.lockedAmount);
    }

    function test_profileFollowsTradesAndTime() public {
        _next();
        _buyIn(tokenA, carol, 2 ether);
        _assertProfile(tokenA);
        _skip(3 days);
        _assertProfile(tokenA);
        _assertProfile(tokenS);
    }

    function test_profileAfterTheCreatorShareIsGivenToHolders() public {
        _skip(2 days);
        MarketModule module = _module(tokenA);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        _assertProfile(tokenA);
        ProfileLens.MarketProfile memory p = lens.marketProfile(tokenA);
        assertEq(p.creatorTarget, 3, "the payout lane goes to holders");
        assertEq(p.manager, address(0));
        assertEq(p.recipients.length, 0);
        assertTrue(p.isFullyImmutable);
        assertFalse(p.takeoverActive, "nothing left to take over");
    }

    function test_profileOfAnUnknownAddressIsEmpty() public {
        ProfileLens.MarketProfile memory empty;
        assertEq(abi.encode(lens.marketProfile(makeAddr("nobody"))), abi.encode(empty));
        assertEq(abi.encode(lens.marketProfile(address(0))), abi.encode(empty));
    }

    function test_profilesInTheOrderGivenAndPages() public {
        address[] memory tokens = new address[](3);
        (tokens[0], tokens[1], tokens[2]) = (tokenS, makeAddr("nobody"), tokenA);
        ProfileLens.MarketProfile[] memory items = lens.marketProfiles(tokens);
        assertEq(items.length, 3);
        assertEq(items[0].token, tokenS);
        assertEq(items[1].token, address(0));
        assertEq(abi.encode(items[2]), abi.encode(lens.marketProfile(tokenA)));

        (uint256 total, uint256 next, ProfileLens.MarketProfile[] memory page) = lens.marketProfilesPage(0, 3, false);
        assertEq(total, 4);
        assertEq(next, 3);
        assertEq(page[0].token, tokenA);
        assertEq(page[2].token, tokenL);
        (, next, page) = lens.marketProfilesPage(0, 2, true);
        assertEq(page[0].token, tokenS);
        assertEq(page[1].token, tokenL);
        assertEq(next, 2);
        (total, next, page) = lens.marketProfilesPage(4, 5, false);
        assertEq(total, 4);
        assertEq(next, 4);
        assertEq(page.length, 0);
        assertEq(lens.MAX_PAGE(), 100);
        assertEq(lens.PROTOCOL_RELEASE(), 5);
    }

    function test_rewardsFeatureBitIsSetWhenRewardsAreOn() public view {
        assertTrue(RewardBase(tokenA).rewardsOn());
        assertTrue(lens.marketProfile(tokenA).features & TokenFeatures.REWARDS != 0, "REWARDS bit set when rewardsOn()");
    }

    // ---------------------------------------------------------------- holders

    function test_holdersPageOfARewardMarket() public view {
        RewardBase rewards = RewardBase(tokenA);
        assertTrue(rewards.rewardsOn());
        uint256 count = rewards.holderCount();
        assertGt(count, 1);
        (uint256 total, uint256 next, ProfileLens.HolderInfo[] memory items) = lens.holdersPage(tokenA, 0, 100);
        assertEq(total, count);
        assertEq(next, count);
        assertEq(items.length, count);
        for (uint256 i; i < items.length; ++i) {
            assertEq(items[i].account, rewards.holderAt(i));
            assertEq(items[i].balance, rewards.balanceOf(items[i].account));
            assertEq(items[i].rewardClaimable, rewards.withdrawable(0, items[i].account));
            assertEq(items[i].heldClaimable, 0, "no escrow stream");
            assertGe(items[i].balance, rewards.MIN_INDEX_BALANCE(), "only holders above the index minimum are listed");
        }
    }

    function test_holdersPagesAddUpToTheWholeList() public view {
        RewardBase rewards = RewardBase(tokenA);
        uint256 count = rewards.holderCount();
        (uint256 total, uint256 next, ProfileLens.HolderInfo[] memory first) = lens.holdersPage(tokenA, 0, 1);
        assertEq(total, count);
        assertEq(next, 1);
        assertEq(first.length, 1);
        (, uint256 next2, ProfileLens.HolderInfo[] memory rest) = lens.holdersPage(tokenA, next, 100);
        assertEq(next2, count);
        assertEq(rest.length, count - 1);
        assertEq(first[0].account, rewards.holderAt(0));
        assertEq(rest[0].account, rewards.holderAt(1));
        (, uint256 beyond, ProfileLens.HolderInfo[] memory none) = lens.holdersPage(tokenA, count, 10);
        assertEq(none.length, 0);
        assertEq(beyond, count);
        (,, none) = lens.holdersPage(tokenA, 0, 0);
        assertEq(none.length, 0);
    }

    function test_holdersPageOfATokenWithoutRewardsIsEmpty() public view {
        (uint256 total, uint256 next, ProfileLens.HolderInfo[] memory items) = lens.holdersPage(tokenP, 0, 100);
        assertEq(total, 0);
        assertEq(next, 0);
        assertEq(items.length, 0);
    }

    function test_holdersPageOfASocialHandleMarketHoldsBackEscrowUntilTheWindowEnds() public {
        (uint256 total,, ProfileLens.HolderInfo[] memory items) = lens.holdersPage(tokenS, 0, 100);
        assertGt(total, 0);
        for (uint256 i; i < items.length; ++i) {
            assertEq(items[i].heldClaimable, 0, "the claim window is open");
        }
        _skip(8 days);
        (total,, items) = lens.holdersPage(tokenS, 0, 100);
        RewardBase rewards = RewardBase(tokenS);
        for (uint256 i; i < items.length; ++i) {
            assertEq(items[i].heldClaimable, rewards.withdrawable(1, items[i].account), "escrow stream after the window");
            assertEq(items[i].rewardClaimable, rewards.withdrawable(0, items[i].account));
        }
    }

    // ---------------------------------------------------------------- takeover proposals

    function _proposal(uint256 id) internal view returns (ProfileLens.ProposalInfo memory expected) {
        (
            address token,
            address candidate,
            uint48 startTime,
            uint48 endTime,
            uint256 eligible,
            uint256 yes,
            uint256 no,
            bool accepted,
            bool executed,
            bool canceled,
            address proposer,
        ) = d.takeover.proposals(id);
        expected =
            ProfileLens.ProposalInfo(id, token, candidate, proposer, startTime, endTime, eligible, yes, no, accepted, executed, canceled);
    }

    function test_proposalsPageAndActiveProposals() public {
        (uint256 total, uint256 next, ProfileLens.ProposalInfo[] memory items) = lens.proposalsPage(tokenA, 0, 10);
        assertEq(total, 0);
        assertEq(next, 0);
        assertEq(items.length, 0);
        assertEq(lens.activeProposals(tokenA).length, 0);

        _skip(3 days);
        vm.prank(alice);
        uint256 id = d.takeover.propose(tokenA, bob);
        vm.prank(carol);
        d.takeover.vote(id, false, 1_000e18);

        (total, next, items) = lens.proposalsPage(tokenA, 0, 10);
        assertEq(total, 1);
        assertEq(next, 1);
        assertEq(items.length, 1);
        assertEq(abi.encode(items[0]), abi.encode(_proposal(id)));
        assertEq(items[0].candidate, bob);
        assertEq(items[0].proposer, alice);
        assertFalse(items[0].accepted, "bob has not agreed yet");
        assertEq(items[0].noVotes, 1_000e18);
        assertGt(items[0].yesVotes, 0);
        assertEq(items[0].endTime, items[0].startTime + 3 days);

        ProfileLens.ProposalInfo[] memory active = lens.activeProposals(tokenA);
        assertEq(active.length, 1);
        assertEq(abi.encode(active[0]), abi.encode(items[0]));

        vm.prank(bob);
        d.takeover.accept(id);
        assertTrue(lens.activeProposals(tokenA)[0].accepted);
        assertEq(abi.encode(lens.activeProposals(tokenA)[0]), abi.encode(_proposal(id)));

        _skip(3 days + 1);
        assertEq(lens.activeProposals(tokenA).length, 0, "voting is over");
        (total,, items) = lens.proposalsPage(tokenA, 0, 10);
        assertEq(total, 1, "it stays in the list");
    }

    function test_proposalsPagesAcrossSeveralProposals() public {
        _skip(3 days);
        vm.prank(alice);
        uint256 first = d.takeover.propose(tokenA, bob);
        vm.prank(bob);
        uint256 second = d.takeover.propose(tokenA, carol);
        (uint256 total, uint256 next, ProfileLens.ProposalInfo[] memory items) = lens.proposalsPage(tokenA, 0, 1);
        assertEq(total, 2);
        assertEq(next, 1);
        assertEq(items[0].id, first);
        (, next, items) = lens.proposalsPage(tokenA, 1, 10);
        assertEq(next, 2);
        assertEq(items[0].id, second);
        assertEq(lens.activeProposals(tokenA).length, 2);
        (,, items) = lens.proposalsPage(tokenA, 2, 10);
        assertEq(items.length, 0);
        // A cancelled proposal stays listed, flagged, and leaves the active list.
        vm.prank(alice);
        d.takeover.cancel(first);
        (,, items) = lens.proposalsPage(tokenA, 0, 10);
        assertTrue(items[0].canceled);
        assertEq(abi.encode(items[0]), abi.encode(_proposal(first)));
        assertEq(lens.activeProposals(tokenA).length, 1);
        assertEq(lens.activeProposals(tokenA)[0].id, second);
    }

    function test_proposalListsOfATokenWithNoProposalsAreEmpty() public view {
        (uint256 total, uint256 next, ProfileLens.ProposalInfo[] memory items) = lens.proposalsPage(tokenP, 0, 10);
        assertEq(total, 0);
        assertEq(next, 0);
        assertEq(items.length, 0);
        assertEq(lens.activeProposals(tokenP).length, 0);
    }

    function test_takeoverFreeLensReturnsEmptyProposalLists() public {
        ProfileLens bare = new ProfileLens(d.marketCore, d.ledger, d.creatorLock, CommunityTakeover(address(0)));
        (uint256 total, uint256 next, ProfileLens.ProposalInfo[] memory items) = bare.proposalsPage(tokenA, 0, 10);
        assertEq(total + next + items.length, 0);
        assertEq(bare.activeProposals(tokenA).length, 0);
    }

    function test_lensWiring() public view {
        assertEq(address(lens.marketCore()), address(d.marketCore));
        assertEq(address(lens.feeLedger()), address(d.ledger));
        assertEq(address(lens.creatorLock()), address(d.creatorLock));
        assertEq(address(lens.takeover()), address(d.takeover));
    }
}
