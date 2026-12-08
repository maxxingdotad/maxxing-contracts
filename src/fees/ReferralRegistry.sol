// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/// @title ReferralRegistry
/// @notice The referral graph that fee splits read up to three levels deep. A trader binds a referrer once and for good: directly,
///         through a contract the owner trusts, or with a signed passport that is valid on every chain.
/// @dev The owner can only choose which contracts may bind on a trader's behalf; no one can change or remove a binding.
contract ReferralRegistry is Ownable {
    /// @notice The referrer bound to a trader. Zero when none is bound.
    mapping(address trader => address referrer) public referrerOf;
    /// @notice Whether a contract may bind referrals on a trader's behalf through `tryBind`.
    mapping(address binder => bool authorized) public authorizedBinder;

    /// @notice A trader's referrer was bound for good.
    /// @param trader The trader.
    /// @param referrer The referrer.
    event ReferralBound(address indexed trader, address indexed referrer);
    /// @notice A contract was allowed or barred from binding on traders' behalf.
    /// @param binder The contract.
    /// @param authorized Whether the binder may bind referrals.
    event AuthorizedBinderSet(address indexed binder, bool authorized);

    /// @notice Thrown when `tryBind` is called by someone other than the trader or an authorized binder.
    error Unauthorized();
    /// @notice Thrown when a referrer is zero, is the trader, or would make a loop; also when a binder address is zero or batch
    ///         lists differ in length.
    error InvalidReferrer();
    /// @notice Thrown when `bind` is called by a trader who already has a referrer.
    error AlreadyBound();
    /// @notice Thrown when a passport signature is not the trader's.
    error InvalidPassport();

    /// @notice Creates an empty referral registry.
    /// @param owner_ The owner, who manages the authorized binders.
    constructor(address owner_) Ownable(owner_) {}

    /// @notice Allows or bars a contract from binding referrals on a trader's behalf.
    /// @dev Only the owner. Reverts with `InvalidReferrer` for the zero address.
    /// @param binder The contract.
    /// @param authorized Whether the binder may bind referrals.
    function setAuthorizedBinder(address binder, bool authorized) external onlyOwner {
        if (binder == address(0)) revert InvalidReferrer();
        authorizedBinder[binder] = authorized;
        emit AuthorizedBinderSet(binder, authorized);
    }

    /// @notice Binds the caller to `referrer`, once and for good.
    /// @dev Reverts with `InvalidReferrer` when `referrer` is zero, the caller, or would make a loop, and with `AlreadyBound` when
    ///      the caller already has a referrer.
    /// @param referrer The referrer.
    function bind(address referrer) external {
        if (referrer == address(0) || referrer == msg.sender || _createsCycle(msg.sender, referrer)) revert InvalidReferrer();
        if (referrerOf[msg.sender] != address(0)) revert AlreadyBound();
        referrerOf[msg.sender] = referrer;
        emit ReferralBound(msg.sender, referrer);
    }

    /// @notice Binds `trader` to `referrer` when possible, and returns false instead of reverting when not.
    /// @dev Callable by the trader or an authorized binder; anyone else gets `Unauthorized`. Returns false when either address is
    ///      zero, `referrer` is the trader, the trader is already bound, or the binding would make a loop.
    /// @param trader The trader.
    /// @param referrer The referrer.
    /// @return bound True when the referral was bound.
    function tryBind(address trader, address referrer) external returns (bool bound) {
        if (msg.sender != trader && !authorizedBinder[msg.sender]) revert Unauthorized();
        if (trader == address(0) || referrer == address(0) || referrer == trader) return false;
        return _bindIfFree(trader, referrer);
    }

    /// @notice Binds `trader` to `referrer` using the trader's passport signature over `passportDigest(trader, referrer)`.
    /// @dev Anyone may submit it. Accepts ECDSA signatures and ERC-1271 contract wallets. Reverts with `InvalidReferrer` when an
    ///      address is zero or `referrer` is the trader, and with `InvalidPassport` on a bad signature. Returns false when the trader
    ///      is already bound or the binding would make a loop. A passport has no nonce or expiry: it stays usable until the trader
    ///      is bound, and it is valid on every chain.
    /// @param trader The trader who signed.
    /// @param referrer The referrer named in the passport.
    /// @param signature The trader's signature.
    /// @return bound True when the referral was bound.
    function bindWithPassport(address trader, address referrer, bytes calldata signature) public returns (bool bound) {
        if (trader == address(0) || referrer == address(0) || referrer == trader) revert InvalidReferrer();
        if (!SignatureChecker.isValidSignatureNow(trader, passportDigest(trader, referrer), signature)) revert InvalidPassport();
        return _bindIfFree(trader, referrer);
    }

    /// @notice Binds many traders from their passports. A trader already bound, or a binding that would loop, is skipped.
    /// @dev Reverts on lists of different lengths and on any invalid passport, as `bindWithPassport` does.
    /// @param traders The traders.
    /// @param referrers The referrer named in each trader's passport.
    /// @param signatures Each trader's signature.
    /// @return bound How many referrals were bound.
    function bindManyWithPassports(address[] calldata traders, address[] calldata referrers, bytes[] calldata signatures)
        external
        returns (uint256 bound)
    {
        if (traders.length != referrers.length || traders.length != signatures.length) revert InvalidReferrer();
        for (uint256 i; i < traders.length; ++i) {
            if (bindWithPassport(traders[i], referrers[i], signatures[i])) ++bound;
        }
    }

    /// @notice The EIP-712 digest a trader signs to bind `referrer`.
    /// @dev The domain has a name, version and salt but no chain id or verifying contract, on purpose, so one passport binds the
    ///      same referral on every chain.
    /// @param trader The trader.
    /// @param referrer The referrer.
    /// @return The digest the trader signs.
    function passportDigest(address trader, address referrer) public pure returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,bytes32 salt)"),
                keccak256("Global Referral Passport"),
                keccak256("1"),
                keccak256("protocol/referral/passport/v1")
            )
        );
        bytes32 structHash = keccak256(abi.encode(keccak256("ReferralPassport(address trader,address referrer)"), trader, referrer));
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    /// @notice The three referral levels above `trader`, using `fallbackReferrer` as the first level when the trader has none
    ///         bound. Does not bind anything.
    /// @dev Each level is the bound referrer of the one below. The walk stops at a missing level or at an address already seen
    ///      (the trader or a lower level), so no one is paid twice for one trade. A zero trader uses `fallbackReferrer` directly.
    /// @param trader The trader, or zero when unknown.
    /// @param fallbackReferrer Used as the first level when the trader has no referrer bound, or zero.
    /// @return l1 The first-level referrer, or zero.
    /// @return l2 The second-level referrer, or zero.
    /// @return l3 The third-level referrer, or zero.
    function resolveLevels(address trader, address fallbackReferrer) public view returns (address l1, address l2, address l3) {
        l1 = trader != address(0) ? referrerOf[trader] : address(0);
        if (l1 == address(0)) l1 = fallbackReferrer;
        if (l1 == address(0) || l1 == trader) return (address(0), address(0), address(0));

        address parent = referrerOf[l1];
        if (parent == address(0) || parent == trader || parent == l1) return (l1, address(0), address(0));
        l2 = parent;

        address grand = referrerOf[l2];
        if (grand == address(0) || grand == trader || grand == l1 || grand == l2) return (l1, l2, address(0));
        l3 = grand;
    }

    /// @dev Binds a referrer unless the trader has one or it would make a loop.
    /// @param trader The trader.
    /// @param referrer The referrer, not zero.
    /// @return True when it was bound.
    function _bindIfFree(address trader, address referrer) private returns (bool) {
        if (referrerOf[trader] != address(0) || _createsCycle(trader, referrer)) return false;
        referrerOf[trader] = referrer;
        emit ReferralBound(trader, referrer);
        return true;
    }

    /// @dev Walks up to 16 levels up from the referrer looking for the trader.
    /// @param trader The trader.
    /// @param referrer The proposed referrer.
    /// @return True when binding would close a loop within 16 levels.
    function _createsCycle(address trader, address referrer) private view returns (bool) {
        address cursor = referrer;
        // The walk is bounded to cap gas. Payouts read only three levels and `resolveLevels` stops at a repeated address, so a
        // longer loop cannot affect a fee split.
        for (uint256 i; i < 16; ++i) {
            if (cursor == address(0)) return false;
            if (cursor == trader) return true;
            cursor = referrerOf[cursor];
        }
        return false;
    }
}
