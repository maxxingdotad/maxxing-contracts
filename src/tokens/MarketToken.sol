// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {RewardBase} from "./RewardBase.sol";

/// @title MarketToken
/// @notice Fixed-supply ERC-20 of a single-chain market. Each launch switches on the features it needs: holder rewards, a Social
///         Handle escrow stream, and locks for community takeover votes. A token with no features transfers like a plain ERC-20.
///         Supports burn, EIP-2612 permit and ERC-7572 metadata.
/// @dev Every market's token is a minimal-proxy clone of one implementation, so a launch does not pay to store this code again.
///      The clone carries its fixed settings in its own code, after the 45-byte proxy, as
///      `abi.encode(uint8 features, string name, string symbol, string contractURI)`; none of them is in storage and none can
///      change. The protocol addresses are immutables of the implementation. The clone has no upgrade path. The implementation
///      itself cannot be initialized, and its own `name`, `symbol`, `contractURI` and `features` are meaningless.
///      Reward accounting, vote locks and the exclusion list live in `RewardBase`.
contract MarketToken is RewardBase {
    /// @dev Offset, in the clone's code, of the last byte of the first argument word, which holds the feature set: the 45-byte
    ///      proxy plus 31 bytes.
    uint256 private constant FEATURES_OFFSET = 0x4c;

    /// @notice Fixes the protocol addresses and locks the implementation, so only its clones can be initialized.
    /// @param factory_ The launch factory, the only address that may set a clone's module.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    /// @param takeover_ The community takeover contract, or zero for none.
    constructor(
        address factory_,
        address adapter_,
        address poolManager_,
        address hook_,
        address feeLedger_,
        address router_,
        address takeover_
    ) RewardBase(factory_, adapter_, poolManager_, hook_, feeLedger_, router_, takeover_) {
        _disableInitializers();
    }

    /// @notice Sets up a new clone and mints the whole supply. Runs once, in the transaction that creates the clone.
    /// @dev Reverts with `InvalidValue` when `supply` is zero or above 2^128 - 1, or the clone's feature set has an unknown bit or
    ///      the escrow stream without rewards. Reverts when called a second time. On a token with rewards, a recipient that is not
    ///      an excluded address starts earning with the mint.
    /// @param recipient Receives the whole supply.
    /// @param supply Tokens to mint, in base units (18 decimals). Also the supply cap for reward accounting: the supply never
    ///        grows, so the total supply bounds every balance.
    function initialize(address recipient, uint256 supply) external initializer {
        // The mint comes first, because the checks read the supply cap from the total supply.
        _mint(recipient, supply);
        __RewardBase_init();
    }

    /// @inheritdoc RewardBase
    /// @dev Reads one byte of the clone's own code, so a transfer never decodes the name, symbol or metadata pointer.
    function features() public view override returns (uint8 set) {
        assembly ("memory-safe") {
            mstore(0x00, 0)
            extcodecopy(address(), 0x1f, FEATURES_OFFSET, 0x01)
            set := mload(0x00)
        }
    }

    /// @notice The token name, read from the clone's code.
    /// @return value The name.
    function name() public view override returns (string memory value) {
        (, value,,) = _settings();
    }

    /// @notice The token symbol, read from the clone's code.
    /// @return value The symbol.
    function symbol() public view override returns (string memory value) {
        (,, value,) = _settings();
    }

    /// @notice Where apps find the token's image, description and links (ERC-7572), read from the clone's code. It cannot change.
    /// @return value The metadata pointer, or an empty string when the token was launched without one.
    function contractURI() external view returns (string memory value) {
        (,,, value) = _settings();
    }

    /// @dev Decodes the settings the clone was created with from its own code.
    function _settings() private view returns (uint8, string memory, string memory, string memory) {
        return abi.decode(Clones.fetchCloneArgs(address(this)), (uint8, string, string, string));
    }
}
