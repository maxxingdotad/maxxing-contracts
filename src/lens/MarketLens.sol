// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MarketCore} from "../core/MarketCore.sol";
import {FeeLedger} from "../fees/FeeLedger.sol";
import {ReferralRegistry} from "../fees/ReferralRegistry.sol";
import {Types} from "../libraries/Types.sol";
import {MaxxingHook} from "../market/MaxxingHook.sol";
import {UniswapV4Adapter} from "../market/UniswapV4Adapter.sol";
import {MarketModule} from "../modules/MarketModule.sol";
import {MarketToken} from "../tokens/MarketToken.sol";
import {RewardBase, TokenFeatures} from "../tokens/RewardBase.sol";

/// @title MarketLens
/// @notice Read-only views that return market summaries, account summaries and referral summaries in one call each, singly, in
///         batches or by page.
/// @dev Holds no state and changes nothing. `ProfileLens` serves market profiles, holder lists and community takeover views; the
///      two are separate so each stays under the EIP-170 contract size limit. Amounts are in the market's quote token or the
///      market token, in base units, unless stated otherwise.
contract MarketLens {
    using StateLibrary for IPoolManager;

    /// @notice Protocol release number.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Most items one page returns.
    uint256 public constant MAX_PAGE = 100;
    /// @notice Gas added on top of the hook's `JOB_GAS` and `TRADE_GAS_RESERVE` in `MarketSummary.suggestedGasLimit`, in gas units.
    uint256 public constant TRADE_GAS_MARGIN = 500_000;

    /// @notice One market's settings and live state.
    struct MarketSummary {
        /// @notice The market token. Zero when the address is not a registered market.
        address token;
        /// @notice The token's name.
        string name;
        /// @notice The token's symbol.
        string symbol;
        /// @notice The token's metadata pointer (ERC-7572), or empty.
        string contractURI;
        /// @notice The quote token, or zero for the native coin.
        address quote;
        /// @notice The wallet that launched the market.
        address creator;
        /// @notice The adapter that holds the market's liquidity.
        address adapter;
        /// @notice The market's fee module, or zero.
        address module;
        /// @notice The market's custom trade rule, or zero.
        address marketHook;
        /// @notice The token's feature bits, as `TokenFeatures`: 1 for holder rewards, 2 for community takeover votes, 4 for the
        ///         Social Handle escrow stream. Zero for a token with none, or one that does not report them.
        uint8 features;
        /// @notice Platform fee on each trade, in basis points of the trade's quote amount.
        uint16 protocolFeeBps;
        /// @notice Creator fee on each trade, in basis points of the trade's quote amount.
        uint16 projectFeeBps;
        /// @notice Launch time, in seconds since the Unix epoch. The market trades from this time on.
        uint64 launchTimestamp;
        /// @notice Launch block number.
        uint64 launchBlock;
        /// @notice The market's Uniswap v4 pool id.
        bytes32 marketId;
        /// @notice The market's launch type id.
        bytes32 typeId;
        /// @notice Market cap at the launch price, in USD with 18 decimals.
        uint256 startingMarketCapUsd;
        /// @notice The starting market cap: the value of the whole supply at the launch price, in quote base units.
        uint256 startCap;
        /// @notice The pool's current square-root price, as Q64.96 (currency1 per currency0 of the pool).
        uint160 sqrtPriceX96;
        /// @notice The pool's current tick.
        int24 tick;
        /// @notice The pool's liquidity in range at the current price, from all providers, in Uniswap liquidity units.
        uint128 liquidity;
        /// @notice The token's total supply, in token base units.
        uint256 totalSupply;
        /// @notice Total balance of the holders: every address except the protocol's own contracts and the burn address, in token
        ///         base units. These are the addresses that earn holder rewards and can vote. Zero for a token that does not
        ///         report it.
        uint256 eligibleSupply;
        /// @notice Number of addresses on the token's holder list. Zero for a token without the holder rewards feature.
        uint256 holderCount;
        /// @notice Creator fees held in the fee ledger and not yet sent to the module, in quote base units.
        uint256 projectFeesWaiting;
        /// @notice Whether the market's waiting creator fees have reached the hook's `JOB_OVERDUE_MULTIPLE` times `jobThreshold`:
        ///         a sign that payments to the market's module are falling behind.
        bool feesOverLimit;
        /// @notice Creator fees at which the market's automatic job sends them to the module, in quote base units:
        ///         `Types.JOB_THRESHOLD_BPS` of `startCap`, at most `jobMaxBatch` and at least 1. The hook's own threshold is
        ///         this amount, or the module's payout minimum when that is larger (never above `jobMaxBatch`); the hook does not
        ///         expose it, so this is a lower bound.
        uint256 jobThreshold;
        /// @notice Ceiling on the market's job threshold, in quote base units: `Types.JOB_MAX_BATCH_BPS` of `startCap`, at
        ///         least 1.
        uint256 jobMaxBatch;
        /// @notice Quote volume from which a trade carries a waiting automatic job, in quote base units: `jobThreshold` divided
        ///         by the hook's `JOB_TRADE_DIVISOR`, rounded down. A lower bound, like `jobThreshold`. A smaller trade never
        ///         runs a job; anyone can run a waiting one with the hook's `poke`.
        uint256 jobMinTradeVolume;
        /// @notice A gas limit for a trade that leaves room for the hook to run an automatic job, in gas units: the hook's
        ///         `JOB_GAS` plus `TRADE_GAS_RESERVE` plus `TRADE_GAS_MARGIN`.
        uint256 suggestedGasLimit;
    }

    /// @notice One account's balances and claimable amounts in one market.
    struct AccountSummary {
        /// @notice Market token balance, in token base units.
        uint256 balance;
        /// @notice Market tokens locked behind community takeover votes, in token base units. They cannot be transferred or burned
        ///         until withdrawn from the vote. Always zero on a token without the votes feature.
        uint256 locked;
        /// @notice Votes the account can still cast in a community takeover vote, in token base units: `balance` less `locked`.
        ///         There is no snapshot, so it follows the balance. Zero on a token without the votes feature and for an address
        ///         the token excludes from holders, such as the protocol's own contracts.
        uint256 votingPower;
        /// @notice Holder rewards on stream 0 the account has earned and not yet been paid, in quote base units.
        uint256 rewardClaimable;
        /// @notice Social Handle escrow rewards on stream 1 the account can withdraw, in quote base units. Zero unless the market
        ///         has a Social Handle lane whose claim deadline passed with no payout account verified.
        uint256 heldClaimable;
        /// @notice Quote owed to the account as a Creator Wallet, in quote base units.
        uint256 payoutOwed;
        /// @notice Quote owed to the Social Handle payout account, in quote base units. Zero unless the account is that payout
        ///         account.
        uint256 socialCreatorOwed;
        /// @notice Native coin owed to the account by the fee ledger, in wei. Not specific to this market.
        uint256 nativeOwed;
        /// @notice The market's quote owed to the account by the fee ledger, in quote base units. Not specific to this market.
        ///         Equals `nativeOwed` when the quote is the native coin.
        uint256 quoteOwed;
        /// @notice Quote from failed automatic holder payouts, claimable from the module, in quote base units.
        uint256 failedQuoteOwed;
    }

    /// @notice The market registry.
    MarketCore public immutable marketCore;
    /// @notice The fee ledger that records platform, referral and creator fees.
    FeeLedger public immutable feeLedger;
    /// @notice The referral registry.
    ReferralRegistry public immutable referrals;

    /// @notice Creates the lens over the protocol's registry, fee ledger and referral registry.
    /// @param marketCore_ The market registry.
    /// @param feeLedger_ The fee ledger.
    /// @param referrals_ The referral registry.
    constructor(MarketCore marketCore_, FeeLedger feeLedger_, ReferralRegistry referrals_) {
        marketCore = marketCore_;
        feeLedger = feeLedger_;
        referrals = referrals_;
    }

    /// @notice One market's settings and live state.
    /// @dev Returns an empty summary when `token` is not a registered market. Reverts if the token, its adapter or its hook
    ///      reverts on a required read; `contractURI`, `features`, `eligibleSupply` and `holderCount` are optional and leave
    ///      their fields zero when they revert.
    /// @param token The market token.
    /// @return summary The market's summary.
    function marketSummary(address token) public view returns (MarketSummary memory summary) {
        Types.Market memory market_ = marketCore.market(token);
        if (market_.token != token || token == address(0)) return summary;
        summary.token = token;
        summary.name = IERC20Metadata(token).name();
        summary.symbol = IERC20Metadata(token).symbol();
        summary.totalSupply = IERC20Metadata(token).totalSupply();
        summary.quote = market_.quote;
        summary.creator = market_.creator;
        summary.adapter = market_.adapter;
        summary.module = market_.module;
        summary.marketHook = market_.marketHook;
        summary.protocolFeeBps = market_.protocolFeeBps;
        summary.projectFeeBps = market_.projectFeeBps;
        summary.launchTimestamp = market_.launchTimestamp;
        summary.launchBlock = market_.launchBlock;
        summary.marketId = market_.marketId;
        summary.typeId = market_.typeId;
        summary.startingMarketCapUsd = market_.startingMarketCapUsd;
        summary.startCap = market_.startCap;
        summary.projectFeesWaiting = feeLedger.projectOwed(token);

        UniswapV4Adapter adapter = UniswapV4Adapter(payable(market_.adapter));
        IPoolManager pm = adapter.poolManager();
        PoolId id = PoolId.wrap(market_.marketId);
        (summary.sqrtPriceX96, summary.tick,,) = pm.getSlot0(id);
        summary.liquidity = pm.getLiquidity(id);
        MaxxingHook hook = MaxxingHook(payable(adapter.hook()));
        summary.suggestedGasLimit = hook.JOB_GAS() + hook.TRADE_GAS_RESERVE() + TRADE_GAS_MARGIN;
        // The job sizes follow `LaunchFactory`: shares of the start cap, the threshold never above the largest batch, neither zero.
        uint256 maxBatch = market_.startCap * Types.JOB_MAX_BATCH_BPS / Types.BPS;
        if (maxBatch == 0) maxBatch = 1;
        uint256 threshold = market_.startCap * Types.JOB_THRESHOLD_BPS / Types.BPS;
        if (threshold > maxBatch) threshold = maxBatch;
        if (threshold == 0) threshold = 1;
        summary.jobThreshold = threshold;
        summary.jobMaxBatch = maxBatch;
        summary.jobMinTradeVolume = threshold / hook.JOB_TRADE_DIVISOR();
        summary.feesOverLimit = feeLedger.overdue(token, market_.quote, threshold * hook.JOB_OVERDUE_MULTIPLE());

        try MarketToken(token).contractURI() returns (string memory uri) {
            summary.contractURI = uri;
        } catch {}
        RewardBase rewards = RewardBase(token);
        try rewards.features() returns (uint8 set) {
            summary.features = set;
        } catch {}
        // Holder rewards can be switched on after launch, when the creator gives the creator share to holders.
        try rewards.rewardsOn() returns (bool on) {
            if (on) summary.features |= TokenFeatures.REWARDS;
        } catch {}
        try rewards.eligibleSupply() returns (uint256 eligible) {
            summary.eligibleSupply = eligible;
        } catch {}
        try rewards.holderCount() returns (uint256 count) {
            summary.holderCount = count;
        } catch {}
    }

    /// @notice The summaries of several markets, in the order given.
    /// @param tokens The market tokens.
    /// @return summaries One summary per token. Empty for an address that is not a registered market.
    function marketSummaries(address[] calldata tokens) external view returns (MarketSummary[] memory summaries) {
        summaries = new MarketSummary[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            summaries[i] = marketSummary(tokens[i]);
        }
    }

    /// @notice A page of all markets, in launch order or newest first.
    /// @dev Returns no items when `offset` is not below `total`.
    /// @param offset Number of markets to skip from the start of the chosen order.
    /// @param limit Most markets to return. Capped at `MAX_PAGE`.
    /// @param descending True for newest first.
    /// @return total Number of markets.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's summaries.
    function marketPage(uint256 offset, uint256 limit, bool descending)
        external
        view
        returns (uint256 total, uint256 nextOffset, MarketSummary[] memory items)
    {
        total = marketCore.marketCount();
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new MarketSummary[](count);
        for (uint256 i; i < count; ++i) {
            uint256 idx = descending ? total - 1 - (offset + i) : offset + i;
            items[i] = marketSummary(marketCore.marketAt(idx));
        }
    }

    /// @notice A page of the markets one creator launched, in launch order or newest first.
    /// @dev Returns no items when `offset` is not below `total`.
    /// @param creator The creator's wallet.
    /// @param offset Number of markets to skip from the start of the chosen order.
    /// @param limit Most markets to return. Capped at `MAX_PAGE`.
    /// @param descending True for newest first.
    /// @return total Number of markets the creator launched.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's summaries.
    function creatorMarketPage(address creator, uint256 offset, uint256 limit, bool descending)
        external
        view
        returns (uint256 total, uint256 nextOffset, MarketSummary[] memory items)
    {
        total = marketCore.creatorMarketCount(creator);
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new MarketSummary[](count);
        for (uint256 i; i < count; ++i) {
            uint256 idx = descending ? total - 1 - (offset + i) : offset + i;
            items[i] = marketSummary(marketCore.creatorMarketAt(creator, idx));
        }
    }

    /// @notice One account's balances and claimable amounts in one market.
    /// @dev Reverts when `token` has no `balanceOf`. Reads from the token's reward accounting and the market's module are
    ///      optional and leave their fields zero when they revert. Does not check that `token` is a registered market.
    /// @param token The market token.
    /// @param account The account.
    /// @return info The account's summary.
    function accountSummary(address token, address account) public view returns (AccountSummary memory info) {
        Types.Market memory market_ = marketCore.market(token);
        info.balance = IERC20Metadata(token).balanceOf(account);
        info.nativeOwed = feeLedger.nativeOwed(account);
        info.quoteOwed = feeLedger.quoteOwed(market_.quote, account);
        RewardBase rewards = RewardBase(token);
        // `takeover()` is zero on a token without the votes feature, which has no locks and no voting power.
        try rewards.takeover() returns (address takeover_) {
            if (takeover_ != address(0)) {
                info.locked = rewards.lockedOf(account);
                if (!rewards.rewardExcluded(account) && info.balance > info.locked) info.votingPower = info.balance - info.locked;
            }
        } catch {}
        // `withdrawable` reverts on a token without the holder rewards feature, and stream 1 exists only with the escrow stream.
        try rewards.withdrawable(0, account) returns (uint256 claimable) {
            info.rewardClaimable = claimable;
        } catch {}
        if (market_.module != address(0)) {
            MarketModule mod = MarketModule(payable(market_.module));
            try mod.payoutOwed(account) returns (uint256 owed) {
                info.payoutOwed = owed;
            } catch {}
            try mod.assetOwed(account, market_.quote) returns (uint256 owed) {
                info.failedQuoteOwed = owed;
            } catch {}
            try mod.social() returns (bytes32 idHash, uint64 deadline, uint48, address payoutAcc, uint256) {
                if (idHash != bytes32(0)) {
                    if (payoutAcc == account) {
                        (,,,,, info.socialCreatorOwed) = mod.reserves();
                    }
                    // Stream 1 escrow becomes the holders' to withdraw only once the claim window has passed with no payout
                    // account verified.
                    if (payoutAcc == address(0) && block.timestamp > deadline) {
                        try rewards.withdrawable(1, account) returns (uint256 held) {
                            info.heldClaimable = held;
                        } catch {}
                    }
                }
            } catch {}
        }
    }

    /// @notice One account's summaries in several markets, in the order given.
    /// @dev Reverts when any token has no `balanceOf`.
    /// @param tokens The market tokens.
    /// @param account The account.
    /// @return infos One summary per token.
    function accountSummaries(address[] calldata tokens, address account) external view returns (AccountSummary[] memory infos) {
        infos = new AccountSummary[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            infos[i] = accountSummary(tokens[i], account);
        }
    }

    /// @notice An account's bound referrer and what the fee ledger owes it in each of the given quotes.
    /// @param account The account.
    /// @param quotes The quote tokens to read. Zero is the native coin.
    /// @return boundReferrer The account's referrer, or zero when none is bound.
    /// @return owed What the fee ledger owes the account in each quote, in that quote's base units, in the order given. Includes
    ///         referral earnings and any other fee-ledger credit to the account.
    function referralSummary(address account, address[] calldata quotes)
        external
        view
        returns (address boundReferrer, uint256[] memory owed)
    {
        boundReferrer = referrals.referrerOf(account);
        owed = new uint256[](quotes.length);
        for (uint256 i; i < quotes.length; ++i) {
            owed[i] = feeLedger.quoteOwed(quotes[i], account);
        }
    }

    /// @dev Items left after `offset`, capped at `limit` and `MAX_PAGE`.
    function _pageSize(uint256 total, uint256 offset, uint256 limit) private pure returns (uint256 count) {
        if (offset >= total) return 0;
        count = total - offset;
        if (count > limit) count = limit;
        if (count > MAX_PAGE) count = MAX_PAGE;
    }
}
