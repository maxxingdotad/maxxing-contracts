// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Types} from "../libraries/Types.sol";
import {ReferralRegistry} from "./ReferralRegistry.sol";

/// @title IFeeSource
/// @notice The MAXXING hook, which holds every collected fee as Uniswap v4 PoolManager claims and pays them out on the ledger's
///         instruction.
interface IFeeSource {
    /// @notice Pays `amount` of `quote` to `to`. For use while the PoolManager is already unlocked, during the hook's own jobs.
    /// @param quote The quote token, or zero for the native coin.
    /// @param amount Amount to pay, in the quote token's base units.
    /// @param to The receiver.
    function redeem(address quote, uint256 amount, address to) external;
    /// @notice Pays `amount` of `quote` to `to`, unlocking the PoolManager to do so. For use outside a trade.
    /// @param quote The quote token, or zero for the native coin.
    /// @param amount Amount to pay, in the quote token's base units.
    /// @param to The receiver.
    function redeemUnlocking(address quote, uint256 amount, address to) external;
    /// @notice Pays several quote amounts to `to` in one PoolManager unlock. Zero amounts are skipped.
    /// @param quotes The quote tokens, zero for the native coin.
    /// @param amounts Amount of each quote token to pay, in its base units.
    /// @param to The receiver.
    function redeemManyUnlocking(address[] calldata quotes, uint256[] calldata amounts, address to) external;
    /// @notice Where a market's creator fees go.
    /// @param token The market's token.
    /// @return quote The market's quote token, or zero for the native coin.
    /// @return module The market's module, or zero when it has none.
    function projectFeeDestination(address token) external view returns (address quote, address module);
    /// @notice Marks a market's module busy when the module reports automatic work waiting.
    /// @param token The market's token.
    function wakeModule(address token) external;
}

/// @title IFeeModule
/// @notice A market's fee module, which is told when it receives creator fees.
interface IFeeModule {
    /// @notice Called by the fee ledger after `amount` of `asset` was paid to the module.
    /// @param asset The quote token paid, or zero for the native coin.
    /// @param amount The amount paid, in the asset's base units.
    function onProjectFeeReceived(address asset, uint256 amount) external;
}

