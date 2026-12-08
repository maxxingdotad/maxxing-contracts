// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {LaunchCurve} from "../launch/LaunchCurve.sol";
import {Types} from "../libraries/Types.sol";
import {UniswapV4Adapter} from "../market/UniswapV4Adapter.sol";
import {RewardBase} from "../tokens/RewardBase.sol";
import {ITokenDeployer} from "../tokens/TokenDeployers.sol";
import {LaunchRegistry} from "./LaunchRegistry.sol";
import {MarketCore} from "./MarketCore.sol";

/// @title IModuleInit
/// @notice One-time initializer the factory calls on a market's freshly cloned fee module.
interface IModuleInit {
    /// @notice Applies the creator's fee module configuration. The module's fixed settings are in its clone arguments.
    /// @param config ABI-encoded `MarketModule.Config`.
    function initialize(bytes calldata config) external;
}

/// @title ITokenPredict
/// @notice Address prediction of the single-chain token deployer.
interface ITokenPredict {
    /// @notice The address a salted deployment by `caller` with these clone arguments gets.
    /// @param caller The account that will call the deployer: the launch factory.
    /// @param salt The salt the caller will pass.
    /// @param features The token's feature bits.
    /// @param name Token name.
    /// @param symbol Token symbol.
    /// @param contractURI The token's ERC-7572 metadata pointer.
    /// @return The token address.
    function predict(
        address caller,
        bytes32 salt,
        uint8 features,
        string calldata name,
        string calldata symbol,
        string calldata contractURI
    ) external view returns (address);
}

/// @title IHookControl
/// @notice The calls `LaunchFactory` makes on the trading hook to set up a new market's pool.
interface IHookControl {
    /// @notice The fee ledger that holds the hook's collected fees.
    /// @return The fee ledger's address.
    function feeLedger() external view returns (address);
    /// @notice Writes the hook's record for a new market's pool.
    /// @dev Only a launch factory allowed in `MarketCore` may call it, once per pool.
    /// @param token The market's token.
    /// @param marketId The market's Uniswap v4 pool id.
    /// @param module The market's fee module, or zero for none.
    /// @param marketHook The market's custom Market Hook, or zero for none.
    /// @param protocolFeeBps Platform fee, in basis points (1/10,000).
    /// @param projectFeeBps Creator fee, in basis points.
    /// @param launchedAt Launch time, as Unix time in seconds.
    /// @param threshold Waiting creator fees at which the market's automatic job runs, in the market's quote token.
    /// @param armBlock0 True to let the launch router's buy of `token` in this transaction pass Block 0 Shield.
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
    ) external;
}

