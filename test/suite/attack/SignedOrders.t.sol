// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev A quote token with EIP-2612 permits.
contract PermitQuote is ERC20Permit {
    constructor() ERC20("Permit Quote", "PQ") ERC20Permit("Permit Quote") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Signed buy and launch orders, permits: replays, other chains, other routers, cancelled nonces, tampering.
contract SignedOrdersTest is AttackBase {
    uint256 internal traderKey = uint256(keccak256("trader key"));
    address internal trader;
    uint256 internal homeChain;
    address internal market;
    address internal otherMarket;
    address internal relayer = makeAddr("relayer");

    function setUp() public override {
        super.setUp();
        // Kept in storage: the build would otherwise re-read `block.chainid` after the cheatcode changed it.
        homeChain = block.chainid;
        trader = vm.addr(traderKey);
        vm.deal(relayer, 1_000 ether);
        vm.deal(trader, 100 ether);
        market = _launchPlain("ORD");
        otherMarket = _launchPlain("ORD2");
    }

    function _order(uint256 amountIn, uint256 nonce) internal view returns (MaxxingRouter.BuyOrder memory) {
        return MaxxingRouter.BuyOrder(trader, market, amountIn, 1, vm.getBlockTimestamp() + 1 hours, nonce, address(0));
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _submit(MaxxingRouter.BuyOrder memory order, bytes memory signature, uint256 value)
        internal
        returns (bool ok, bytes memory ret)
    {
        vm.prank(relayer);
        return address(d.router).call{value: value}(abi.encodeCall(MaxxingRouter.buyFor, (order, signature)));
    }

    function test_signedBuyPaysTheRelayerAndDeliversToTheSignerOnly() public {
        MaxxingRouter.BuyOrder memory order = _order(1 ether, 0);
        bytes memory sig = _sign(traderKey, d.router.buyOrderDigest(order));
        uint256 relayerBefore = relayer.balance;
        (bool ok,) = _submit(order, sig, 1 ether);
        assertTrue(ok);
        assertGt(ERC20(market).balanceOf(trader), 0, "tokens went to the signer");
        assertEq(ERC20(market).balanceOf(relayer), 0, "the relayer gets none");
        assertEq(relayerBefore - relayer.balance, 1 ether, "the relayer paid exactly the signed amount");
        assertEq(d.router.nonces(trader), 1);
    }

    function test_replayedOrderIsRefused() public {
        MaxxingRouter.BuyOrder memory order = _order(1 ether, 0);
        bytes memory sig = _sign(traderKey, d.router.buyOrderDigest(order));
        (bool ok,) = _submit(order, sig, 1 ether);
        assertTrue(ok);
        uint256 held = ERC20(market).balanceOf(trader);
        _next();
        bytes memory ret;
        (ok, ret) = _submit(order, sig, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);
        assertEq(ERC20(market).balanceOf(trader), held, "nothing more was bought");
    }

    function test_cancelledNonceKillsEveryOlderOrder() public {
        MaxxingRouter.BuyOrder memory order = _order(1 ether, 0);
        bytes memory sig = _sign(traderKey, d.router.buyOrderDigest(order));
        MaxxingRouter.BuyOrder memory later = _order(1 ether, 3);
        bytes memory laterSig = _sign(traderKey, d.router.buyOrderDigest(later));
        vm.prank(trader);
        d.router.cancelOrders(3);
        (bool ok, bytes memory ret) = _submit(order, sig, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);
        // The order at the new nonce is the next valid one; nobody else can cancel on the trader's behalf.
        vm.prank(attacker);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.cancelOrders(0);
        (ok,) = _submit(later, laterSig, 1 ether);
        assertTrue(ok);
    }

    function test_orderSignedForAnotherChainOrAnotherRouterOrTamperedIsRefused() public {
        MaxxingRouter.BuyOrder memory order = _order(1 ether, 0);
        // Another router instance has another domain: its signature does not open this one.
        MaxxingRouter other =
            new MaxxingRouter(d.factory, d.marketCore, IPoolManager(address(manager)), d.referrals, d.creatorLock, d.adapter);
        bytes memory otherSig = _sign(traderKey, other.buyOrderDigest(order));
        (bool ok, bytes memory ret) = _submit(order, otherSig, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "signed for another router");
        // The same router on another chain id has another domain too.
        bytes memory sig = _sign(traderKey, d.router.buyOrderDigest(order));
        vm.chainId(homeChain + 1);
        (ok, ret) = _submit(order, sig, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "signed for another chain");
        vm.chainId(homeChain);
        // The relayer changes a signed field: a larger amount, another minimum, another market, another referrer.
        // Memory structs are references, so each variant is built afresh.
        MaxxingRouter.BuyOrder memory tampered = _order(1 ether, 0);
        tampered.amountIn = 2 ether;
        (ok, ret) = _submit(tampered, sig, 2 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "larger amount");
        tampered = _order(1 ether, 0);
        tampered.referrer = relayer;
        (ok, ret) = _submit(tampered, sig, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "swapped referrer");
        tampered = _order(1 ether, 0);
        tampered.token = otherMarket;
        (ok, ret) = _submit(tampered, sig, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "another market");
        // A signature by someone else names the trader but does not authorise the buy.
        bytes memory wrongSigner = _sign(uint256(keccak256("stranger")), d.router.buyOrderDigest(order));
        (ok, ret) = _submit(order, wrongSigner, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "another signer");
        // After all of that, the untouched order still works once.
        (ok,) = _submit(order, sig, 1 ether);
        assertTrue(ok);
    }

    function test_expiredOrderAndWrongValueAreRefused() public {
        MaxxingRouter.BuyOrder memory order = _order(1 ether, 0);
        bytes memory sig = _sign(traderKey, d.router.buyOrderDigest(order));
        (bool ok, bytes memory ret) = _submit(order, sig, 0.5 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidValue.selector, "the relayer must send exactly the signed amount");
        _skip(2 hours);
        (ok, ret) = _submit(order, sig, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.Expired.selector);
        // A failed attempt does not burn the nonce: the trader's next order is still number zero.
        assertEq(d.router.nonces(trader), 0);
    }

    function test_launchOrderBindsTheWholeConfigSoARelayerCannotSwapTheWallets() public {
        LaunchFactory.LaunchConfig memory config = _cfg(200, _lanes(10_000, 0));
        MaxxingRouter.LaunchOrder memory order =
            MaxxingRouter.LaunchOrder(trader, 1 ether, 1, vm.getBlockTimestamp() + 1 hours, 0, address(0));
        bytes memory sig = _sign(traderKey, d.router.launchOrderDigest(_token("SIGNED"), config, order));
        // The relayer swaps the payout wallet for its own and submits.
        (address[] memory forgedWallets, uint16[] memory forgedShares) = _one(relayer);
        LaunchFactory.LaunchConfig memory forged = _cfg(200, _lanesTo(10_000, 0, forgedWallets, forgedShares));
        vm.prank(relayer);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.launchAndBuyFor{value: 1 ether}(_token("SIGNED"), forged, order, sig);
        // The real order works, makes the signer the creator, and cannot be replayed.
        vm.prank(relayer);
        (address token,, uint256 got) = d.router.launchAndBuyFor{value: 1 ether}(_token("SIGNED"), config, order, sig);
        assertEq(d.marketCore.market(token).creator, trader);
        assertEq(ERC20(token).balanceOf(trader), got);
        vm.prank(relayer);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.launchAndBuyFor{value: 1 ether}(_token("SIGNED"), config, order, sig);
    }

    function test_frontRunPermitOnTheQuoteDoesNotBlockTheBuy() public {
        PermitQuote pq = new PermitQuote();
        pq.mint(trader, 1_000 ether);
        address token = _launch(creator, "PQM", _cfgFor(address(pq), 5_000 ether, 0, ""));
        _pastLaunchLimits();
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                trader,
                address(d.router),
                100 ether,
                pq.nonces(trader),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", pq.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderKey, digest);
        // The attacker submits the permit first, which uses it up.
        vm.prank(attacker);
        pq.permit(trader, address(d.router), 100 ether, deadline, v, r, s);
        // The trader's buy with the same permit still goes through: the failed permit is ignored, the allowance is there.
        vm.prank(trader);
        (uint256 spent, uint256 got) =
            d.router.buyExactInputWithPermit(token, 100 ether, 1, trader, type(uint256).max, address(0), deadline, v, r, s);
        assertEq(spent, 100 ether);
        assertGt(got, 0);
        // The permit named the router and the trader only: the attacker cannot spend the trader's quote through it.
        vm.prank(attacker);
        vm.expectRevert();
        pq.transferFrom(trader, attacker, 1);
    }

    function test_frontRunPermitOnTheMarketTokenDoesNotBlockTheSaleAndMovesNothingElse() public {
        uint256 got = _buy(market, trader, 1 ether);
        _next();
        ERC20Permit marketToken = ERC20Permit(market);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                trader,
                address(d.router),
                got,
                marketToken.nonces(trader),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", marketToken.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderKey, digest);
        vm.prank(attacker);
        marketToken.permit(trader, address(d.router), got, deadline, v, r, s);
        vm.prank(trader);
        (uint256 spent, uint256 out) = d.router.sellExactInputWithPermit(market, got, 1, trader, type(uint256).max, deadline, v, r, s);
        assertEq(spent, got);
        assertGt(out, 0);
        // Selling through the router pulls from the caller only: the attacker cannot sell the trader's tokens.
        _next();
        uint256 more = _buy(market, trader, 1 ether);
        vm.prank(attacker);
        vm.expectRevert();
        d.router.sellExactInput(market, more, 1, attacker, type(uint256).max);
        assertEq(ERC20(market).balanceOf(trader), more);
    }
}
