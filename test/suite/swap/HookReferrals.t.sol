// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev A bare swap router for native-coin buys that passes hook data through and reports a chosen wallet as `msgSender()`.
contract DataRouter is IUnlockCallback {
    IPoolManager public immutable pm;
    address public msgSender;

    constructor(IPoolManager pm_) {
        pm = pm_;
    }

    function buy(PoolKey calldata key, uint256 amountIn, bytes calldata data, address wallet) external payable returns (uint256) {
        msgSender = wallet;
        bytes memory result = pm.unlock(abi.encode(key, amountIn, data, wallet));
        msgSender = address(0);
        return abi.decode(result, (uint256));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm), "pool manager only");
        (PoolKey memory key, uint256 amountIn, bytes memory data, address wallet) = abi.decode(raw, (PoolKey, uint256, bytes, address));
        pm.sync(key.currency0);
        pm.settle{value: amountIn}();
        BalanceDelta delta = pm.swap(key, SwapParams(true, -int256(amountIn), TickMath.MIN_SQRT_PRICE + 1), data);
        uint256 out = uint256(uint128(delta.amount1()));
        // The tokens go to the wallet, or to a dead address when the router reports nobody.
        pm.take(key.currency1, wallet == address(0) ? address(0xdead) : wallet, out);
        return abi.encode(out);
    }
}

