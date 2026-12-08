// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {ReferralRegistry} from "../../../src/fees/ReferralRegistry.sol";

/// @notice Settles one question: does a plain key signature (a referral passport, a signed buy or launch order) still verify once
///         the signer's wallet carries the account code the app's gas-free trades put on it (EIP-7702)?
///         Every signature check in the contracts goes through OpenZeppelin's SignatureChecker, which asks an address with code
///         through ERC-1271 and never tries the key signature. Needs BASE_RPC (the account code is read from the real chain).
contract Eip7702SignerForkTest is Test {
    /// The only contract the wallet lets an account delegate to (packages/wallet-core/src/signing.ts ALLOWED_DELEGATE).
    address constant ACCOUNT_CODE = 0x000000009B1D0aF20D8C6d0A44e162d11F9b8f00;

    function test_passportAndOrderSignatureFromAWalletWithAccountCode() public {
        string memory rpc = vm.envOr("BASE_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertGt(ACCOUNT_CODE.code.length, 0, "account code not on this chain");

        ReferralRegistry registry = new ReferralRegistry(address(this));
        (address trader, uint256 key) = makeAddrAndKey("trader-with-account-code");
        address referrer = makeAddr("referrer");
        bytes32 digest = registry.passportDigest(trader, referrer);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        bytes memory signature = abi.encodePacked(r, s, v);

        // Control: a wallet with no code. The passport binds.
        uint256 snapshot = vm.snapshotState();
        assertTrue(registry.bindWithPassport(trader, referrer, signature), "control: plain wallet binds");
        vm.revertToState(snapshot);

        // The same wallet after a gas-free trade: its code is the account code (run in the wallet's own context, as a delegation does).
        vm.etch(trader, ACCOUNT_CODE.code);
        // Control: someone else's signature over the same digest must not pass, or the check would prove nothing.
        (, uint256 otherKey) = makeAddrAndKey("someone-else");
        (uint8 ov, bytes32 or_, bytes32 os) = vm.sign(otherKey, digest);
        assertFalse(this.check(trader, digest, abi.encodePacked(or_, os, ov)), "control: another key's signature is refused");
        bool valid = this.check(trader, digest, signature);
        console2.log("plain key signature valid with account code:", valid);
        bool bound;
        try registry.bindWithPassport(trader, referrer, signature) returns (bool ok) {
            bound = ok;
        } catch {}
        console2.log("passport bound with account code:", bound);
        // Recorded, not assumed: the assertion states what the chain answered when this was written.
        assertEq(valid, bound, "the registry follows the signature check");
        emit log_named_string("VERDICT", valid ? "signatures verify with the account code" : "signatures FAIL with the account code");
    }

    function check(address signer, bytes32 digest, bytes memory signature) external view returns (bool) {
        return SignatureChecker.isValidSignatureNow(signer, digest, signature);
    }
}
