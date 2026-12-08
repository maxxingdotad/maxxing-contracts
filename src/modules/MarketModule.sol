// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IExttload} from "@uniswap/v4-core/src/interfaces/IExttload.sol";
import {NonzeroDeltaCount} from "@uniswap/v4-core/src/libraries/NonzeroDeltaCount.sol";
import {MarketCore} from "../core/MarketCore.sol";
import {Types} from "../libraries/Types.sol";
import {UniswapV4Adapter} from "../market/UniswapV4Adapter.sol";
import {RewardBase} from "../tokens/RewardBase.sol";

/// @title IHookWake
/// @notice The `MaxxingHook` call that marks a market's module busy when it has automatic work waiting.
interface IHookWake {
    /// @notice Marks the module of `token` busy when it reports work waiting, so the next trade runs it.
    /// @param token The market token.
    function wakeModule(address token) external;
}

/// @title IFeeLedgerFlush
/// @notice The `FeeLedger` call that sends a market's pending creator fees to its module.
interface IFeeLedgerFlush {
    /// @notice Sends every pending creator fee of `token` to its module, with no minimum.
    /// @dev Anyone may call. Opens its own pool manager unlock, so it cannot run inside a trade.
    /// @param token The market token.
    /// @return amount Quote amount sent, in quote base units. Zero when nothing is pending or the market has no module.
    function flushProjectFees(address token) external returns (uint256 amount);
}

/// @title ITakeoverPending
/// @notice The `CommunityTakeover` call that says whether a takeover of a market may still be decided.
interface ITakeoverPending {
    /// @notice Whether a takeover proposal on `token` is still in voting, or has passed and can still be executed.
    /// @param token The market token.
    /// @return True while a takeover could still happen.
    function takeoverPending(address token) external view returns (bool);
}

