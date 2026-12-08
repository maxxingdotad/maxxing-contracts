// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {OFTUpgradeable} from "@layerzerolabs/oft-evm-upgradeable/contracts/oft/OFTUpgradeable.sol";
import {SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {RewardBase} from "./RewardBase.sol";

/// @title PvEToken
/// @notice One chain's token of an omnichain (PvE) coin: a LayerZero OFT with a 0.2% bridge fee and the features its launch
///         switched on (holder rewards, a Social Handle escrow stream, locks for community takeover votes).
/// @dev Every chain mints the same per-chain supply at launch, so a coin on N chains has N times that supply in total.
///      `totalSupply` reports that coin-wide total on every chain; `localSupply` is what exists on this chain. Bridging burns on the
///      source chain and mints on the destination. `PveTokenDeployer` sets the peers, libraries and verifiers, then clears the
///      LayerZero delegate and renounces ownership in the same transaction, so the bridge configuration can never change.
///      Every coin on a chain is a minimal-proxy clone of one implementation, which itself cannot be initialised. The endpoint,
///      the bridge fee receiver and the protocol addresses are immutables of that implementation, shared by every clone on the
///      chain. The name, symbol, feature set and metadata pointer are kept in storage, because the clone's code must be the same
///      on every chain for the coin to have one address. The bridge fee receiver earns no rewards, like the protocol addresses.
contract PvEToken is OFTUpgradeable, RewardBase {
    /// @notice Bridge fee, in basis points (1/10,000) of the amount sent. It is paid to `bridgeFeeTo` on the source chain, not burned.
    uint16 public constant BRIDGE_FEE_BPS = 20;
    /// @notice LayerZero endpoint id of Solana, whose addresses use all 32 bytes.
    uint32 public constant SOLANA_EID = 30_168;

    /// @notice Receives the bridge fee on this chain.
    address public immutable bridgeFeeTo;
    /// @notice How many chains the coin lives on, this one included.
    uint256 public chainCount;
    /// @notice The most that can exist on this chain at once, in base units: the per-chain supply times `chainCount`, which is the
    ///         whole coin.
    uint256 public localCap;
    /// @notice Tokens destroyed on this chain with `burn` or `burnFrom`, in base units. Bridge sends are not counted.
    uint256 public burned;

    /// @dev The metadata pointer (ERC-7572), written once when the clone is set up.
    string private _contractURI;

    /// @notice Thrown when a delivery would take this chain's supply above `localCap`. The LayerZero message stays retryable.
    error SupplyCapReached();
    /// @notice Thrown when a send names a zero recipient, or one for an EVM chain that does not fit in 20 bytes.
    error InvalidRecipient();

    /// @notice Fixes the endpoint, the bridge fee receiver and the protocol addresses, and locks the implementation, so only its
    ///         clones can be initialized.
    /// @dev Reverts with `InvalidValue` when `bridgeFeeTo_` is zero.
    /// @param endpoint_ This chain's LayerZero endpoint.
    /// @param bridgeFeeTo_ Receives the bridge fee. Must not be zero.
    /// @param factory_ The launch factory, the only address that may set a clone's module.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    /// @param takeover_ The community takeover contract, or zero for none.
    constructor(
        address endpoint_,
        address bridgeFeeTo_,
        address factory_,
        address adapter_,
        address poolManager_,
        address hook_,
        address feeLedger_,
        address router_,
        address takeover_
    ) OFTUpgradeable(endpoint_) RewardBase(factory_, adapter_, poolManager_, hook_, feeLedger_, router_, takeover_) {
        if (bridgeFeeTo_ == address(0)) revert InvalidValue();
        bridgeFeeTo = bridgeFeeTo_;
        _disableInitializers();
    }

    /// @notice Sets up a new clone and mints this chain's supply. Runs once, in the transaction that creates the clone.
    /// @dev Reverts with `InvalidValue` when `chainSupply * chainCount_` is zero or above 2^128 - 1, or `features_` has an unknown
    ///      bit or the escrow stream without rewards, and with `ContractURITooLong` when `contractURI_` is longer than
    ///      `MAX_CONTRACT_URI_BYTES`. On a token with rewards, a recipient that is not an excluded address starts earning with the
    ///      mint.
    /// @param name_ The token name.
    /// @param symbol_ The token symbol.
    /// @param recipient Receives this chain's supply (the launch factory).
    /// @param chainSupply Tokens minted on this chain, in base units (18 decimals).
    /// @param owner_ The temporary owner and LayerZero delegate (the deployer), which configures the bridge and then gives up both.
    /// @param chainCount_ How many chains the coin lives on, this one included.
    /// @param features_ The token's feature set (see `TokenFeatures`).
    /// @param contractURI_ The token's metadata pointer, or an empty string for none.
    function initialize(
        string calldata name_,
        string calldata symbol_,
        address recipient,
        uint256 chainSupply,
        address owner_,
        uint256 chainCount_,
        uint8 features_,
        string calldata contractURI_
    ) external initializer {
        if (bytes(contractURI_).length > MAX_CONTRACT_URI_BYTES) revert ContractURITooLong();
        __Ownable_init(owner_);
        __OFT_init(name_, symbol_, owner_);
        _storedFeatures = features_;
        chainCount = chainCount_;
        // The supply cap for reward accounting is `totalSupply()`, which reports `localCap`.
        localCap = chainSupply * chainCount_;
        __RewardBase_init();
        if (bytes(contractURI_).length != 0) _contractURI = contractURI_;
        _mint(recipient, chainSupply);
    }

    /// @notice Where apps find the token's image, description and links (ERC-7572). It cannot change.
    /// @return The metadata pointer, or an empty string when the token was launched without one.
    function contractURI() external view returns (string memory) {
        return _contractURI;
    }

    /// @notice The whole coin's supply at launch, across all chains. Every chain reports the same figure, and it does not fall when
    ///         tokens are burned; `burned` records burns on this chain.
    /// @return The coin-wide supply, in base units.
    function totalSupply() public view override returns (uint256) {
        return localCap;
    }

    /// @notice Tokens that exist on this chain right now.
    /// @return This chain's supply, in base units.
    function localSupply() external view returns (uint256) {
        return super.totalSupply();
    }

    /// @notice Burns the caller's tokens on this chain and adds them to `burned`. `totalSupply` does not change.
    /// @param amount Tokens to burn, in base units.
    function burn(uint256 amount) public override {
        burned += amount;
        super.burn(amount);
    }

    /// @notice Burns `account`'s tokens on this chain, using the caller's allowance, and adds them to `burned`. `totalSupply` does
    ///         not change.
    /// @param account The holder whose tokens are burned.
    /// @param amount Tokens to burn, in base units.
    function burnFrom(address account, uint256 amount) public override {
        burned += amount;
        super.burnFrom(account, amount);
    }

    /// @dev Removes dust from the amount, then takes `BRIDGE_FEE_BPS` of it (also dust-free, rounded down) as the bridge fee. The
    ///      recipient receives the rest. Reverts when that is below `minAmountLD`.
    function _debitView(uint256 amountLD, uint256 minAmountLD, uint32 dstEid)
        internal
        view
        override
        returns (uint256 amountSentLD, uint256 amountReceivedLD)
    {
        amountSentLD = _removeDust(amountLD);
        amountReceivedLD = amountSentLD - _removeDust(amountSentLD * BRIDGE_FEE_BPS / 10_000);
        if (amountReceivedLD < minAmountLD) revert SlippageExceeded(amountReceivedLD, minAmountLD);
        dstEid;
    }

    /// @dev The fee moves to `bridgeFeeTo` as an ordinary transfer; only the amount the recipient receives is burned here. Both go
    ///      through `_update`, so voting locks apply to a bridge send.
    function _debit(address from, uint256 amountLD, uint256 minAmountLD, uint32 dstEid)
        internal
        override
        returns (uint256 amountSentLD, uint256 amountReceivedLD)
    {
        (amountSentLD, amountReceivedLD) = _debitView(amountLD, minAmountLD, dstEid);
        uint256 fee = amountSentLD - amountReceivedLD;
        if (fee != 0) _transfer(from, bridgeFeeTo, fee);
        _burn(from, amountReceivedLD);
    }

    /// @dev Caps this chain's supply at `localCap`. A reverting delivery stays retryable at the endpoint.
    function _credit(address to, uint256 amountLD, uint32 srcEid) internal override returns (uint256) {
        if (super.totalSupply() + amountLD > localCap) revert SupplyCapReached();
        return super._credit(to, amountLD, srcEid);
    }

    /// @dev An EVM recipient must fit in 20 bytes, so its upper 12 bytes must be zero; otherwise the destination would truncate it
    ///      and mint to a different address. Solana recipients use all 32 bytes. A zero recipient is refused on every chain: the
    ///      destination would credit the burn address, so the sender's tokens would be lost.
    function _buildMsgAndOptions(SendParam calldata sendParam, uint256 amountLD)
        internal
        view
        override
        returns (bytes memory message, bytes memory options)
    {
        if (sendParam.to == bytes32(0) || (sendParam.dstEid != SOLANA_EID && uint256(sendParam.to) >> 160 != 0)) {
            revert InvalidRecipient();
        }
        return super._buildMsgAndOptions(sendParam, amountLD);
    }

    /// @dev The bridge fee receiver earns no rewards.
    function _alsoExcluded() internal view override returns (address) {
        return bridgeFeeTo;
    }

    /// @dev Resolves the two inherited definitions in favor of `RewardBase._update`.
    function _update(address from, address to, uint256 value) internal override(ERC20Upgradeable, RewardBase) {
        super._update(from, to, value);
    }
}
