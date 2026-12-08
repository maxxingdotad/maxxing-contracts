// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {MarketLens} from "../../../src/lens/MarketLens.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {RewardBase, TokenFeatures} from "../../../src/tokens/RewardBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {LensBase} from "./LensBase.sol";

/// @dev Every field of `MarketLens`, read after a scripted history, against the state of the contracts it summarises.
contract MarketLensTest is LensBase {
    using StateLibrary for IPoolManager;

    MarketLens internal lens;
    address internal tokenA; // both lanes (payout and rewards), 2% fee, native quote
    address internal tokenB; // plain native market with no creator fee, launched in the current second
    address internal tokenC; // 6-decimal quote, 3% fee, payout lane only

    function setUp() public override {
        super.setUp();
        lens = d.lens;
        tokenA = _launchLanes("LENSA", 5_000, 5_000);
        tokenB = _launch(creator, "LENSB", _cfg(0, ""));
        tokenC = _market(ERC6, 300, "LENSC");
        // History: buys and a sell on A with a referrer, one buy on C.
        _buyWithReferrer(tokenA, alice, 3 ether, bob);
        _next();
        _buyIn(tokenA, carol, 1 ether);
        _next();
        _sellIn(tokenA, alice, 1_000_000e18);
        _next();
        _buyIn(tokenC, alice, 100e6);
    }

    function _buyWithReferrer(address token, address who, uint256 amountIn, address referrer) internal {
        vm.prank(who);
        d.router.buyExactInput{value: amountIn}(token, amountIn, 1, who, vm.getBlockTimestamp(), referrer);
    }

    // ---------------------------------------------------------------- market summary

    function _assertSummary(address token) internal view {
        MarketLens.MarketSummary memory s = lens.marketSummary(token);
        Types.Market memory m = d.marketCore.market(token);
        assertEq(s.token, token);
        assertEq(s.name, IERC20Metadata(token).name());
        assertEq(s.symbol, IERC20Metadata(token).symbol());
        assertEq(s.contractURI, MarketToken(token).contractURI());
        assertEq(s.quote, m.quote);
        assertEq(s.creator, m.creator);
        assertEq(s.adapter, m.adapter);
        assertEq(s.module, m.module);
        assertEq(s.marketHook, m.marketHook);
        assertEq(s.features, RewardBase(token).features());
        assertEq(s.protocolFeeBps, m.protocolFeeBps);
        assertEq(s.projectFeeBps, m.projectFeeBps);
        assertEq(s.launchTimestamp, m.launchTimestamp);
        assertEq(s.launchBlock, m.launchBlock);
        assertEq(s.marketId, m.marketId);
        assertEq(s.typeId, m.typeId);
        assertEq(s.startingMarketCapUsd, m.startingMarketCapUsd);
        assertEq(s.startCap, m.startCap);
        PoolId id = PoolId.wrap(m.marketId);
        (uint160 sqrtPrice, int24 tick,,) = manager.getSlot0(id);
        assertEq(s.sqrtPriceX96, sqrtPrice);
        assertEq(s.tick, tick);
        assertEq(s.liquidity, manager.getLiquidity(id));
        assertEq(s.totalSupply, IERC20Metadata(token).totalSupply());
        assertEq(s.eligibleSupply, RewardBase(token).eligibleSupply());
        assertEq(s.holderCount, RewardBase(token).holderCount());
        assertEq(s.projectFeesWaiting, d.ledger.projectOwed(token));

        uint256 maxBatch = m.startCap * Types.JOB_MAX_BATCH_BPS / Types.BPS;
        if (maxBatch == 0) maxBatch = 1;
        uint256 threshold = m.startCap * Types.JOB_THRESHOLD_BPS / Types.BPS;
        if (threshold > maxBatch) threshold = maxBatch;
        if (threshold == 0) threshold = 1;
        assertEq(s.jobMaxBatch, maxBatch, "largest job batch is 2.5% of the start cap");
        assertEq(s.jobThreshold, threshold, "job threshold is 0.65% of the start cap");
        assertEq(s.jobMinTradeVolume, threshold / d.hook.JOB_TRADE_DIVISOR(), "smallest trade that carries a job");
        assertEq(s.suggestedGasLimit, d.hook.JOB_GAS() + d.hook.TRADE_GAS_RESERVE() + lens.TRADE_GAS_MARGIN());
        assertEq(s.feesOverLimit, d.ledger.overdue(token, m.quote, threshold * d.hook.JOB_OVERDUE_MULTIPLE()));
    }

    function test_summaryOfAMarketWithBothLanes() public view {
        _assertSummary(tokenA);
        MarketLens.MarketSummary memory s = lens.marketSummary(tokenA);
        assertEq(s.projectFeeBps, 200);
        assertEq(s.protocolFeeBps, 100);
        assertEq(s.quote, address(0));
        assertEq(s.marketHook, address(0));
        assertGt(s.eligibleSupply, 0);
        assertGt(s.holderCount, 0, "holders are listed");
    }

    function test_summaryOfAPlainMarketWithNoCreatorFee() public view {
        _assertSummary(tokenB);
        MarketLens.MarketSummary memory s = lens.marketSummary(tokenB);
        assertEq(s.projectFeeBps, 0);
        assertEq(s.protocolFeeBps, 10, "a 0% creator fee pays the lower platform fee");
        assertEq(s.module, address(0), "no creator fee, no module");
        assertEq(s.launchTimestamp, d.marketCore.market(tokenB).launchTimestamp);
        assertEq(s.startCap, START_CAP);
    }

    function test_summaryOfAPlainMarketHasExactValues() public view {
        MarketLens.MarketSummary memory s = lens.marketSummary(tokenB);
        Types.Market memory m = d.marketCore.market(tokenB);
        assertEq(s.token, tokenB);
        assertEq(s.name, "Test Token");
        assertEq(s.symbol, "LENSB");
        assertEq(s.creator, creator);
        assertEq(s.adapter, address(d.adapter));
        assertEq(s.marketHook, address(0));
        assertEq(s.features, 0, "a market with no creator fee has no token features");
        assertEq(s.typeId, TypeIds.UNIFIED);
        assertEq(s.startingMarketCapUsd, 2_800 ether);
        assertEq(s.marketId, m.marketId);
        assertEq(s.totalSupply, TOTAL_SUPPLY);
        assertEq(s.holderCount, 0);
        assertEq(s.projectFeesWaiting, 0);
    }

    function test_summaryOfAnErc20QuoteMarket() public view {
        _assertSummary(tokenC);
        MarketLens.MarketSummary memory s = lens.marketSummary(tokenC);
        assertEq(s.quote, address(quote6));
        assertEq(s.startCap, 5_000e6);
        assertEq(s.jobThreshold, 5_000e6 * 65 / 10_000);
    }

    function test_summaryFollowsThePoolAfterMoreTrades() public {
        _next();
        _buyIn(tokenA, bob, 2 ether);
        _assertSummary(tokenA);
        _skip(3 days);
        _assertSummary(tokenA);
    }

    function test_summaryOfAnUnknownAddressIsEmpty() public {
        MarketLens.MarketSummary memory s = lens.marketSummary(makeAddr("nobody"));
        MarketLens.MarketSummary memory empty;
        assertEq(s.token, address(0));
        assertEq(abi.encode(s), abi.encode(empty), "every field is zero");
        assertEq(lens.marketSummary(address(0)).token, address(0));
    }

    function test_summariesComeInTheOrderGivenWithEmptyEntriesForUnknownAddresses() public {
        address[] memory tokens = new address[](4);
        (tokens[0], tokens[1], tokens[2], tokens[3]) = (tokenC, makeAddr("nobody"), tokenA, tokenC);
        MarketLens.MarketSummary[] memory items = lens.marketSummaries(tokens);
        assertEq(items.length, 4);
        assertEq(items[0].token, tokenC);
        assertEq(items[1].token, address(0));
        assertEq(items[2].token, tokenA);
        assertEq(items[3].token, tokenC);
        assertEq(abi.encode(items[2]), abi.encode(lens.marketSummary(tokenA)));
        assertEq(lens.marketSummaries(new address[](0)).length, 0);
    }

    // ---------------------------------------------------------------- pages

    function test_marketPageInLaunchOrderAndNewestFirst() public view {
        assertEq(d.marketCore.marketCount(), 3);
        (uint256 total, uint256 next, MarketLens.MarketSummary[] memory items) = lens.marketPage(0, 2, false);
        assertEq(total, 3);
        assertEq(next, 2);
        assertEq(items.length, 2);
        assertEq(items[0].token, tokenA);
        assertEq(items[1].token, tokenB);
        (total, next, items) = lens.marketPage(2, 2, false);
        assertEq(total, 3);
        assertEq(next, 3, "the page stops at the end");
        assertEq(items.length, 1);
        assertEq(items[0].token, tokenC);
        (, next, items) = lens.marketPage(0, 2, true);
        assertEq(items[0].token, tokenC);
        assertEq(items[1].token, tokenB);
        assertEq(next, 2);
        (, next, items) = lens.marketPage(2, 5, true);
        assertEq(items.length, 1);
        assertEq(items[0].token, tokenA);
        assertEq(next, 3);
    }

    function test_marketPageEmptyCases() public view {
        (uint256 total, uint256 next, MarketLens.MarketSummary[] memory items) = lens.marketPage(3, 10, false);
        assertEq(total, 3);
        assertEq(next, 3, "nextOffset is offset when nothing is returned");
        assertEq(items.length, 0);
        (total, next, items) = lens.marketPage(50, 10, true);
        assertEq(next, 50);
        assertEq(items.length, 0);
        (, next, items) = lens.marketPage(0, 0, false);
        assertEq(items.length, 0, "a limit of zero returns nothing");
        assertEq(next, 0);
    }

    function test_marketPageLimitIsCappedAtTheMaximumPage() public view {
        assertEq(lens.MAX_PAGE(), 100);
        (,, MarketLens.MarketSummary[] memory items) = lens.marketPage(0, type(uint256).max, false);
        assertEq(items.length, 3, "a huge limit returns what exists");
    }

    function test_marketPageOnAnEmptyRegistry() public {
        _deployProtocol();
        (uint256 total, uint256 next, MarketLens.MarketSummary[] memory items) = d.lens.marketPage(0, 10, false);
        assertEq(total, 0);
        assertEq(next, 0);
        assertEq(items.length, 0);
        (total,, items) = d.lens.marketPage(0, 10, true);
        assertEq(items.length, 0);
    }

    function test_creatorMarketPages() public {
        (uint256 total, uint256 next, MarketLens.MarketSummary[] memory items) = lens.creatorMarketPage(creator, 0, 10, false);
        assertEq(total, 3);
        assertEq(next, 3);
        assertEq(items[0].token, tokenA);
        assertEq(items[2].token, tokenC);
        (, next, items) = lens.creatorMarketPage(creator, 1, 1, true);
        assertEq(items.length, 1);
        assertEq(items[0].token, tokenB, "second newest");
        assertEq(next, 2);
        (total, next, items) = lens.creatorMarketPage(alice, 0, 10, false);
        assertEq(total, 0, "alice launched nothing");
        assertEq(items.length, 0);
        assertEq(next, 0);
        address other = _launch(bob, "BOBS", _cfg(0, ""));
        (total,, items) = lens.creatorMarketPage(bob, 0, 10, true);
        assertEq(total, 1);
        assertEq(items[0].token, other);
        (total,,) = lens.creatorMarketPage(creator, 0, 10, false);
        assertEq(total, 3, "bob's launch is not counted for the creator");
    }

    // ---------------------------------------------------------------- account summary

    function _assertAccount(address token, address who) internal view {
        MarketLens.AccountSummary memory a = lens.accountSummary(token, who);
        Types.Market memory m = d.marketCore.market(token);
        RewardBase rewards = RewardBase(token);
        assertEq(a.balance, rewards.balanceOf(who), "balance");
        assertEq(a.nativeOwed, d.ledger.nativeOwed(who), "native owed by the ledger");
        assertEq(a.quoteOwed, d.ledger.quoteOwed(m.quote, who), "quote owed by the ledger");
        if (rewards.takeover() != address(0)) {
            assertEq(a.locked, rewards.lockedOf(who), "locked");
            uint256 power = rewards.rewardExcluded(who) || a.balance <= a.locked ? 0 : a.balance - a.locked;
            assertEq(a.votingPower, power, "voting power");
        } else {
            assertEq(a.locked, 0);
            assertEq(a.votingPower, 0);
        }
        if (m.module != address(0)) {
            MarketModule mod = MarketModule(payable(m.module));
            assertEq(a.payoutOwed, mod.payoutOwed(who), "creator wallet payout owed");
            assertEq(a.failedQuoteOwed, mod.assetOwed(who, m.quote), "failed quote payout");
            if (rewards.rewardsOn()) assertEq(a.rewardClaimable, rewards.withdrawable(0, who), "reward claimable");
        } else {
            assertEq(a.payoutOwed, 0);
            assertEq(a.rewardClaimable, 0);
        }
    }

    function test_rewardsFeatureBitFollowsRewardsOn() public view {
        address[3] memory tokens = [tokenA, tokenB, tokenC];
        for (uint256 i; i < tokens.length; ++i) {
            RewardBase r = RewardBase(tokens[i]);
            MarketLens.MarketSummary memory s = lens.marketSummary(tokens[i]);
            bool bit = s.features & TokenFeatures.REWARDS != 0;
            assertEq(bit, r.rewardsOn() || r.features() & TokenFeatures.REWARDS != 0, "the REWARDS bit is set when rewardsOn()");
        }
        assertTrue(RewardBase(tokenA).rewardsOn());
        assertTrue(lens.marketSummary(tokenA).features & TokenFeatures.REWARDS != 0, "a market with a holder lane shows REWARDS");
    }

    function test_accountSummaryOfEveryKindOfAccount() public {
        address[6] memory accounts = [alice, bob, carol, creator, creatorWallet, treasury];
        for (uint256 i; i < accounts.length; ++i) {
            _assertAccount(tokenA, accounts[i]);
            _assertAccount(tokenB, accounts[i]);
            _assertAccount(tokenC, accounts[i]);
        }
        _assertAccount(tokenA, address(manager));
        _assertAccount(tokenA, address(d.hook));
        _assertAccount(tokenA, makeAddr("a stranger"));
        MarketLens.AccountSummary memory a = lens.accountSummary(tokenA, alice);
        assertGt(a.balance, 0);
        assertEq(a.votingPower, a.balance - a.locked);
    }

    function test_protocolContractsHaveNoVotingPower() public view {
        MarketLens.AccountSummary memory pool = lens.accountSummary(tokenA, address(manager));
        assertGt(pool.balance, 0, "the pool manager holds the supply");
        assertEq(pool.votingPower, 0, "it cannot vote");
        assertTrue(RewardBase(tokenA).rewardExcluded(address(manager)));
    }

    function test_accountSummaryAfterTheCreatorWalletIsPaidSomething() public {
        // Fees build up in the module; claim whatever it owes the creator wallet, then read the summary at each step.
        for (uint256 i; i < 6; ++i) {
            _buyIn(tokenA, bob, 1 ether);
            _next();
            _assertAccount(tokenA, creatorWallet);
            _assertAccount(tokenA, treasury);
        }
        _skip(2 days);
        _assertAccount(tokenA, creatorWallet);
    }

    function test_accountSummaryShowsLocksAndVotingPowerDuringATakeoverProposal() public {
        _skip(3 days);
        uint256 id = _proposeTakeover(tokenA, alice);
        assertGt(id, 0);
        MarketLens.AccountSummary memory a = lens.accountSummary(tokenA, alice);
        assertGt(a.locked, 0, "the proposer's tokens are locked as yes votes");
        assertEq(a.locked, d.takeover.yesLocked(id, alice));
        assertEq(a.votingPower, a.balance - a.locked);
        _assertAccount(tokenA, alice);
        _assertAccount(tokenA, bob);
    }

    /// @dev Alice has to hold 2% of the holders' supply and the holders 350M tokens; the history gave her far more than that.
    function _proposeTakeover(address token, address proposer) internal returns (uint256 id) {
        vm.prank(proposer);
        id = d.takeover.propose(token, proposer);
    }

    function test_accountSummaryOfAnAddressThatIsNotAMarketTokenReverts() public {
        vm.expectRevert();
        lens.accountSummary(makeAddr("not a token"), alice);
    }

    function test_accountSummariesInTheOrderGiven() public view {
        address[] memory tokens = new address[](3);
        (tokens[0], tokens[1], tokens[2]) = (tokenC, tokenA, tokenB);
        MarketLens.AccountSummary[] memory infos = lens.accountSummaries(tokens, alice);
        assertEq(infos.length, 3);
        assertEq(abi.encode(infos[0]), abi.encode(lens.accountSummary(tokenC, alice)));
        assertEq(abi.encode(infos[1]), abi.encode(lens.accountSummary(tokenA, alice)));
        assertEq(abi.encode(infos[2]), abi.encode(lens.accountSummary(tokenB, alice)));
        assertEq(infos[0].balance, RewardBase(tokenC).balanceOf(alice));
        assertEq(lens.accountSummaries(new address[](0), alice).length, 0);
    }

    // ---------------------------------------------------------------- referrals

    function test_referralSummaryOfAReferredBuyerAndItsReferrer() public view {
        address[] memory quotes = new address[](2);
        (quotes[0], quotes[1]) = (address(0), address(quote6));
        (address boundReferrer, uint256[] memory owed) = lens.referralSummary(alice, quotes);
        assertEq(boundReferrer, bob, "alice's first buy named bob");
        assertEq(owed.length, 2);
        assertEq(owed[0], d.ledger.quoteOwed(address(0), alice));
        assertEq(owed[1], d.ledger.quoteOwed(address(quote6), alice));
        (boundReferrer, owed) = lens.referralSummary(bob, quotes);
        assertEq(boundReferrer, address(0), "bob has no referrer");
        assertEq(owed[0], d.ledger.quoteOwed(address(0), bob));
        (boundReferrer, owed) = lens.referralSummary(treasury, quotes);
        assertEq(owed[0], d.ledger.quoteOwed(address(0), treasury));
    }

    function test_referralSummaryEmptyCases() public {
        (address boundReferrer, uint256[] memory owed) = lens.referralSummary(makeAddr("nobody"), new address[](0));
        assertEq(boundReferrer, address(0));
        assertEq(owed.length, 0);
        address[] memory quotes = new address[](1);
        quotes[0] = address(0);
        (boundReferrer, owed) = lens.referralSummary(makeAddr("nobody"), quotes);
        assertEq(owed[0], 0);
    }

    function test_lensConstantsAndWiring() public view {
        assertEq(lens.PROTOCOL_RELEASE(), 5);
        assertEq(address(lens.marketCore()), address(d.marketCore));
        assertEq(address(lens.feeLedger()), address(d.ledger));
        assertEq(address(lens.referrals()), address(d.referrals));
    }
}