/// @title MarketModule
/// @notice Receives a market's creator fees in its quote and splits them, by basis points fixed at launch, into two lanes:
///         holder rewards, paid in the quote, and a payout lane. The payout lane goes either to up to five Creator Wallets,
///         under a manager who can change the wallets, give the lane to holders for good, or renounce, and who can be replaced
///         by community takeover, or to a Social Handle escrow that a verified payout account claims within a fixed window.
///         Both lanes run from the market's first trade.
/// @dev Each market uses its own minimal clone of this contract, created and initialized by the launch factory in the launch
///      transaction. Immutables live in the implementation's code and are shared by every clone. A market's fixed settings
///      (token, creator, quote, start cap, payout minimum and launch time) are appended to its clone's code as
///      `abi.encode(address market, address creator, address quote, uint256 startCap, uint256 minPayout, uint64 launchedAt)`
///      and read from there; only what changes after launch is kept in the clone's storage.
///      Fees are accounted from the quote balance the module holds above its reserves, so it does not trust callback
///      amounts. Automatic work (Creator Wallet, Social Handle and holder payouts) runs only from `work`, which only the hook
///      calls, in bounded gas-checked rounds; every payout that fails automatically stays claimable by its owner. Manual
///      claims have no minimum. Lifecycle events are emitted through the singleton `MarketCore`, so indexers do not need to
///      track module clones.
contract MarketModule is ReentrancyGuardTransient {
    /// @notice Protocol release this module belongs to.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Most Creator Wallets the payout lane can be split across.
    uint256 public constant MAX_RECIPIENTS = 5;

    /// @dev Time after launch, in seconds, before the manager may change the Creator Wallets or give the lane to holders.
    uint256 private constant REDIRECT_DELAY = 24 hours;
    /// @dev Offset of the clone arguments in a clone's code: the length of the proxy that precedes them, in bytes.
    uint256 private constant ARGS_OFFSET = 0x2d;
    /// @dev Length of a clone's code, in bytes: the proxy followed by the six argument words.
    uint256 private constant CLONE_SIZE = 0xed;
    /// @dev Most holders paid in one automatic round that has at least `LARGE_ROUND_GAS` to spend (a `poke`).
    uint256 private constant AUTO_HOLDERS = 25;
    /// @dev Multiple of `minPayout` of new rewards on a stream, since its last restart, that starts its holder scans again once
    ///      a full pass found nobody payable. Holder rounds then run in bursts instead of after every small fee hand-over;
    ///      anyone owed less than the minimum claims at any time.
    uint256 private constant HOLDER_ROUND_RESTART = 10;
    /// @dev Most holders paid in a round that rides inside a trade, so the trade stays cheap.
    uint256 private constant TRADE_HOLDERS = 2;
    /// @dev Most holder-list entries scanned in a round that rides inside a trade.
    uint256 private constant TRADE_SCAN = 6;
    /// @dev Gas a round must have left to use the large limits. A job inside a trade gets the hook's `JOB_GAS`, far below this.
    uint256 private constant LARGE_ROUND_GAS = 1_500_000;
    /// @dev Gas kept available for each holder added to a round, so the payments that follow can complete.
    uint256 private constant GAS_PER_HOLDER = 60_000;
    /// @dev `GAS_PER_HOLDER` on a native-quote market, where a coin transfer to a new account costs more and a failed payment
    ///      must still be recorded: about twice the cost of a token payment.
    uint256 private constant GAS_PER_NATIVE_HOLDER = 120_000;
    /// @dev Most holder-list entries scanned in one automatic round that has at least `LARGE_ROUND_GAS` to spend.
    uint256 private constant AUTO_SCAN = 40;
    /// @dev Gas kept back so a bounded loop can finish its bookkeeping and return.
    uint256 private constant AUTO_GAS_RESERVE = 140_000;
    /// @dev Gas forwarded to a recipient for an automatic native-coin payment: none beyond the 2,300 stipend a coin transfer always
    ///      carries. The payment runs inside a trade while the pool manager is unlocked; with more gas a recipient could open a debt
    ///      there (a `take`) and make the whole trade revert at settlement. Every pool manager call that opens a debt needs a coin
    ///      transfer or a storage write, which the stipend cannot pay. A recipient that needs more gas is recorded as failed and
    ///      claims by hand.
    uint256 private constant AUTO_NATIVE_GAS = 0;
    /// @dev Gas forwarded to the token for an automatic ERC-20 payment.
    uint256 private constant AUTO_TOKEN_GAS = 250_000;
    /// @dev Wait, in seconds, before a Creator Wallet or payout account whose automatic payment failed is tried again.
    uint48 private constant AUTO_PAY_COOLDOWN = 1 hours;

    /// @dev Payout lane target: the Creator Wallets.
    uint8 internal constant TARGET_WALLETS = 0;
    /// @dev Payout lane target: holder rewards. Set by `giveCreatorShareToHolders` and final. Values 1 and 2 are not used.
    uint8 internal constant TARGET_HOLDERS = 3;

    /// @dev Reward stream that holds the Social Handle escrow. Stream 0 is the main holder reward stream.
    uint8 private constant ESCROW_STREAM = 1;
    /// @dev Half the secp256k1 curve order. Signatures with a larger `s` are rejected as malleable.
    uint256 private constant SECP256K1_HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    /// @dev Type tag of the Social Handle claim message signed by the verifier.
    bytes32 private constant CLAIM_TYPEHASH = keccak256(
        "SocialClaim(uint256 chainId,address module,bytes32 identityHash,address payoutAccount,uint256 verificationNonce,uint64 validUntil)"
    );

    /// @notice Launch configuration, ABI-encoded into `LaunchConfig.moduleConfig`. Fixed-size fields come first so the header can
    ///         be read without decoding the arrays.
    /// @dev The two lane shares are in basis points of the creator fee and must add up to 10,000. Exactly one payout form is
    ///      used: none (`payoutBps == 0`), a Social Handle (`identityHash` set, no recipients), or Creator Wallets (recipients and
    ///      shares, in basis points of the payout lane, adding up to 10,000).
    struct Config {
        // Share of the creator fee for the payout lane, in basis points.
        uint16 payoutBps;
        // Share of the creator fee for holder rewards, in basis points.
        uint16 rewardBps;
        // Hash of the Social Handle that may claim the payout lane. Zero for Creator Wallets or no payout lane.
        bytes32 identityHash;
        // Creator Wallets of the payout lane.
        address[] recipients;
        // Share of each Creator Wallet, in basis points of the payout lane.
        uint16[] shares;
    }

    /// @notice How incoming fees are split, as stored after launch.
    /// @dev The two lane shares are fixed at launch. `creatorTarget` and `hasRewardToken` change at most once, through
    ///      `giveCreatorShareToHolders`.
    struct LaneConfig {
        // Share of the creator fee for the payout lane, in basis points.
        uint16 payoutBps;
        // Share of the creator fee for holder rewards, in basis points.
        uint16 rewardBps;
        // True when the module uses the market token's reward functions: the market has a holder reward share or a Social
        // Handle, or its manager has given the creator share to holders. While false the module never calls them.
        bool hasRewardToken;
        // Where the Creator Wallet payout lane goes: `TARGET_WALLETS`, or `TARGET_HOLDERS` once given to holders.
        uint8 creatorTarget;
    }

    /// @notice State of the Social Handle payout lane.
    struct SocialState {
        // Hash of the Social Handle. Zero when the market has no Social Handle lane.
        bytes32 identityHash;
        // Unix time, in seconds, by which the first payout account must be verified.
        uint64 claimDeadline;
        // Unix time, in seconds, before which a failed automatic payment to the payout account is not retried.
        uint48 retryAfter;
        // Verified account that receives the payout lane. Zero until the first claim.
        address payoutAccount;
        // Number of successful claims. Each claim invalidates every earlier verifier signature.
        uint256 verificationNonce;
    }

    /// @notice Quote amounts the module holds for each purpose, in quote base units. Any quote balance above their sum is
    ///         unaccounted fee income.
    struct Reserves {
        // Distributed to holders on any reward stream and not yet paid, plus failed payouts to holders.
        uint256 holder;
        // Credited to Creator Wallets and not yet paid.
        uint256 payout;
        // Holder rewards for stream 0 that could not be distributed yet.
        uint256 rewardWaiting;
        // Distributed on the escrow stream while the Social Handle was unclaimed. Part of `holder`.
        uint256 escrowTotal;
        // Escrow that could not be distributed on the escrow stream yet.
        uint256 escrowWaiting;
        // Owed to the verified Social Handle payout account.
        uint256 creatorOwed;
    }

    /// @dev Holders found in one bounded scan of the holder list, with what each is owed.
    struct HolderRound {
        // Holders to pay. Only the first `found` entries are used.
        address[] accounts;
        // Quote owed to each holder in `accounts`, in quote base units.
        uint256[] owed;
        // Number of holders to pay.
        uint256 found;
        // Number of holder-list entries looked at.
        uint256 scanned;
        // Holder-list index at which the next scan starts.
        uint256 cursor;
    }

    /// @notice The singleton market registry and event emitter.
    MarketCore public immutable marketCore;
    /// @notice The `MaxxingHook`. The only caller of `work`.
    address public immutable hook;
    /// @notice The `FeeLedger` that sends creator fees to this module.
    address public immutable feeLedger;
    /// @notice The community takeover contract, which may replace the manager after a successful vote.
    address public immutable takeover;
    /// @notice The Uniswap v4 adapter that holds the market's launch position.
    UniswapV4Adapter public immutable adapter;
    /// @dev The adapter's Uniswap v4 pool manager, read once at deployment. `autoPay` checks its open debts.
    address private immutable _poolManager;
    /// @notice Time, in seconds after launch, within which a Social Handle must verify its first payout account.
    uint64 public immutable claimWindow;
    /// @notice Contract whose owner may change the verifier on the implementation.
    Ownable public immutable governor;

    /// @dev Signer of Social Handle claims. Read from the implementation; a clone's own copy is unused.
    address private _verifier;

    /// @notice Manager of the Creator Wallets lane. Zero for a Social Handle lane, no payout lane, or after renouncing.
    address public manager;

    /// @notice How incoming fees are split.
    LaneConfig public laneConfig;
    /// @notice State of the Social Handle payout lane.
    SocialState public social;
    /// @notice Quote amounts held for each purpose.
    Reserves public reserves;

    /// @dev Lane `work` tries first on its next call: 0 the payout lane, 1 holder rewards.
    uint8 private _nextLane;
    /// @dev Index of the Creator Wallet the payout lane looks at first on its next call. Each call pays one wallet at most, so a
    ///      trade never carries several wallet payments.
    uint8 private _walletCursor;
    /// @dev Alternates holder rounds between stream 0 and the escrow stream once an unclaimed Social Handle's deadline has passed.
    ///      It is flipped at the start of each such round: true when the latest round paid the escrow stream.
    bool private _payEscrowNext;
    /// @dev Set on the implementation by the constructor and on a clone by `initialize`.
    bool private _initialized;

    /// @notice Quote owed to each Creator Wallet, in quote base units.
    mapping(address account => uint256 amount) public payoutOwed;
    /// @notice Share of each current Creator Wallet, in basis points of the payout lane.
    mapping(address account => uint16 shareBps) public payoutShare;
    /// @notice Unix time, in seconds, before which a failed automatic payment to a Creator Wallet is not retried.
    mapping(address account => uint48 time) public payoutRetryAfter;
    /// @notice Holder payouts that failed automatically, per account and asset, claimable. The asset is always the quote.
    mapping(address account => mapping(address asset => uint256 amount)) public assetOwed;

    /// @dev Current Creator Wallets, in configuration order.
    address[] private _recipients;
    /// @dev Next holder-list index each reward stream scans.
    mapping(uint8 stream => uint256 cursor) private _holderCursor;
    /// @dev Holder-list entries scanned in a row on each stream with nothing payable. A round that finds a payable holder
    ///      resets it, and so do `HOLDER_ROUND_RESTART` minimums of new rewards on the stream (see `_freshRewards`). See
    ///      `_streamIdle`.
    mapping(uint8 stream => uint256 scans) private _quietScans;
    /// @dev Rewards distributed on each stream since its scan was last restarted, in quote base units. A stream whose whole
    ///      holder list was scanned with nothing payable stays idle until this reaches `HOLDER_ROUND_RESTART` times
    ///      `minPayout`; a holder below the minimum until then claims by hand.
    mapping(uint8 stream => uint256 amount) private _freshRewards;

    /// @notice The verifier that signs Social Handle claims changed. Emitted by the implementation only.
    /// @param previous The verifier replaced.
    /// @param next The new verifier.
    event VerifierUpdated(address indexed previous, address indexed next);

    /// @notice Thrown when `initialize` is called a second time, or on the implementation.
    error AlreadyInitialized();
    /// @notice Thrown when a configuration, address or recipient list is not valid, and when `claimCreator` is called on
    ///         a market with no Social Handle lane.
    error InvalidModuleConfig();
    /// @notice Thrown when a hook-only function is called by another account.
    error NotHook();
    /// @notice Thrown when the market record does not name this module, or does not match the settings in the clone's code.
    error NotMarket();
    /// @notice Thrown when the caller is not the manager (for `setManagerFromTakeover`, not the takeover contract), or the lane
    ///         has no manager.
    error NotManager();
    /// @notice Thrown when the manager changes the Creator Wallets or gives the lane to holders less than 24 hours after launch.
    error StrategyLocked();
    /// @notice Thrown when a claim finds nothing owed to the caller, and when `payCreator` is called before a payout account is
    ///         verified.
    error NothingToClaim();
    /// @notice Thrown when a transfer or approval fails.
    error TransferFailed();
    /// @notice Thrown when a claim signature is malformed, malleable, or not from the verifier.
    error InvalidSignature();
    /// @notice Thrown when a claim signature is past its `validUntil` time.
    error VerificationExpired();
    /// @notice Thrown when a first Social Handle claim comes after the claim deadline.
    /// @param deadline The claim deadline, as Unix time in seconds.
    error ClaimWindowClosed(uint64 deadline);
    /// @notice Thrown when `setVerifier` is called on a market's clone, or by an account that is not the owner of `governor`.
    error Unauthorized();
    /// @notice Thrown when the manager tries to renounce while a takeover proposal may still be voted on or executed.
    error TakeoverPending();

    /// @dev Restricts a function to the hook.
    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    /// @notice Deploys the implementation that every market's module clones.
    /// @dev Marks the implementation initialized so it can never be set up as a market's module. Reverts with
    ///      `InvalidModuleConfig` if any argument is zero.
    /// @param marketCore_ The singleton market registry.
    /// @param hook_ The `MaxxingHook`.
    /// @param feeLedger_ The `FeeLedger`.
    /// @param takeover_ The community takeover contract.
    /// @param adapter_ The Uniswap v4 adapter.
    /// @param verifier_ Initial signer of Social Handle claims.
    /// @param claimWindow_ Social Handle claim window, in seconds.
    /// @param governor_ Contract whose owner may change the verifier.
    constructor(
        MarketCore marketCore_,
        address hook_,
        address feeLedger_,
        address takeover_,
        UniswapV4Adapter adapter_,
        address verifier_,
        uint64 claimWindow_,
        Ownable governor_
    ) {
        if (
            address(marketCore_) == address(0) || hook_ == address(0) || feeLedger_ == address(0) || takeover_ == address(0)
                || address(adapter_) == address(0) || verifier_ == address(0) || claimWindow_ == 0 || address(governor_) == address(0)
        ) revert InvalidModuleConfig();
        marketCore = marketCore_;
        hook = hook_;
        feeLedger = feeLedger_;
        takeover = takeover_;
        adapter = adapter_;
        _poolManager = address(adapter_.poolManager());
        _verifier = verifier_;
        claimWindow = claimWindow_;
        governor = governor_;
        _initialized = true;
    }

    /// @notice Sets up this clone as the module of the market named in its code.
    /// @dev Called once by the launch factory in the launch transaction, after the market is registered in `MarketCore`.
    ///      Anyone may call, but only the first call succeeds: a second call reverts with `AlreadyInitialized`. Reverts with
    ///      `NotMarket` unless the market record names this clone as its module and carries the same creator, quote, start cap
    ///      and launch time as the clone's code, so a clone cannot be set up for another market or with other settings.
    ///      Reverts with `InvalidModuleConfig` on a configuration whose lane shares do not add up to 10,000 or that breaks the
    ///      payout form rules of `Config`. A Creator Wallets lane makes the creator its manager; a Social Handle lane starts its
    ///      claim window at the current block time. The module uses the market token's reward functions only when the launch
    ///      has a holder reward share or a Social Handle.
    /// @param config ABI-encoded `Config`.
    function initialize(bytes calldata config) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;
        address market_ = market();
        address creator_ = creator();
        Types.Market memory record = marketCore.market(market_);
        if (
            record.token != market_ || record.module != address(this) || record.creator != creator_ || record.quote != quote()
                || record.startCap != startCap() || record.launchTimestamp != launchedAt()
        ) revert NotMarket();

        Config memory cfg = abi.decode(config, (Config));
        if (uint256(cfg.payoutBps) + cfg.rewardBps != Types.BPS) revert InvalidModuleConfig();

        bool hasSocial = cfg.identityHash != bytes32(0);
        uint64 deadline;
        if (cfg.payoutBps == 0) {
            if (hasSocial || cfg.recipients.length != 0 || cfg.shares.length != 0) revert InvalidModuleConfig();
        } else if (hasSocial) {
            if (cfg.recipients.length != 0 || cfg.shares.length != 0) revert InvalidModuleConfig();
            deadline = uint64(block.timestamp) + claimWindow;
            social.identityHash = cfg.identityHash;
            social.claimDeadline = deadline;
        } else {
            manager = creator_;
            _setRecipients(cfg.recipients, cfg.shares);
        }

        laneConfig = LaneConfig({
            payoutBps: cfg.payoutBps,
            rewardBps: cfg.rewardBps,
            hasRewardToken: cfg.rewardBps != 0 || hasSocial,
            creatorTarget: TARGET_WALLETS
        });

        marketCore.emitMarketConfigured(
            market_, manager, cfg.payoutBps, cfg.rewardBps, TARGET_WALLETS, cfg.recipients, cfg.shares, cfg.identityHash, deadline
        );
    }

    /// @notice The market token, which is also the reward token when the launch uses holder rewards.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The market token.
    function market() public view returns (address) {
        return address(uint160(_arg(0)));
    }

    /// @notice The account that launched the market.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The creator.
    function creator() public view returns (address) {
        return address(uint160(_arg(1)));
    }

    /// @notice The market's quote. Zero means the chain's native coin.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The quote.
    function quote() public view returns (address) {
        return address(uint160(_arg(2)));
    }

    /// @notice The market's start cap: the value of the whole supply at the launch price, in quote base units.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The start cap, in quote base units.
    function startCap() public view returns (uint256) {
        return _arg(3);
    }

    /// @notice Smallest automatic payment to a holder or recipient, in quote base units. Smaller amounts wait and stay claimable.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The payout minimum, in quote base units.
    function minPayout() public view returns (uint256) {
        return _arg(4);
    }

    /// @notice Launch time of the market, as Unix time in seconds. The manager's lane changes are allowed 24 hours after it.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The launch time, as Unix time in seconds.
    function launchedAt() public view returns (uint64) {
        return uint64(_arg(5));
    }

    /// @notice The signer whose signature verifies a Social Handle payout account.
    /// @dev A market's clone reads the verifier from its implementation, so one `setVerifier` call there covers every market.
    /// @return The verifier address.
    function verifier() public view returns (address) {
        return market() == address(0) ? _verifier : MarketModule(payable(_implementation())).verifier();
    }

    /// @notice Changes the signer of Social Handle claims for every market using this implementation.
    /// @dev Only the owner of `governor`, and only on the implementation; reverts with `Unauthorized` otherwise. Signatures from
    ///      the previous verifier stop being accepted immediately.
    /// @param next The new verifier. Must not be zero.
    function setVerifier(address next) external {
        if (market() != address(0) || msg.sender != governor.owner()) revert Unauthorized();
        if (next == address(0)) revert InvalidModuleConfig();
        emit VerifierUpdated(_verifier, next);
        _verifier = next;
    }

    /// @notice Accounts any quote the module holds above its reserves as new fee income and splits it across the lanes.
    /// @dev Called by the fee ledger after it sends creator fees. Anyone may call: the arguments are ignored and the split is
    ///      worked out from the module's balance, so a direct transfer to the module is treated as fee income.
    ///      While another module call is running it does nothing. A holder payout sends to accounts one by one after it has
    ///      already taken the round out of the reserves, so a recipient calling back here mid-round would see the unsent part as
    ///      new income and split it a second time. The running call accounts its own income: every guarded entry point that
    ///      flushes the fee ledger runs the split itself straight after.
    function onProjectFeeReceived(address, uint256) external {
        if (_reentrancyGuardEntered()) return;
        _accountFeesGuarded();
    }

    /// @dev `_accountFees` under the reentrancy guard, for the unguarded fee callback.
    function _accountFeesGuarded() private nonReentrant {
        _accountFees();
    }

    // ---- Manager controls (Creator Wallet lane only) ----

    /// @notice Hands the manager role to `next`.
    /// @dev Only the manager. Reverts if `next` is zero or the market token.
    /// @param next The new manager.
    function setManager(address next) external {
        if (msg.sender != manager) revert NotManager();
        _setManager(next);
    }

    /// @notice Gives up the manager role for good, which fixes the payout lane as it is and ends community takeover.
    /// @dev Only the manager. A lane with no manager cannot be taken over. Reverts with `TakeoverPending` while a takeover
    ///      proposal may still be voted on or executed, so a manager about to be voted out cannot keep the payout lane by
    ///      renouncing.
    function renounceManager() external {
        // A renounced lane has a zero manager, which no caller can be.
        if (msg.sender != manager) revert NotManager();
        _endManagement(market());
    }

    /// @notice Replaces the manager after a successful community takeover vote.
    /// @dev Only the takeover contract, and only while the lane still has a manager. Reverts if `next` is zero or the market token.
    /// @param next The new manager.
    function setManagerFromTakeover(address next) external {
        if (msg.sender != takeover || manager == address(0)) revert NotManager();
        _setManager(next);
    }

    /// @notice Replaces the Creator Wallets of the payout lane.
    /// @dev Only the manager, and only from 24 hours after `launchedAt` (reverts with `StrategyLocked` before). A lane given to
    ///      holders has no manager, so it cannot be called there. Reverts with `InvalidModuleConfig` on a wallet list that
    ///      breaks the rules below. Fees received before the call, including those still in the fee ledger, are split among
    ///      the old wallets first; the call reverts if the fee ledger cannot pay them now. Amounts already credited to replaced
    ///      wallets stay in `payoutOwed` and remain claimable through `claimAll`, but are no longer paid automatically.
    /// @param recipients New Creator Wallets: 1 to `MAX_RECIPIENTS`, non-zero, no duplicates.
    /// @param shares Share of each wallet, in basis points of the payout lane, each non-zero, adding up to 10,000.
    function setRecipients(address[] calldata recipients, uint16[] calldata shares) external nonReentrant {
        _settleForManager();
        _setRecipients(recipients, shares);
        marketCore.emitCreatorTargetChanged(market(), TARGET_WALLETS, recipients, shares);
    }

    /// @notice Gives the Creator Wallet payout lane to the market's holders, for good.
    /// @dev Only the manager, and only from 24 hours after `launchedAt` (reverts with `StrategyLocked` before). Reverts with
    ///      `TakeoverPending` while a takeover proposal may still be voted on or executed, so a manager cannot use it to end a
    ///      live vote. Fees received before the call, including those still in the fee ledger, are split among the Creator
    ///      Wallets first; the call reverts if the fee ledger cannot pay them now. Those amounts stay in `payoutOwed` and remain
    ///      claimable through `claimAll`, but are no longer paid automatically. The call then turns the token's holder rewards on
    ///      if they are not on yet, adds the payout share of every later fee to the holder reward lane, removes the Creator
    ///      Wallets and clears the manager. Nothing can move the share back, and with no manager no takeover can follow.
    function giveCreatorShareToHolders() external nonReentrant {
        _settleForManager();
        address market_ = market();
        if (!RewardBase(market_).rewardsOn()) RewardBase(market_).activateRewards();
        laneConfig.creatorTarget = TARGET_HOLDERS;
        laneConfig.hasRewardToken = true;
        _clearRecipients();
        marketCore.emitCreatorTargetChanged(market_, TARGET_HOLDERS, new address[](0), new uint16[](0));
        // Reverts the whole call, the steps above included, while a takeover may still be decided.
        _endManagement(market_);
    }

    /// @dev Clears the manager, who must be the caller, and emits the change through `MarketCore`. Reverts with
    ///      `TakeoverPending` while a takeover proposal on the market may still be voted on or executed.
    function _endManagement(address market_) private {
        if (ITakeoverPending(takeover).takeoverPending(market_)) revert TakeoverPending();
        manager = address(0);
        marketCore.emitManagerChanged(market_, msg.sender, address(0));
    }

    /// @dev Opens a manager's change to the payout lane. Reverts with `NotManager` unless the caller is the manager, and with
    ///      `StrategyLocked` during the first 24 hours after launch; a lane with no manager has a zero manager, which no caller
    ///      can be. Then pulls and splits every fee earned so far under the current setting, reverting if the fee ledger cannot
    ///      pay now.
    function _settleForManager() private {
        if (msg.sender != manager) revert NotManager();
        if (block.timestamp < launchedAt() + REDIRECT_DELAY) revert StrategyLocked();
        _flushAndAccount(true);
    }

    // ---- Social Handle verification and payouts ----

    /// @notice The message the verifier signs to confirm `account` as the Social Handle's payout account.
    /// @dev An EIP-191 personal-sign digest over the chain id, this module, the Social Handle hash, `account`, the current
    ///      verification nonce and `validUntil`. A signature is bound to one module and one claim.
    /// @param account The payout account being verified.
    /// @param validUntil Last Unix time, in seconds, at which the signature is accepted.
    /// @return The digest to sign.
    function verificationDigest(address account, uint64 validUntil) public view returns (bytes32) {
        bytes32 hash = keccak256(
            abi.encode(CLAIM_TYPEHASH, block.chainid, address(this), social.identityHash, account, social.verificationNonce, validUntil)
        );
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", hash));
    }

    /// @notice Verifies the caller as the Social Handle's payout account.
    /// @dev Callable by any account that holds a valid verifier signature for its own address. The first claim must come by the
    ///      claim deadline; it moves the escrow held for the Social Handle out of the holder reserve and into
    ///      `reserves.creatorOwed`. Once an account is verified, a later signature can move the payout account to another address
    ///      at any time, and any unpaid balance then goes to the new account. Pending creator fees are flushed and accounted
    ///      first. Reverts on a market with no Social Handle lane, an expired or invalid signature, or a first claim after the
    ///      deadline.
    ///      Nothing is paid here: the balance owed is paid by the automatic payout lane, `payCreator` or `claimAll`. A payment
    ///      that fails therefore cannot undo the verification, and an account that cannot receive the quote cannot lose its
    ///      claim.
    /// @param validUntil Last Unix time, in seconds, at which the signature is accepted.
    /// @param signature 65-byte verifier signature over `verificationDigest(msg.sender, validUntil)`.
    function claimCreator(uint64 validUntil, bytes calldata signature) external nonReentrant {
        SocialState storage s = social;
        if (s.identityHash == bytes32(0)) revert InvalidModuleConfig();
        if (s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) revert ClaimWindowClosed(s.claimDeadline);
        if (block.timestamp > validUntil) revert VerificationExpired();
        if (_recover(verificationDigest(msg.sender, validUntil), signature) != verifier()) revert InvalidSignature();
        _flushAndAccount(false);
        ++s.verificationNonce;
        if (s.payoutAccount == address(0)) {
            uint256 esc = reserves.escrowTotal;
            reserves.creatorOwed += esc + reserves.escrowWaiting;
            reserves.holder -= esc;
            reserves.escrowTotal = 0;
            reserves.escrowWaiting = 0;
        }
        s.payoutAccount = msg.sender;
        s.retryAfter = 0;
        address market_ = market();
        marketCore.emitPayoutAccountVerified(market_, msg.sender, s.verificationNonce);
        // The escrow just became the account's balance; marking the module busy lets the next trade pay it automatically.
        IHookWake(hook).wakeModule(market_);
    }

    /// @notice Pays the verified Social Handle payout account everything it is owed, with no minimum.
    /// @dev Anyone may call; the payment always goes to the payout account. Pending creator fees are flushed and accounted
    ///      first. Reverts if no payout account is verified yet, or if the transfer fails. Does nothing when nothing is owed.
    function payCreator() external nonReentrant {
        if (social.payoutAccount == address(0)) revert NothingToClaim();
        _flushAndAccount(false);
        _paySocialCreator();
    }

    // ---- Claims (no minimum) ----

    /// @notice Pays the caller, to `to`, everything the module owes them: holder rewards, expired Social Handle escrow,
    ///         Creator Wallet payouts, the verified payout account's balance, and failed automatic payouts.
    /// @dev Anyone may call for themselves. Pending creator fees are flushed and accounted first. Escrow on the escrow stream is
    ///      claimable only after the claim deadline has passed with no payout account verified. Reverts if `to` is zero,
    ///      nothing is owed, or a transfer fails.
    /// @param to Receiver of the payment.
    /// @return quotePaid Quote sent, in quote base units.
    function claimAll(address to) external nonReentrant returns (uint256 quotePaid) {
        if (to == address(0)) revert InvalidModuleConfig();
        _flushAndAccount(false);

        address caller = msg.sender;
        address quote_ = quote();
        address market_ = market();
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;

        if (lc.hasRewardToken) {
            quotePaid += _claimStream(0, caller);
            if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) {
                quotePaid += _claimStream(ESCROW_STREAM, caller);
            }
        }

        uint256 pOwed = payoutOwed[caller];
        if (pOwed != 0) {
            payoutOwed[caller] = 0;
            reserves.payout -= pOwed;
            quotePaid += pOwed;
            marketCore.emitPayoutPaid(market_, caller, to, pOwed);
        }

        if (s.identityHash != bytes32(0) && caller == s.payoutAccount && reserves.creatorOwed != 0) {
            uint256 cOwed = reserves.creatorOwed;
            reserves.creatorOwed = 0;
            quotePaid += cOwed;
            marketCore.emitCreatorPaid(market_, caller, cOwed);
        }

        uint256 failedQuote = assetOwed[caller][quote_];
        if (failedQuote != 0) {
            assetOwed[caller][quote_] = 0;
            reserves.holder -= failedQuote;
            quotePaid += failedQuote;
        }

        if (quotePaid == 0) revert NothingToClaim();
        _send(quote_, to, quotePaid);
    }

    /// @notice Pays the caller, to `to`, the failed automatic holder payouts they are owed in one asset.
    /// @dev Anyone may call for themselves. Unlike `claimAll`, it does not flush the fee ledger. Reverts if `to` is zero,
    ///      nothing is owed in `asset`, or the transfer fails.
    /// @param asset The quote (zero for the native coin).
    /// @param to Receiver of the payment.
    /// @return amount Amount of `asset` sent, in its base units.
    function claimAsset(address asset, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert InvalidModuleConfig();
        amount = assetOwed[msg.sender][asset];
        if (amount == 0) revert NothingToClaim();
        assetOwed[msg.sender][asset] = 0;
        reserves.holder -= amount;
        _send(asset, to, amount);
    }

    // ---- Automatic bounded work (hook only) ----

    /// @notice Whether `work` has something to do: unaccounted fees, undistributed rewards or escrow, a payout above the
    ///         minimum, or holders still to scan.
    /// @dev The hook calls this to decide whether to keep the module marked busy.
    /// @return True when `work` may make progress.
    function hasReadyWork() external view returns (bool) {
        Reserves storage r = reserves;
        if (_unaccounted() != 0) return true;
        if (r.escrowWaiting != 0 || r.rewardWaiting != 0) return true;
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;
        uint256 minP = minPayout();
        if (s.identityHash != bytes32(0)) {
            if (s.payoutAccount != address(0)) {
                if (r.creatorOwed >= minP && block.timestamp >= s.retryAfter) return true;
            } else if (block.timestamp > s.claimDeadline && lc.hasRewardToken) {
                // Both streams pay from the holder reserve, so below one minimum payout nobody is payable on either.
                if (r.holder >= minP && ((r.escrowTotal != 0 && !_streamIdle(ESCROW_STREAM)) || !_streamIdle(0))) return true;
            }
        } else if (r.payout >= minP) {
            uint256 count = _recipients.length;
            for (uint256 i; i < count; ++i) {
                address acc = _recipients[i];
                if (payoutOwed[acc] > minP && block.timestamp >= payoutRetryAfter[acc]) return true;
            }
        }
        return lc.hasRewardToken && _mainHolderReserve() >= minP && !_streamIdle(0);
    }

    /// @notice Accounts new fees, then runs one bounded step of automatic work: one Creator Wallet or Social Handle payment,
    ///         or one holder reward round.
    /// @dev Only the hook, inside its job, while the pool manager is unlocked. Lanes are tried in a rotating order so no lane
    ///      starves another, and the call stops after the first lane that makes progress. Failed transfers do not revert:
    ///      they are kept as claimable balances and retried later.
    ///      While another module call is running it does nothing and reports work remaining: a recipient that trades from
    ///      inside its own payment reaches here mid-call, and a revert would make the hook drop the work that is waiting.
    /// @return more True when more work may remain, so the hook keeps the module marked busy.
    function work() external onlyHook returns (bool more) {
        if (_reentrancyGuardEntered()) return true;
        return _work();
    }

    /// @dev `work` under the reentrancy guard.
    function _work() private nonReentrant returns (bool) {
        _accountFees();
        uint8 first = _nextLane;
        _nextLane = first ^ 1;
        for (uint8 i; i < 2; ++i) {
            uint8 lane = first ^ i;
            if (lane == 0 && _payRecipientLane()) return true;
            if (lane == 1 && _payRewards()) return true;
        }
        return false;
    }

    // ---- Views ----

    /// @notice Number of current Creator Wallets.
    /// @return The number of wallets.
    function recipientCount() external view returns (uint256) {
        return _recipients.length;
    }

    /// @notice Creator Wallet at `index`, in configuration order.
    /// @dev Reverts when `index` is not below `recipientCount()`.
    /// @param index Position in the wallet list, from zero.
    /// @return The wallet address.
    function recipientAt(uint256 index) external view returns (address) {
        return _recipients[index];
    }

    // ---- Internal helpers ----

    /// @dev Pulls pending creator fees from the fee ledger, then accounts them. Used only from user entry points outside the
    ///      pool manager's unlock, because the flush opens its own unlock. A failed flush never blocks a claim; with `strict`
    ///      (a change of Creator Wallets, or giving the lane to holders) a failed flush reverts the call: fees waiting in the
    ///      fee ledger were earned under the old setting, and a flush that could fail quietly (for example on a gas limit
    ///      chosen to make it run out) would let them be split under the new one.
    function _flushAndAccount(bool strict) private {
        address market_ = market();
        if (strict) IFeeLedgerFlush(feeLedger).flushProjectFees(market_);
        else try IFeeLedgerFlush(feeLedger).flushProjectFees(market_) {} catch {}
        _accountFees();
    }

    /// @dev Splits any quote held above the reserves across the lanes. With no new income it still retries distributions that
    ///      could not be made earlier. Rounding dust stays in the payout lane; when there is no payout lane it goes to rewards.
    ///      While a Social Handle is unclaimed, its share is distributed on the escrow stream (so holders accrue it but cannot
    ///      withdraw it yet); after the deadline it goes to holder rewards instead.
    function _accountFees() private {
        Reserves storage r = reserves;
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;
        uint256 incoming = _unaccounted();

        if (incoming == 0) {
            if (lc.hasRewardToken) {
                if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && r.escrowWaiting != 0) {
                    uint256 w = r.escrowWaiting;
                    if (block.timestamp > s.claimDeadline) {
                        r.escrowWaiting = 0;
                        _shareRewards(w);
                        return;
                    } else if (_shareWithHolders(ESCROW_STREAM, w)) {
                        r.escrowTotal += w;
                        r.escrowWaiting = 0;
                    }
                }
                _shareRewards(0);
            }
            return;
        }

        uint256 reward = incoming * lc.rewardBps / Types.BPS;
        uint256 payout = incoming - reward;
        // With no payout lane the whole income goes to holders (the reward share is then 10,000 by `initialize`).
        if (lc.payoutBps == 0) {
            reward = incoming;
            payout = 0;
        }

        if (payout != 0) {
            if (s.identityHash != bytes32(0)) {
                if (s.payoutAccount != address(0)) {
                    r.creatorOwed += payout;
                } else if (block.timestamp <= s.claimDeadline) {
                    uint256 totalEscrow = r.escrowWaiting + payout;
                    if (_shareWithHolders(ESCROW_STREAM, totalEscrow)) {
                        r.escrowTotal += totalEscrow;
                        r.escrowWaiting = 0;
                        marketCore.emitFeesHeld(market(), payout, s.claimDeadline);
                    } else {
                        r.escrowWaiting = totalEscrow;
                    }
                } else {
                    reward += payout;
                }
            } else {
                // A lane given to holders always has `hasRewardToken` set, so its share is distributed below.
                if (lc.creatorTarget == TARGET_WALLETS) _creditRecipients(payout);
                else reward += payout;
            }
        }

        if (lc.hasRewardToken) {
            if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline && r.escrowWaiting != 0)
            {
                reward += r.escrowWaiting;
                r.escrowWaiting = 0;
            }
            _shareRewards(reward);
        }
    }

    /// @dev Distributes `reward` plus earlier undistributed rewards on stream 0, or keeps the total waiting if the token
    ///      cannot distribute it yet.
    function _shareRewards(uint256 reward) private {
        uint256 amount = reserves.rewardWaiting + reward;
        if (amount == 0) return;
        reserves.rewardWaiting = _shareWithHolders(0, amount) ? 0 : amount;
    }

    /// @dev Distributes `amount` across eligible holders on `stream` and moves it into the holder reserve. The token refuses,
    ///      under the conditions listed at `RewardBase.distribute` (for example an eligible supply below one whole token); the
    ///      caller then keeps the amount waiting. A distribution resets the stream's quiet-scan count, since holders now have
    ///      something to collect.
    function _shareWithHolders(uint8 stream, uint256 amount) private returns (bool shared) {
        if (amount == 0) return false;
        shared = RewardBase(market()).distribute(stream, amount);
        if (shared) {
            reserves.holder += amount;
            uint256 fresh = _freshRewards[stream] + amount;
            if (fresh >= minPayout() * HOLDER_ROUND_RESTART) {
                _quietScans[stream] = 0;
                // Restarts from 1, not 0, so the slot stays in use and the next distribution does not pay to fill it.
                fresh = 1;
            }
            _freshRewards[stream] = fresh;
        }
    }

    /// @dev Credits `amount` to the Creator Wallets by share. The last wallet takes the rounding remainder.
    function _creditRecipients(uint256 amount) private {
        uint256 count = _recipients.length;
        uint256 assigned;
        for (uint256 i; i < count; ++i) {
            address account = _recipients[i];
            uint256 share = i + 1 == count ? amount - assigned : amount * payoutShare[account] / Types.BPS;
            payoutOwed[account] += share;
            assigned += share;
        }
        reserves.payout += amount;
    }

    /// @dev Pays the verified Social Handle account, or one Creator Wallet owed more than `minPayout`, with a gas-capped
    ///      transfer. Wallets take turns from `_walletCursor`, one per call, so a trade never carries several wallet payments;
    ///      the next call starts after the wallet tried. A failed transfer changes no balance and pauses that account's
    ///      automatic payments for `AUTO_PAY_COOLDOWN`; the amount stays claimable. Returns true when a payment was tried.
    function _payRecipientLane() private returns (bool) {
        SocialState storage s = social;
        uint256 minimum = minPayout();
        address quote_ = quote();
        address market_ = market();
        if (s.identityHash != bytes32(0)) {
            if (s.payoutAccount == address(0) || reserves.creatorOwed < minimum || block.timestamp < s.retryAfter) return false;
            // Written after the payment, like the Creator Wallet balances below.
            uint256 amount = reserves.creatorOwed;
            if (_trySend(quote_, s.payoutAccount, amount)) {
                reserves.creatorOwed = 0;
                marketCore.emitCreatorPaid(market_, s.payoutAccount, amount);
                return true;
            }
            s.retryAfter = uint48(block.timestamp) + AUTO_PAY_COOLDOWN;
            marketCore.emitAutoPayFailed(market_, s.payoutAccount, quote_, amount);
            return false;
        }
        uint256 count = _recipients.length;
        uint256 start = _walletCursor;
        for (uint256 i; i < count; ++i) {
            uint256 index = (start + i) % count;
            address account = _recipients[index];
            uint256 owed = payoutOwed[account];
            // The factory never sets a minimum below 1, so `owed` is at least 2 here.
            if (owed <= minimum || block.timestamp < payoutRetryAfter[account]) continue;
            _walletCursor = uint8((index + 1) % count);
            // One base unit stays owed, so the wallet's next credit updates a balance already in storage instead of paying to
            // fill an empty one. `claimAll` pays it out.
            // The balance is written after the payment: every entry point that reads or changes it is behind the reentrancy
            // guard this call holds, so a recipient cannot reach it from inside its own payment.
            uint256 amount = owed - 1;
            if (_trySend(quote_, account, amount)) {
                payoutOwed[account] = 1;
                reserves.payout -= amount;
                marketCore.emitPayoutPaid(market_, account, account, amount);
            } else {
                payoutRetryAfter[account] = uint48(block.timestamp) + AUTO_PAY_COOLDOWN;
                marketCore.emitAutoPayFailed(market_, account, quote_, amount);
            }
            return true;
        }
        return false;
    }

    /// @dev Pays the Social Handle payout account its full balance with all remaining gas. Reverts if the transfer fails.
    function _paySocialCreator() private {
        uint256 amount = reserves.creatorOwed;
        if (amount == 0) return;
        reserves.creatorOwed = 0;
        address to = social.payoutAccount;
        marketCore.emitCreatorPaid(market(), to, amount);
        _send(quote(), to, amount);
    }

    /// @dev Runs one holder reward round. After an unclaimed Social Handle's deadline, rounds alternate between stream 0 and
    ///      the escrow stream, and the lane reports more work while either stream still has holders to scan.
    function _payRewards() private returns (bool) {
        LaneConfig memory lc = laneConfig;
        // With nothing set aside for holders (escrow included) there is nothing to pay, so the scan is skipped to save the
        // caller's gas.
        // No holder can be owed more than the whole holder reserve, so below one minimum payout nobody is payable either.
        if (!lc.hasRewardToken || _mainHolderReserve() < minPayout()) return false;
        SocialState storage s = social;
        if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) {
            // Rounds alternate only while both streams have holders left to scan; an idle stream is skipped, so a fully paid
            // escrow stream does not take every other round for good.
            bool escrowOn = !_streamIdle(ESCROW_STREAM);
            bool mainOn = !_streamIdle(0);
            bool escrowNext = escrowOn && (!mainOn || !_payEscrowNext);
            if (!escrowNext && !mainOn) return false;
            _payEscrowNext = escrowNext;
            bool more = _payHolders(escrowNext ? ESCROW_STREAM : 0);
            return more || (escrowNext ? mainOn : escrowOn);
        }
        // Rewards already owed are paid whatever the lanes point at now, so the holder reserve decides, not the lane
        // configuration. Once a full pass has found nothing payable the stream is idle: leftovers below the minimum and failed
        // payouts waiting to be claimed do not restart the scan; the next distribution to holders does.
        return !_streamIdle(0) && _payHolders(0);
    }

    /// @dev Scans part of the holder list from the stream's cursor, records the payouts of holders owed at least `minPayout`,
    ///      and pays them in the quote. A failed transfer is kept in `assetOwed` for the holder to claim. Returns false when the
    ///      token has no holders, or once a full pass of the list has found nothing to pay.
    function _payHolders(uint8 stream) private returns (bool more) {
        address market_ = market();
        address quote_ = quote();
        RewardBase token = RewardBase(market_);
        uint256 count = token.holderCount();
        if (count == 0) return false;
        HolderRound memory round = _findHolders(stream, count, AUTO_GAS_RESERVE);
        if (round.scanned == 0) return true;
        _holderCursor[stream] = round.cursor;
        uint256 found = round.found;
        if (found == 0) {
            uint256 quiet = _quietScans[stream] + round.scanned;
            _quietScans[stream] = quiet;
            return quiet < count;
        }
        _quietScans[stream] = 0;

        uint256 total;
        for (uint256 i; i < found; ++i) {
            token.recordPayout(stream, round.accounts[i], round.owed[i]);
            total += round.owed[i];
        }
        reserves.holder -= total;

        address[] memory paidAccounts = new address[](found);
        uint256[] memory paidAmounts = new uint256[](found);
        uint256 paidCount;
        for (uint256 i; i < found; ++i) {
            uint256 share = round.owed[i];
            address account = round.accounts[i];
            if (_trySend(quote_, account, share)) {
                paidAccounts[paidCount] = account;
                paidAmounts[paidCount] = share;
                ++paidCount;
            } else {
                assetOwed[account][quote_] += share;
                reserves.holder += share;
                marketCore.emitAutoPayFailed(market_, account, quote_, share);
            }
        }
        if (paidCount != 0) {
            // Shorten the arrays in place to the paid entries before emitting them.
            assembly ("memory-safe") {
                mstore(paidAccounts, paidCount)
                mstore(paidAmounts, paidCount)
            }
            marketCore.emitHoldersPaid(market_, quote_, paidAccounts, paidAmounts);
        }
        return true;
    }

    /// @dev Walks the holder list from the stream's cursor, wrapping at the end, and stops early when the remaining gas could
    ///      not cover one more payment plus `overhead`. A round inside a trade looks at `TRADE_SCAN` entries and pays
    ///      `TRADE_HOLDERS` holders at most, so the trade that carries it stays cheap; a round with `LARGE_ROUND_GAS` or more
    ///      (a `poke`) uses `AUTO_SCAN` and `AUTO_HOLDERS`.
    function _findHolders(uint8 stream, uint256 count, uint256 overhead) private view returns (HolderRound memory round) {
        RewardBase token = RewardBase(market());
        bool large = gasleft() >= LARGE_ROUND_GAS;
        uint256 maxFound = large ? AUTO_HOLDERS : TRADE_HOLDERS;
        uint256 maxScan = large ? AUTO_SCAN : TRADE_SCAN;
        if (count < maxScan) maxScan = count;
        round.accounts = new address[](maxFound);
        round.owed = new uint256[](maxFound);
        uint256 minimum = minPayout();
        uint256 cursor = _holderCursor[stream] % count;
        uint256 perHolder = quote() == address(0) ? GAS_PER_NATIVE_HOLDER : GAS_PER_HOLDER;
        uint256 scanned;
        uint256 found;
        for (; scanned < maxScan && found < maxFound && gasleft() > overhead + (found + 1) * perHolder; ++scanned) {
            address account = token.holderAt(cursor);
            cursor = cursor + 1 == count ? 0 : cursor + 1;
            uint256 amount = token.withdrawable(stream, account);
            if (amount == 0 || amount < minimum) continue;
            round.accounts[found] = account;
            round.owed[found] = amount;
            ++found;
        }
        round.found = found;
        round.scanned = scanned;
        round.cursor = cursor;
    }

    /// @dev Records everything `account` can withdraw on `stream` as paid and takes it out of the holder reserve. The caller
    ///      sends it.
    function _claimStream(uint8 stream, address account) private returns (uint256 amount) {
        RewardBase token = RewardBase(market());
        amount = token.withdrawable(stream, account);
        if (amount == 0) return 0;
        token.recordPayout(stream, account, amount);
        reserves.holder -= amount;
    }

    /// @dev The part of the holder reserve that holders can be paid from now. While a Social Handle is unclaimed and its claim
    ///      window is open, the escrow distributed on the escrow stream cannot be withdrawn yet, so it is left out; otherwise
    ///      the whole holder reserve.
    function _mainHolderReserve() private view returns (uint256) {
        SocialState storage s = social;
        uint256 held = reserves.holder;
        if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp <= s.claimDeadline) {
            return held - reserves.escrowTotal;
        }
        return held;
    }

    /// @dev True when `stream` has nothing left to pay automatically: no reward token, no holders, or a full pass of the holder
    ///      list since the last distribution found nothing payable.
    function _streamIdle(uint8 stream) private view returns (bool) {
        if (!laneConfig.hasRewardToken) return true;
        uint256 count = RewardBase(market()).holderCount();
        return count == 0 || _quietScans[stream] >= count;
    }

    /// @dev Quote the module holds above its reserves: fee income not yet split across the lanes.
    function _unaccounted() private view returns (uint256) {
        Reserves storage r = reserves;
        uint256 reserved = r.holder + r.payout + r.rewardWaiting + r.escrowWaiting + r.creatorOwed;
        uint256 bal = _quoteBalance();
        return bal > reserved ? bal - reserved : 0;
    }

    /// @dev The module's balance of the quote: its native-coin balance when the quote is address zero.
    function _quoteBalance() private view returns (uint256) {
        address quote_ = quote();
        return quote_ == address(0) ? address(this).balance : IERC20(quote_).balanceOf(address(this));
    }

    /// @dev Sets the manager and emits the change through `MarketCore`. Reverts if `next` is zero or the market token.
    function _setManager(address next) private {
        address market_ = market();
        if (next == address(0) || next == market_) revert InvalidModuleConfig();
        address prev = manager;
        manager = next;
        marketCore.emitManagerChanged(market_, prev, next);
    }

    /// @dev Replaces the Creator Wallets. Reverts unless there are 1 to `MAX_RECIPIENTS` distinct non-zero wallets, each with a
    ///      non-zero share, and the shares add up to 10,000. Balances already owed to wallets are kept.
    function _setRecipients(address[] memory recipients, uint16[] memory shares) private {
        uint256 count = recipients.length;
        if (count == 0 || count != shares.length || count > MAX_RECIPIENTS) revert InvalidModuleConfig();
        _clearRecipients();
        uint256 total;
        for (uint256 i; i < count; ++i) {
            address account = recipients[i];
            if (account == address(0) || shares[i] == 0 || payoutShare[account] != 0) revert InvalidModuleConfig();
            payoutShare[account] = shares[i];
            _recipients.push(account);
            total += shares[i];
        }
        if (total != Types.BPS) revert InvalidModuleConfig();
    }

    /// @dev Removes every Creator Wallet and its share. Balances in `payoutOwed` are kept.
    function _clearRecipients() private {
        for (uint256 i; i < _recipients.length; ++i) {
            payoutShare[_recipients[i]] = 0;
        }
        delete _recipients;
    }

    /// @dev Automatic payment with capped gas, so a recipient that reverts or burns gas cannot block the work round. An ERC-20
    ///      payment runs as a separate call (`autoPay`) that is undone when the recipient leaves a debt open in the pool manager.
    function _trySend(address asset, address to, uint256 amount) private returns (bool ok) {
        if (asset == address(0)) return _rawSend(asset, to, amount, AUTO_NATIVE_GAS);
        try this.autoPay(asset, to, amount) {
            return true;
        } catch {
            return false;
        }
    }

    /// @notice One automatic ERC-20 payment. This module only, from its automatic work.
    /// @dev Automatic payments run inside a trade while the pool manager is unlocked. A token that calls its receiver on transfer
    ///      would let the receiver open a debt there (a `take`), which reverts the whole trade when the unlock ends. The number
    ///      of open pool manager debts must be the same after the payment as before it; otherwise this call reverts, which
    ///      undoes the payment and the debt, and the payment counts as failed and stays claimable. Reverts with `Unauthorized`
    ///      for any other caller and `TransferFailed` when the payment fails.
    /// @param asset The ERC-20 to pay.
    /// @param to The receiver.
    /// @param amount Amount, in the token's base units.
    function autoPay(address asset, address to, uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        IExttload pool = IExttload(_poolManager);
        bytes32 openBefore = pool.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT);
        if (!_rawSend(asset, to, amount, AUTO_TOKEN_GAS) || pool.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT) != openBefore) {
            revert TransferFailed();
        }
    }

    /// @dev Payment with all remaining gas. Reverts if it fails.
    function _send(address asset, address to, uint256 amount) private {
        if (!_rawSend(asset, to, amount, gasleft())) revert TransferFailed();
    }

    /// @dev Sends the native coin (`asset == address(0)`) or an ERC-20 without reverting. An ERC-20 call counts as successful
    ///      only if it returns true, or returns nothing from an address that has code. Any other reply, shorter than a word or a
    ///      word that is neither true nor false, reverts the whole call, so a token that moves funds and then answers oddly cannot
    ///      leave the amount both paid and still owed.
    function _rawSend(address asset, address to, uint256 amount, uint256 gasLimit) private returns (bool ok) {
        if (asset == address(0)) {
            // No return data is copied: a recipient that answers with a large reply cannot make the module pay for the copy.
            assembly ("memory-safe") {
                ok := call(gasLimit, to, amount, 0, 0, 0, 0)
            }
            return ok;
        }
        bytes memory data;
        (ok, data) = asset.call{gas: gasLimit}(abi.encodeCall(IERC20.transfer, (to, amount)));
        ok = ok && (data.length == 0 ? asset.code.length != 0 : abi.decode(data, (bool)));
    }

    /// @dev Recovers the signer of a 65-byte (r, s, v) signature. Rejects high-`s` (malleable) signatures, a `v` other than 27
    ///      or 28, and a zero result.
    function _recover(bytes32 digest, bytes calldata sig) private pure returns (address signer) {
        if (sig.length != 65) revert InvalidSignature();
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        if (uint256(s) > SECP256K1_HALF_N || (v != 27 && v != 28)) revert InvalidSignature();
        signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert InvalidSignature();
    }

    /// @dev The implementation this clone delegates to, read from the clone's code, where the 20-byte address starts at
    ///      byte 10.
    function _implementation() private view returns (address implementation) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0, 10, 20)
            implementation := shr(96, mload(0))
        }
    }

    /// @dev Word `index` of the clone arguments, copied alone from this clone's own code: 0 market, 1 creator, 2 quote,
    ///      3 start cap, 4 payout minimum, 5 launch time. Zero on any account whose code is not exactly a clone with those six
    ///      words, which covers the implementation itself.
    function _arg(uint256 index) private view returns (uint256 word) {
        // The early return keeps this reader one shared routine in the compiled code, not a copy at every use.
        if (address(this).code.length != CLONE_SIZE) return 0;
        assembly ("memory-safe") {
            extcodecopy(address(), 0, add(ARGS_OFFSET, shl(5, index)), 0x20)
            word := mload(0)
        }
    }

    /// @notice Accepts native-coin fees and pool manager payments. Any native coin received counts as fee income on a
    ///         native-quote market.
    receive() external payable {}
}
