// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title LaunchRegistry
/// @notice Lists what new launches may choose: token types and their token deployers, adapters, Market Hooks and quote assets.
/// @dev Read by `LaunchFactory` at launch time only. Nothing here can change a market that has already launched: a launch copies
///      everything it needs into its own `MarketCore` record and hook pool record. Every setter is owner only.
contract LaunchRegistry is Ownable {
    /// @notice Token kind: plain ERC-20 with no holder rewards (`MarketToken`).
    uint8 public constant TOKEN_PLAIN = 0;
    /// @notice Token kind: reward token with one reward stream.
    uint8 public constant TOKEN_REWARD = 1;
    /// @notice Token kind: reward token with a second stream that escrows Social Handle fees.
    uint8 public constant TOKEN_REWARD_ESCROW = 2;
    /// @notice Token kind: omnichain LayerZero OFT token (`PvEToken`), launched through `launchPve` or `launchPveFor` only.
    uint8 public constant TOKEN_PVE = 3;
    /// @notice Token kind: single-chain unified type. The factory picks `MarketToken` or a reward token with 1 or 2 streams
    ///         from the launch's fee module configuration.
    uint8 public constant TOKEN_UNIFIED = 4;

    /// @notice Highest platform fee a token type may set, in basis points (1/10,000): 100 = 1%.
    uint16 public constant MAX_PROTOCOL_FEE_BPS = 100;
    /// @notice Widest creator fee mask: bits 0 to 3 set, allowing creator fees of 0%, 1%, 2% and 3%.
    uint8 public constant MAX_PROJECT_FEE_MASK = 0x0F;
    /// @notice The ERC-1820 interface registry, at the same address on every chain where it is deployed.
    address public constant ERC1820_REGISTRY = 0x1820a4B7618BdE71Dce8cdc73aAB6C95905faD24;
    /// @notice The ERC-1820 interface name hash an ERC-777 token registers itself under: `keccak256("ERC777Token")`.
    bytes32 public constant ERC777_TOKEN_HASH = keccak256("ERC777Token");

    /// @notice A token type: its module implementation, fees, token kind, launch rules and token deployer.
    struct TokenType {
        /// @notice Fee module implementation each market clones when its creator fee is above 0%. Zero for a type with no module.
        address moduleImplementation;
        /// @notice Platform fee on every trade, in basis points (1/10,000). At most `MAX_PROTOCOL_FEE_BPS`.
        uint16 protocolFeeBps;
        /// @notice Bit `n` set allows a creator fee of `n`% (bits 0 to 3, so 0% to 3%).
        uint8 projectFeeMask;
        /// @notice One of the `TOKEN_*` kinds.
        uint8 tokenKind;
        /// @notice When true, only the owner may launch this type, as creator or as caller.
        bool ownerOnly;
        /// @notice When false, new launches of this type revert.
        bool enabled;
        /// @notice Contract that deploys this type's token, through `ITokenDeployer`. Must have code. For `TOKEN_UNIFIED` the
        ///         factory uses its own plain or reward token deployer instead.
        address tokenDeployer;
    }

    /// @notice When true, any ERC-20 contract that is not denied may be chosen as a quote. Listed quotes are allowed either way.
    /// @dev The native coin (address zero) is allowed only when listed. Whether the quote has a usable price is checked by the
    ///      `LaunchCurve` at launch, not here.
    bool public openQuotes;
    /// @notice Token type definition by id. A zero `tokenDeployer` means the id is not set.
    mapping(bytes32 typeId => TokenType definition) public tokenTypes;
    /// @notice Adapter address by id. Zero means new launches may not use that id.
    mapping(bytes32 adapterId => address adapter) public adapters;
    /// @notice Whether new launches may attach a custom Market Hook.
    mapping(address marketHook => bool approved) public approvedMarketHook;
    /// @notice Whether a quote is listed for new launches.
    mapping(address quote => bool listed) public listedQuote;
    /// @notice Whether a quote is blocked from new launches. A denial overrides both listing and `openQuotes`.
    mapping(address quote => bool blocked) public deniedQuote;

    /// @notice A token type was set or replaced. Affects future launches only.
    /// @param typeId Id of the token type.
    /// @param moduleImplementation Fee module implementation the type's markets clone, or zero for none.
    /// @param protocolFeeBps Platform fee on every trade, in basis points (1/10,000).
    /// @param projectFeeMask Allowed creator fees: bit `n` set allows `n`%.
    /// @param tokenKind One of the `TOKEN_*` kinds.
    /// @param ownerOnly True when only the owner may launch the type.
    /// @param enabled True when new launches of the type are allowed.
    /// @param tokenDeployer Contract that deploys the type's token.
    event TokenTypeSet(
        bytes32 indexed typeId,
        address moduleImplementation,
        uint16 protocolFeeBps,
        uint8 projectFeeMask,
        uint8 tokenKind,
        bool ownerOnly,
        bool enabled,
        address tokenDeployer
    );
    /// @notice An adapter id was pointed at `adapter`.
    /// @param adapterId Id of the adapter.
    /// @param adapter The adapter contract. Zero removes the id for new launches.
    event AdapterSet(bytes32 indexed adapterId, address adapter);
    /// @notice A custom Market Hook was approved or removed for new launches.
    /// @param marketHook The Market Hook contract.
    /// @param approved True when new launches may attach it.
    event MarketHookSet(address indexed marketHook, bool approved);
    /// @notice A quote was listed or unlisted for new launches.
    /// @param quote The quote token, or address zero for the native coin.
    /// @param listed True when the quote is listed.
    event QuoteListed(address indexed quote, bool listed);
    /// @notice A quote was denied or allowed again for new launches.
    /// @param quote The quote token, or address zero for the native coin.
    /// @param denied True when the quote is denied.
    event QuoteDenied(address indexed quote, bool denied);
    /// @notice Open quotes were switched on or off.
    /// @param open True when any non-denied ERC-20 contract may be a quote.
    event OpenQuotesSet(bool open);

    /// @notice Thrown when a setter receives an id, address or token type definition that fails validation.
    error InvalidValue();

    /// @notice Creates an empty registry.
    /// @param owner_ The owner, who manages every list in this registry.
    constructor(address owner_) Ownable(owner_) {}

    /// @notice Sets or replaces a token type for future launches. Owner only.
    /// @dev Reverts with `InvalidValue` on a zero id, a protocol fee above `MAX_PROTOCOL_FEE_BPS`, an empty or too-wide fee mask,
    ///      an unknown token kind, a token deployer with no code, or a module implementation with no code or one that reverts
    ///      on an empty call (so has no `receive` or fallback).
    /// @param typeId Id of the token type. Must not be zero.
    /// @param definition The token type definition.
    function setTokenType(bytes32 typeId, TokenType calldata definition) external onlyOwner {
        if (
            typeId == bytes32(0) || definition.protocolFeeBps > MAX_PROTOCOL_FEE_BPS || definition.projectFeeMask == 0
                || definition.projectFeeMask > MAX_PROJECT_FEE_MASK || definition.tokenKind > TOKEN_UNIFIED
                || definition.tokenDeployer.code.length == 0
                || (definition.moduleImplementation != address(0) && definition.moduleImplementation.code.length == 0)
        ) revert InvalidValue();
        // A market may use the native coin as its quote, and a module that cannot receive it would never be paid its fees.
        if (definition.moduleImplementation != address(0)) {
            (bool receives,) = definition.moduleImplementation.call("");
            if (!receives) revert InvalidValue();
        }
        tokenTypes[typeId] = definition;
        emit TokenTypeSet(
            typeId,
            definition.moduleImplementation,
            definition.protocolFeeBps,
            definition.projectFeeMask,
            definition.tokenKind,
            definition.ownerOnly,
            definition.enabled,
            definition.tokenDeployer
        );
    }

    /// @notice Points an adapter id at an adapter for future launches, or removes it with address zero. Owner only.
    /// @dev Reverts with `InvalidValue` on a zero id. Markets already launched keep the adapter they recorded.
    /// @param adapterId Id of the adapter. Must not be zero.
    /// @param adapter The adapter contract, or address zero to remove the id.
    function setAdapter(bytes32 adapterId, address adapter) external onlyOwner {
        if (adapterId == bytes32(0)) revert InvalidValue();
        adapters[adapterId] = adapter;
        emit AdapterSet(adapterId, adapter);
    }

    /// @notice Approves or removes a custom Market Hook for future launches. Owner only.
    /// @dev Reverts with `InvalidValue` on address zero, or when approving an address with no code.
    /// @param marketHook The Market Hook contract.
    /// @param approved True to approve, false to remove.
    function setMarketHook(address marketHook, bool approved) external onlyOwner {
        if (marketHook == address(0) || (approved && marketHook.code.length == 0)) revert InvalidValue();
        approvedMarketHook[marketHook] = approved;
        emit MarketHookSet(marketHook, approved);
    }

    /// @notice Lists or unlists a quote for future launches. Owner only.
    /// @dev Address zero is the native coin. Reverts with `InvalidValue` when listing a non-zero address with no code.
    /// @param quote The quote token, or address zero for the native coin.
    /// @param listed True to list, false to unlist.
    function setListedQuote(address quote, bool listed) external onlyOwner {
        if (listed && quote != address(0) && quote.code.length == 0) revert InvalidValue();
        listedQuote[quote] = listed;
        emit QuoteListed(quote, listed);
    }

    /// @notice Denies a quote for future launches, or lifts the denial. A denial overrides listing and open quotes. Owner only.
    /// @param quote The quote token, or address zero for the native coin.
    /// @param denied True to deny, false to lift the denial.
    function setDeniedQuote(address quote, bool denied) external onlyOwner {
        deniedQuote[quote] = denied;
        emit QuoteDenied(quote, denied);
    }

    /// @notice Switches open quotes on or off for future launches. Owner only.
    /// @param open True to let any non-denied ERC-20 contract be a quote.
    function setOpenQuotes(bool open) external onlyOwner {
        openQuotes = open;
        emit OpenQuotesSet(open);
    }

    /// @notice Whether a new launch may use `quote`.
    /// @dev False when denied; true when listed; otherwise true only with open quotes on, `quote` a non-zero address with code,
    ///      and `quote` not registered as an ERC-777 token. An ERC-777 token calls its receivers on every transfer, and the fee
    ///      payments to holders and wallets run inside trades; the owner can still list one after review.
    /// @param quote The quote token, or address zero for the native coin.
    /// @return True when a new launch may use `quote`.
    function quoteAllowed(address quote) external view returns (bool) {
        if (deniedQuote[quote]) return false;
        if (listedQuote[quote]) return true;
        return openQuotes && quote != address(0) && quote.code.length != 0 && !_isErc777(quote);
    }

    /// @dev Whether `token` names itself as its own ERC-777 implementer in the ERC-1820 registry, as every ERC-777 token does.
    ///      False on a chain without the registry, or when the registry's reply is not one word.
    function _isErc777(address token) private view returns (bool) {
        if (ERC1820_REGISTRY.code.length == 0) return false;
        (bool ok, bytes memory data) =
            ERC1820_REGISTRY.staticcall(abi.encodeWithSignature("getInterfaceImplementer(address,bytes32)", token, ERC777_TOKEN_HASH));
        return ok && data.length == 32 && abi.decode(data, (address)) == token;
    }
}
