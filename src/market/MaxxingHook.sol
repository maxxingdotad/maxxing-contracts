// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {NonzeroDeltaCount} from "@uniswap/v4-core/src/libraries/NonzeroDeltaCount.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MarketCore} from "../core/MarketCore.sol";
import {FeeLedger} from "../fees/FeeLedger.sol";
import {IMarketHook} from "../hooks/IMarketHook.sol";
import {Types} from "../libraries/Types.sol";

/// @title IMsgSender
/// @notice Lets a trusted router report the wallet it is trading for.
/// @dev The hook reads it only from routers the owner has marked in `trustedRouter`.
interface IMsgSender {
    /// @notice The wallet on whose behalf the router is swapping.
    /// @return The wallet address.
    function msgSender() external view returns (address);
}

/// @title IModuleWork
/// @notice The calls the hook makes to a market module to schedule and run the module's automatic work.
/// @dev The hook calls `work` only inside a job, and `hasReadyWork` whenever it decides whether to mark the module busy.
interface IModuleWork {
    /// @notice Runs one bounded step of the module's automatic work.
    /// @return more True when more work may remain.
    function work() external returns (bool more);
    /// @notice Whether `work` has something to do.
    /// @return True when `work` may make progress.
    function hasReadyWork() external view returns (bool);
}

