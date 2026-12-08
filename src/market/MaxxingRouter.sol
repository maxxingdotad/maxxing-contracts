// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LaunchFactory} from "../core/LaunchFactory.sol";
import {MarketCore} from "../core/MarketCore.sol";
import {ReferralRegistry} from "../fees/ReferralRegistry.sol";
import {Types} from "../libraries/Types.sol";
import {CreatorLock} from "./CreatorLock.sol";
import {UniswapV4Adapter} from "./UniswapV4Adapter.sol";

/// @title MaxxingRouter
/// @notice Entry point for launching and trading MAXXING markets: single-chain and Omnichain launches with an optional first
///         buy (locked in CreatorLock if the creator chooses), exact-input buys and sells (optionally with an EIP-2612 permit),
///         and EIP-712 signed orders that a relayer submits and pays for (Relay Cash).
/// @dev Swaps run through the Uniswap v4 pool manager in `unlockCallback`. During each swap the router exposes the trader
///      (`msgSender`) and the wallet receiving or selling the tokens (`holder`) in transient storage, which the hook and a
///      custom market hook read. A buy spends its whole input or reverts, and a sell sells its whole input or reverts. Tokens sent
///      to the router outside a trade cannot be recovered.
contract MaxxingRouter is IUnlockCallback, EIP712, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice Protocol release number, for indexers and SDKs.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice EIP-712 type hash of a signed single-chain launch order. `configHash` is `keccak256(abi.encode(tokenConfig, config))`.
    bytes32 public constant LAUNCH_ORDER_TYPEHASH = keccak256(
        "LaunchOrder(address creator,bytes32 configHash,uint256 amountIn,uint256 minTokensOut,uint256 deadline,uint256 nonce,address referrer)"
    );
    /// @notice EIP-712 type hash of a signed Omnichain launch order. `peersHash` is `keccak256(abi.encode(peerEids, peers))`.
    bytes32 public constant PVE_LAUNCH_ORDER_TYPEHASH = keccak256(
        "PveLaunchOrder(address creator,bytes32 configHash,bytes32 peersHash,uint256 pveDeadline,uint256 amountIn,uint256 minTokensOut,uint256 deadline,uint256 nonce,address referrer)"
    );
    /// @notice EIP-712 type hash of a signed buy order.
    bytes32 public constant BUY_ORDER_TYPEHASH = keccak256(
        "BuyOrder(address trader,address token,uint256 amountIn,uint256 minTokensOut,uint256 deadline,uint256 nonce,address referrer)"
    );
    /// @dev Transient storage slot of `msgSender`: `keccak256("maxxing.router.trader")`.
    bytes32 private constant TRADER_SLOT = 0x0c07e115b7454eef7deb9b52ad5f7322b468ce35322be01a0a86564b884f7706;
    /// @dev Transient storage slot of `holder`: `keccak256("maxxing.router.holder")`.
    bytes32 private constant HOLDER_SLOT = 0xdd1aa409ad7219eceba108cac1797e03bbc9f0e52895f97ea0bcf4cddc9e6724;

    /// @notice A launch order signed by the creator and submitted by a relayer. Used for single-chain and Omnichain launches.
    struct LaunchOrder {
        /// @notice The creator who signed the order and receives the first buy.
        address creator;
        /// @notice Quote for the first buy, in the market's quote token. Zero for no buy.
        uint256 amountIn;
        /// @notice Least tokens the first buy must return. Zero exactly when `amountIn` is zero.
        uint256 minTokensOut;
        /// @notice Unix time, in seconds, after which the order is no longer accepted.
        uint256 deadline;
        /// @notice Must equal the creator's current `nonces` value.
        uint256 nonce;
        /// @notice Referrer to bind to the creator, or zero.
        address referrer;
    }

    /// @notice A buy order signed by the trader and submitted by a relayer.
    struct BuyOrder {
        /// @notice The trader who signed the order and receives the tokens.
        address trader;
        /// @notice The market's token.
        address token;
        /// @notice Quote to spend, in the market's quote token.
        uint256 amountIn;
        /// @notice Least tokens the buy must return.
        uint256 minTokensOut;
        /// @notice Unix time, in seconds, after which the order is no longer accepted.
        uint256 deadline;
        /// @notice Must equal the trader's current `nonces` value.
        uint256 nonce;
        /// @notice Referrer to bind to the trader, or zero.
        address referrer;
    }

    /// @dev One buy's parameters, shared by every buy path. `payer` pays the quote (always the caller), `recipient` receives the
    ///      tokens and is reported as `holder`, `trader` is reported as `msgSender` and bound to the referrer, and `exactOut` is
    ///      zero for an exact-input buy of `amountIn`, or the exact token amount to buy for at most `amountIn`.
    struct BuyReq {
        address payer;
        address recipient;
        address token;
        uint256 amountIn;
        uint256 minTokensOut;
        address referrer;
        address trader;
        uint256 exactOut;
    }

    /// @notice The launch factory.
    LaunchFactory public immutable factory;
    /// @notice The market registry.
    MarketCore public immutable marketCore;
    /// @notice The Uniswap v4 pool manager.
    IPoolManager public immutable poolManager;
    /// @notice The referral registry the router binds referrers in.
    ReferralRegistry public immutable referrals;
    /// @notice The CreatorLock used for locked launch buys. Zero disables locked launch buys.
    CreatorLock public immutable creatorLock;
    /// @notice Adapter whose pool keys the router builds locally, without a call, or zero for none. For a market on any other
    ///         adapter the router calls that adapter's `poolKey`.
    address public immutable defaultAdapter;
    /// @notice Hook of `defaultAdapter`'s pools. Zero when there is no default adapter.
    address public immutable defaultHook;
    /// @notice Tick spacing of `defaultAdapter`'s pools. Zero when there is no default adapter.
    int24 public immutable defaultTickSpacing;

    /// @notice Next valid signed-order nonce for each account. Each accepted order raises it by 1; `cancelOrders` raises it
    ///         further.
    mapping(address account => uint256 nonce) public nonces;

    /// @notice A market was launched through the router, with or without a first buy.
    /// @param token The new market's token.
    /// @param creator The market's creator.
    /// @param quoteSpent Quote spent on the first buy, in the market's quote token. Zero with no buy.
    /// @param tokensOut Tokens bought. Zero with no buy.
    event LaunchAndBuy(address indexed token, address indexed creator, uint256 quoteSpent, uint256 tokensOut);
    /// @notice An account canceled every signed order with a nonce below `nextNonce`.
    /// @param account The account whose orders were canceled.
    /// @param nextNonce The account's new next nonce.
    event OrdersCancelled(address indexed account, uint256 nextNonce);

    /// @notice Thrown when a call or signed order is past its deadline.
    error Expired();
    /// @notice Thrown when `msg.value` does not match the quote: it must equal the amount for a native quote, and be zero otherwise.
    error InvalidValue();
    /// @notice Thrown on a zero or out-of-range amount or recipient, or an inconsistent launch buy setting.
    error InvalidAmount();
    /// @notice Thrown when the token has no registered market.
    error UnknownMarket();
    /// @notice Thrown when a trade returns less than the caller's minimum, or a buy returns zero tokens.
    /// @param actual Output of the trade, in the output asset's base units.
    /// @param minimum The minimum the caller asked for.
    error MinimumOutput(uint256 actual, uint256 minimum);
    /// @notice Thrown when the swap did not consume the full input, for example because a price limit was reached.
    error PartialFill();
    /// @notice Thrown when pool manager settlement or swap deltas do not match the expected amounts.
    error BadAccounting();
    /// @notice Thrown on a wrong nonce, an invalid signature, a zero signer, inconsistent order amounts, or a `cancelOrders` nonce
    ///         that is not above the current one.
    error InvalidOrder();
    /// @notice Thrown when `unlockCallback` or `receive` is not called by the pool manager.
    error Unauthorized();
    /// @notice Thrown when returning unspent native coin to the buyer of an exact-output buy fails.
    error NativeTransferFailed();
    /// @notice Thrown when the router receives less quote than requested, as with fee-on-transfer tokens.
    error TaxedQuote();

    /// @notice Creates the router and, when a default adapter is given, reads its hook and tick spacing once.
    /// @param factory_ The launch factory.
    /// @param marketCore_ The market registry.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param referrals_ The referral registry.
    /// @param creatorLock_ The CreatorLock, or zero to disable locked launch buys.
    /// @param defaultAdapter_ The adapter whose pool keys are built locally, or zero for none.
    constructor(
        LaunchFactory factory_,
        MarketCore marketCore_,
        IPoolManager poolManager_,
        ReferralRegistry referrals_,
        CreatorLock creatorLock_,
        UniswapV4Adapter defaultAdapter_
    ) EIP712("MAXXING Router", "1") {
        factory = factory_;
        marketCore = marketCore_;
        poolManager = poolManager_;
        referrals = referrals_;
        creatorLock = creatorLock_;
        defaultAdapter = address(defaultAdapter_);
        if (address(defaultAdapter_) != address(0)) {
            defaultHook = defaultAdapter_.hook();
            defaultTickSpacing = defaultAdapter_.tickSpacing();
        }
    }

    /// @notice The trader of the swap in progress, read by the hook for fee attribution and referrals.
    /// @dev Set in transient storage just before the pool manager is unlocked and cleared right after.
    /// @return trader The trader, or zero outside a router swap.
    function msgSender() public view returns (address trader) {
        assembly ("memory-safe") {
            trader := tload(TRADER_SLOT)
        }
    }

    /// @notice The wallet receiving bought tokens, or selling tokens, in the swap in progress.
    /// @dev For a locked launch buy this is the creator's lock box. Cleared right after the swap. A custom market hook may read it.
    /// @return wallet The wallet, or zero outside a router swap.
    function holder() public view returns (address wallet) {
        assembly ("memory-safe") {
            wallet := tload(HOLDER_SLOT)
        }
    }

    // ---- Single-chain launch with an optional first buy ----

    /// @notice Launches a single-chain market with the caller as creator, and optionally buys in the same transaction.
    /// @dev The first buy is the only buy allowed in the launch second (Block 0 Shield). With `config.lockDuration` set, the
    ///      bought tokens go to the creator's CreatorLock box; otherwise to the caller. With `amountIn` zero, `minTokensOut`,
    ///      `msg.value`, `config.lockDuration` and `config.vestDuration` must all be zero, and `referrer` is still bound to the
    ///      creator. Reverts with `InvalidAmount` when that rule is broken, when a vest duration is given without a lock
    ///      duration, or when a lock is requested and `creatorLock` is zero.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param amountIn Quote for the first buy, in the market's quote token. Zero for no buy. Sent as `msg.value` for a
    ///        native quote, or pulled from the caller for an ERC-20 quote.
    /// @param minTokensOut Least tokens the first buy must return.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the creator, or zero.
    /// @return token The new token.
    /// @return quoteSpent Quote spent on the first buy.
    /// @return tokensOut Tokens bought.
    function launchAndBuy(
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        uint256 amountIn,
        uint256 minTokensOut,
        uint256 deadline,
        address referrer
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        return _launchAndBuy(msg.sender, tokenConfig, config, amountIn, minTokensOut, referrer);
    }

    /// @notice Launches a single-chain market from a creator-signed order, and optionally buys for the creator. Anyone may
    ///         submit the order; the caller pays the first buy's quote.
    /// @dev Same buy rules as `launchAndBuy`. Checks the deadline, uses the creator's nonce, and verifies the EIP-712 signature
    ///      (EOA or ERC-1271); reverts with `Expired` or `InvalidOrder` otherwise. `order.amountIn` and `order.minTokensOut` must
    ///      both be zero or both be non-zero. Tokens go to the creator, or to the creator's lock box with a lock duration.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param order The creator's signed order.
    /// @param signature The creator's signature over `launchOrderDigest`.
    /// @return token The new token.
    /// @return quoteSpent Quote spent on the first buy.
    /// @return tokensOut Tokens bought.
    function launchAndBuyFor(
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        LaunchOrder calldata order,
        bytes calldata signature
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > order.deadline) revert Expired();
        if ((order.amountIn == 0) != (order.minTokensOut == 0)) revert InvalidOrder();
        _useNonce(order.creator, order.nonce);
        if (!SignatureChecker.isValidSignatureNow(order.creator, launchOrderDigest(tokenConfig, config, order), signature)) {
            revert InvalidOrder();
        }
        return _launchAndBuy(order.creator, tokenConfig, config, order.amountIn, order.minTokensOut, order.referrer);
    }

    // ---- Omnichain (PvE) launch with an optional first buy ----

    /// @notice Launches one chain's market of an Omnichain token with the caller as creator, and optionally buys in the same
    ///         transaction.
    /// @dev Same buy rules as `launchAndBuy`. The factory also checks `pveSignature` from its `pveSigner`.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param peerEids LayerZero endpoint ids of the token's peers on other chains.
    /// @param peers Peer token addresses, as bytes32, in the same order as `peerEids`.
    /// @param pveDeadline Unix time, in seconds, after which `pveSignature` is no longer accepted.
    /// @param pveSignature The factory's `pveSigner` signature over `LaunchFactory.pveDigest`.
    /// @param amountIn Quote for the first buy, in the market's quote token. Zero for no buy. Sent as `msg.value` for a
    ///        native quote, or pulled from the caller for an ERC-20 quote.
    /// @param minTokensOut Least tokens the first buy must return.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the creator, or zero.
    /// @return token The new token.
    /// @return quoteSpent Quote spent on the first buy.
    /// @return tokensOut Tokens bought.
    function launchPveAndBuy(
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 pveDeadline,
        bytes calldata pveSignature,
        uint256 amountIn,
        uint256 minTokensOut,
        uint256 deadline,
        address referrer
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        return
            _launchPveAndBuy(msg.sender, tokenConfig, config, peerEids, peers, pveDeadline, pveSignature, amountIn, minTokensOut, referrer);
    }

    /// @notice Launches one chain's market of an Omnichain token from a creator-signed order, and optionally buys for the
    ///         creator. Anyone may submit the order; the caller pays the first buy's quote.
    /// @dev Same order rules as `launchAndBuyFor`, with the order also binding the peer list and `pveDeadline`.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param peerEids LayerZero endpoint ids of the token's peers on other chains.
    /// @param peers Peer token addresses, as bytes32, in the same order as `peerEids`.
    /// @param pveDeadline Unix time, in seconds, after which `pveSignature` is no longer accepted.
    /// @param pveSignature The factory's `pveSigner` signature over `LaunchFactory.pveDigest`.
    /// @param order The creator's signed order.
    /// @param orderSignature The creator's signature over `pveLaunchOrderDigest`.
    /// @return token The new token.
    /// @return quoteSpent Quote spent on the first buy.
    /// @return tokensOut Tokens bought.
    function launchPveAndBuyFor(
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 pveDeadline,
        bytes calldata pveSignature,
        LaunchOrder calldata order,
        bytes calldata orderSignature
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > order.deadline) revert Expired();
        if ((order.amountIn == 0) != (order.minTokensOut == 0)) revert InvalidOrder();
        _useNonce(order.creator, order.nonce);
        bytes32 digest = pveLaunchOrderDigest(tokenConfig, config, peerEids, peers, pveDeadline, order);
        if (!SignatureChecker.isValidSignatureNow(order.creator, digest, orderSignature)) revert InvalidOrder();
        return _launchPveAndBuy(
            order.creator,
            tokenConfig,
            config,
            peerEids,
            peers,
            pveDeadline,
            pveSignature,
            order.amountIn,
            order.minTokensOut,
            order.referrer
        );
    }

    // ---- Buys: direct, with permit, and signed orders ----

    /// @notice Buys market tokens with an exact quote amount.
    /// @dev The whole of `amountIn` is spent, or the call reverts with `PartialFill`. Reverts with `UnknownMarket` for a token
    ///      without a market, `InvalidAmount` for a zero `amountIn` or `recipient`, `InvalidValue` when `msg.value` does not
    ///      match the quote, `TaxedQuote` for a quote that delivers less than it transfers, and `MinimumOutput` below
    ///      `minTokensOut` or on zero tokens.
    /// @param token The market's token.
    /// @param amountIn Quote to spend, in the market's quote token. Sent as `msg.value` for a native quote, or pulled from the
    ///        caller for an ERC-20 quote.
    /// @param minTokensOut Least tokens to receive.
    /// @param recipient Receiver of the tokens. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the caller, or zero.
    /// @return quoteSpent Quote actually spent.
    /// @return tokensOut Tokens received.
    function buyExactInput(address token, uint256 amountIn, uint256 minTokensOut, address recipient, uint256 deadline, address referrer)
        external
        payable
        nonReentrant
        returns (uint256 quoteSpent, uint256 tokensOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0)) revert InvalidAmount();
        return _buy(BuyReq(msg.sender, recipient, token, amountIn, minTokensOut, referrer, msg.sender, 0));
    }

    /// @notice Buys an exact amount of market tokens, spending at most `maxQuoteIn`.
    /// @dev The caller provides `maxQuoteIn` (as `msg.value` for a native quote, or pulled for an ERC-20 quote) and what is not
    ///      spent is returned to the caller in the same call. Not available on a market with a custom market hook (the hook
    ///      reverts with `ExactInputOnly`). The same errors as `buyExactInput` apply; `MinimumOutput` is thrown when fewer than
    ///      `tokensOut` arrive.
    /// @param token The market's token.
    /// @param tokensOut Tokens to buy, in token base units. Must not be zero.
    /// @param maxQuoteIn Most quote to spend, fees included, in the market's quote token.
    /// @param recipient Receiver of the tokens. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the caller, or zero.
    /// @return quoteSpent Quote actually spent, fees included.
    /// @return tokensReceived Tokens received.
    function buyExactOutput(address token, uint256 tokensOut, uint256 maxQuoteIn, address recipient, uint256 deadline, address referrer)
        external
        payable
        nonReentrant
        returns (uint256 quoteSpent, uint256 tokensReceived)
    {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0) || tokensOut == 0 || tokensOut > uint256(type(int256).max)) revert InvalidAmount();
        return _buy(BuyReq(msg.sender, recipient, token, maxQuoteIn, tokensOut, referrer, msg.sender, tokensOut));
    }

    /// @notice Buys like `buyExactInput`, first applying an EIP-2612 permit on an ERC-20 quote so no separate approval is needed.
    /// @dev The permit is skipped for a native quote. A failing permit is ignored, so a permit already used by someone who
    ///      front-ran it cannot block the buy; the transfer still needs a sufficient allowance.
    /// @param token The market's token.
    /// @param amountIn Quote to spend, in the market's quote token. Also the permit amount.
    /// @param minTokensOut Least tokens to receive.
    /// @param recipient Receiver of the tokens. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the caller, or zero.
    /// @param permitDeadline The permit's deadline, as Unix time in seconds.
    /// @param v The permit signature's `v`.
    /// @param r The permit signature's `r`.
    /// @param s The permit signature's `s`.
    /// @return quoteSpent Quote actually spent.
    /// @return tokensOut Tokens received.
    function buyExactInputWithPermit(
        address token,
        uint256 amountIn,
        uint256 minTokensOut,
        address recipient,
        uint256 deadline,
        address referrer,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external payable nonReentrant returns (uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0)) revert InvalidAmount();
        (address quote,,,, uint64 launchTimestamp) = marketCore.tradeInfo(token);
        if (launchTimestamp == 0) revert UnknownMarket();
        if (quote != address(0)) {
            try IERC20Permit(quote).permit(msg.sender, address(this), amountIn, permitDeadline, v, r, s) {} catch {}
        }
        return _buy(BuyReq(msg.sender, recipient, token, amountIn, minTokensOut, referrer, msg.sender, 0));
    }

    /// @notice Buys for a trader from their signed order. Anyone may submit it; the caller pays the quote.
    /// @dev Checks the deadline, uses the trader's nonce, and verifies the EIP-712 signature (EOA or ERC-1271). Tokens go to
    ///      the trader.
    /// @param order The trader's signed order.
    /// @param signature The trader's signature over `buyOrderDigest`.
    /// @return quoteSpent Quote actually spent.
    /// @return tokensOut Tokens received.
    function buyFor(BuyOrder calldata order, bytes calldata signature)
        external
        payable
        nonReentrant
        returns (uint256 quoteSpent, uint256 tokensOut)
    {
        if (block.timestamp > order.deadline) revert Expired();
        _useNonce(order.trader, order.nonce);
        if (!SignatureChecker.isValidSignatureNow(order.trader, buyOrderDigest(order), signature)) revert InvalidOrder();
        return _buy(BuyReq(msg.sender, order.trader, order.token, order.amountIn, order.minTokensOut, order.referrer, order.trader, 0));
    }

    // ---- Sells: direct and with permit ----

    /// @notice Sells an exact amount of market tokens for quote.
    /// @dev Pulls the tokens from the caller. The caller is reported as both trader and holder. For an ERC-20 quote, `quoteOut`
    ///      is what reached `recipient`, measured around the final transfer. Reverts with `InvalidAmount` for a zero `amountIn`, `minQuoteOut` or `recipient`, `UnknownMarket` for a token
    ///      without a market, `PartialFill` when the pool cannot take all of `amountIn`, and `MinimumOutput` below `minQuoteOut`.
    /// @param token The market's token.
    /// @param amountIn Tokens to sell.
    /// @param minQuoteOut Least quote to receive, in the market's quote token. Must not be zero.
    /// @param recipient Receiver of the quote. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @return tokensSpent Tokens sold.
    /// @return quoteOut Quote received.
    function sellExactInput(address token, uint256 amountIn, uint256 minQuoteOut, address recipient, uint256 deadline)
        external
        nonReentrant
        returns (uint256 tokensSpent, uint256 quoteOut)
    {
        if (block.timestamp > deadline) revert Expired();
        return _sell(token, amountIn, minQuoteOut, recipient, 0);
    }

    /// @notice Sells market tokens for an exact amount of quote, selling at most `maxTokensIn`.
    /// @dev Swaps first and then pulls only the tokens the swap used from the caller, so the caller needs a balance (beyond
    ///      tokens locked behind takeover votes) and an allowance of the tokens actually sold, not of `maxTokensIn`, and the
    ///      unsold tokens never leave the caller's wallet. Not available on a market with a custom market hook (the hook reverts
    ///      with `ExactInputOnly`). Reverts with `InvalidAmount` for a zero `quoteOut`, `maxTokensIn` or `recipient`,
    ///      `UnknownMarket` for a token without a market, and `MinimumOutput` when less than `quoteOut` reaches `recipient`.
    /// @param token The market's token.
    /// @param quoteOut Quote to receive after fees, in the market's quote token. Must not be zero.
    /// @param maxTokensIn Most tokens to sell.
    /// @param recipient Receiver of the quote. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @return tokensSpent Tokens sold.
    /// @return quoteReceived Quote received.
    function sellExactOutput(address token, uint256 quoteOut, uint256 maxTokensIn, address recipient, uint256 deadline)
        external
        nonReentrant
        returns (uint256 tokensSpent, uint256 quoteReceived)
    {
        if (block.timestamp > deadline) revert Expired();
        if (quoteOut > uint256(type(int256).max)) revert InvalidAmount();
        return _sell(token, maxTokensIn, quoteOut, recipient, quoteOut);
    }

    /// @notice Sells like `sellExactInput`, first applying an EIP-2612 permit on the market token so no separate approval is
    ///         needed.
    /// @dev A failing permit is ignored, so a permit already used by someone who front-ran it cannot block the sale.
    /// @param token The market's token.
    /// @param amountIn Tokens to sell. Also the permit amount.
    /// @param minQuoteOut Least quote to receive, in the market's quote token. Must not be zero.
    /// @param recipient Receiver of the quote. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param permitDeadline The permit's deadline, as Unix time in seconds.
    /// @param v The permit signature's `v`.
    /// @param r The permit signature's `r`.
    /// @param s The permit signature's `s`.
    /// @return tokensSpent Tokens sold.
    /// @return quoteOut Quote received.
    function sellExactInputWithPermit(
        address token,
        uint256 amountIn,
        uint256 minQuoteOut,
        address recipient,
        uint256 deadline,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant returns (uint256 tokensSpent, uint256 quoteOut) {
        if (block.timestamp > deadline) revert Expired();
        try IERC20Permit(token).permit(msg.sender, address(this), amountIn, permitDeadline, v, r, s) {} catch {}
        return _sell(token, amountIn, minQuoteOut, recipient, 0);
    }

    // ---- Order digests and nonce cancellation ----

    /// @notice The EIP-712 digest a creator signs for `launchAndBuyFor`.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param order The launch order.
    /// @return The digest to sign.
    function launchOrderDigest(
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        LaunchOrder calldata order
    ) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    LAUNCH_ORDER_TYPEHASH,
                    order.creator,
                    keccak256(abi.encode(tokenConfig, config)),
                    order.amountIn,
                    order.minTokensOut,
                    order.deadline,
                    order.nonce,
                    order.referrer
                )
            )
        );
    }

    /// @notice The EIP-712 digest a creator signs for `launchPveAndBuyFor`.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param peerEids LayerZero endpoint ids of the token's peers.
    /// @param peers Peer token addresses, as bytes32.
    /// @param pveDeadline Deadline of the factory signer's signature, in Unix seconds.
    /// @param order The launch order.
    /// @return The digest to sign.
    function pveLaunchOrderDigest(
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 pveDeadline,
        LaunchOrder calldata order
    ) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    PVE_LAUNCH_ORDER_TYPEHASH,
                    order.creator,
                    keccak256(abi.encode(tokenConfig, config)),
                    keccak256(abi.encode(peerEids, peers)),
                    pveDeadline,
                    order.amountIn,
                    order.minTokensOut,
                    order.deadline,
                    order.nonce,
                    order.referrer
                )
            )
        );
    }

    /// @notice The EIP-712 digest a trader signs for `buyFor`.
    /// @dev `BuyOrder` has only static fields, so `abi.encode(BUY_ORDER_TYPEHASH, order)` is its EIP-712 struct encoding.
    /// @param order The buy order.
    /// @return The digest to sign.
    function buyOrderDigest(BuyOrder calldata order) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(BUY_ORDER_TYPEHASH, order)));
    }

    /// @notice Cancels every unused signed order of the caller with a nonce below `nextNonce`.
    /// @dev Reverts with `InvalidOrder` unless `nextNonce` is above the current nonce.
    /// @param nextNonce The caller's new next nonce.
    function cancelOrders(uint256 nextNonce) external {
        if (nextNonce <= nonces[msg.sender]) revert InvalidOrder();
        nonces[msg.sender] = nextNonce;
        emit OrdersCancelled(msg.sender, nextNonce);
    }

    // ---- Pool manager unlock callback ----

    /// @notice Runs one swap while the pool manager is unlocked by this router. Pool manager only.
    /// @dev Without a `payer`, pays the largest input to the pool manager first, swaps, takes back any unspent input to the
    ///      router, and sends the output straight to the recipient. With a `payer` (an exact-output sell), swaps first and then
    ///      pays only the input the swap used, straight from `payer`. `exactOut` zero is an exact-input swap of `amount`;
    ///      otherwise the swap asks for exactly `exactOut` of the output and may spend up to `amount`. Only the router can unlock
    ///      with itself as callback, so `data` always comes from `_buy` or `_sell`.
    /// @param data ABI-encoded pool key, token, quote, direction, largest input, exact output (or zero), price limit, recipient
    ///        and payer (or zero).
    /// @return ABI-encoded input spent and output received.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorized();
        (
            PoolKey memory key,
            address token,
            address quote,
            bool isBuy,
            uint256 amount,
            uint256 exactOut,
            uint160 priceLimit,
            address recipient,
            address payer
        ) = abi.decode(data, (PoolKey, address, address, bool, uint256, uint256, uint160, address, address));

        Currency input = Currency.wrap(isBuy ? quote : token);
        Currency output = Currency.wrap(isBuy ? token : quote);
        // Settling the input before the swap gives the router a credit the swap's negative input delta then consumes. The
        // check on `paid` rejects tokens whose transfer delivers less than requested.
        if (payer == address(0)) {
            poolManager.sync(input);
            uint256 paid;
            if (input.isAddressZero()) {
                paid = poolManager.settle{value: amount}();
            } else {
                IERC20(Currency.unwrap(input)).safeTransfer(address(poolManager), amount);
                paid = poolManager.settle();
            }
            if (paid != amount) revert BadAccounting();
        }

        bool zeroForOne = Currency.unwrap(key.currency0) == Currency.unwrap(input);
        int256 specified = exactOut == 0 ? -int256(amount) : int256(exactOut);
        BalanceDelta delta = poolManager.swap(key, SwapParams(zeroForOne, specified, priceLimit), bytes(""));
        int128 inputDelta = zeroForOne ? delta.amount0() : delta.amount1();
        int128 outputDelta = zeroForOne ? delta.amount1() : delta.amount0();
        if (inputDelta >= 0 || outputDelta <= 0) revert BadAccounting();
        uint256 spent = uint256(uint128(-inputDelta));
        uint256 received = uint256(uint128(outputDelta));
        if (spent > amount) revert BadAccounting();
        if (payer != address(0)) {
            // The seller's unsold tokens stayed in the seller's wallet through the swap, so a holder reward shared out by a job
            // inside it counted them, and a seller with tokens locked behind takeover votes needs only the tokens sold.
            poolManager.sync(input);
            IERC20(Currency.unwrap(input)).safeTransferFrom(payer, address(poolManager), spent);
            if (poolManager.settle() != spent) revert BadAccounting();
        } else {
            // The router takes back its whole remaining credit in the input, read from the pool manager, not `amount - spent`.
            // A receiver paid by a job inside the swap can settle a unit onto the router's balance there (`settleFor`); taking
            // only the unspent part would leave that unit open and the pool manager would revert the trade.
            int256 credit = TransientStateLibrary.currencyDelta(poolManager, address(this), input);
            if (credit > 0) poolManager.take(input, address(this), uint256(credit));
        }
        // The swap and the jobs it runs are done, so the recipient's balance change around this transfer is the output alone.
        // An ERC-20 can tax the transfer, so what arrives is what is returned; the native coin arrives in full.
        if (output.isAddressZero()) {
            poolManager.take(output, recipient, received);
        } else {
            IERC20 out = IERC20(Currency.unwrap(output));
            uint256 before = out.balanceOf(recipient);
            poolManager.take(output, recipient, received);
            uint256 afterTake = out.balanceOf(recipient);
            received = afterTake > before ? afterTake - before : 0;
        }
        return abi.encode(spent, received);
    }

    // ---- Internal helpers ----

    /// @dev A launch without a buy may carry no native coin, minimum, lock or vest. The factory lets a buy pass Block 0 Shield
    ///      only when one follows (`amountIn != 0`).
    function _launchAndBuy(
        address creator,
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        uint256 amountIn,
        uint256 minTokensOut,
        address referrer
    ) private returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (amountIn == 0 && (minTokensOut != 0 || msg.value != 0 || config.lockDuration != 0 || config.vestDuration != 0)) {
            revert InvalidAmount();
        }
        (token,) = factory.launchFor(creator, tokenConfig, config, amountIn != 0);
        (quoteSpent, tokensOut) =
            _finishLaunchBuy(creator, token, config.lockDuration, config.vestDuration, amountIn, minTokensOut, referrer);
    }

    /// @dev The Omnichain form of `_launchAndBuy`, with the same rules.
    function _launchPveAndBuy(
        address creator,
        LaunchFactory.TokenConfig calldata tokenConfig,
        LaunchFactory.LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 pveDeadline,
        bytes calldata pveSignature,
        uint256 amountIn,
        uint256 minTokensOut,
        address referrer
    ) private returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (amountIn == 0 && (minTokensOut != 0 || msg.value != 0 || config.lockDuration != 0 || config.vestDuration != 0)) {
            revert InvalidAmount();
        }
        (token,) = factory.launchPveFor(creator, tokenConfig, config, peerEids, peers, pveDeadline, pveSignature, amountIn != 0);
        (quoteSpent, tokensOut) =
            _finishLaunchBuy(creator, token, config.lockDuration, config.vestDuration, amountIn, minTokensOut, referrer);
    }

    /// @dev Runs a launch's first buy, if any, and emits `LaunchAndBuy`. No buy: only binds the referrer, and a failed bind is
    ///      ignored. Unlocked buy: tokens go to the creator. Locked buy: tokens go straight to the creator's lock box, and
    ///      `CreatorLock.lock` then checks the box holds them. The caller pays the quote.
    function _finishLaunchBuy(
        address creator,
        address token,
        uint32 lockDuration,
        uint32 vestDuration,
        uint256 amountIn,
        uint256 minTokensOut,
        address referrer
    ) private returns (uint256 quoteSpent, uint256 tokensOut) {
        if (amountIn == 0) {
            if (referrer != address(0)) {
                try referrals.tryBind(creator, referrer) {} catch {}
            }
        } else if (lockDuration == 0) {
            if (vestDuration != 0) revert InvalidAmount();
            (quoteSpent, tokensOut) = _buy(BuyReq(msg.sender, creator, token, amountIn, minTokensOut, referrer, creator, 0));
        } else {
            if (address(creatorLock) == address(0)) revert InvalidAmount();
            (quoteSpent, tokensOut) =
                _buy(BuyReq(msg.sender, creatorLock.boxFor(token), token, amountIn, minTokensOut, referrer, creator, 0));
            creatorLock.lock(token, creator, tokensOut, lockDuration, vestDuration);
        }
        emit LaunchAndBuy(token, creator, quoteSpent, tokensOut);
    }

    /// @dev Runs one buy: checks the market and the value sent, pulls an ERC-20 quote from `req.payer`, binds the referrer and
    ///      swaps. An exact-input buy spends its whole input or reverts. An exact-output buy returns the quote it did not need
    ///      to `req.payer`.
    function _buy(BuyReq memory req) private returns (uint256 quoteSpent, uint256 tokensOut) {
        (address quote, address adapterAddr,,, uint64 launchTimestamp) = marketCore.tradeInfo(req.token);
        if (launchTimestamp == 0) revert UnknownMarket();
        if (req.amountIn == 0 || req.amountIn > uint256(type(int256).max)) revert InvalidAmount();

        if (quote == address(0) ? msg.value != req.amountIn : msg.value != 0) revert InvalidValue();
        // Fee-on-transfer quotes are rejected: the swap must spend exactly what was pulled.
        if (quote != address(0)) {
            uint256 beforeBal = IERC20(quote).balanceOf(address(this));
            IERC20(quote).safeTransferFrom(req.payer, address(this), req.amountIn);
            if (IERC20(quote).balanceOf(address(this)) - beforeBal != req.amountIn) revert TaxedQuote();
        }

        // Binding a referrer never blocks a buy.
        if (req.referrer != address(0)) {
            try referrals.tryBind(req.trader, req.referrer) {} catch {}
        }

        PoolKey memory key = _poolKey(adapterAddr, req.token, quote);
        bool zeroForOne = Currency.unwrap(key.currency0) == quote;
        // No price limit: slippage is bounded by `minTokensOut`, and any unfilled input reverts as `PartialFill`.
        uint160 priceLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        _setTrader(req.trader, req.recipient);
        (quoteSpent, tokensOut) = abi.decode(
            poolManager.unlock(abi.encode(key, req.token, quote, true, req.amountIn, req.exactOut, priceLimit, req.recipient, address(0))),
            (uint256, uint256)
        );
        _setTrader(address(0), address(0));
        if (tokensOut == 0 || tokensOut < req.minTokensOut) revert MinimumOutput(tokensOut, req.minTokensOut);
        if (req.exactOut == 0) {
            if (quoteSpent != req.amountIn) revert PartialFill();
        } else {
            _refund(quote, req.payer, req.amountIn - quoteSpent);
        }
    }

    /// @dev Runs one sell for the caller and has the pool manager pay the quote to `recipient`. `exactOut` zero pulls `amountIn`
    ///      first and sells all of it or reverts; otherwise the sell asks for exactly `exactOut` quote after fees, may use up to
    ///      `amountIn` tokens, and the pool manager is paid only the tokens used, straight from the caller after the swap.
    function _sell(address token, uint256 amountIn, uint256 minQuoteOut, address recipient, uint256 exactOut)
        private
        returns (uint256 tokensSpent, uint256 quoteOut)
    {
        if (recipient == address(0) || minQuoteOut == 0) revert InvalidAmount();
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert InvalidAmount();
        (address quote, address adapterAddr,,, uint64 launchTimestamp) = marketCore.tradeInfo(token);
        if (launchTimestamp == 0) revert UnknownMarket();
        if (exactOut == 0) IERC20(token).safeTransferFrom(msg.sender, address(this), amountIn);

        PoolKey memory key = _poolKey(adapterAddr, token, quote);
        bool zeroForOne = Currency.unwrap(key.currency0) == token;
        uint160 priceLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        // `quoteOut` is what reached the recipient, measured around the final transfer in `unlockCallback`.
        _setTrader(msg.sender, msg.sender);
        (tokensSpent, quoteOut) = abi.decode(
            poolManager.unlock(
                abi.encode(key, token, quote, false, amountIn, exactOut, priceLimit, recipient, exactOut == 0 ? address(0) : msg.sender)
            ),
            (uint256, uint256)
        );
        _setTrader(address(0), address(0));
        if (quoteOut < minQuoteOut) revert MinimumOutput(quoteOut, minQuoteOut);
        if (exactOut == 0 && tokensSpent != amountIn) revert PartialFill();
    }

    /// @dev Sends `amount` of the quote to `to`. Reverts with `NativeTransferFailed` when `to` refuses the native coin.
    function _refund(address quote, address to, uint256 amount) private {
        if (amount == 0) return;
        if (quote == address(0)) {
            (bool sent,) = payable(to).call{value: amount}("");
            if (!sent) revert NativeTransferFailed();
        } else {
            IERC20(quote).safeTransfer(to, amount);
        }
    }

    /// @dev Markets on the default adapter get their key built locally, matching the adapter's `poolKey`, to save an external
    ///      call.
    function _poolKey(address adapterAddr, address token, address quote) private view returns (PoolKey memory) {
        if (defaultAdapter != address(0) && adapterAddr == defaultAdapter) {
            (address c0, address c1) = token < quote ? (token, quote) : (quote, token);
            return PoolKey(Currency.wrap(c0), Currency.wrap(c1), 0, defaultTickSpacing, IHooks(defaultHook));
        }
        return UniswapV4Adapter(payable(adapterAddr)).poolKey(token);
    }

    /// @dev Consumes `nonce`, which must be the account's current one. Reverts with `InvalidOrder` otherwise, or for a zero
    ///      account.
    function _useNonce(address account, uint256 nonce) private {
        if (account == address(0) || nonce != nonces[account]) revert InvalidOrder();
        nonces[account] = nonce + 1;
    }

    /// @dev Writes `msgSender` and `holder` to transient storage. Zeros clear them.
    function _setTrader(address trader, address wallet) private {
        assembly ("memory-safe") {
            tstore(TRADER_SLOT, trader)
            tstore(HOLDER_SLOT, wallet)
        }
    }

    /// @notice Accepts the native coin from the pool manager only.
    receive() external payable {
        if (msg.sender != address(poolManager)) revert Unauthorized();
    }
}
