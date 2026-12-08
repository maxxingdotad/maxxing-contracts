// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Create3} from "@openzeppelin/contracts/utils/Create3.sol";

/// @title SameAddress
/// @notice Deploys a contract with CREATE3 at an address that depends only on the caller and a salt, never on the contract's code or
///         constructor inputs. When this contract sits at one address on every chain, one deploy wallet gets the same address for
///         a contract everywhere.
/// @dev Anyone may deploy. The caller is mixed into the salt, so no one can take an address reserved for another wallet. Each
///      (caller, salt) pair can be used once per chain.
contract SameAddress {
    /// @notice Deploys `code` at the address `addressOf(msg.sender, salt)` returns. Sends no value.
    /// @dev Reverts when `code` is empty, the salt was already used, or the contract's constructor reverts.
    /// @param salt The caller's salt.
    /// @param code The contract's creation code, constructor inputs included.
    /// @return The new contract.
    function deploy(bytes32 salt, bytes calldata code) external returns (address) {
        return Create3.deploy(0, _salt(msg.sender, salt), code);
    }

    /// @notice Where `caller` deploys with `salt`. The same on every chain where this contract has the same address.
    /// @param caller The deploying account.
    /// @param salt The caller's salt.
    /// @return The address.
    function addressOf(address caller, bytes32 salt) external view returns (address) {
        return Create3.computeAddress(_salt(caller, salt));
    }

    /// @dev The salt passed to CREATE3.
    /// @param caller The deploying account.
    /// @param salt The caller's salt.
    /// @return The combined salt.
    function _salt(address caller, bytes32 salt) private pure returns (bytes32) {
        return keccak256(abi.encode(caller, salt));
    }
}
