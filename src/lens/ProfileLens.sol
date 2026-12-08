// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MarketCore} from "../core/MarketCore.sol";
import {FeeLedger} from "../fees/FeeLedger.sol";
import {CommunityTakeover} from "../governance/CommunityTakeover.sol";
import {Types} from "../libraries/Types.sol";
import {CreatorLock, CreatorLockBox} from "../market/CreatorLock.sol";
import {UniswapV4Adapter} from "../market/UniswapV4Adapter.sol";
import {MarketModule} from "../modules/MarketModule.sol";
import {RewardBase, TokenFeatures} from "../tokens/RewardBase.sol";

/// @title ProfileLens
/// @notice Read-only views for a market's profile (fees, fee lanes, reserves, creator lock and locked liquidity), its holder list,
///         and its community takeover proposals, each in one call.
/// @dev Holds no state and changes nothing. A companion to `MarketLens`; the two are separate so each stays under the EIP-170
///      contract size limit. Amounts are in base units of the market's quote token or the market token unless stated otherwise.
contract ProfileLens {
    using StateLibrary for IPoolManager;

    /// @notice Protocol release number.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Most items one page returns.
    uint256 public constant MAX_PAGE = 100;

    /// @notice A market's settings, fee lanes, reserves, creator lock and locked liquidity.
    struct MarketProfile {
        /// @notice The market token. Zero when the address is not a registered market.
        address token;
        /// @notice The quote token, or zero for the native coin.
        address quote;
        /// @notice The wallet that launched the market.
        address creator;
        /// @notice The market's fee module, or zero.
        address module;
        /// @notice Launch time, in seconds since the Unix epoch. The market trades from this time on.
        uint64 launchTimestamp;
        /// @notice The starting market cap: the value of the whole supply at the launch price, in quote base units.
        uint256 startCap;
        /// @notice The token's feature bits, as `TokenFeatures`: 1 for holder rewards, 2 for community takeover votes, 4 for the
        ///         Social Handle escrow stream. Zero for a token with none, or one that does not report them.
        uint8 features;
        /// @notice The market's launch type id.
        bytes32 typeId;
        /// @notice Platform fee on each trade, in basis points of the trade's quote amount.
        uint16 protocolFeeBps;
        /// @notice Creator fee on each trade, in basis points of the trade's quote amount.
        uint16 projectFeeBps;
        /// @notice The market's custom trade rule, or zero.
        address marketHook;
        /// @notice Always true for a registered market: a market token's metadata is frozen at launch.
        bool metadataImmutable;
        /// @notice True when the market has no module or its module has no Creator Wallets manager.
        bool isFullyImmutable;
        // Fee lanes, in basis points of the creator fee. All zero when the market has no module.
        /// @notice Share paid to the Creator Wallets or the Social Handle.
        uint16 payoutBps;
        /// @notice Share paid to holders, in the quote.
        uint16 rewardBps;
        // Creator Wallets and community takeover state.
        /// @notice Manager of the Creator Wallets lane. Zero for a Social Handle lane, no payout lane, or after renouncing.
        address manager;
        /// @notice Where the Creator Wallets payout lane goes: 0 for the Creator Wallets, 3 for holder rewards (the module's
        ///         `TARGET_*` values).
        uint8 creatorTarget;
        /// @notice The current Creator Wallets.
        address[] recipients;
        /// @notice Each Creator Wallet's share, in basis points of the payout lane, in the order of `recipients`.
        uint16[] recipientShares;
        /// @notice True when the token has the votes feature and the lane still has a manager to replace. A proposal also needs
        ///         the market to be `CommunityTakeover.MIN_MARKET_AGE` old and the holders to have
        ///         `CommunityTakeover.MIN_ELIGIBLE_SUPPLY` between them.
        bool takeoverActive;
        // Social Handle state.
        /// @notice Hash of the Social Handle. Zero when the market has no Social Handle lane.
        bytes32 identityHash;
        /// @notice Time by which the first payout account must be verified, in seconds since the Unix epoch.
        uint64 claimDeadline;
        /// @notice The verified Social Handle payout account. Zero until the first claim.
        address payoutAccount;
        /// @notice Quote distributed on the escrow stream while the Social Handle was unclaimed, in quote base units. Part of
        ///         `holderReserve`.
        uint256 escrowTotal;
        /// @notice Quote owed to the verified Social Handle payout account, in quote base units.
        uint256 creatorOwed;
        // Module reserves and fees not yet sent to the module, in quote base units.
        /// @notice Quote distributed to holders on any reward stream and not yet paid, plus failed quote payouts to holders.
        uint256 holderReserve;
        /// @notice Quote credited to Creator Wallets and not yet paid.
        uint256 payoutReserve;
        /// @notice Quote for stream 0 holder rewards that could not be distributed yet.
        uint256 rewardWaiting;
        /// @notice Creator fees held in the fee ledger and not yet sent to the module, in quote base units.
        uint256 unsweptProjectFees;
        // Creator lock schedule. All zero when the market has no lock box.
        /// @notice The market's creator lock box. Zero when none was deployed.
        address lockBox;
        /// @notice Market tokens locked at the start, in token base units.
        uint128 lockedAmount;
        /// @notice Locked market tokens already claimed, in token base units.
        uint128 lockedClaimed;
        /// @notice Time at which the locked tokens start to unlock, in seconds since the Unix epoch.
        uint64 unlockAt;
        /// @notice Time at which all locked tokens are unlocked, in seconds since the Unix epoch. Equal to `unlockAt` when there
        ///         is no vesting.
        uint64 vestEnd;
        // Liquidity of the adapter's own permanent position, in Uniswap liquidity units.
        /// @notice Liquidity of the launch position, which holds the whole supply from the launch price to the end of the usable
        ///         tick range.
        uint128 launchLiquidity;
        /// @notice The launch position's liquidity when it is in range at the current price, else zero. Liquidity added by
        ///         others is not counted.
        uint128 activeLockedLiquidity;
    }

    /// @notice One listed holder and what it can withdraw.
    struct HolderInfo {
        /// @notice The holder.
        address account;
        /// @notice The holder's market token balance, in token base units.
        uint256 balance;
        /// @notice Holder rewards on stream 0 the holder has earned and not yet been paid, in quote base units.
        uint256 rewardClaimable;
        /// @notice Social Handle escrow rewards on stream 1 the holder can withdraw, in quote base units. Zero unless the market
        ///         has a Social Handle lane whose claim deadline passed with no payout account verified.
        uint256 heldClaimable;
    }

    /// @notice One community takeover proposal.
    struct ProposalInfo {
        /// @notice The proposal id.
        uint256 id;
        /// @notice The market token.
        address token;
        /// @notice The proposed new manager.
        address candidate;
        /// @notice The account that opened the proposal.
        address proposer;
        /// @notice Time at which the proposal was made, in seconds since the Unix epoch. There is no snapshot: a voter's power is
        ///         their balance when they vote, less what they already have locked.
        uint48 startTime;
        /// @notice Time at which voting ends, inclusive, in seconds since the Unix epoch.
        uint48 endTime;
        /// @notice The holders' supply when the proposal was made, in token base units: the token's eligible supply without the
        ///         creator lock box. The quorum is `CommunityTakeover.QUORUM_BPS` of it.
        uint256 eligibleSupply;
        /// @notice Votes for, in token base units.
        uint256 yesVotes;
        /// @notice Votes against, in token base units.
        uint256 noVotes;
        /// @notice Whether the candidate agreed to serve. It does not mean the proposal passed: that also needs the quorum and
        ///         more yes than no votes, and `executed` says whether it was carried out.
        bool accepted;
        /// @notice Whether the proposal was carried out.
        bool executed;
        /// @notice Whether the proposal was canceled.
        bool canceled;
    }

    /// @notice The market registry.
    MarketCore public immutable marketCore;
    /// @notice The fee ledger that holds creator fees until they reach the module.
    FeeLedger public immutable feeLedger;
    /// @notice The creator lock factory. Zero when not deployed on this chain.
    CreatorLock public immutable creatorLock;
    /// @notice The community takeover contract. Zero when not deployed on this chain.
    CommunityTakeover public immutable takeover;

    /// @notice Creates the lens over the protocol's registry, fee ledger, creator lock and takeover contract.
    /// @param marketCore_ The market registry.
    /// @param feeLedger_ The fee ledger.
    /// @param creatorLock_ The creator lock factory, or zero.
    /// @param takeover_ The community takeover contract, or zero.
    constructor(MarketCore marketCore_, FeeLedger feeLedger_, CreatorLock creatorLock_, CommunityTakeover takeover_) {
        marketCore = marketCore_;
        feeLedger = feeLedger_;
        creatorLock = creatorLock_;
        takeover = takeover_;
    }

    /// @notice A market's settings, fee lanes, reserves, creator lock and locked liquidity.
    /// @dev Returns an empty profile when `token` is not a registered market. Reverts if the market's module, lock box or
    ///      adapter reverts on a read; the token's `features` and `takeover` reads are optional and leave `features` zero and
    ///      `takeoverActive` false when they revert.
    /// @param token The market token.
    /// @return p The market's profile.
    function marketProfile(address token) public view returns (MarketProfile memory p) {
        Types.Market memory m = marketCore.market(token);
        if (m.token != token || token == address(0)) return p;

        p.token = token;
        p.quote = m.quote;
        p.creator = m.creator;
        p.module = m.module;
        p.launchTimestamp = m.launchTimestamp;
        p.startCap = m.startCap;
        p.typeId = m.typeId;
        p.protocolFeeBps = m.protocolFeeBps;
        p.projectFeeBps = m.projectFeeBps;
        p.marketHook = m.marketHook;
        p.metadataImmutable = true;
        p.unsweptProjectFees = feeLedger.projectOwed(token);

        if (m.module != address(0)) {
            _fillModule(p, MarketModule(payable(m.module)));
        }
        p.isFullyImmutable = m.module == address(0) || p.manager == address(0);

        try RewardBase(token).features() returns (uint8 set) {
            p.features = set;
        } catch {}
        // Holder rewards can be switched on after launch, when the creator gives the creator share to holders.
        try RewardBase(token).rewardsOn() returns (bool on) {
            if (on) p.features |= TokenFeatures.REWARDS;
        } catch {}
        // `takeover()` is zero on a token without the votes feature.
        try RewardBase(token).takeover() returns (address toAddr) {
            p.takeoverActive = toAddr != address(0) && p.manager != address(0);
        } catch {}

        if (address(creatorLock) != address(0)) {
            address box = creatorLock.boxFor(token);
            if (box.code.length != 0) {
                CreatorLockBox b = CreatorLockBox(payable(box));
                p.lockBox = box;
                p.lockedAmount = b.amount();
                p.lockedClaimed = b.claimed();
                p.unlockAt = b.unlockAt();
                p.vestEnd = b.vestEnd();
            }
        }

        UniswapV4Adapter adapter = UniswapV4Adapter(payable(m.adapter));
        UniswapV4Adapter.MarketLiquidity memory ml = adapter.marketLiquidity(token);
        p.launchLiquidity = ml.launch.liquidity;
        (uint160 sqrtPrice,,,) = adapter.poolManager().getSlot0(PoolId.wrap(m.marketId));
        p.activeLockedLiquidity = adapter.lockedLiquidityAt(token, sqrtPrice);
    }

    /// @notice The profiles of several markets, in the order given.
    /// @param tokens The market tokens.
    /// @return items One profile per token. Empty for an address that is not a registered market.
    function marketProfiles(address[] calldata tokens) external view returns (MarketProfile[] memory items) {
        items = new MarketProfile[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            items[i] = marketProfile(tokens[i]);
        }
    }

    /// @notice A page of all market profiles, in launch order or newest first.
    /// @dev Returns no items when `offset` is not below `total`.
    /// @param offset Number of markets to skip from the start of the chosen order.
    /// @param limit Most markets to return. Capped at `MAX_PAGE`.
    /// @param descending True for newest first.
    /// @return total Number of markets.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's profiles.
    function marketProfilesPage(uint256 offset, uint256 limit, bool descending)
        external
        view
        returns (uint256 total, uint256 nextOffset, MarketProfile[] memory items)
    {
        total = marketCore.marketCount();
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new MarketProfile[](count);
        for (uint256 i; i < count; ++i) {
            uint256 idx = descending ? total - 1 - (offset + i) : offset + i;
            items[i] = marketProfile(marketCore.marketAt(idx));
        }
    }

    /// @notice A page of the token's holder list, with balances and withdrawable rewards.
    /// @dev The holder list holds reward-earning addresses with at least `RewardBase.MIN_INDEX_BALANCE`, not every holder, and
    ///      its order changes as holders leave, so pages read in different blocks can skip or repeat a holder. Only a token with
    ///      the holder rewards feature keeps the list: any other token returns an empty page, with `total` and `nextOffset`
    ///      zero. `heldClaimable` is read only on a token with the escrow stream.
    /// @param token The market token.
    /// @param offset Number of holders to skip.
    /// @param limit Most holders to return. Capped at `MAX_PAGE`.
    /// @return total Number of listed holders.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's holders.
    function holdersPage(address token, uint256 offset, uint256 limit)
        external
        view
        returns (uint256 total, uint256 nextOffset, HolderInfo[] memory items)
    {
        RewardBase rewards = RewardBase(token);
        // `streams()` is 0 on a token without holder rewards, where `withdrawable` reverts; such a token lists no holders.
        uint8 streams;
        try rewards.streams() returns (uint8 streamCount) {
            streams = streamCount;
        } catch {}
        if (streams == 0) return (0, 0, new HolderInfo[](0));
        total = rewards.holderCount();
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new HolderInfo[](count);

        bool escrowClaimable;
        address modAddr = marketCore.market(token).module;
        if (streams > 1 && modAddr != address(0)) {
            MarketModule mod = MarketModule(payable(modAddr));
            try mod.social() returns (bytes32 idHash, uint64 deadline, uint48, address payoutAcc, uint256) {
                if (idHash != bytes32(0) && payoutAcc == address(0) && block.timestamp > deadline) {
                    escrowClaimable = true;
                }
            } catch {}
        }

        for (uint256 i; i < count; ++i) {
            address account = rewards.holderAt(offset + i);
            uint256 bal = IERC20(token).balanceOf(account);
            uint256 r0 = rewards.withdrawable(0, account);
            uint256 r1 = escrowClaimable ? rewards.withdrawable(1, account) : 0;
            items[i] = HolderInfo(account, bal, r0, r1);
        }
    }

    /// @notice A page of the token's community takeover proposals, oldest first.
    /// @param token The market token.
    /// @param offset Number of proposals to skip.
    /// @param limit Most proposals to return. Capped at `MAX_PAGE`.
    /// @return total Number of proposals for the token. Zero when no takeover contract is set.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's proposals.
    function proposalsPage(address token, uint256 offset, uint256 limit)
        external
        view
        returns (uint256 total, uint256 nextOffset, ProposalInfo[] memory items)
    {
        if (address(takeover) == address(0)) return (0, 0, new ProposalInfo[](0));
        total = takeover.tokenProposalCount(token);
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new ProposalInfo[](count);
        for (uint256 i; i < count; ++i) {
            uint256 id = takeover.tokenProposalAt(token, offset + i);
            items[i] = _proposalInfo(id);
        }
    }

    /// @notice The token's community takeover proposals that are still in voting, as `CommunityTakeover.activeProposalIds`
    ///         reports them.
    /// @param token The market token.
    /// @return items The active proposals. Empty when no takeover contract is set.
    function activeProposals(address token) external view returns (ProposalInfo[] memory items) {
        if (address(takeover) == address(0)) return new ProposalInfo[](0);
        uint256[] memory ids = takeover.activeProposalIds(token);
        items = new ProposalInfo[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            items[i] = _proposalInfo(ids[i]);
        }
    }

    /// @dev Copies the module's lane settings, manager, Social Handle state, reserves and Creator Wallets into `p`.
    function _fillModule(MarketProfile memory p, MarketModule mod) private view {
        (p.payoutBps, p.rewardBps,, p.creatorTarget) = mod.laneConfig();
        p.manager = mod.manager();
        (p.identityHash, p.claimDeadline,, p.payoutAccount,) = mod.social();
        (p.holderReserve, p.payoutReserve, p.rewardWaiting, p.escrowTotal,, p.creatorOwed) = mod.reserves();
        uint256 count = mod.recipientCount();
        p.recipients = new address[](count);
        p.recipientShares = new uint16[](count);
        for (uint256 i; i < count; ++i) {
            address r = mod.recipientAt(i);
            p.recipients[i] = r;
            p.recipientShares[i] = mod.payoutShare(r);
        }
    }

    /// @dev Reads proposal `id` from the takeover contract. An unknown id gives a record with a zero `token`.
    function _proposalInfo(uint256 id) private view returns (ProposalInfo memory info) {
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
        ) = takeover.proposals(id);
        info = ProposalInfo(
            id, token, candidate, proposer, startTime, endTime, eligibleSupply, yesVotes, noVotes, accepted, executed, canceled
        );
    }

    /// @dev Items left after `offset`, capped at `limit` and `MAX_PAGE`.
    function _pageSize(uint256 total, uint256 offset, uint256 limit) private pure returns (uint256 count) {
        if (offset >= total) return 0;
        count = total - offset;
        if (count > limit) count = limit;
        if (count > MAX_PAGE) count = MAX_PAGE;
    }
}