/// @title LaunchFactory
/// @notice Creates markets. A launch deploys the token, clones the fee module when the creator fee is above 0%, creates the
///         Uniswap v4 pool through the adapter with the whole supply as locked liquidity, registers the market in `MarketCore`,
///         and writes the hook's pool record. A market trades from the moment it is launched; there is no later stage.
/// @dev The factory picks the token contract from the launch choices: a plain `MarketToken`, a reward token with one or two
///      streams, or a `PvEToken` for Omnichain launches. Token metadata and reward exclusions are set during the launch and then
///      frozen for good. Anyone may launch directly; `launchFor` and `launchPveFor` are reserved for `launchRouter` (which adds
///      the first buy, CreatorLock and signed Relay Cash orders) and the owner. The owner's pause stops new launches only.
contract LaunchFactory is Ownable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice Protocol release number, for indexers and SDKs.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Longest token name, in bytes.
    uint256 public constant MAX_NAME_BYTES = 64;
    /// @notice Longest token symbol, in bytes.
    uint256 public constant MAX_SYMBOL_BYTES = 16;
    /// @notice Highest creator fee any launch may choose, in basis points (1/10,000): 300 = 3%.
    uint16 public constant MAX_PROJECT_FEE_BPS = 300;

    /// @dev Token feature: holder rewards (holder list, reward accounting). On for a holder reward share or a Social Handle.
    uint8 private constant FEATURE_REWARDS = 1;
    /// @dev Token feature: takeover vote locks. On for a Creator Wallets share.
    uint8 private constant FEATURE_VOTES = 2;
    /// @dev Token feature: a second reward stream that escrows Social Handle fees.
    uint8 private constant FEATURE_ESCROW_STREAM = 4;

    /// @notice The payout minimum for new markets: the smallest amount their fee modules pay automatically, in USD with 18
    ///         decimals.
    /// @dev Converted into the market's quote once, at launch, at the launch price (the start cap). Changing it affects future
    ///      launches only.
    uint256 public holderPayoutMinimumUsd = Types.PAYOUT_MINIMUM_USD;
    /// @notice When true, new launches revert. Trading and claiming on existing markets are never paused.
    bool public launchesPaused;
    /// @notice Platform fee for new launches with a 0% creator fee, in basis points (1/10,000): 10 = 0.1%. Such a token has no
    ///         fee module, so no holder fee and no Social Handle either.
    /// @dev Never raises a fee: a launch pays the lower of this and its token type's platform fee. Fixed into each market at
    ///      launch; changing it affects future launches only.
    uint16 public noCreatorFeeProtocolFeeBps = 10;

    /// @notice Token name, symbol and metadata.
    struct TokenConfig {
        /// @notice Token name, 1 to `MAX_NAME_BYTES` bytes.
        string name;
        /// @notice Token symbol, 1 to `MAX_SYMBOL_BYTES` bytes.
        string symbol;
        /// @notice ERC-7572 `contractURI`, written once at launch and never changeable afterwards.
        string metadataURI;
    }

    /// @notice A creator's launch choices.
    struct LaunchConfig {
        /// @notice Quote token, or address zero for the native coin. Must be allowed by the registry.
        address quote;
        /// @notice Creator fee, in basis points (1/10,000): 0, 100, 200 or 300, as the token type allows. With 0 the market pays
        ///         the lower platform fee, `noCreatorFeeProtocolFeeBps`.
        uint16 projectFeeBps;
        /// @notice Token type id in the registry.
        bytes32 typeId;
        /// @notice Adapter id in the registry.
        bytes32 adapterId;
        /// @notice Market cap at the launch price, in USD with 18 decimals: $2,000 to $50,000 for a single-chain launch, exactly
        ///         $1,500 for an Omnichain launch (`LaunchCurve`).
        uint256 startingMarketCapUsd;
        /// @notice Optional registry-approved custom Market Hook. Zero for none.
        address marketHook;
        /// @notice Bound on the start cap: `abi.encode(uint256 expected, uint256 toleranceBps)`. Required unless `quotePrice`
        ///         states the start cap (32 bytes); a launch with neither reverts with `StartCapNotStated`. The launch reverts
        ///         with `StartCapMoved` when `expected` is zero, `toleranceBps` is above 10,000, or the computed start cap is
        ///         further than `toleranceBps` from `expected`.
        bytes targetPin;
        /// @notice ABI-encoded `MarketModule.Config` when `projectFeeBps > 0`. Must be empty when `projectFeeBps == 0`.
        bytes moduleConfig;
        /// @notice Seconds the creator's launch buy stays locked in CreatorLock. Only the router's launch paths accept non-zero.
        uint32 lockDuration;
        /// @notice Seconds over which the locked buy vests linearly once `lockDuration` ends. Zero releases it all at once.
        uint32 vestDuration;
        /// @notice Optional pricing input. Exactly 32 bytes are the start cap in quote base units, used as given and never
        ///         replaced by the pools the default valuation reads. Anything else is a valuation route, which is ignored when
        ///         the default valuation already returns a qualified price and never lowers the start cap below it. Empty
        ///         leaves the pricing to the default valuation, which then needs a `targetPin`. An Omnichain launch must state
        ///         the 32-byte start cap.
        bytes quotePrice;
        /// @notice Optional CREATE2 vanity salt for single-chain launches, bound to the creator. Zero for a standard deploy.
        ///         Ignored for Omnichain launches, whose salt is derived from creator, name, symbol and creator fee.
        bytes32 salt;
    }

    /// @notice The contracts the factory works with. Set once by `configure`.
    struct Wiring {
        /// @notice The market record store every launch registers in.
        MarketCore marketCore;
        /// @notice The registry of token types, adapters, Market Hooks and quotes a launch may choose.
        LaunchRegistry registry;
        /// @notice The contract that turns each launch's starting market cap in USD into its start cap in the quote.
        LaunchCurve curves;
        /// @notice The Uniswap v4 pool manager, excluded from holder rewards.
        address poolManager;
        /// @notice Deployer of single-chain market tokens.
        address tokenDeployer;
    }

    /// @dev What a launch deploys, worked out by `_plan`.
    struct DeployPlan {
        /// @dev True for an Omnichain (`PvEToken`) launch.
        bool isPve;
        /// @dev The token's feature bits: `FEATURE_REWARDS`, `FEATURE_VOTES`, `FEATURE_ESCROW_STREAM`.
        uint8 features;
        /// @dev True when the launch clones a fee module.
        bool deployModule;
    }

    /// @notice The contracts the factory works with. Zero until `configure` runs.
    Wiring public wiring;
    /// @notice The router allowed to call `launchFor` and `launchPveFor` and to arm the creator's launch-second buy.
    address public launchRouter;
    /// @notice Signer whose signature authorizes each Omnichain launch and its peer list. Zero disables Omnichain launches.
    address public pveSigner;

    /// @dev LayerZero endpoint ids of the peers of the Omnichain launch in progress. Set and cleared within one `_launchPve`
    ///      call; non-empty only during it.
    uint32[] private _pveEids;
    /// @dev Peer token addresses of the Omnichain launch in progress, in the order of `_pveEids`.
    bytes32[] private _pvePeers;

    /// @notice A market was created. Carries everything an indexer needs about the launch.
    /// @param token The new market's token.
    /// @param creator The market's creator.
    /// @param marketId The market's Uniswap v4 pool id.
    /// @param name Token name.
    /// @param symbol Token symbol.
    /// @param metadataURI The token's ERC-7572 `contractURI`.
    /// @param quote The quote token, or address zero for the native coin.
    /// @param adapter The adapter that holds the market's liquidity.
    /// @param module The market's fee module, or zero when the creator fee is 0%.
    /// @param typeId Token type id in the registry.
    /// @param protocolFeeBps Platform fee, in basis points (1/10,000).
    /// @param projectFeeBps Creator fee, in basis points.
    /// @param startingMarketCapUsd Market cap at the launch price, in USD with 18 decimals.
    /// @param startCap The starting market cap in the market's quote token: the value of the whole supply at the launch price.
    /// @param initialSqrtPriceX96 The pool's starting price, as a Uniswap Q64.96 square root price.
    event Launch(
        address indexed token,
        address indexed creator,
        bytes32 indexed marketId,
        string name,
        string symbol,
        string metadataURI,
        address quote,
        address adapter,
        address module,
        bytes32 typeId,
        uint16 protocolFeeBps,
        uint16 projectFeeBps,
        uint256 startingMarketCapUsd,
        uint256 startCap,
        uint160 initialSqrtPriceX96
    );
    /// @notice The Omnichain launch signer changed.
    /// @param signer The new signer. Zero disables Omnichain launches.
    event PveSignerSet(address indexed signer);
    /// @notice The payout minimum for new launches changed.
    /// @param usd The new minimum, in USD with 18 decimals.
    event HolderPayoutMinimumSet(uint256 usd);
    /// @notice New launches were paused or resumed.
    /// @param paused True when new launches are paused.
    event LaunchesPausedSet(bool paused);
    /// @notice The platform fee for new launches with a 0% creator fee changed.
    /// @param bps The new fee, in basis points (1/10,000).
    event NoCreatorFeeProtocolFeeSet(uint16 bps);

    /// @notice Thrown when a launch or configuration input is invalid or the caller may not use this path.
    error InvalidLaunch();
    /// @notice Thrown when the token name or symbol is empty or too long.
    error InvalidMetadata();
    /// @notice Thrown when the creator fee is not allowed by the token type, or needs a module the type does not have.
    error InvalidProjectFee();
    /// @notice Thrown when a token type reserved for the owner is launched by someone else.
    error OwnerOnly();
    /// @notice Thrown when the registry does not allow the chosen quote.
    error QuoteNotAllowed();
    /// @notice Thrown when the computed start cap falls outside the creator's `targetPin`.
    error StartCapMoved();
    /// @notice Thrown when a launch states no start cap (a 32-byte `quotePrice`) and sets no `targetPin`, because a pool price
    ///         anyone can move in the launch block would then fix the launch price for good. Also thrown when an Omnichain
    ///         launch states no start cap, with or without a `targetPin`.
    error StartCapNotStated();
    /// @notice Thrown when an Omnichain token type is launched through a single-chain path, or the reverse.
    error WrongLaunchPath();
    /// @notice Thrown when an Omnichain launch signature is expired, invalid or not from `pveSigner`.
    error InvalidPeerSignature();
    /// @notice Thrown when `configure` is called a second time.
    error AlreadyConfigured();
    /// @notice Thrown when a launch is attempted while new launches are paused.
    error LaunchesPaused();

    /// @notice Creates the factory. It launches nothing until the owner calls `configure`.
    /// @param owner_ The owner, who configures the factory, sets the Omnichain signer and payout minimum, and can pause launches.
    constructor(address owner_) Ownable(owner_) {}

    /// @notice Sets the contracts the factory works with and the launch router. Callable once. Owner only.
    /// @dev Reverts with `AlreadyConfigured` on a second call, and with `InvalidLaunch` unless `MarketCore` already lists this
    ///      factory as a registrar, the router is non-zero, and the token deployer has code.
    /// @param wiring_ The contracts the factory works with.
    /// @param launchRouter_ The router allowed to call `launchFor` and `launchPveFor`.
    function configure(Wiring calldata wiring_, address launchRouter_) external onlyOwner {
        if (address(wiring.marketCore) != address(0)) revert AlreadyConfigured();
        if (!wiring_.marketCore.isRegistrar(address(this)) || launchRouter_ == address(0) || wiring_.tokenDeployer.code.length == 0) {
            revert InvalidLaunch();
        }
        wiring = wiring_;
        launchRouter = launchRouter_;
    }

    /// @notice Sets the payout minimum for future launches. Owner only.
    /// @dev Existing markets keep the quote amount fixed at their launch.
    /// @param usd The new minimum, in USD with 18 decimals.
    function setHolderPayoutMinimumUsd(uint256 usd) external onlyOwner {
        holderPayoutMinimumUsd = usd;
        emit HolderPayoutMinimumSet(usd);
    }

    /// @notice Sets the platform fee for future launches with a 0% creator fee. Owner only.
    /// @dev A value at or above a token type's platform fee gives that type's launches no discount. Existing markets keep the
    ///      fee fixed at their launch.
    /// @param bps The new fee, in basis points (1/10,000).
    function setNoCreatorFeeProtocolFeeBps(uint16 bps) external onlyOwner {
        noCreatorFeeProtocolFeeBps = bps;
        emit NoCreatorFeeProtocolFeeSet(bps);
    }

    /// @notice Sets the signer that authorizes Omnichain launches. Owner only.
    /// @param signer The new signer. Zero disables Omnichain launches.
    function setPveSigner(address signer) external onlyOwner {
        pveSigner = signer;
        emit PveSignerSet(signer);
    }

    /// @notice Pauses or resumes new launches. Owner only.
    /// @dev Trading and claiming on existing markets are never paused.
    /// @param paused True to pause new launches, false to resume them.
    function setLaunchesPaused(bool paused) external onlyOwner {
        launchesPaused = paused;
        emit LaunchesPausedSet(paused);
    }

    /// @notice Predicts the token address a single-chain launch by `creator` with vanity `salt` would get.
    /// @dev The address depends on the token's clone arguments as well as the salt, so the prediction takes the launch's token
    ///      settings and fee module configuration, from which the factory derives the features exactly as the launch does. The
    ///      salt passed to the deployer is `keccak256(abi.encode(creator, salt))`, bound to this factory, so the address can
    ///      only be taken by this creator's launch.
    /// @param creator The creator the salt is bound to.
    /// @param tokenConfig Token name, symbol and metadata of the launch.
    /// @param config Launch choices of the launch. Only `typeId`, `projectFeeBps`, `moduleConfig` and `salt` are read.
    /// @return The predicted address, or zero when `config.salt` is zero or the launch would be Omnichain.
    function predictToken(address creator, TokenConfig calldata tokenConfig, LaunchConfig calldata config) external view returns (address) {
        if (config.salt == bytes32(0) || _pveEids.length != 0) return address(0);
        Wiring memory w = wiring;
        LaunchRegistry.TokenType memory tokenType;
        (tokenType.moduleImplementation,,, tokenType.tokenKind,,,) = w.registry.tokenTypes(config.typeId);
        if (tokenType.tokenKind != w.registry.TOKEN_UNIFIED()) return address(0);
        DeployPlan memory plan = _plan(w, tokenType, config);
        return ITokenPredict(w.tokenDeployer)
            .predict(
                address(this),
                keccak256(abi.encode(creator, config.salt)),
                plan.features,
                tokenConfig.name,
                tokenConfig.symbol,
                tokenConfig.metadataURI
            );
    }

    /// @notice Creates one chain's market of an Omnichain (PvE) token, with the caller as creator.
    /// @dev Requires a `pveSigner` signature over `pveDigest` that has not passed `deadline`, and a 32-byte start cap in
    ///      `config.quotePrice`. Rejects a lock or vest duration, which only the router path can honour.
    ///      Block 0 Shield stays closed: no buy can land in the launch second.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param peerEids LayerZero endpoint ids of the token's peers on other chains.
    /// @param peers Peer token addresses, as bytes32, in the same order as `peerEids`.
    /// @param deadline Unix time, in seconds, after which the signature is no longer accepted.
    /// @param signature `pveSigner` signature over `pveDigest`.
    /// @return token The new token.
    /// @return marketId The market's Uniswap v4 pool id.
    function launchPve(
        TokenConfig calldata tokenConfig,
        LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 deadline,
        bytes calldata signature
    ) external nonReentrant returns (address token, bytes32 marketId) {
        if (config.lockDuration != 0 || config.vestDuration != 0) revert InvalidLaunch();
        return _launchPve(msg.sender, tokenConfig, config, peerEids, peers, deadline, signature, false);
    }

    /// @notice Creates one chain's market of an Omnichain (PvE) token for `creator`. `launchRouter` or the owner only.
    /// @dev The router uses this path for the creator's first buy, CreatorLock and signed Relay Cash orders. `armBlock0` takes
    ///      effect only when the caller is `launchRouter`: it lets the router's single launch buy pass Block 0 Shield.
    ///      Otherwise the same checks as `launchPve` apply, except that lock and vest durations are accepted.
    /// @param creator The market's creator. Must not be zero.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param peerEids LayerZero endpoint ids of the token's peers on other chains.
    /// @param peers Peer token addresses, as bytes32, in the same order as `peerEids`.
    /// @param deadline Unix time, in seconds, after which the signature is no longer accepted.
    /// @param signature `pveSigner` signature over `pveDigest`.
    /// @param armBlock0 True to let the router's launch buy in the launch second.
    /// @return token The new token.
    /// @return marketId The market's Uniswap v4 pool id.
    function launchPveFor(
        address creator,
        TokenConfig calldata tokenConfig,
        LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 deadline,
        bytes calldata signature,
        bool armBlock0
    ) external nonReentrant returns (address token, bytes32 marketId) {
        if (creator == address(0) || (msg.sender != launchRouter && msg.sender != owner())) revert InvalidLaunch();
        return _launchPve(creator, tokenConfig, config, peerEids, peers, deadline, signature, armBlock0 && msg.sender == launchRouter);
    }

    /// @notice The digest `pveSigner` signs to authorize an Omnichain launch.
    /// @dev An EIP-191 signed-message hash binding the chain id, this factory, the creator, name, symbol, creator fee, peer list,
    ///      deadline and every launch choice except `targetPin` and `metadataURI`.
    /// @param creator The market's creator.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param peerEids LayerZero endpoint ids of the token's peers.
    /// @param peers Peer token addresses, as bytes32.
    /// @param deadline Unix time, in seconds, after which the signature is no longer accepted.
    /// @return The digest to sign.
    function pveDigest(
        address creator,
        TokenConfig calldata tokenConfig,
        LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 deadline
    ) public view returns (bytes32) {
        bytes32 coin = keccak256(abi.encode(creator, tokenConfig.name, tokenConfig.symbol, config.projectFeeBps));
        bytes32 peerList = keccak256(abi.encode(peerEids, peers));
        bytes32 launchHash = keccak256(
            abi.encode(
                config.quote,
                keccak256(config.quotePrice),
                config.typeId,
                config.adapterId,
                config.startingMarketCapUsd,
                config.marketHook,
                config.lockDuration,
                config.vestDuration,
                config.salt,
                keccak256(config.moduleConfig)
            )
        );
        return
            MessageHashUtils.toEthSignedMessageHash(
                keccak256(abi.encode(block.chainid, address(this), coin, peerList, launchHash, deadline))
            );
    }

    /// @notice Creates a single-chain market with the caller as creator.
    /// @dev Rejects a lock or vest duration, which only the router path can honour. Block 0 Shield stays closed: no buy can
    ///      land in the launch second.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @return token The new token.
    /// @return marketId The market's Uniswap v4 pool id.
    function launch(TokenConfig calldata tokenConfig, LaunchConfig calldata config)
        external
        nonReentrant
        returns (address token, bytes32 marketId)
    {
        if (config.lockDuration != 0 || config.vestDuration != 0) revert InvalidLaunch();
        return _launch(msg.sender, tokenConfig, config, false);
    }

    /// @notice Creates a single-chain market for `creator`. `launchRouter` or the owner only.
    /// @dev Reverts with `InvalidLaunch` for any other caller or a zero `creator`. `armBlock0` takes effect only when the caller
    ///      is `launchRouter`: it lets the router's single launch buy pass Block 0 Shield. Lock and vest durations are accepted;
    ///      the router enforces them through CreatorLock.
    /// @param creator The market's creator. Must not be zero.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param armBlock0 True to let the router's launch buy in the launch second.
    /// @return token The new token.
    /// @return marketId The market's Uniswap v4 pool id.
    function launchFor(address creator, TokenConfig calldata tokenConfig, LaunchConfig calldata config, bool armBlock0)
        external
        nonReentrant
        returns (address token, bytes32 marketId)
    {
        if (creator == address(0) || (msg.sender != launchRouter && msg.sender != owner())) revert InvalidLaunch();
        return _launch(creator, tokenConfig, config, armBlock0 && msg.sender == launchRouter);
    }

    /// @dev Checks the Omnichain launch signature, then runs `_launch` with the peer list staged in storage.
    function _launchPve(
        address creator,
        TokenConfig calldata tokenConfig,
        LaunchConfig calldata config,
        uint32[] calldata peerEids,
        bytes32[] calldata peers,
        uint256 deadline,
        bytes calldata signature,
        bool armBlock0
    ) private returns (address token, bytes32 marketId) {
        // The peer list is staged in storage for `_plan`, `_startCap` and `_deployToken`, and cleared before returning.
        // A non-empty `_pveEids` is what marks the launch as Omnichain; `nonReentrant` on every entry point keeps it isolated.
        if (block.timestamp > deadline) revert InvalidPeerSignature();
        bytes32 digest = pveDigest(creator, tokenConfig, config, peerEids, peers, deadline);
        if (pveSigner == address(0) || ECDSA.recover(digest, signature) != pveSigner) revert InvalidPeerSignature();
        _pveEids = peerEids;
        _pvePeers = peers;
        (token, marketId) = _launch(creator, tokenConfig, config, armBlock0);
        delete _pveEids;
        delete _pvePeers;
    }

    /// @dev The launch itself, in order: validate the choices, work out the start cap, deploy the token with the whole supply
    ///      minted to the adapter, clone the fee module, create the pool with the supply as its one locked position, register
    ///      the market in `MarketCore`, then write the hook's pool record and initialize the module.
    function _launch(address creator, TokenConfig calldata tokenConfig, LaunchConfig calldata config, bool armBlock0)
        private
        returns (address token, bytes32 marketId)
    {
        if (launchesPaused) revert LaunchesPaused();
        _checkInputs(tokenConfig, config);

        Wiring memory w = wiring;
        LaunchRegistry.TokenType memory tokenType = _tokenTypeFor(w, config, creator);
        address adapter = w.registry.adapters(config.adapterId);
        if (adapter == address(0)) revert InvalidLaunch();
        uint256 startCap = _startCap(w, config);
        DeployPlan memory plan = _plan(w, tokenType, config);

        token = _deployToken(w, tokenConfig, tokenType, plan, creator, config, adapter);
        address hook = UniswapV4Adapter(adapter).hook();
        (uint256 minPayout, uint256 threshold) = _jobSizes(w, config, startCap);

        address module;
        if (plan.deployModule) {
            module = _cloneModule(
                tokenType.moduleImplementation, hook, abi.encode(token, creator, config.quote, startCap, minPayout, uint64(block.timestamp))
            );
            // A token with holder rewards pays its reward streams through the module. A token with a manager can have its
            // holder rewards turned on later, by the module, when the manager hands the creator share to holders. Either
            // way the token must know its module.
            if (plan.features != 0) RewardBase(token).setModule(module);
        }

        uint160 initialSqrtPriceX96;
        (marketId, initialSqrtPriceX96) = UniswapV4Adapter(adapter).createMarket(token, config.quote, startCap);

        Types.Market memory market_;
        market_.token = token;
        market_.quote = config.quote;
        market_.creator = creator;
        market_.adapter = adapter;
        market_.module = module;
        market_.marketHook = config.marketHook;
        market_.protocolFeeBps = tokenType.protocolFeeBps;
        market_.projectFeeBps = config.projectFeeBps;
        market_.launchBlock = uint64(block.number);
        market_.launchTimestamp = uint64(block.timestamp);
        market_.marketId = marketId;
        market_.typeId = config.typeId;
        market_.startingMarketCapUsd = uint96(config.startingMarketCapUsd);
        market_.startCap = startCap;
        w.marketCore.register(market_);

        IHookControl(hook)
            .configurePool(
                token,
                marketId,
                module,
                config.marketHook,
                tokenType.protocolFeeBps,
                config.projectFeeBps,
                uint40(block.timestamp),
                threshold,
                armBlock0
            );
        if (module != address(0)) IModuleInit(module).initialize(config.moduleConfig);

        _emitLaunch(token, creator, marketId, tokenConfig, config, adapter, module, tokenType.protocolFeeBps, startCap, initialSqrtPriceX96);
    }

    /// @dev Reverts with `InvalidMetadata` on an empty or too long name or symbol, and with `InvalidLaunch` on a starting market
    ///      cap that does not fit the market record.
    function _checkInputs(TokenConfig calldata tokenConfig, LaunchConfig calldata config) private pure {
        uint256 nameLength = bytes(tokenConfig.name).length;
        uint256 symbolLength = bytes(tokenConfig.symbol).length;
        if (nameLength == 0 || nameLength > MAX_NAME_BYTES || symbolLength == 0 || symbolLength > MAX_SYMBOL_BYTES) {
            revert InvalidMetadata();
        }
        if (config.startingMarketCapUsd > type(uint96).max) revert InvalidLaunch();
    }

    /// @dev Converts the USD payout minimum into quote units and sizes the market's automatic job.
    ///      The minimum is converted at the launch's implied price, `startCap` quote per `usd` USD, with the `LaunchCurve` reference
    ///      floor under it so a made-up start cap cannot turn it into dust. The job threshold is a share of the start cap, kept
    ///      between the payout minimum and the largest batch, and never zero.
    /// @return minPayout Smallest automatic payout the fee module makes, in quote base units.
    /// @return threshold Waiting creator fees at which the market's automatic job runs, in quote base units.
    function _jobSizes(Wiring memory w, LaunchConfig calldata config, uint256 startCap)
        private
        view
        returns (uint256 minPayout, uint256 threshold)
    {
        (uint256 basis, uint256 usd) = w.curves.minimumsBasis(config.startingMarketCapUsd, config.quote, startCap);
        minPayout = usd == 0 ? 1 : basis * holderPayoutMinimumUsd / usd;
        // A minimum of zero would count an empty balance as a payout due, and keep the market's job running for nothing.
        if (minPayout == 0) minPayout = 1;

        uint256 maxBatch = startCap * Types.JOB_MAX_BATCH_BPS / Types.BPS;
        if (maxBatch == 0) maxBatch = 1;
        uint256 byStartCap = startCap * Types.JOB_THRESHOLD_BPS / Types.BPS;
        threshold = byStartCap > minPayout ? byStartCap : minPayout;
        if (threshold > maxBatch) threshold = maxBatch;
        if (threshold == 0) threshold = 1;
    }

    /// @dev Emits `Launch`. A separate function keeps `_launch` within the stack limit.
    function _emitLaunch(
        address token,
        address creator,
        bytes32 marketId,
        TokenConfig calldata tokenConfig,
        LaunchConfig calldata config,
        address adapter,
        address module,
        uint16 protocolFeeBps,
        uint256 startCap,
        uint160 initialSqrtPriceX96
    ) private {
        emit Launch(
            token,
            creator,
            marketId,
            tokenConfig.name,
            tokenConfig.symbol,
            tokenConfig.metadataURI,
            config.quote,
            adapter,
            module,
            config.typeId,
            protocolFeeBps,
            config.projectFeeBps,
            config.startingMarketCapUsd,
            startCap,
            initialSqrtPriceX96
        );
    }

    /// @dev Loads the token type and checks every registry-backed launch choice: type enabled, creator fee allowed and backed
    ///      by a module, quote allowed, Market Hook approved, and owner-only types used by the owner. With a 0% creator fee the
    ///      returned platform fee is lowered to `noCreatorFeeProtocolFeeBps` when that is below the type's.
    function _tokenTypeFor(Wiring memory w, LaunchConfig calldata config, address creator)
        private
        view
        returns (LaunchRegistry.TokenType memory tokenType)
    {
        (
            tokenType.moduleImplementation,
            tokenType.protocolFeeBps,
            tokenType.projectFeeMask,
            tokenType.tokenKind,
            tokenType.ownerOnly,
            tokenType.enabled,
            tokenType.tokenDeployer
        ) = w.registry.tokenTypes(config.typeId);
        if (!tokenType.enabled) revert InvalidLaunch();
        if (!_feeAllowed(config.projectFeeBps, tokenType.projectFeeMask)) revert InvalidProjectFee();
        if (config.projectFeeBps != 0 && tokenType.moduleImplementation == address(0)) revert InvalidProjectFee();
        if (config.projectFeeBps == 0 && config.moduleConfig.length != 0) revert InvalidLaunch();
        if (!w.registry.quoteAllowed(config.quote)) revert QuoteNotAllowed();
        if (config.marketHook != address(0) && !w.registry.approvedMarketHook(config.marketHook)) revert InvalidLaunch();
        address owner_ = owner();
        if (tokenType.ownerOnly && creator != owner_ && msg.sender != owner_) revert OwnerOnly();
        // A 0% creator fee means no fee module, so no holder fee and no Social Handle: such a launch pays the lower platform fee.
        uint16 noCreatorFee = noCreatorFeeProtocolFeeBps;
        if (config.projectFeeBps == 0 && noCreatorFee < tokenType.protocolFeeBps) tokenType.protocolFeeBps = noCreatorFee;
    }

    /// @dev Works out the token's features and whether a fee module is cloned. The features follow the fee module
    ///      configuration, so each token pays only for what its launch uses: a holder reward share or a Social Handle turns on
    ///      rewards (a Social Handle also the escrow stream), and a Creator Wallets share turns on takeover votes. A launch
    ///      with no creator fee gets a token with no features. Only the unified and Omnichain token kinds are launched.
    function _plan(Wiring memory w, LaunchRegistry.TokenType memory tokenType, LaunchConfig calldata config)
        private
        view
        returns (DeployPlan memory p)
    {
        uint8 kind = tokenType.tokenKind;
        p.isPve = kind == w.registry.TOKEN_PVE();
        if (p.isPve != (_pveEids.length != 0)) revert WrongLaunchPath();
        if (!p.isPve && kind != w.registry.TOKEN_UNIFIED()) revert InvalidLaunch();
        p.deployModule = config.projectFeeBps != 0 && tokenType.moduleImplementation != address(0);
        if (!p.deployModule) return p;

        // Reads the fixed head fields of the ABI-encoded `MarketModule.Config` directly instead of decoding its dynamic
        // arrays, which keeps the factory's bytecode small. Standard layout: [0..31] tuple offset (0x20), [32..63] payoutBps,
        // [64..95] rewardBps, [96..127] identityHash. The module's own `abi.decode` in `initialize` validates the full
        // encoding later.
        if (config.moduleConfig.length < 128) revert InvalidLaunch();
        uint16 payoutBps;
        uint16 rewardBps;
        bytes32 identityHash;
        bytes calldata raw = config.moduleConfig;
        assembly ("memory-safe") {
            let base := add(raw.offset, calldataload(raw.offset))
            payoutBps := calldataload(base)
            rewardBps := calldataload(add(base, 0x20))
            identityHash := calldataload(add(base, 0x40))
        }
        bool hasSocial = identityHash != bytes32(0);
        if (rewardBps != 0 || hasSocial) p.features |= FEATURE_REWARDS;
        if (hasSocial) p.features |= FEATURE_ESCROW_STREAM;
        if (payoutBps != 0 && !hasSocial) p.features |= FEATURE_VOTES;
    }

    /// @dev The start cap, from `LaunchCurve` (Omnichain launches use its fixed-start variant), then checked against the
    ///      creator's `targetPin` when one is set.
    function _startCap(Wiring memory w, LaunchConfig calldata config) private view returns (uint256 startCap) {
        // A launch either states its start cap or bounds the one the pools give: an unbounded pool price can be moved by
        // anyone in the launch block and would fix the launch price for good.
        if (config.quotePrice.length != 32 && config.targetPin.length == 0) revert StartCapNotStated();
        // An Omnichain launch's pin is not covered by the signer's signature, so a creator could add one that bounds nothing to a
        // signed launch. Only the signed start cap itself prices an Omnichain launch.
        if (_pveEids.length != 0 && config.quotePrice.length != 32) revert StartCapNotStated();
        (startCap,) = _pveEids.length != 0
            ? w.curves.startCapForPveVia(config.startingMarketCapUsd, config.quote, config.quotePrice)
            : w.curves.startCapForLaunchVia(config.startingMarketCapUsd, config.quote, config.quotePrice);
        if (config.targetPin.length != 0) {
            (uint256 expected, uint256 toleranceBps) = abi.decode(config.targetPin, (uint256, uint256));
            uint256 gap = startCap > expected ? startCap - expected : expected - startCap;
            if (expected == 0 || toleranceBps > Types.BPS || gap * Types.BPS > expected * toleranceBps) revert StartCapMoved();
        }
    }

    /// @dev Deploys the token and requires the whole supply to be minted to the adapter, which adds it to the pool as the
    ///      launch position. A single-chain token carries its features and metadata in its clone arguments; its vanity salt
    ///      is bound to the creator. An Omnichain token's salt comes from creator, name, symbol and creator fee.
    function _deployToken(
        Wiring memory w,
        TokenConfig calldata tokenConfig,
        LaunchRegistry.TokenType memory tokenType,
        DeployPlan memory plan,
        address creator,
        LaunchConfig calldata config,
        address adapter
    ) private returns (address token) {
        address deployer;
        bytes memory data;
        if (plan.isPve) {
            deployer = tokenType.tokenDeployer;
            bytes32 pveSalt = keccak256(abi.encode(creator, tokenConfig.name, tokenConfig.symbol, config.projectFeeBps));
            data = abi.encode(_pveEids, _pvePeers, pveSalt, plan.features, tokenConfig.metadataURI);
        } else {
            deployer = w.tokenDeployer;
            bytes32 deploySalt = config.salt == bytes32(0) ? bytes32(0) : keccak256(abi.encode(creator, config.salt));
            data = abi.encode(plan.features, tokenConfig.metadataURI, deploySalt);
        }
        token = ITokenDeployer(deployer).deployToken(tokenConfig.name, tokenConfig.symbol, adapter, Types.TOTAL_SUPPLY, data);
        // The pool is seeded with exactly the whole supply; a token that mints anything else is refused. An Omnichain token
        // reports the coin's supply across every chain, so only the amount minted to the adapter is checked for it.
        if (IERC20(token).balanceOf(adapter) != Types.TOTAL_SUPPLY) revert InvalidLaunch();
        if (!plan.isPve && IERC20(token).totalSupply() != Types.TOTAL_SUPPLY) revert InvalidLaunch();
    }

    /// @dev Clones the type's module with its fixed settings as immutable arguments. When the implementation reports a
    ///      `hook()`, it must be the adapter's hook, so a module built for another hook cannot be attached to this market.
    function _cloneModule(address implementation, address hook, bytes memory args) private returns (address module) {
        (bool ok, bytes memory data) = implementation.staticcall(abi.encodeWithSignature("hook()"));
        if (ok && data.length == 32 && abi.decode(data, (address)) != hook) revert InvalidLaunch();
        module = Clones.cloneWithImmutableArgs(implementation, args);
    }

    /// @dev A creator fee must be a whole percent up to `MAX_PROJECT_FEE_BPS`, with its bit set in the type's mask.
    function _feeAllowed(uint16 projectFeeBps, uint8 mask) private pure returns (bool) {
        if (projectFeeBps > MAX_PROJECT_FEE_BPS || projectFeeBps % 100 != 0) return false;
        return mask & (uint8(1) << uint8(projectFeeBps / 100)) != 0;
    }
}