/// @title MaxxingHook
/// @notice The Uniswap v4 hook of every MAXXING market. It charges the platform fee and the creator fee on every trade, records
///         them in the `FeeLedger`, guards the launch second, and runs automatic fee jobs inside trades.
/// @dev One hook serves every market. Each market has one official pool, registered by the adapter and configured once by a
///      launch factory. Pools have a static LP fee of zero; the hook takes its fees as ERC-6909 claims through swap deltas,
///      always in the quote and for all four swap shapes (see `_beforeSwap` and `_afterSwap`). Anyone may add or remove
///      liquidity of their own; the launch liquidity is owned by the adapter, which has no way to remove it. Trust: the owner
///      sets the wiring once and chooses the trusted routers; it cannot change a configured pool.
contract MaxxingHook is BaseHook, Ownable, IUnlockCallback {
    using StateLibrary for IPoolManager;

    /// @notice Protocol release this hook belongs to.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice First word of unsigned referral hook data: `abi.encode(REFERRAL_TAG, referrer)`, 64 bytes. The referrer counts
    ///         only when a trusted router reports the trader.
    bytes32 public constant REFERRAL_TAG = keccak256("MAXXING_REF");
    /// @notice First word of signed referral hook data:
    ///         `abi.encode(SIGNED_REFERRAL_TAG, trader, referrer, nonce, deadline, signature)`.
    bytes32 public constant SIGNED_REFERRAL_TAG = keccak256("MAXXING_SIGNED_REF_V1");
    /// @notice EIP-712 type hash of the signed referral message.
    bytes32 public constant REFERRAL_TRADE_TYPEHASH = keccak256(
        "ReferralTrade(address trader,address referrer,address router,bytes32 poolId,bool zeroForOne,int256 amountSpecified,uint256 nonce,uint256 deadline)"
    );
    /// @notice Gas, in gas units, kept back for the rest of a trade or poke after a job runs.
    uint256 public constant TRADE_GAS_RESERVE = 250_000;
    /// @notice Multiple of a market's job threshold above which off-chain views report its fees as overdue. Not used on chain.
    uint256 public constant JOB_OVERDUE_MULTIPLE = 10;
    /// @dev Gas given to the module's `social()` view when its work runs out.
    uint256 private constant WAKE_READ_GAS = 20_000;

    /// @notice A job rides only on a trade whose quote volume is at least the market's job threshold divided by this number, so
    ///         a small trade never pays for the market's fee work. Anyone can still run a waiting job with `poke`.
    uint256 public constant JOB_TRADE_DIVISOR = 4;

    /// @dev Pool flag: the module has automatic work waiting.
    uint8 private constant FLAG_MODULE_BUSY = 1 << 1;
    /// @dev Pool flag: the market token is currency0.
    uint8 private constant FLAG_TOKEN_IS_0 = 1 << 2;
    /// @dev Pool flag: the market has a custom `IMarketHook`.
    uint8 private constant FLAG_HAS_CUSTOM_HOOK = 1 << 3;
    /// @dev Bit 4 of the flags holds the job step to try first next time (0 or 1); bit 5 is unused.
    uint8 private constant STEP_SHIFT = 4;
    /// @dev Mask of the job step bits in the flags.
    uint8 private constant STEP_MASK = 0x30;

    /// @dev Unlock callback action: run one job, for `poke`.
    uint8 private constant UNLOCK_POKE = 0;
    /// @dev Unlock callback action: redeem one quote, for `redeemUnlocking`.
    uint8 private constant UNLOCK_REDEEM = 1;
    /// @dev Unlock callback action: redeem several quotes, for `redeemManyUnlocking`.
    uint8 private constant UNLOCK_REDEEM_MANY = 2;

    /// @dev EIP-712 domain type hash for signed referrals.
    bytes32 private constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    /// @dev Transient storage slot, `keccak256("maxxing.hook.jobRunning")`: a flag set while a job runs.
    bytes32 private constant JOB_RUNNING_SLOT = 0x24ed63b0dbebc0a8879f26d6eef6e7c7d18eaad751b5db07af8cd7e5a563175e;
    /// @dev Transient storage slot, a fixed constant used only by this hook: the token whose launch-second buy is allowed. It
    ///      is armed by `configurePool` for the launch router's buy in the launch transaction, and cleared by that buy.
    bytes32 private constant LAUNCH_TX_SLOT = 0x8a3a7b6c4a418d9f862957710a3b963d4a7908f90f6f8368f7d996d544f42891;

    /// @notice Per-pool state, packed so the swap path reads few slots. Written at registration and configuration; afterwards
    ///         only the flags and the module wake time change.
    struct PoolData {
        // Slot 0: the market token, fees in basis points of trade volume (protocol = platform fee, project = creator fee),
        // launch time (Unix seconds), flags.
        address token;
        uint16 protocolFeeBps;
        uint16 projectFeeBps;
        uint40 launchedAt;
        uint8 flags;
        // Slot 1: the quote (zero means the chain's native coin), and the Unix time from which the first trade marks the module
        // busy (zero for none). Set when the module's work runs out while a Social Handle claim window is still open.
        address quote;
        uint40 wakeAt;
        // Slots 2-4: the adapter, the market module (zero if none), and the custom market hook (zero if none).
        address adapter;
        address module;
        address marketHook;
        // Slot 5, in quote base units: pending creator fees that trigger a module payment.
        uint128 threshold;
    }

    /// @notice The registered identity of a pool, as returned by `poolConfig`.
    struct PoolConfig {
        // The market token.
        address token;
        // The quote. Zero means the chain's native coin.
        address quote;
        // The adapter that registered the pool.
        address adapter;
    }

    /// @dev One swap as seen by the hook. Amounts are in base units; fees and `volume` are in the quote.
    struct Trade {
        // The pool id.
        bytes32 marketId;
        // The market token.
        address token;
        // The quote. Zero means the chain's native coin.
        address quote;
        // The trader named by a signed referral or a trusted router, or zero when unknown.
        address trader;
        // The referrer passed to the fee ledger, or zero.
        address referrer;
        // True when the swap buys the market token.
        bool isBuy;
        // True for an exact-input swap, false for an exact-output swap.
        bool exactInput;
        // Amount the pool took in: the quote without both fees on a buy, market tokens on a sell.
        uint256 input;
        // Amount the pool paid out: market tokens on a buy, the quote before both fees on a sell.
        uint256 output;
        // Gross quote amount both fees are charged on: everything the buyer pays on a buy, or `output` of a sell.
        uint256 volume;
        // Platform fee (the protocol fee).
        uint256 platformFee;
        // Creator fee (the project fee).
        uint256 projectFee;
    }

    /// @dev Decoded signed referral hook data.
    struct SignedTrade {
        // The trader who signed.
        address trader;
        // The referrer to credit.
        address referrer;
        // The trader's `referralNonce` the signature is valid for.
        uint256 nonce;
        // Last Unix time, in seconds, at which the signature is accepted.
        uint256 deadline;
        // The trader's signature over `referralDigest`: ECDSA, or ERC-1271 for a contract wallet.
        bytes signature;
    }

    /// @notice The singleton market registry. Names the launch factories that may configure pools.
    MarketCore public immutable marketCore;
    /// @notice Gas, in gas units, given to the automatic job that runs inside a trade.
    uint256 public immutable JOB_GAS;

    /// @notice The fee ledger that records every trade's fees. Set once by `configure`.
    FeeLedger public feeLedger;
    /// @notice The adapter that registers pools and owns launch liquidity. Set once by `configure`.
    address public adapter;
    /// @notice The router whose launch-and-buy transaction may buy in the launch second. Set once by `configure`.
    address public launchRouter;

    /// @notice Routers whose `msgSender()` is taken as the trader, and that must forward enough gas for a waiting job.
    mapping(address router => bool trusted) public trustedRouter;
    /// @notice Next signed-referral nonce of each trader.
    mapping(address trader => uint256 nonce) public referralNonce;
    /// @notice Pool id of each market token's official pool. Zero for an unknown token.
    mapping(address token => bytes32 marketId) public marketIdByToken;

    /// @dev State of each official pool, by pool id.
    mapping(bytes32 marketId => PoolData pool) private _pools;

    /// @notice The adapter registered a market token's official pool.
    /// @param token The market token.
    /// @param marketId The pool id, which is also the market id.
    /// @param quote The quote. Zero means the chain's native coin.
    event PoolRegistered(address indexed token, bytes32 indexed marketId, address indexed quote);
    /// @notice The owner trusted or untrusted a router.
    /// @param router The router.
    /// @param trusted True when the router is now trusted.
    event TrustedRouterSet(address indexed router, bool trusted);
    /// @notice A trader bought the market token.
    /// @param token The market token.
    /// @param trader The trader reported by a signed referral or trusted router, otherwise the swap sender.
    /// @param referrer The referrer, or zero.
    /// @param marketId The pool id.
    /// @param quoteIn Quote paid, including both fees.
    /// @param tokensOut Market tokens received.
    /// @param platformFee Platform fee, in the quote.
    /// @param projectFee Creator fee, in the quote.
    /// @param sqrtPriceX96 Pool sqrt price (Q64.96) after the trade.
    event Buy(
        address indexed token,
        address indexed trader,
        address indexed referrer,
        bytes32 marketId,
        uint256 quoteIn,
        uint256 tokensOut,
        uint256 platformFee,
        uint256 projectFee,
        uint160 sqrtPriceX96
    );
    /// @notice A trader sold the market token.
    /// @param token The market token.
    /// @param trader The trader reported by a signed referral or trusted router, otherwise the swap sender.
    /// @param referrer The referrer, or zero.
    /// @param marketId The pool id.
    /// @param tokensIn Market tokens sold.
    /// @param quoteOut Quote out of the pool before fees. The trader receives `quoteOut - platformFee - projectFee`.
    /// @param platformFee Platform fee, in the quote.
    /// @param projectFee Creator fee, in the quote.
    /// @param sqrtPriceX96 Pool sqrt price (Q64.96) after the trade.
    event Sell(
        address indexed token,
        address indexed trader,
        address indexed referrer,
        bytes32 marketId,
        uint256 tokensIn,
        uint256 quoteOut,
        uint256 platformFee,
        uint256 projectFee,
        uint160 sqrtPriceX96
    );
    /// @notice An automatic job reverted, or the module's `work` call inside it reverted. The trade or poke that ran the job is
    ///         not reverted by it.
    /// @param token The market token.
    event JobFailed(address indexed token);

    /// @notice Thrown when the caller is not allowed to make the call: `registerOfficialPool` by anyone but the adapter,
    ///         `configurePool` by anyone but an allowed launch factory, a redeem function by anyone but the fee ledger, `runJob` by
    ///         anyone but this hook, and a pool initialization that is not the adapter initializing a registered pool.
    error Unauthorized();
    /// @notice Thrown by the constructor on a zero job gas, and by `configure` on a zero address or a second call.
    error InvalidConfig();
    /// @notice Thrown by `registerOfficialPool` when the pool key does not fit the market or the token or pool is already
    ///         registered, and by `configurePool` when the pool is not registered for the token, is already configured or is
    ///         given a zero launch time.
    error InvalidPool();
    /// @notice Thrown when the token or pool is not registered: in `poke` and in a swap.
    error UnknownPool();
    /// @notice Thrown when a job is waiting and a trusted router's trade or a `poke` has less than
    ///         `JOB_GAS + TRADE_GAS_RESERVE` gas left to run it.
    error GasLimitTooLow();
    /// @notice Thrown on an exact-output swap on a market with a custom market hook: it judges a trade by its input amount,
    ///         which an exact-output swap does not state.
    error ExactInputOnly();
    /// @notice Thrown when a swap is not filled in full where the fee was charged on the full amount: an exact-input buy that
    ///         does not swap its whole input, an exact-output swap that delivers less than asked, and a sell that swaps nothing
    ///         or runs out of liquidity part way.
    error PartialFill();
    /// @notice Thrown on a buy in the launch second other than the launch router's armed launch buy.
    /// @param opensAt First Unix time, in seconds, at which anyone may buy.
    error Block0Closed(uint64 opensAt);
    /// @notice Thrown inside `runJob` when the job left more debts open in the pool manager than it found, as a quote token that
    ///         calls its receiver can cause. The job is undone and the trade goes on.
    error JobLeftDebt();

    /// @notice Deploys the hook. The deployment reverts unless the hook address encodes the permissions of `getHookPermissions`.
    /// @param owner_ The owner, who sets the wiring once and chooses the trusted routers.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param marketCore_ The singleton market registry.
    /// @param jobGas_ Gas given to the automatic job inside a trade. Must not be zero.
    constructor(address owner_, IPoolManager poolManager_, MarketCore marketCore_, uint256 jobGas_) BaseHook(poolManager_) Ownable(owner_) {
        if (jobGas_ == 0) revert InvalidConfig();
        marketCore = marketCore_;
        JOB_GAS = jobGas_;
    }

    /// @notice The Uniswap v4 callbacks this hook uses: before initialize, and before and after swap, both swap callbacks
    ///         returning deltas for fees.
    /// @return The hook permissions.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Sets the fee ledger, adapter and launch router, once.
    /// @dev Only the owner. Reverts if already configured or if any address is zero.
    /// @param feeLedger_ The fee ledger.
    /// @param adapter_ The Uniswap v4 adapter.
    /// @param launchRouter_ The launch router.
    function configure(FeeLedger feeLedger_, address adapter_, address launchRouter_) external onlyOwner {
        if (address(feeLedger) != address(0) || address(feeLedger_) == address(0) || adapter_ == address(0) || launchRouter_ == address(0))
        {
            revert InvalidConfig();
        }
        feeLedger = feeLedger_;
        adapter = adapter_;
        launchRouter = launchRouter_;
    }

    /// @notice Trusts or untrusts a router.
    /// @dev Only the owner. A trusted router's `msgSender()` is reported as the trader and credited for referrals, and its
    ///      trades revert with `GasLimitTooLow` when a job is waiting and too little gas is left to run it.
    /// @param router The router.
    /// @param trusted True to trust it.
    function setTrustedRouter(address router, bool trusted) external onlyOwner {
        trustedRouter[router] = trusted;
        emit TrustedRouterSet(router, trusted);
    }

    /// @notice Registers the official pool of `token`.
    /// @dev Only the adapter; any other caller gets `Unauthorized`. Reverts with `InvalidPool` unless `token` is not zero and
    ///      differs from `quote`, the pool pairs `token` with `quote`, uses this hook and has an LP fee of zero, and neither
    ///      `token` nor the pool is registered already. The key's tick spacing is not checked: the adapter is trusted to use
    ///      its own `tickSpacing`.
    /// @param token The market token.
    /// @param quote The quote. Zero means the chain's native coin.
    /// @param key The pool key.
    /// @return marketId The pool id, which is also the market id.
    function registerOfficialPool(address token, address quote, PoolKey calldata key) external returns (bytes32 marketId) {
        if (msg.sender != adapter) revert Unauthorized();
        address currency0 = Currency.unwrap(key.currency0);
        address currency1 = Currency.unwrap(key.currency1);
        if (
            token == address(0) || token == quote || address(key.hooks) != address(this) || key.fee != 0
                || !((currency0 == token && currency1 == quote) || (currency1 == token && currency0 == quote))
        ) revert InvalidPool();
        marketId = PoolId.unwrap(PoolIdLibrary.toId(key));
        if (_pools[marketId].token != address(0) || marketIdByToken[token] != bytes32(0)) revert InvalidPool();
        PoolData storage pool = _pools[marketId];
        pool.token = token;
        pool.quote = quote;
        pool.adapter = msg.sender;
        if (currency0 == token) pool.flags = FLAG_TOKEN_IS_0;
        marketIdByToken[token] = marketId;
        emit PoolRegistered(token, marketId, quote);
    }

    /// @notice Writes a registered pool's trading configuration at launch, and optionally allows one buy in the launch second.
    /// @dev Only a launch factory allowed in `MarketCore`; any other caller gets `Unauthorized`. Reverts with `InvalidPool`
    ///      when the pool is not registered for `token`, already has a launch time, or `launchedAt` is zero, which makes the
    ///      call once-only. The fees are stored as given; the factory is trusted to pass valid ones. `threshold` is capped at
    ///      2^128 - 1 and a zero value is stored as 1. With `armBlock0`, the launch router's next buy of `token` in this
    ///      transaction passes the Block 0 Shield.
    /// @param token The market token.
    /// @param marketId The pool id.
    /// @param module The market module, or zero for none.
    /// @param marketHook A custom `IMarketHook` called before every trade, or zero for none.
    /// @param protocolFeeBps Platform fee, in basis points of trade volume.
    /// @param projectFeeBps Creator fee, in basis points of trade volume.
    /// @param launchedAt Launch time, Unix seconds. Must not be zero.
    /// @param threshold Pending creator fees, in quote base units, at which the job pays the module.
    /// @param armBlock0 True to allow the launch router's buy in this transaction.
    function configurePool(
        address token,
        bytes32 marketId,
        address module,
        address marketHook,
        uint16 protocolFeeBps,
        uint16 projectFeeBps,
        uint40 launchedAt,
        uint256 threshold,
        bool armBlock0
    ) external {
        if (!marketCore.isRegistrar(msg.sender)) revert Unauthorized();
        PoolData storage pool = _pools[marketId];
        if (pool.token != token || pool.launchedAt != 0 || launchedAt == 0) revert InvalidPool();
        pool.protocolFeeBps = protocolFeeBps;
        pool.projectFeeBps = projectFeeBps;
        pool.launchedAt = launchedAt;
        if (marketHook != address(0)) {
            pool.flags |= FLAG_HAS_CUSTOM_HOOK;
            pool.marketHook = marketHook;
        }
        if (module != address(0)) pool.module = module;
        pool.threshold = _amount128(threshold);
        if (armBlock0) {
            assembly ("memory-safe") {
                tstore(LAUNCH_TX_SLOT, token)
            }
        }
    }

    /// @notice Marks `token`'s module busy when the module says it has automatic work waiting, so the next trade runs it.
    /// @dev Anyone may call. The fee ledger calls it after a flush, which pays the module outside the hook's own jobs, and
    ///      every poke starts with it. The flag is set only on the module's own word and `work` clears it again, so a call
    ///      that was not needed costs its gas and nothing else. When the module reports no work, the Social Handle wake time
    ///      is scheduled instead (see `_scheduleWake`); the module itself calls this after a Social Handle is verified. Does
    ///      nothing for an unknown token, a market with no module, a module already marked busy, or a module whose
    ///      `hasReadyWork` fails.
    /// @param token The market token.
    function wakeModule(address token) public {
        PoolData storage pool = _pools[marketIdByToken[token]];
        address mod = pool.module;
        if (mod == address(0) || (pool.flags & FLAG_MODULE_BUSY) != 0) return;
        try IModuleWork(mod).hasReadyWork() returns (bool ready) {
            if (ready) pool.flags |= FLAG_MODULE_BUSY;
            else _scheduleWake(pool, mod);
        } catch {}
    }

    // ---- Views ----

    /// @notice The registered token, quote and adapter of a pool. All zero for an unknown pool.
    /// @param marketId The pool id.
    /// @return The pool's registered identity.
    function poolConfig(bytes32 marketId) external view returns (PoolConfig memory) {
        PoolData storage pool = _pools[marketId];
        return PoolConfig(pool.token, pool.quote, pool.adapter);
    }

    /// @notice Whether `token`'s module has automatic work waiting.
    /// @param token The market token.
    /// @return True when the module is marked busy.
    function moduleBusy(address token) external view returns (bool) {
        return (_pools[marketIdByToken[token]].flags & FLAG_MODULE_BUSY) != 0;
    }

    /// @notice Where `token`'s creator fees go, as read by the fee ledger.
    /// @param token The market token.
    /// @return quote The market's quote. Zero means the chain's native coin.
    /// @return module The market module, or zero for none.
    function projectFeeDestination(address token) external view returns (address quote, address module) {
        PoolData storage pool = _pools[marketIdByToken[token]];
        return (pool.quote, pool.module);
    }

    // ---- Jobs and redemptions ----

    /// @notice Runs one automatic job for `token` outside a trade.
    /// @dev Anyone may call. It first marks the module busy if the module reports work waiting (see `wakeModule`). The job gets
    ///      all gas left minus `TRADE_GAS_RESERVE`. Reverts with `GasLimitTooLow` if work is waiting and less than
    ///      `JOB_GAS + TRADE_GAS_RESERVE` gas is left, so a caller cannot make the job fail for lack of gas and clear the
    ///      module's busy flag. Reverts with `UnknownPool` for a token with no pool. It opens its own pool manager unlock, so
    ///      it cannot be called while the pool manager is already unlocked, such as from inside a trade.
    /// @param token The market token.
    /// @return worked True when a job step made progress.
    function poke(address token) external returns (bool worked) {
        if (marketIdByToken[token] == bytes32(0)) revert UnknownPool();
        bytes memory result = poolManager.unlock(abi.encode(UNLOCK_POKE, abi.encode(token)));
        worked = abi.decode(result, (bool));
    }

    /// @notice Turns `amount` of the hook's fee claims in `quote` into tokens sent to `to`.
    /// @dev Only the fee ledger, while the pool manager is unlocked (inside a job).
    /// @param quote The quote. Zero means the chain's native coin.
    /// @param amount Amount, in quote base units.
    /// @param to Receiver.
    function redeem(address quote, uint256 amount, address to) external {
        if (msg.sender != address(feeLedger)) revert Unauthorized();
        _redeem(quote, amount, to);
    }

    /// @notice Same as `redeem`, for use while the pool manager is locked: opens its own unlock.
    /// @dev Only the fee ledger. Reverts while the pool manager is already unlocked.
    /// @param quote The quote. Zero means the chain's native coin.
    /// @param amount Amount, in quote base units.
    /// @param to Receiver.
    function redeemUnlocking(address quote, uint256 amount, address to) external {
        if (msg.sender != address(feeLedger)) revert Unauthorized();
        poolManager.unlock(abi.encode(UNLOCK_REDEEM, abi.encode(quote, amount, to)));
    }

    /// @notice Redeems several quotes to one receiver in a single unlock. Zero amounts are skipped.
    /// @dev Only the fee ledger. `amounts` must be at least as long as `quotes`. Reverts while the pool manager is already
    ///      unlocked.
    /// @param quotes The quotes. Zero means the chain's native coin.
    /// @param amounts Amount of each quote, in its base units.
    /// @param to Receiver.
    function redeemManyUnlocking(address[] calldata quotes, uint256[] calldata amounts, address to) external {
        if (msg.sender != address(feeLedger)) revert Unauthorized();
        poolManager.unlock(abi.encode(UNLOCK_REDEEM_MANY, abi.encode(quotes, amounts, to)));
    }

    /// @notice Pool manager callback for `poke` and the redeem functions.
    /// @dev Only the pool manager. For a poke, returns the ABI-encoded `worked` flag.
    /// @param data ABI-encoded action and its payload.
    /// @return The encoded result.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (uint8 action, bytes memory payload) = abi.decode(data, (uint8, bytes));
        if (action == UNLOCK_REDEEM) {
            (address quote, uint256 amount, address to) = abi.decode(payload, (address, uint256, address));
            _redeem(quote, amount, to);
            return "";
        }
        if (action == UNLOCK_REDEEM_MANY) {
            (address[] memory quotes, uint256[] memory amounts, address to) = abi.decode(payload, (address[], uint256[], address));
            for (uint256 i; i < quotes.length; ++i) {
                if (amounts[i] != 0) _redeem(quotes[i], amounts[i], to);
            }
            return "";
        }
        address token = abi.decode(payload, (address));
        bytes32 marketId = marketIdByToken[token];
        // The module may hold work the hook was never told about (fees flushed to it, or a job that failed part-way).
        wakeModule(token);
        uint256 gas_ = gasleft();
        // Refuse a low-gas poke while work waits: an out-of-gas job would skip its step or clear the module's busy flag.
        if (gas_ < JOB_GAS + TRADE_GAS_RESERVE && _jobWaiting(token, marketId)) revert GasLimitTooLow();
        return abi.encode(gas_ > TRADE_GAS_RESERVE && _runJobGuarded(token, marketId, gas_ - TRADE_GAS_RESERVE));
    }

    /// @notice Runs one automatic job: the first of two steps that makes progress, starting from a rotating step.
    /// @dev Only this hook, through a gas-capped try/catch call. Step 0 sends the market's creator fees to its module once
    ///      they reach the threshold; a payment that reverts is undone on its own and counts as no progress. Step 1 calls the
    ///      module's `work` while it is marked busy. The treasury and referrers are never paid inside a job; they claim from
    ///      the fee ledger. Whenever the module reports no work waiting, or its `work` reverts, `_scheduleWake` runs, so a
    ///      Social Handle claim deadline still wakes the module. After step 0 pays, the module is marked busy if it reports
    ///      work waiting or its `hasReadyWork` fails. When `work` reports no more work, the busy flag is cleared and
    ///      `_scheduleWake` runs. A reverting `work` clears the busy flag and emits `JobFailed`. The transient job flag is set
    ///      for the duration, which stops a nested job.
    /// @param token The market token.
    /// @param marketId The pool id.
    /// @return worked True when a step made progress.
    function runJob(address token, bytes32 marketId) external returns (bool worked) {
        if (msg.sender != address(this)) revert Unauthorized();
        _setJobRunning(true);
        // A job pays people while the pool manager is unlocked. A quote token that calls its receiver on transfer would let the
        // receiver open a debt there (a `take`) that reverts the whole trade when the unlock ends. The job must leave as many
        // open pool manager debts as it found; otherwise it reverts here, which undoes it and the debt, and the trade goes on.
        bytes32 openBefore = poolManager.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT);
        PoolData storage pool = _pools[marketId];
        uint8 flags = pool.flags;
        uint8 first = ((flags & STEP_MASK) >> STEP_SHIFT) & 1;
        pool.flags = (flags & ~STEP_MASK) | ((first ^ 1) << STEP_SHIFT);

        for (uint8 i; i < 2 && !worked; ++i) {
            uint8 step = first ^ i;
            if (step == 0) {
                address mod = pool.module;
                bool paid;
                // A failed payment is undone on its own, so the module's busy mark and the rest of the job are unaffected.
                if (mod != address(0)) {
                    try feeLedger.payModule(token, pool.quote, mod, pool.threshold) returns (bool ok) {
                        paid = ok;
                    } catch {}
                }
                if (paid) {
                    worked = true;
                    try IModuleWork(mod).hasReadyWork() returns (bool ready) {
                        if (ready) pool.flags |= FLAG_MODULE_BUSY;
                        else _scheduleWake(pool, mod);
                    } catch {
                        // Fees just arrived: if the module cannot say, let `work` run and decide.
                        pool.flags |= FLAG_MODULE_BUSY;
                    }
                }
            } else {
                if ((pool.flags & FLAG_MODULE_BUSY) != 0) {
                    address mod = pool.module;
                    try IModuleWork(mod).work() returns (bool more) {
                        if (!more) {
                            pool.flags &= ~FLAG_MODULE_BUSY;
                            _scheduleWake(pool, mod);
                        }
                    } catch {
                        pool.flags &= ~FLAG_MODULE_BUSY;
                        _scheduleWake(pool, mod);
                        emit JobFailed(token);
                    }
                    worked = true;
                }
            }
        }
        if (poolManager.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT) != openBefore) revert JobLeftDebt();
        _setJobRunning(false);
    }

    // ---- Uniswap v4 hook callbacks ----

    /// @dev Only the adapter may initialize a pool, and only a registered one, so no pool with this hook exists outside the
    ///      registry. Reverts with `Unauthorized` otherwise.
    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal view override returns (bytes4) {
        PoolData storage pool = _pools[PoolId.unwrap(PoolIdLibrary.toId(key))];
        if (pool.token == address(0) || sender != pool.adapter) revert Unauthorized();
        return this.beforeInitialize.selector;
    }

    /// @dev Applies the Block 0 Shield, runs the custom market hook, and takes the fee when the quote is the swap's specified
    ///      currency.
    ///
    ///      Fees are always in the quote, on the trade's quote volume (everything a buyer pays, or the pool's quote output
    ///      of a sell), and round up. The quote is the specified currency of an exact-input buy and of an exact-output sell;
    ///      there the fee is taken here, through the specified delta. It is the unspecified currency of an exact-input sell
    ///      and of an exact-output buy; there `_afterSwap` takes it, through the unspecified delta.
    ///      - Exact-input buy of `A` quote: fee `f = ceil(A * bps / 10,000)`; the pool swaps `A - f`.
    ///      - Exact-output sell for `N` quote: the pool pays out `N + f`, with `f` chosen so that it is `bps` of `N + f`; the
    ///        seller receives `N`.
    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        bytes32 marketId = PoolId.unwrap(PoolIdLibrary.toId(key));
        PoolData storage pool = _pools[marketId];
        address token = pool.token;
        uint40 launchedAt = pool.launchedAt;
        // A pool that is registered but not yet configured has no launch time and cannot trade.
        if (token == address(0) || launchedAt == 0 || params.amountSpecified == 0) revert UnknownPool();

        uint8 flags = pool.flags;
        bool exactInput = params.amountSpecified < 0;
        bool isBuy = params.zeroForOne != ((flags & FLAG_TOKEN_IS_0) != 0);
        uint256 specified = exactInput ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);

        // 1. Block 0 Shield, always on: no buys in the launch second (by block timestamp, so it can span several blocks on fast
        //    chains), except one buy by the launch router in the launch transaction, allowed by the transient slot it clears.
        //    Sells are not restricted.
        if (isBuy && block.timestamp == launchedAt) {
            address armed;
            assembly ("memory-safe") {
                armed := tload(LAUNCH_TX_SLOT)
            }
            if (armed == token && sender == launchRouter) {
                assembly ("memory-safe") {
                    tstore(LAUNCH_TX_SLOT, 0)
                }
            } else {
                revert Block0Closed(uint64(launchedAt) + 1);
            }
        }

        // 2. The custom market hook, if any, on every trade. It is given the trade's input amount, so an exact-output swap is
        //    refused on such a market.
        if ((flags & FLAG_HAS_CUSTOM_HOOK) != 0) {
            if (!exactInput) revert ExactInputOnly();
            IMarketHook(pool.marketHook).beforeTrade(sender, token, isBuy, specified, hookData);
        }

        // 3. The fee, when the quote is the specified currency. The hook mints itself an ERC-6909 claim for the fee and
        //    returns it as a positive specified delta: an exact-input buy then swaps that much less, and an exact-output sell
        //    makes the pool pay out that much more, which the hook keeps.
        BeforeSwapDelta delta = BeforeSwapDeltaLibrary.ZERO_DELTA;
        if (isBuy == exactInput) {
            uint256 bps = uint256(pool.protocolFeeBps) + pool.projectFeeBps;
            uint256 fee = exactInput ? _feeWithin(specified, bps) : _feeOnTop(specified, bps);
            if (fee != 0) {
                poolManager.mint(address(this), Currency.wrap(pool.quote).toId(), fee);
                delta = toBeforeSwapDelta(_toInt128(fee), 0);
            }
        }
        return (this.beforeSwap.selector, delta, 0);
    }

    /// @dev Checks the fill, takes the fee when the quote is the swap's unspecified currency, records both fees and the
    ///      referral in the fee ledger, emits `Buy` or `Sell`, marks the module busy once the pool's `wakeAt` time has come, and
    ///      runs a job if one is waiting, the trade is large enough to carry it (see `JOB_TRADE_DIVISOR`), no job is running
    ///      already and at least `JOB_GAS + TRADE_GAS_RESERVE` gas is left. Without enough gas, a trusted router's trade reverts
    ///      with `GasLimitTooLow`; any other trade skips the job.
    ///      - Exact-input sell paying out `G` quote: fee `f = ceil(G * bps / 10,000)`; the seller receives `G - f`.
    ///      - Exact-output buy that costs the pool `X` quote: the buyer pays `X + f`, with `f` chosen so that it is `bps` of
    ///        `X + f`.
    function _afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata hookData)
        internal
        override
        returns (bytes4, int128)
    {
        Trade memory trade = _readSwap(key, params, delta);
        PoolData storage pool = _pools[trade.marketId];
        int128 afterDelta;
        if (trade.isBuy != trade.exactInput) {
            // The quote is the unspecified currency: mint the hook a claim for the fee and return it as a positive unspecified
            // delta, which shrinks a seller's output and adds to a buyer's input.
            uint256 totalFee = trade.platformFee + trade.projectFee;
            if (totalFee != 0) {
                poolManager.mint(address(this), Currency.wrap(trade.quote).toId(), totalFee);
                afterDelta = _toInt128(totalFee);
            }
        }

        (trade.trader, trade.referrer) = _readTrader(hookData, sender, trade.marketId, params);
        uint256 threshold = pool.threshold;
        bool ledgerWaiting =
            feeLedger.record(trade.token, trade.quote, trade.trader, trade.referrer, trade.platformFee, trade.projectFee, threshold);

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(PoolId.wrap(trade.marketId));
        address reported = trade.trader != address(0) ? trade.trader : sender;
        if (trade.isBuy) {
            emit Buy(
                trade.token,
                reported,
                trade.referrer,
                trade.marketId,
                trade.volume,
                trade.output,
                trade.platformFee,
                trade.projectFee,
                sqrtPriceX96
            );
        } else {
            emit Sell(
                trade.token,
                reported,
                trade.referrer,
                trade.marketId,
                trade.input,
                trade.volume,
                trade.platformFee,
                trade.projectFee,
                sqrtPriceX96
            );
        }

        // A Social Handle claim window that closed since the module last ran: the held escrow now goes to holders.
        uint40 wake = pool.wakeAt;
        if (wake != 0 && block.timestamp >= wake) {
            pool.wakeAt = 0;
            pool.flags |= FLAG_MODULE_BUSY;
        }
        bool waiting = ledgerWaiting || (pool.flags & FLAG_MODULE_BUSY) != 0;
        // A small trade does not carry the market's fee work; a larger trade or a `poke` runs it.
        if (waiting && trade.volume >= threshold / JOB_TRADE_DIVISOR && !_jobRunning()) {
            if (gasleft() >= JOB_GAS + TRADE_GAS_RESERVE) {
                _runJobGuarded(trade.token, trade.marketId, JOB_GAS);
            } else if (trustedRouter[sender]) {
                revert GasLimitTooLow();
            }
        }
        return (this.afterSwap.selector, afterDelta);
    }

    /// @dev Reads a swap from the pool's delta, which excludes the hook's fee deltas, works out the quote volume and both fees
    ///      for its shape, and refuses a fill that does not match what the fee was charged on.
    ///      `volume` is the gross quote amount: everything the buyer pays on a buy, or the pool's quote output of a sell
    ///      before the fee. The total fee rounds up; the platform fee is its pro-rata share rounded down and the creator fee
    ///      is the rest, so the two always add up to the amount taken.
    function _readSwap(PoolKey calldata key, SwapParams calldata params, BalanceDelta delta) private view returns (Trade memory trade) {
        trade.marketId = PoolId.unwrap(PoolIdLibrary.toId(key));
        PoolData storage pool = _pools[trade.marketId];
        trade.token = pool.token;
        trade.quote = pool.quote;
        trade.isBuy = params.zeroForOne != ((pool.flags & FLAG_TOKEN_IS_0) != 0);
        trade.exactInput = params.amountSpecified < 0;
        trade.input = uint256(uint128(-(params.zeroForOne ? delta.amount0() : delta.amount1())));
        trade.output = uint256(uint128(params.zeroForOne ? delta.amount1() : delta.amount0()));
        uint256 specified = trade.exactInput ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        uint256 protocolBps = pool.protocolFeeBps;
        uint256 bps = protocolBps + pool.projectFeeBps;

        uint256 totalFee;
        if (trade.isBuy) {
            if (trade.exactInput) {
                // The fee was taken from the full input in `_beforeSwap`, so the pool must have swapped all of the rest.
                trade.volume = specified;
                totalFee = _feeWithin(specified, bps);
                if (trade.input != specified - totalFee) revert PartialFill();
            } else {
                // The buyer asked for an exact amount of tokens; the fee is added on top of what the pool took.
                if (trade.output != specified) revert PartialFill();
                totalFee = _feeOnTop(trade.input, bps);
                trade.volume = trade.input + totalFee;
            }
        } else if (trade.exactInput) {
            // A sell that swaps nothing would only move the price through empty ticks, which on a never-bought market sends it to
            // the edge of the range for free. The same goes for a sell that runs out of liquidity part way: the rest of it would
            // push the price on for nothing, so it is refused. A part fill that stops at the seller's own price limit, with
            // liquidity still there, stays allowed.
            if (trade.input == 0 || (trade.input != specified && poolManager.getLiquidity(PoolId.wrap(trade.marketId)) == 0)) {
                revert PartialFill();
            }
            trade.volume = trade.output;
            totalFee = _feeWithin(trade.output, bps);
        } else {
            // The seller asked for an exact amount of quote; `_beforeSwap` made the pool pay that plus the fee.
            totalFee = _feeOnTop(specified, bps);
            trade.volume = specified + totalFee;
            if (trade.output != trade.volume) revert PartialFill();
        }
        if (totalFee != 0) {
            trade.platformFee = totalFee * protocolBps / bps;
            trade.projectFee = totalFee - trade.platformFee;
        }
    }

    /// @dev The fee contained in a gross quote amount: `bps` of `gross`, rounded up.
    function _feeWithin(uint256 gross, uint256 bps) private pure returns (uint256) {
        return (gross * bps + Types.BPS - 1) / Types.BPS;
    }

    /// @dev The fee to add to a net quote amount so that the fee is `bps` of the total, rounded up. `bps` is always below
    ///      10,000: the platform and creator fees together are a few percent.
    function _feeOnTop(uint256 net, uint256 bps) private pure returns (uint256) {
        uint256 rest = Types.BPS - bps;
        return (net * Types.BPS + rest - 1) / rest - net;
    }

    /// @dev Casts a quote amount to the int128 a hook delta carries. Reverts with `PartialFill` on an amount no pool can hold.
    function _toInt128(uint256 amount) private pure returns (int128) {
        if (amount > uint128(type(int128).max)) revert PartialFill();
        return int128(uint128(amount));
    }

    /// @dev Stores a quote amount in 128 bits: capped at 2^128 - 1, and never zero.
    function _amount128(uint256 amount) private pure returns (uint128) {
        if (amount == 0) return 1;
        return amount > type(uint128).max ? type(uint128).max : uint128(amount);
    }

    /// @dev Runs `runJob` with at most `jobGas`, so a failing job never reverts the trade. Both steps catch their own failures,
    ///      so `runJob` reverts only when it runs out of gas or leaves a pool manager debt open (`JobLeftDebt`). A revert also
    ///      undoes the step rotation written inside `runJob`, so the step is advanced here; otherwise a step that always
    ///      reverts would be retried first forever. The module's busy mark is cleared too, so a module whose work keeps failing
    ///      is retried when its next fees arrive, not on every trade.
    function _runJobGuarded(address token, bytes32 marketId, uint256 jobGas) private returns (bool worked) {
        try this.runJob{gas: jobGas}(token, marketId) returns (bool didWork) {
            worked = didWork;
        } catch {
            _setJobRunning(false);
            PoolData storage pool = _pools[marketId];
            uint8 flags = pool.flags;
            uint8 nextStep = (((flags & STEP_MASK) >> STEP_SHIFT) & 1) ^ 1;
            pool.flags = (flags & ~STEP_MASK & ~FLAG_MODULE_BUSY) | (nextStep << STEP_SHIFT);
            emit JobFailed(token);
        }
    }

    /// @dev True when the module is busy or the fee ledger holds creator fees at the market's threshold. False for a pool
    ///      that is not configured yet.
    function _jobWaiting(address token, bytes32 marketId) private view returns (bool) {
        PoolData storage pool = _pools[marketId];
        if (pool.threshold == 0) return false;
        return (pool.flags & FLAG_MODULE_BUSY) != 0 || feeLedger.hasWork(token, pool.quote, pool.threshold);
    }

    /// @dev Called whenever the module has no work waiting or its work failed. While a Social Handle is unclaimed, its share is
    ///      held as escrow, and once the claim window closes the escrow goes to holders. No fee arrives at that moment to wake
    ///      the module, so the deadline is read from the module's `social()` view and the first trade after it marks the module
    ///      busy. A module without that view, or with no claim window still open, schedules nothing.
    function _scheduleWake(PoolData storage pool, address mod) private {
        (bool ok, bytes memory data) = mod.staticcall{gas: WAKE_READ_GAS}(abi.encodeWithSignature("social()"));
        if (!ok || data.length < 160) return;
        // Read as plain words, so an odd reply cannot make the decode revert.
        (bytes32 identityHash, uint256 deadline,, uint256 payoutAccount,) = abi.decode(data, (bytes32, uint256, uint256, uint256, uint256));
        if (identityHash != bytes32(0) && payoutAccount == 0 && block.timestamp <= deadline && deadline < type(uint40).max) {
            pool.wakeAt = uint40(deadline + 1);
        }
    }

    /// @dev Burns the hook's ERC-6909 claim and takes the underlying from the pool manager to `to`. Needs an open unlock.
    function _redeem(address quote, uint256 amount, address to) private {
        Currency currency = Currency.wrap(quote);
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, to, amount);
    }

    /// @dev Works out the trader and referrer of a swap. A valid signed referral sets both and uses up the trader's nonce. An
    ///      invalid one names nobody. Hook data of exactly 64 bytes that starts with `REFERRAL_TAG` may name a referrer. In
    ///      every case but a valid signed referral, a trusted router's `msgSender()` names the trader; a failing call names
    ///      nobody. A referrer is kept only when the trader is known.
    function _readTrader(bytes calldata hookData, address sender, bytes32 poolId, SwapParams calldata params)
        private
        returns (address trader, address referrer)
    {
        if (hookData.length >= 32 && bytes32(hookData[:32]) == SIGNED_REFERRAL_TAG) {
            bool signed;
            (signed, trader, referrer) = _readSignedTrader(hookData, sender, poolId, params);
            if (signed) return (trader, referrer);
            (trader, referrer) = (address(0), address(0));
        } else if (hookData.length == 64 && bytes32(hookData[:32]) == REFERRAL_TAG) {
            uint256 raw = uint256(bytes32(hookData[32:64]));
            // Accept only a cleanly encoded address.
            if (raw >> 160 == 0) referrer = address(uint160(raw));
        }
        if (trustedRouter[sender]) {
            try IMsgSender(sender).msgSender() returns (address wallet) {
                trader = wallet;
            } catch {}
        }
        if (trader == address(0)) referrer = address(0);
    }

    /// @dev Checks a signed referral: a non-zero trader, a deadline not passed, the trader's current nonce, and a signature by
    ///      the trader (an EOA or an ERC-1271 wallet) over this router, pool, direction and amount. Returns `signed == false`
    ///      instead of reverting, so a bad signature never blocks a trade. Malformed hook data reverts in decoding.
    function _readSignedTrader(bytes calldata hookData, address sender, bytes32 poolId, SwapParams calldata params)
        private
        returns (bool signed, address, address)
    {
        SignedTrade memory trade;
        (, trade.trader, trade.referrer, trade.nonce, trade.deadline, trade.signature) =
            abi.decode(hookData, (bytes32, address, address, uint256, uint256, bytes));
        if (trade.trader == address(0) || trade.deadline < block.timestamp || trade.nonce != referralNonce[trade.trader]) {
            return (false, address(0), address(0));
        }
        bytes32 digest = referralDigest(
            trade.trader, trade.referrer, sender, poolId, params.zeroForOne, params.amountSpecified, trade.nonce, trade.deadline
        );
        if (!SignatureChecker.isValidSignatureNow(trade.trader, digest, trade.signature)) return (false, address(0), address(0));
        referralNonce[trade.trader] = trade.nonce + 1;
        return (true, trade.trader, trade.referrer);
    }

    /// @notice The EIP-712 digest a trader signs to attach a referral to one swap.
    /// @dev Domain: name "MAXXING Referral Trade", version "1", this chain and this hook.
    /// @param trader The trader who signs.
    /// @param referrer The referrer to credit.
    /// @param router The address that will call the pool manager's `swap` (the swap sender).
    /// @param poolId The pool id.
    /// @param zeroForOne The swap direction.
    /// @param amountSpecified The swap's `amountSpecified`: negative for an exact input, positive for an exact output.
    /// @param nonce The trader's current `referralNonce`.
    /// @param deadline Last Unix time, in seconds, at which the signature is accepted.
    /// @return The digest to sign.
    function referralDigest(
        address trader,
        address referrer,
        address router,
        bytes32 poolId,
        bool zeroForOne,
        int256 amountSpecified,
        uint256 nonce,
        uint256 deadline
    ) public view returns (bytes32) {
        // Every field is static, so the three parts concatenate to the same bytes as one `abi.encode` of all fields.
        bytes memory head = abi.encode(REFERRAL_TRADE_TYPEHASH, trader, referrer, router);
        bytes memory swapPart = abi.encode(poolId, zeroForOne, amountSpecified);
        bytes32 structHash = keccak256(bytes.concat(head, swapPart, abi.encode(nonce, deadline)));
        return keccak256(abi.encodePacked("\x19\x01", _referralDomain(), structHash));
    }

    /// @dev The EIP-712 domain separator of signed referrals, computed on each call so that it follows the chain id.
    function _referralDomain() private view returns (bytes32) {
        return
            keccak256(abi.encode(EIP712_DOMAIN_TYPEHASH, keccak256("MAXXING Referral Trade"), keccak256("1"), block.chainid, address(this)));
    }

    /// @dev Reads the transient job flag at `JOB_RUNNING_SLOT`.
    function _jobRunning() private view returns (bool running) {
        assembly ("memory-safe") {
            running := tload(JOB_RUNNING_SLOT)
        }
    }

    /// @dev Writes the transient job flag at `JOB_RUNNING_SLOT`.
    function _setJobRunning(bool running) private {
        assembly ("memory-safe") {
            tstore(JOB_RUNNING_SLOT, running)
        }
    }
}
