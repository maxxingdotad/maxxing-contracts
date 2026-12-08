// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {TokenFeatures} from "./RewardBase.sol";
import {MarketToken} from "./MarketToken.sol";

/// @title ITokenDeployer
/// @notice What the launch factory calls to create a market's token. Each token type in the launch registry names its deployer, so
///         a new token contract can be added by registering a new deployer and type, without changing the factory.
interface ITokenDeployer {
    /// @notice Creates a token and mints `supply` to `recipient`.
    /// @param name The token name.
    /// @param symbol The token symbol.
    /// @param recipient Receives the minted supply.
    /// @param supply Tokens to mint, in base units (18 decimals).
    /// @param data Deployer-specific options, such as the token's features, its metadata pointer or a salt.
    /// @return token The new token.
    function deployToken(string calldata name, string calldata symbol, address recipient, uint256 supply, bytes calldata data)
        external
        returns (address token);
}

/// @title DeployerSalt
/// @notice The CREATE2 salt a token deployer uses for a caller's chosen salt.
/// @dev The salt is bound to the caller, so only the caller that will launch a token can create it at its predicted address. A
///      salt anyone could use would let a watcher of a pending launch deploy a token of their own at that address first, which
///      makes the launch revert and leaves a look-alike token where the creator announced theirs.
library DeployerSalt {
    /// @notice The salt the clone is created with.
    /// @param caller The account calling `deployToken` (the launch factory for markets).
    /// @param salt The salt the caller chose.
    /// @return The CREATE2 salt.
    function forCaller(address caller, bytes32 salt) internal pure returns (bytes32) {
        return keccak256(abi.encode(caller, salt));
    }
}

/// @title MarketTokenDeployer
/// @notice Creates `MarketToken`s as minimal-proxy clones of one implementation, each with its features, name, symbol and metadata
///         pointer fixed in the clone's code, at a CREATE2 address when a salt is given.
/// @dev Anyone may call. Only a token created by the launch factory can ever get a fee module, because the implementation lets
///      only the factory set one. A chosen address is reserved to the caller (see `DeployerSalt`) and also depends on the token's
///      features, name, symbol and metadata pointer.
contract MarketTokenDeployer is ITokenDeployer {
    /// @notice Longest accepted metadata pointer (`contractURI`), in bytes.
    uint256 public constant MAX_CONTRACT_URI_BYTES = TokenFeatures.MAX_CONTRACT_URI_BYTES;

    /// @notice The implementation every clone runs. It cannot be initialized or used as a token itself.
    address public immutable implementation;

    /// @notice Thrown when the metadata pointer is longer than `MAX_CONTRACT_URI_BYTES`.
    error ContractURITooLong();

    /// @notice Deploys the token implementation with the protocol addresses every clone shares.
    /// @dev No address is checked.
    /// @param factory_ The launch factory, the only address that may set a token's module.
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
    ) {
        implementation = address(new MarketToken(factory_, adapter_, poolManager_, hook_, feeLedger_, router_, takeover_));
    }

    /// @notice The address a clone created by `caller` with `salt` and these settings lands on.
    /// @dev Every argument is part of the address: a different feature set, name, symbol or metadata pointer gives another one.
    /// @param caller The account that will call `deployToken`.
    /// @param salt The non-zero salt it will pass.
    /// @param features The token's feature set (see `TokenFeatures`).
    /// @param name The token name.
    /// @param symbol The token symbol.
    /// @param contractURI The token's metadata pointer.
    /// @return The predicted address.
    function predict(
        address caller,
        bytes32 salt,
        uint8 features,
        string calldata name,
        string calldata symbol,
        string calldata contractURI
    ) external view returns (address) {
        return Clones.predictDeterministicAddressWithImmutableArgs(
            implementation, abi.encode(features, name, symbol, contractURI), DeployerSalt.forCaller(caller, salt)
        );
    }

    /// @inheritdoc ITokenDeployer
    /// @dev `data` is `abi.encode(uint8 features, string contractURI, bytes32 salt)`. A zero salt gives an ordinary clone; any other
    ///      salt gives a CREATE2 clone at the address `predict` returns for the caller, and reverts when the caller has already
    ///      used it with the same settings. The clone is initialized in this call and the whole `supply` goes to `recipient`.
    ///      Reverts with `ContractURITooLong` when the metadata pointer is longer than `MAX_CONTRACT_URI_BYTES`. Also reverts when
    ///      `data` does not decode, when the name, symbol and metadata pointer together do not fit in a clone's code, and, with the
    ///      token's `InvalidValue`, when `supply` is zero or above 2^128 - 1 or `features` has an unknown bit or the escrow stream
    ///      without rewards.
    function deployToken(string calldata name, string calldata symbol, address recipient, uint256 supply, bytes calldata data)
        external
        returns (address token)
    {
        (uint8 features, string memory contractURI, bytes32 salt) = abi.decode(data, (uint8, string, bytes32));
        if (bytes(contractURI).length > MAX_CONTRACT_URI_BYTES) revert ContractURITooLong();
        bytes memory args = abi.encode(features, name, symbol, contractURI);
        token = salt == bytes32(0)
            ? Clones.cloneWithImmutableArgs(implementation, args)
            : Clones.cloneDeterministicWithImmutableArgs(implementation, args, DeployerSalt.forCaller(msg.sender, salt));
        MarketToken(token).initialize(recipient, supply);
    }
}