/// @title FeeLedger
/// @notice Records every trading fee a market collects, in that market's quote, and decides who it belongs to: the treasury, up
///         to three levels of referrers, and the market's fee module. The treasury and referrers claim what they are owed
///         whenever they want; nothing is paid to them inside a trade.
/// @dev Only the hook may record fees and pay a market's module; the hook holds the funds and pays on this contract's
///      instruction. There is no payout queue: platform fees are credited per quote and beneficiary, and paid only through
///      `claimQuote` and `claimQuotes`. Creator fees accrue per market and go to its module once they reach the market's job
///      threshold, or at any time through `flushProjectFees`. The owner may change the treasury and the referral split.
contract FeeLedger is Ownable {
    /// @notice Largest share of the platform fee that may go to referrers, in basis points (1/10,000): 50%.
    uint16 public constant MAX_REFERRAL_SHARE_BPS = 5_000;

    /// @notice The MAXXING hook: the only caller of `record` and `payModule`, and the holder of all fee funds.
    address public immutable hook;
    /// @notice The referral graph used to find a trader's referrers.
    ReferralRegistry public immutable referrals;

    /// @notice Receives the platform fee left after referral shares.
    address public treasury;
    // The three split values share a storage slot with `treasury`. Defaults: half of the platform fee goes to referrers, of which
    // level 1 gets 60%, level 2 gets 25% and level 3 gets the remaining 15%.
    /// @notice Share of the platform fee offered to referrers, in basis points (1/10,000).
    uint16 public referralShareBps = 5_000;
    /// @notice Level 1's share of the referral pool, in basis points (1/10,000).
    uint16 public level1Bps = 6_000;
    /// @notice Level 2's share of the referral pool, in basis points (1/10,000). Level 3 gets what levels 1 and 2 leave.
    uint16 public level2Bps = 2_500;

    /// @notice Creator fees a market has collected and not yet sent to its module, in the market's quote base units.
    mapping(address token => uint256 amount) public projectOwed;

    /// @dev What each beneficiary is owed in each quote token, in its base units.
    mapping(address quote => mapping(address beneficiary => uint256 amount)) private _owed;

    /// @notice Referral shares of one trade's platform fee were credited. Levels that do not exist have a zero address and amount.
    /// @param token The market's token.
    /// @param trader The trader, or zero when unknown.
    /// @param l1 The first-level referrer.
    /// @param l2 The second-level referrer.
    /// @param l3 The third-level referrer.
    /// @param quote The quote token the shares are in, or zero for the native coin.
    /// @param amount1 Level 1's share, in quote token base units.
    /// @param amount2 Level 2's share, in quote token base units.
    /// @param amount3 Level 3's share, in quote token base units.
    event ReferralsCredited(
        address indexed token,
        address indexed trader,
        address indexed l1,
        address l2,
        address l3,
        address quote,
        uint256 amount1,
        uint256 amount2,
        uint256 amount3
    );
    /// @notice A market's creator fees were sent to its module.
    /// @param token The market's token.
    /// @param module The market's module, which received the payment.
    /// @param quote The quote token paid, or zero for the native coin.
    /// @param amount The amount sent, in quote token base units.
    event ProjectFeePaid(address indexed token, address indexed module, address indexed quote, uint256 amount);
    /// @notice The module received creator fees but its `onProjectFeeReceived` call reverted. The payment itself stands.
    /// @param token The market's token.
    /// @param module The market's module.
    event ModuleCallbackFailed(address indexed token, address indexed module);
    /// @notice A beneficiary claimed what it is owed.
    /// @param quote The quote token claimed, or zero for the native coin.
    /// @param beneficiary The beneficiary that claimed.
    /// @param to The receiver the beneficiary chose.
    /// @param amount The amount claimed, in quote token base units.
    event QuoteClaimed(address indexed quote, address indexed beneficiary, address indexed to, uint256 amount);
    /// @notice The treasury was changed.
    /// @param treasury The new treasury.
    event TreasurySet(address indexed treasury);
    /// @notice The referral split was changed. All values are in basis points (1/10,000).
    /// @param shareBps Share of the platform fee offered to referrers.
    /// @param level1Bps Level 1's share of the referral pool.
    /// @param level2Bps Level 2's share of the referral pool.
    event ReferralSplitSet(uint16 shareBps, uint16 level1Bps, uint16 level2Bps);

    /// @notice Thrown when a caller other than the hook calls a hook-only function.
    error NotHook();
    /// @notice Thrown when an address argument is zero, a claim list is empty, or a referral split is out of range.
    error InvalidValue();
    /// @notice Thrown when a claim finds nothing owed.
    error NothingToClaim();

    /// @dev Reverts with `NotHook` unless the caller is `hook`.
    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    /// @notice Creates the ledger.
    /// @dev Reverts with `InvalidValue` when the hook, the referral registry or the treasury is zero.
    /// @param owner_ The owner, who may change the treasury and the referral split.
    /// @param hook_ The MAXXING hook.
    /// @param referrals_ The referral registry.
    /// @param treasury_ The first treasury.
    constructor(address owner_, address hook_, ReferralRegistry referrals_, address treasury_) Ownable(owner_) {
        if (hook_ == address(0) || treasury_ == address(0) || address(referrals_) == address(0)) revert InvalidValue();
        hook = hook_;
        referrals = referrals_;
        treasury = treasury_;
    }

    /// @notice Changes the address that receives the platform fee left after referral shares.
    /// @dev Only the owner. Applies to fees recorded from then on; what the old treasury is owed stays with it.
    /// @param treasury_ The new treasury. Must not be zero.
    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert InvalidValue();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice Changes how the platform fee is split with referrers. Level 3 gets what levels 1 and 2 leave of the referral pool.
    /// @dev Only the owner. Reverts when `shareBps` exceeds `MAX_REFERRAL_SHARE_BPS`, `level1Bps_` is zero, or levels 1 and 2
    ///      together exceed 10,000. Applies to fees recorded from then on.
    /// @param shareBps Share of the platform fee offered to referrers, in basis points (1/10,000).
    /// @param level1Bps_ Level 1's share of the referral pool, in basis points.
    /// @param level2Bps_ Level 2's share of the referral pool, in basis points.
    function setReferralSplit(uint16 shareBps, uint16 level1Bps_, uint16 level2Bps_) external onlyOwner {
        if (shareBps > MAX_REFERRAL_SHARE_BPS || level1Bps_ == 0 || uint256(level1Bps_) + level2Bps_ > Types.BPS) revert InvalidValue();
        referralShareBps = shareBps;
        level1Bps = level1Bps_;
        level2Bps = level2Bps_;
        emit ReferralSplitSet(shareBps, level1Bps_, level2Bps_);
    }

    /// @notice Records one trade's fees and reports whether the market's creator fees are due to its module, so the hook needs
    ///         no separate `hasWork` call.
    /// @dev Only the hook. The creator fee accrues to the market. The platform fee is split: when the trader (or the fallback
    ///      `referrer`) resolves to a first-level referrer, `referralShareBps` of it forms the referral pool, shared by level as
    ///      set by `level1Bps` and `level2Bps`, with level 3 taking the rest. A missing level's share stays with the treasury
    ///      and does not move to another referrer. Shares round down, level 3 takes the pool's remainder, and the treasury
    ///      receives everything the referrers do not.
    /// @param token The market's token.
    /// @param quote The market's quote token, or zero for the native coin.
    /// @param trader The trader, or zero when unknown.
    /// @param referrer Referrer to use when the trader has none bound, or zero.
    /// @param platformFee Platform fee of the trade, in quote base units.
    /// @param projectFee Creator fee of the trade, in quote base units.
    /// @param projectThreshold Pending creator fees, in quote base units, at which the module payment becomes due. Zero never
    ///        makes it due here.
    /// @return workWaiting True when the market's pending creator fees, after this trade's, are at or above a non-zero
    ///         `projectThreshold`.
    function record(
        address token,
        address quote,
        address trader,
        address referrer,
        uint256 platformFee,
        uint256 projectFee,
        uint256 projectThreshold
    ) external onlyHook returns (bool workWaiting) {
        uint256 projAfter;
        if (projectFee != 0) {
            projAfter = projectOwed[token] + projectFee;
            projectOwed[token] = projAfter;
        }
        if (platformFee != 0) {
            uint256 shareBps = referralShareBps;
            uint256 refTotal;
            uint256 a1;
            uint256 a2;
            uint256 a3;
            address l1;
            address l2;
            address l3;
            if (shareBps != 0 && (trader != address(0) || referrer != address(0))) {
                (l1, l2, l3) = referrals.resolveLevels(trader, referrer);
                if (l1 != address(0)) {
                    uint256 pool = platformFee * shareBps / Types.BPS;
                    a1 = pool * level1Bps / Types.BPS;
                    if (l2 != address(0)) {
                        a2 = pool * level2Bps / Types.BPS;
                        if (l3 != address(0)) a3 = pool - a1 - a2;
                    }
                    refTotal = a1 + a2 + a3;
                }
            }
            _owed[quote][treasury] += platformFee - refTotal;
            if (refTotal != 0) {
                if (a1 != 0) _owed[quote][l1] += a1;
                if (a2 != 0) _owed[quote][l2] += a2;
                if (a3 != 0) _owed[quote][l3] += a3;
                emit ReferralsCredited(token, trader, l1, l2, l3, quote, a1, a2, a3);
            }
        }
        workWaiting = projAfter >= projectThreshold && projectThreshold != 0;
    }

    /// @notice Sends a market's creator fees to its module once they reach `threshold`, then notifies the module.
    /// @dev Only the hook, as the first step of a trade's fee jobs, while the PoolManager is unlocked. Returns false without
    ///      effect when the balance is below `threshold` or `module` is zero. A reverting module callback does not undo the
    ///      payment; it emits `ModuleCallbackFailed`. With a zero threshold the call pays even when nothing is owed.
    /// @param token The market's token.
    /// @param quote The market's quote token, or zero for the native coin.
    /// @param module The market's module.
    /// @param threshold Smallest balance to pay, in quote token base units.
    /// @return True when a payment was made.
    function payModule(address token, address quote, address module, uint256 threshold) external onlyHook returns (bool) {
        uint256 amount = projectOwed[token];
        if (amount < threshold || module == address(0)) return false;
        projectOwed[token] = 0;
        IFeeSource(hook).redeem(quote, amount, module);
        emit ProjectFeePaid(token, module, quote, amount);
        try IFeeModule(module).onProjectFeeReceived(quote, amount) {}
        catch {
            emit ModuleCallbackFailed(token, module);
        }
        return true;
    }

    /// @notice Sends all of a market's pending creator fees to its module, with no minimum, then notifies the module.
    /// @dev Anyone may call; the market module calls it before its own claims and payouts. Unlocks the PoolManager, so it cannot
    ///      run inside a trade. Returns zero without effect when nothing is owed or the market has no module. After paying, it
    ///      has the hook mark the module busy if the module now has automatic work, since this payment did not go through the
    ///      hook's own job, which is what otherwise sets that mark.
    /// @param token The market's token.
    /// @return amount The amount sent, in quote token base units.
    function flushProjectFees(address token) external returns (uint256 amount) {
        amount = projectOwed[token];
        if (amount == 0) return 0;
        (address quote, address module) = IFeeSource(hook).projectFeeDestination(token);
        if (module == address(0)) return 0;
        projectOwed[token] = 0;
        IFeeSource(hook).redeemUnlocking(quote, amount, module);
        emit ProjectFeePaid(token, module, quote, amount);
        try IFeeModule(module).onProjectFeeReceived(quote, amount) {}
        catch {
            emit ModuleCallbackFailed(token, module);
        }
        IFeeSource(hook).wakeModule(token);
    }

    /// @notice Pays the caller's whole balance in `quote` to `to`, with no minimum.
    /// @dev Anyone owed may call. Reverts when `to` is zero or nothing is owed. State is cleared before the payment. Opens a pool
    ///      manager unlock, so it cannot run inside a trade.
    /// @param quote The quote token, or zero for the native coin.
    /// @param to The receiver.
    /// @return amount The amount paid, in quote token base units.
    function claimQuote(address quote, address to) external returns (uint256 amount) {
        if (to == address(0)) revert InvalidValue();
        amount = _owed[quote][msg.sender];
        if (amount == 0) revert NothingToClaim();
        _owed[quote][msg.sender] = 0;
        emit QuoteClaimed(quote, msg.sender, to, amount);
        IFeeSource(hook).redeemUnlocking(quote, amount, to);
    }

    /// @notice Pays the caller's whole balance in each of `quotes` to `to` in one PoolManager unlock.
    /// @dev Quote tokens with nothing owed, and repeats, are skipped. Reverts when `to` is zero, `quotes` is empty, or nothing is
    ///      owed in any of them.
    /// @param quotes The quote tokens, zero for the native coin.
    /// @param to The receiver.
    /// @return amounts The amount paid in each quote token, in its base units, in the order of `quotes`.
    function claimQuotes(address[] calldata quotes, address to) external returns (uint256[] memory amounts) {
        if (to == address(0) || quotes.length == 0) revert InvalidValue();
        amounts = new uint256[](quotes.length);
        bool any;
        for (uint256 i; i < quotes.length; ++i) {
            address q = quotes[i];
            uint256 amt = _owed[q][msg.sender];
            if (amt == 0) continue;
            _owed[q][msg.sender] = 0;
            amounts[i] = amt;
            any = true;
            emit QuoteClaimed(q, msg.sender, to, amt);
        }
        if (!any) revert NothingToClaim();
        IFeeSource(hook).redeemManyUnlocking(quotes, amounts, to);
    }

    // ---- Views ----

    /// @notice What `beneficiary` is owed in `quote`.
    /// @param quote The quote token, or zero for the native coin.
    /// @param beneficiary The beneficiary.
    /// @return The amount, in quote token base units.
    function quoteOwed(address quote, address beneficiary) external view returns (uint256) {
        return _owed[quote][beneficiary];
    }

    /// @notice What `beneficiary` is owed in the native coin.
    /// @param beneficiary The beneficiary.
    /// @return The amount, in wei.
    function nativeOwed(address beneficiary) external view returns (uint256) {
        return _owed[address(0)][beneficiary];
    }

    /// @notice Whether the market's creator fees reached `threshold`, so a fee job would pay its module. A zero threshold always
    ///         counts as reached.
    /// @dev The second parameter, the market's quote, is unused: fees are kept per market.
    /// @param token The market's token.
    /// @param threshold The market's job threshold, in quote base units.
    /// @return True when the module payment is due.
    function hasWork(address token, address, uint256 threshold) external view returns (bool) {
        return projectOwed[token] >= threshold;
    }

    /// @notice Whether the market's pending creator fees have reached `limit`: a sign that its module payments are falling
    ///         behind.
    /// @dev The second parameter, the market's quote, is unused: fees are kept per market.
    /// @param token The market's token.
    /// @param limit The level that counts as overdue, in quote base units.
    /// @return True when the pending creator fees are at or above `limit`.
    function overdue(address token, address, uint256 limit) external view returns (bool) {
        return projectOwed[token] >= limit;
    }
}
