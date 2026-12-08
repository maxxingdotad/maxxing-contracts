// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {SwapBase} from "./SwapBase.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";

/// @dev A quote token with EIP-2612 permits.
contract PermitQuote is ERC20Permit {
    constructor() ERC20("Permit quote", "PQ") ERC20Permit("Permit quote") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev A contract wallet that accepts one fixed digest, for ERC-1271 signed orders.
contract OneDigestWallet is IERC1271 {
    bytes32 public okDigest;

    function allow(bytes32 digest) external {
        okDigest = digest;
    }

    function isValidSignature(bytes32 digest, bytes calldata) external view returns (bytes4) {
        return digest == okDigest ? IERC1271.isValidSignature.selector : bytes4(0xffffffff);
    }
}

/// @dev Signed buy orders (`buyFor`, nonces, `cancelOrders`) and the permit paths of the router.
contract RouterOrdersTest is SwapBase {
    bytes32 private constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    address internal token;
    uint256 internal unit;
    address internal trader;
    uint256 internal traderKey;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "ORDERS");
        unit = _unitOf(QuoteKind.Native);
        (trader, traderKey) = makeAddrAndKey("order trader");
    }

    // ---------------------------------------------------------------- buyFor

    function test_signedBuyDeliversToTheSignerAndTheRelayerPays() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        bytes memory signature = _sign(traderKey, order);
        uint256 relayerBefore = bob.balance;
        vm.recordLogs();
        vm.prank(bob);
        (uint256 spent, uint256 got) = d.router.buyFor{value: order.amountIn}(order, signature);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        assertEq(spent, order.amountIn);
        assertEq(relayerBefore - bob.balance, order.amountIn, "the relayer pays the quote");
        assertEq(ERC20(token).balanceOf(trader), got, "the signer receives the tokens");
        assertEq(ERC20(token).balanceOf(bob), 0);
        assertEq(e.trader, trader, "the signer is the reported trader");
        assertEq(d.router.nonces(trader), 1, "the nonce is used");
    }

    function test_signedBuyBindsTheNamedReferrerToTheSigner() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, carol);
        vm.prank(bob);
        d.router.buyFor{value: order.amountIn}(order, _sign(traderKey, order));
        assertEq(d.referrals.referrerOf(trader), carol);
        assertEq(d.referrals.referrerOf(bob), address(0), "the relayer is not bound");
    }

    function test_signedOrderCannotBeReplayed() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        bytes memory signature = _sign(traderKey, order);
        vm.prank(bob);
        d.router.buyFor{value: order.amountIn}(order, signature);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: order.amountIn}(order, signature);
    }

    function test_signedOrderWithAFutureNonceIsRefusedUntilItsTurn() public {
        MaxxingRouter.BuyOrder memory later = _order(unit * 5, 1, 1, address(0));
        bytes memory laterSignature = _sign(traderKey, later);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: later.amountIn}(later, laterSignature);

        MaxxingRouter.BuyOrder memory first = _order(unit * 5, 1, 0, address(0));
        vm.prank(bob);
        d.router.buyFor{value: first.amountIn}(first, _sign(traderKey, first));
        vm.prank(bob);
        d.router.buyFor{value: later.amountIn}(later, laterSignature);
        assertEq(d.router.nonces(trader), 2);
    }

    function test_cancelOrdersKillsEveryOrderBelowTheNewNonce() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        bytes memory signature = _sign(traderKey, order);
        vm.prank(trader);
        d.router.cancelOrders(5);
        assertEq(d.router.nonces(trader), 5);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: order.amountIn}(order, signature);
        // An order at the new nonce works.
        MaxxingRouter.BuyOrder memory fresh = _order(unit * 5, 1, 5, address(0));
        vm.prank(bob);
        d.router.buyFor{value: fresh.amountIn}(fresh, _sign(traderKey, fresh));
    }

    function test_cancelOrdersNeedsAHigherNonce() public {
        vm.startPrank(trader);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.cancelOrders(0);
        d.router.cancelOrders(3);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.cancelOrders(3);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.cancelOrders(2);
        vm.stopPrank();
    }

    function test_cancelOrdersEmitsAndOnlyAffectsTheCaller() public {
        vm.expectEmit(true, false, false, true, address(d.router));
        emit MaxxingRouter.OrdersCancelled(trader, 7);
        vm.prank(trader);
        d.router.cancelOrders(7);
        assertEq(d.router.nonces(bob), 0);
    }

    function test_signatureFromAnotherKeyIsRefused() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        (, uint256 otherKey) = makeAddrAndKey("someone else");
        bytes memory bad = _sign(otherKey, order);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: order.amountIn}(order, bad);
        // The failed attempt does not burn the nonce for the real signer.
        assertEq(d.router.nonces(trader), 0);
    }

    function test_alteredOrderFieldsInvalidateTheSignature() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        bytes memory signature = _sign(traderKey, order);
        MaxxingRouter.BuyOrder memory changed = order;
        changed.minTokensOut = 2;
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: changed.amountIn}(changed, signature);
        changed = order;
        changed.referrer = bob;
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: changed.amountIn}(changed, signature);
        changed = order;
        changed.token = address(quote18);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: changed.amountIn}(changed, signature);
    }

    function test_expiredOrderIsRefused() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        order.deadline = vm.getBlockTimestamp() - 1;
        bytes memory signature = _sign(traderKey, order);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.Expired.selector);
        d.router.buyFor{value: order.amountIn}(order, signature);
    }

    function test_orderSignedForAnotherRouterOrChainIsRefused() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        bytes memory signature = _sign(traderKey, order);
        // A different chain id changes the domain, so the signature no longer matches.
        vm.chainId(block.chainid + 1);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: order.amountIn}(order, signature);
    }

    function test_orderWithAZeroSignerIsRefused() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        order.trader = address(0);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: order.amountIn}(order, new bytes(65));
    }

    function test_orderMinimumIsEnforcedAndKeepsTheNonceOnRevert() public {
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, type(uint128).max, 0, address(0));
        bytes memory signature = _sign(traderKey, order);
        vm.prank(bob);
        vm.expectPartialRevert(MaxxingRouter.MinimumOutput.selector);
        d.router.buyFor{value: order.amountIn}(order, signature);
        assertEq(d.router.nonces(trader), 0, "a reverted order leaves the nonce unused");
    }

    function test_contractWalletCanSignOrdersWithErc1271() public {
        OneDigestWallet wallet = new OneDigestWallet();
        MaxxingRouter.BuyOrder memory order = _order(unit * 5, 1, 0, address(0));
        order.trader = address(wallet);
        wallet.allow(d.router.buyOrderDigest(order));
        vm.prank(bob);
        (, uint256 got) = d.router.buyFor{value: order.amountIn}(order, hex"01");
        assertEq(ERC20(token).balanceOf(address(wallet)), got);
        // A different order from the same wallet is not approved.
        MaxxingRouter.BuyOrder memory other = _order(unit * 6, 1, 1, address(0));
        other.trader = address(wallet);
        vm.prank(bob);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.buyFor{value: other.amountIn}(other, hex"01");
    }

    function test_signedBuyOnAnErc20QuoteTakesTheQuoteFromTheRelayer() public {
        address token18 = _marketOf(QuoteKind.Dec18, 0, "ORD18");
        uint256 amount = _unitOf(QuoteKind.Dec18) * 4;
        MaxxingRouter.BuyOrder memory order =
            MaxxingRouter.BuyOrder(trader, token18, amount, 1, vm.getBlockTimestamp() + 1 hours, 0, address(0));
        uint256 relayerBefore = quote18.balanceOf(bob);
        bytes memory signature = _sign(traderKey, order);
        vm.prank(bob);
        d.router.buyFor(order, signature);
        assertEq(relayerBefore - quote18.balanceOf(bob), amount);
        assertEq(quote18.balanceOf(trader), 0, "the signer pays nothing");
        assertGt(ERC20(token18).balanceOf(trader), 0);
    }

    // ---------------------------------------------------------------- permits

    function test_buyWithAPermitNeedsNoApproval() public {
        (PermitQuote pq, address permitToken) = _permitMarket();
        uint256 amount = 100 ether;
        pq.mint(trader, amount);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(address(pq), traderKey, trader, address(d.router), amount, deadline);
        vm.prank(trader);
        (uint256 spent, uint256 got) =
            d.router.buyExactInputWithPermit(permitToken, amount, 1, trader, deadline, address(0), deadline, v, r, s);
        assertEq(spent, amount);
        assertEq(pq.balanceOf(trader), 0);
        assertEq(ERC20(permitToken).balanceOf(trader), got);
        assertEq(pq.allowance(trader, address(d.router)), 0, "the permit allowance is used up");
    }

    function test_buyWithABadPermitAndNoAllowanceReverts() public {
        (PermitQuote pq, address permitToken) = _permitMarket();
        uint256 amount = 100 ether;
        pq.mint(trader, amount);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        // Signed for a smaller value than the buy: the permit fails quietly and the transfer then lacks allowance.
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(address(pq), traderKey, trader, address(d.router), amount - 1, deadline);
        vm.prank(trader);
        vm.expectRevert();
        d.router.buyExactInputWithPermit(permitToken, amount, 1, trader, deadline, address(0), deadline, v, r, s);
    }

    function test_aFrontRunPermitDoesNotBlockTheBuy() public {
        (PermitQuote pq, address permitToken) = _permitMarket();
        uint256 amount = 100 ether;
        pq.mint(trader, amount);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(address(pq), traderKey, trader, address(d.router), amount, deadline);
        // Someone submits the permit first: the buy's own permit call then fails, but the allowance is already there.
        pq.permit(trader, address(d.router), amount, deadline, v, r, s);
        vm.prank(trader);
        (uint256 spent,) = d.router.buyExactInputWithPermit(permitToken, amount, 1, trader, deadline, address(0), deadline, v, r, s);
        assertEq(spent, amount);
    }

    function test_permitIsSkippedForANativeQuote() public {
        vm.prank(alice);
        (uint256 spent,) =
            d.router.buyExactInputWithPermit{value: unit}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0), 0, 0, 0, 0);
        assertEq(spent, unit);
    }

    function test_sellWithAPermitOnTheMarketToken() public {
        // The trader buys, gives no approval, and sells with a permit signed for the router.
        vm.deal(trader, 10 ether);
        vm.prank(trader);
        (, uint256 got) = d.router.buyExactInput{value: unit * 10}(token, unit * 10, 1, trader, vm.getBlockTimestamp(), address(0));
        _next();
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(token, traderKey, trader, address(d.router), got, deadline);
        uint256 before = trader.balance;
        vm.prank(trader);
        (uint256 sold, uint256 out) = d.router.sellExactInputWithPermit(token, got, 1, trader, deadline, deadline, v, r, s);
        assertEq(sold, got);
        assertEq(trader.balance - before, out);
        assertEq(ERC20(token).balanceOf(trader), 0);
    }

    function test_sellWithABadPermitAndNoAllowanceReverts() public {
        vm.deal(trader, 10 ether);
        vm.prank(trader);
        (, uint256 got) = d.router.buyExactInput{value: unit * 10}(token, unit * 10, 1, trader, vm.getBlockTimestamp(), address(0));
        _next();
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(token, traderKey, trader, address(d.router), got - 1, deadline);
        vm.prank(trader);
        vm.expectRevert();
        d.router.sellExactInputWithPermit(token, got, 1, trader, deadline, deadline, v, r, s);
    }

    // ---------------------------------------------------------------- helpers

    function _order(uint256 amountIn, uint256 minTokensOut, uint256 nonce, address referrer)
        internal
        view
        returns (MaxxingRouter.BuyOrder memory)
    {
        return MaxxingRouter.BuyOrder(trader, token, amountIn, minTokensOut, vm.getBlockTimestamp() + 1 hours, nonce, referrer);
    }

    function _sign(uint256 key, MaxxingRouter.BuyOrder memory order) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, d.router.buyOrderDigest(order));
        return abi.encodePacked(r, s, v);
    }

    function _permitMarket() internal returns (PermitQuote pq, address permitToken) {
        pq = new PermitQuote();
        permitToken = _launch(creator, "PERMIT", _cfgFor(address(pq), 5_000 ether, 0, ""));
        _pastLaunchLimits();
    }

    function _permitSig(address asset, uint256 key, address owner_, address spender, uint256 value, uint256 deadline)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        uint256 nonce = IERC20Permit(asset).nonces(owner_);
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner_, spender, value, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", IERC20Permit(asset).DOMAIN_SEPARATOR(), structHash));
        (v, r, s) = vm.sign(key, digest);
    }
}