/// @dev Referrals through hook data: the unsigned tag, the signed referral, who counts as the trader, and what a bound referrer
///      does to either.
contract HookReferralsTest is SwapBase {
    address internal token;
    DataRouter internal router;
    uint256 internal amount;
    address internal signer;
    uint256 internal signerKey;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 0, "HOOKREF");
        router = new DataRouter(manager);
        amount = _unitOf(QuoteKind.Native) * 5;
        (signer, signerKey) = makeAddrAndKey("signer");
        vm.deal(address(this), 100 ether);
    }

    function _tag(address referrer) internal view returns (bytes memory) {
        return abi.encode(d.hook.REFERRAL_TAG(), referrer);
    }

    function _trade(bytes memory data, address wallet) internal returns (TradeEvent memory e) {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.recordLogs();
        router.buy{value: amount}(key, amount, data, wallet);
        e = _lastTradeEvent(vm.getRecordedLogs());
        assertTrue(e.found && e.isBuy);
    }

    /// @dev Level 1's share of a platform fee at the default split.
    function _level1(uint256 platform) internal pure returns (uint256) {
        return platform * 5_000 / BPS * 6_000 / BPS;
    }

    function _owed(address who) internal view returns (uint256) {
        return d.ledger.quoteOwed(address(0), who);
    }

    // ---------------------------------------------------------------- the unsigned tag

    function test_anUntrustedRouterCannotNameAReferrer() public {
        TradeEvent memory e = _trade(_tag(bob), alice);
        assertEq(e.trader, address(router), "no trusted router: the swap sender is reported");
        assertEq(e.referrer, address(0));
        assertEq(_owed(bob), 0);
    }

    function test_aTrustedRouterNamesTheTraderAndTheTagNamesTheReferrer() public {
        vm.prank(owner);
        d.hook.setTrustedRouter(address(router), true);
        TradeEvent memory e = _trade(_tag(bob), alice);
        assertEq(e.trader, alice);
        assertEq(e.referrer, bob);
        assertEq(_owed(bob), _level1(e.platformFee), "the named referrer is level 1 when the trader has none bound");
    }

    function test_aBoundReferrerWinsOverTheTag() public {
        vm.prank(owner);
        d.hook.setTrustedRouter(address(router), true);
        vm.prank(alice);
        d.referrals.bind(carol);
        TradeEvent memory e = _trade(_tag(bob), alice);
        assertEq(e.referrer, bob, "the event shows what the data named");
        assertEq(_owed(carol), _level1(e.platformFee));
        assertEq(_owed(bob), 0);
    }

    function test_aBadTagIsIgnored() public {
        vm.prank(owner);
        d.hook.setTrustedRouter(address(router), true);
        // 65 bytes, and an address word with high bits set.
        TradeEvent memory e = _trade(abi.encodePacked(_tag(bob), uint8(1)), alice);
        assertEq(e.referrer, address(0));
        assertEq(e.trader, alice, "the trader is still the router's wallet");
        e = _trade(abi.encode(d.hook.REFERRAL_TAG(), uint256(uint160(bob)) | (uint256(1) << 200)), alice);
        assertEq(e.referrer, address(0));
        // A different first word.
        e = _trade(abi.encode(bytes32(uint256(1)), bob), alice);
        assertEq(e.referrer, address(0));
        assertEq(_owed(bob), 0);
    }

    function test_aTrustedRouterThatReportsNobodyDropsTheReferrer() public {
        vm.prank(owner);
        d.hook.setTrustedRouter(address(router), true);
        // The mock reports the wallet it was given; zero means nobody, so the trader is unknown and a referrer needs a trader.
        TradeEvent memory e = _trade(_tag(bob), address(0));
        assertEq(e.trader, address(router), "the swap sender is shown when no wallet is reported");
        assertEq(e.referrer, address(0));
        assertEq(_owed(bob), 0);
    }

    // ---------------------------------------------------------------- the signed referral

    function _signedData(uint256 key, address trader, address referrer, int256 amountSpecified, uint256 nonce, uint256 deadline)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = d.hook.referralDigest(trader, referrer, address(router), _marketId(token), true, amountSpecified, nonce, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encode(d.hook.SIGNED_REFERRAL_TAG(), trader, referrer, nonce, deadline, abi.encodePacked(r, s, v));
    }

    function test_aSignedReferralNamesTheTraderAndTheReferrerEvenFromAnUntrustedRouter() public {
        bytes memory data = _signedData(signerKey, signer, bob, -int256(amount), 0, vm.getBlockTimestamp() + 1 hours);
        TradeEvent memory e = _trade(data, alice);
        assertEq(e.trader, signer);
        assertEq(e.referrer, bob);
        assertEq(_owed(bob), _level1(e.platformFee));
        assertEq(d.hook.referralNonce(signer), 1, "the signature's nonce is used up");
    }

    function test_aSignedReferralCannotBeReplayed() public {
        bytes memory data = _signedData(signerKey, signer, bob, -int256(amount), 0, vm.getBlockTimestamp() + 1 hours);
        _trade(data, alice);
        _next();
        uint256 bobBefore = _owed(bob);
        TradeEvent memory e = _trade(data, alice);
        assertEq(e.trader, address(router), "the replay names nobody and the trade still goes through");
        assertEq(e.referrer, address(0));
        assertEq(_owed(bob), bobBefore);
        assertEq(d.hook.referralNonce(signer), 1);
    }

    function test_aSignedReferralNeedsItsCurrentNonceAndAFutureDeadline() public {
        bytes memory wrongNonce = _signedData(signerKey, signer, bob, -int256(amount), 5, vm.getBlockTimestamp() + 1 hours);
        assertEq(_trade(wrongNonce, alice).referrer, address(0));
        _next();
        bytes memory late = _signedData(signerKey, signer, bob, -int256(amount), 0, vm.getBlockTimestamp() - 1);
        assertEq(_trade(late, alice).referrer, address(0));
        _next();
        // A deadline equal to now is still good.
        bytes memory onTime = _signedData(signerKey, signer, bob, -int256(amount), 0, vm.getBlockTimestamp());
        assertEq(_trade(onTime, alice).referrer, bob);
        assertEq(d.hook.referralNonce(signer), 1);
    }

    function test_aSignedReferralBindsToTheAmountDirectionAndRouter() public {
        // Signed for another amount.
        bytes memory otherAmount = _signedData(signerKey, signer, bob, -int256(amount + 1), 0, vm.getBlockTimestamp() + 1 hours);
        assertEq(_trade(otherAmount, alice).referrer, address(0));
        _next();
        // Signed by someone else.
        (, uint256 otherKey) = makeAddrAndKey("not the signer");
        bytes memory forged = _signedData(otherKey, signer, bob, -int256(amount), 0, vm.getBlockTimestamp() + 1 hours);
        assertEq(_trade(forged, alice).referrer, address(0));
        _next();
        // Signed for another router: the digest names the router that calls the pool manager.
        bytes32 digest = d.hook
        .referralDigest(signer, bob, address(0xbad), _marketId(token), true, -int256(amount), 0, vm.getBlockTimestamp() + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        bytes memory elsewhere =
            abi.encode(d.hook.SIGNED_REFERRAL_TAG(), signer, bob, uint256(0), vm.getBlockTimestamp() + 1 hours, abi.encodePacked(r, s, v));
        assertEq(_trade(elsewhere, alice).referrer, address(0));
        assertEq(d.hook.referralNonce(signer), 0, "no failed attempt used the nonce");
    }

    function test_aSignedReferralBeatsATrustedRouterWallet() public {
        vm.prank(owner);
        d.hook.setTrustedRouter(address(router), true);
        bytes memory data = _signedData(signerKey, signer, bob, -int256(amount), 0, vm.getBlockTimestamp() + 1 hours);
        TradeEvent memory e = _trade(data, alice);
        assertEq(e.trader, signer);
        assertEq(e.referrer, bob);
    }

    function test_aBadSignedReferralFallsBackToTheTrustedRoutersWallet() public {
        vm.prank(owner);
        d.hook.setTrustedRouter(address(router), true);
        bytes memory wrongNonce = _signedData(signerKey, signer, bob, -int256(amount), 9, vm.getBlockTimestamp() + 1 hours);
        TradeEvent memory e = _trade(wrongNonce, alice);
        assertEq(e.trader, alice);
        assertEq(e.referrer, address(0), "the failed signature's referrer is dropped");
    }

    function test_aContractWalletSignsReferralsWithErc1271() public {
        Wallet1271 wallet = new Wallet1271();
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 digest = d.hook.referralDigest(address(wallet), bob, address(router), _marketId(token), true, -int256(amount), 0, deadline);
        wallet.allow(digest);
        bytes memory data = abi.encode(d.hook.SIGNED_REFERRAL_TAG(), address(wallet), bob, uint256(0), deadline, hex"01");
        TradeEvent memory e = _trade(data, alice);
        assertEq(e.trader, address(wallet));
        assertEq(e.referrer, bob);
    }

    function test_malformedSignedDataRevertsTheTrade() public {
        PoolKey memory key = d.adapter.poolKey(token);
        bytes memory shortData = abi.encode(d.hook.SIGNED_REFERRAL_TAG());
        vm.expectRevert(_wrapped(IHooks.afterSwap.selector, ""));
        router.buy{value: amount}(key, amount, shortData, alice);
    }

    function test_theDigestDependsOnTheChainAndTheHook() public {
        bytes32 first = d.hook.referralDigest(signer, bob, address(router), _marketId(token), true, -1, 0, 1);
        vm.chainId(block.chainid + 1);
        assertTrue(first != d.hook.referralDigest(signer, bob, address(router), _marketId(token), true, -1, 0, 1));
    }

    receive() external payable override {}
}

/// @dev A contract wallet that approves one digest, for signed referrals.
contract Wallet1271 {
    bytes32 public okDigest;

    function allow(bytes32 digest) external {
        okDigest = digest;
    }

    function isValidSignature(bytes32 digest, bytes calldata) external view returns (bytes4) {
        return digest == okDigest ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}
