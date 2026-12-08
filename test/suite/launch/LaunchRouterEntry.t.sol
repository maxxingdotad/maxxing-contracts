// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {CreatorLockBox} from "../../../src/market/CreatorLock.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The router's launch entry points: `launchAndBuy`, and `launchAndBuyFor` with a creator-signed order.
contract LaunchRouterEntryTest is LaunchBase {
    address internal signer;
    uint256 internal signerKey;
    address internal relayer;

    function setUp() public override {
        super.setUp();
        (signer, signerKey) = makeAddrAndKey("order signer");
        relayer = bob;
    }

    function _order(uint256 amountIn, uint256 minTokensOut, uint256 nonce) internal view returns (MaxxingRouter.LaunchOrder memory) {
        return MaxxingRouter.LaunchOrder(signer, amountIn, minTokensOut, vm.getBlockTimestamp() + 1 hours, nonce, address(0));
    }

    function _sign(
        LaunchFactory.TokenConfig memory tokenConfig,
        LaunchFactory.LaunchConfig memory config,
        MaxxingRouter.LaunchOrder memory order
    ) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, d.router.launchOrderDigest(tokenConfig, config, order));
        return abi.encodePacked(r, s, v);
    }

    function _submit(
        LaunchFactory.TokenConfig memory tokenConfig,
        LaunchFactory.LaunchConfig memory config,
        MaxxingRouter.LaunchOrder memory order,
        bytes memory signature,
        uint256 value
    ) internal returns (bool ok, bytes memory ret) {
        vm.prank(relayer);
        (ok, ret) =
            address(d.router).call{value: value}(abi.encodeCall(MaxxingRouter.launchAndBuyFor, (tokenConfig, config, order, signature)));
    }

    // ---------------------------------------------------------------- launchAndBuy

    function test_launchAndBuyLaunchesAndBuysForTheCaller() public {
        uint256 before = creator.balance;
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy{value: 2 ether}(_token("LB1"), _cfg(0, ""), 2 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 2 ether);
        assertEq(before - creator.balance, 2 ether, "the creator pays the whole amount");
        assertEq(ERC20(token).balanceOf(creator), bought);
        assertEq(d.marketCore.market(token).creator, creator);
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY);
    }

    function test_launchAndBuyWithNoBuyOnlyLaunches() public {
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy(_token("LB2"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 0);
        assertEq(bought, 0);
        assertEq(ERC20(token).balanceOf(creator), 0);
        assertEq(d.marketCore.market(token).creator, creator);
    }

    function test_aLaunchWithNoBuyRefusesStrayValueMinimumsAndDurations() public {
        LaunchFactory.TokenConfig memory tc = _token("LB3");
        vm.startPrank(creator);
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.launchAndBuy{value: 1 wei}(tc, _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.launchAndBuy(tc, _cfg(0, ""), 0, 1, vm.getBlockTimestamp(), address(0));
        vm.stopPrank();
    }

    function test_launchAndBuyRefusesAnExpiredDeadline() public {
        vm.prank(creator);
        vm.expectRevert(MaxxingRouter.Expired.selector);
        d.router.launchAndBuy{value: 1 ether}(_token("LB4"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp() - 1, address(0));
        vm.prank(creator);
        d.router.launchAndBuy{value: 1 ether}(_token("LB4"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
    }

    function test_launchAndBuyChecksTheValueSentAgainstTheQuote() public {
        vm.startPrank(creator);
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.launchAndBuy{value: 0.5 ether}(_token("LB5"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.launchAndBuy{value: 2 ether}(_token("LB5"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        // An ERC-20 quote takes no native coin.
        quote18.approve(address(d.router), type(uint256).max);
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.launchAndBuy{value: 1 wei}(
            _token("LB6"), _cfgFor(address(quote18), 5_000 ether, 0, ""), 100 ether, 1, vm.getBlockTimestamp(), address(0)
        );
        vm.stopPrank();
    }

    function test_launchAndBuyPullsAnErc20QuoteFromTheCaller() public {
        vm.startPrank(creator);
        quote6.approve(address(d.router), type(uint256).max);
        uint256 before = quote6.balanceOf(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy(_token("LB7"), _cfgFor(address(quote6), 5_000e6, 0, ""), 50e6, 1, vm.getBlockTimestamp(), address(0));
        vm.stopPrank();
        assertEq(spent, 50e6);
        assertEq(before - quote6.balanceOf(creator), 50e6);
        assertEq(ERC20(token).balanceOf(creator), bought);
    }

    function test_launchAndBuyWithATooHighMinimumRevertsTheWholeLaunch() public {
        uint256 markets = d.marketCore.marketCount();
        vm.prank(creator);
        vm.expectPartialRevert(MaxxingRouter.MinimumOutput.selector);
        d.router.launchAndBuy{value: 1 ether}(_token("LB8"), _cfg(0, ""), 1 ether, type(uint256).max, vm.getBlockTimestamp(), address(0));
        assertEq(d.marketCore.marketCount(), markets, "no market was left behind");
    }

    function test_launchAndBuyBindsTheReferrerToTheCreatorWithOrWithoutABuy() public {
        vm.prank(creator);
        d.router.launchAndBuy(_token("LB9"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), alice);
        assertEq(d.referrals.referrerOf(creator), alice);
        vm.prank(carol);
        d.router.launchAndBuy{value: 1 ether}(_token("LBA"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), alice);
        assertEq(d.referrals.referrerOf(carol), alice);
        // A referrer that cannot be bound (the creator themself) never blocks the launch.
        vm.prank(bob);
        d.router.launchAndBuy(_token("LBB"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), bob);
        assertEq(d.referrals.referrerOf(bob), address(0));
    }

    function test_theRouterKeepsNothingAfterALaunchBuy() public {
        vm.prank(creator);
        (address token,,) =
            d.router.launchAndBuy{value: 1 ether}(_token("LBC"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(address(d.router).balance, 0);
        assertEq(ERC20(token).balanceOf(address(d.router)), 0);
        assertEq(d.router.msgSender(), address(0));
        assertEq(d.router.holder(), address(0));
    }

    // ---------------------------------------------------------------- launchAndBuyFor (signed)

    function test_aSignedOrderLaunchesForTheSignerAndTheRelayerPays() public {
        LaunchFactory.TokenConfig memory tc = _token("SG1");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        uint256 relayerBefore = relayer.balance;
        (bool ok, bytes memory ret) = _submit(tc, config, order, _sign(tc, config, order), 1 ether);
        assertTrue(ok);
        (address token, uint256 spent, uint256 bought) = abi.decode(ret, (address, uint256, uint256));
        assertEq(spent, 1 ether);
        assertEq(relayerBefore - relayer.balance, 1 ether, "the relayer pays");
        assertEq(d.marketCore.market(token).creator, signer, "the signer is the creator");
        assertEq(ERC20(token).balanceOf(signer), bought, "the signer gets the tokens");
        assertEq(ERC20(token).balanceOf(relayer), 0);
        assertEq(d.router.nonces(signer), 1);
    }

    function test_aSignedOrderCannotBeReplayed() public {
        LaunchFactory.TokenConfig memory tc = _token("SG2");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        bytes memory signature = _sign(tc, config, order);
        (bool ok,) = _submit(tc, config, order, signature, 1 ether);
        assertTrue(ok);
        bytes memory ret;
        (ok, ret) = _submit(tc, config, order, signature, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);
    }

    function test_aSignedOrderNeedsTheCurrentNonce() public {
        LaunchFactory.TokenConfig memory tc = _token("SG3");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 1);
        (bool ok, bytes memory ret) = _submit(tc, config, order, _sign(tc, config, order), 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);
    }

    function test_aSignedOrderWithAnotherSignerOrChangedTermsIsRefused() public {
        LaunchFactory.TokenConfig memory tc = _token("SG4");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        bytes memory good = _sign(tc, config, order);

        // Signed by somebody else.
        (, uint256 otherKey) = makeAddrAndKey("someone else");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(otherKey, d.router.launchOrderDigest(tc, config, order));
        (bool ok, bytes memory ret) = _submit(tc, config, order, abi.encodePacked(r, s, v), 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);

        // The relayer changes the launch config after the creator signed.
        LaunchFactory.LaunchConfig memory changed = _cfg(0, "");
        changed.startingMarketCapUsd = 2_801 ether;
        (ok, ret) = _submit(tc, changed, order, good, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);

        // ... or the token config.
        LaunchFactory.TokenConfig memory otherToken = _token("SG5");
        (ok, ret) = _submit(otherToken, config, order, good, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);

        // ... or the amount.
        MaxxingRouter.LaunchOrder memory bigger = _order(2 ether, 1, 0);
        (ok, ret) = _submit(tc, config, bigger, good, 2 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);

        // A garbage signature.
        (ok, ret) = _submit(tc, config, order, hex"1234", 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);

        // The untouched order still works.
        (ok,) = _submit(tc, config, order, good, 1 ether);
        assertTrue(ok);
    }

    function test_aSignedOrderPastItsDeadlineIsRefusedAndAmountAndMinimumGoTogether() public {
        LaunchFactory.TokenConfig memory tc = _token("SG6");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        order.deadline = vm.getBlockTimestamp() - 1;
        (bool ok, bytes memory ret) = _submit(tc, config, order, _sign(tc, config, order), 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.Expired.selector);

        order = _order(1 ether, 0, 0);
        (ok, ret) = _submit(tc, config, order, _sign(tc, config, order), 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "an amount with no minimum");
        order = _order(0, 1, 0);
        (ok, ret) = _submit(tc, config, order, _sign(tc, config, order), 0);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector, "a minimum with no amount");
    }

    function test_aSignedOrderWithNoBuyJustLaunches() public {
        LaunchFactory.TokenConfig memory tc = _token("SG7");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        MaxxingRouter.LaunchOrder memory order = _order(0, 0, 0);
        (bool ok, bytes memory ret) = _submit(tc, config, order, _sign(tc, config, order), 0);
        assertTrue(ok);
        (address token,,) = abi.decode(ret, (address, uint256, uint256));
        assertEq(d.marketCore.market(token).creator, signer);
    }

    function test_cancellingOrdersInvalidatesTheOnesBelowTheNewNonce() public {
        LaunchFactory.TokenConfig memory tc = _token("SG8");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        MaxxingRouter.LaunchOrder memory first = _order(1 ether, 1, 0);
        bytes memory firstSignature = _sign(tc, config, first);

        vm.startPrank(signer);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.cancelOrders(0);
        vm.expectEmit(true, false, false, true, address(d.router));
        emit MaxxingRouter.OrdersCancelled(signer, 3);
        d.router.cancelOrders(3);
        vm.expectRevert(MaxxingRouter.InvalidOrder.selector);
        d.router.cancelOrders(3);
        vm.stopPrank();
        assertEq(d.router.nonces(signer), 3);

        (bool ok, bytes memory ret) = _submit(tc, config, first, firstSignature, 1 ether);
        assertFalse(ok, "the cancelled order cannot be used");
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);

        MaxxingRouter.LaunchOrder memory fresh = _order(1 ether, 1, 3);
        (ok,) = _submit(tc, config, fresh, _sign(tc, config, fresh), 1 ether);
        assertTrue(ok, "an order at the new nonce works");
    }

    function test_aSignedLaunchOrderCanLockTheBuyForTheSigner() public {
        LaunchFactory.TokenConfig memory tc = _token("SG9");
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.lockDuration = 5 days;
        config.vestDuration = 5 days;
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        (bool ok, bytes memory ret) = _submit(tc, config, order, _sign(tc, config, order), 1 ether);
        assertTrue(ok);
        (address token,, uint256 bought) = abi.decode(ret, (address, uint256, uint256));
        CreatorLockBox box = CreatorLockBox(payable(d.creatorLock.boxFor(token)));
        assertEq(box.creator(), signer, "the lock pays the signer");
        assertEq(box.amount(), bought);
        assertEq(ERC20(token).balanceOf(signer), 0);
    }

    function test_aSignedErc20LaunchOrderPullsTheQuoteFromTheRelayer() public {
        LaunchFactory.TokenConfig memory tc = _token("SGA");
        LaunchFactory.LaunchConfig memory config = _cfgFor(address(quote18), 5_000 ether, 0, "");
        MaxxingRouter.LaunchOrder memory order = _order(100 ether, 1, 0);
        vm.prank(relayer);
        quote18.approve(address(d.router), type(uint256).max);
        uint256 before = quote18.balanceOf(relayer);
        (bool ok, bytes memory ret) = _submit(tc, config, order, _sign(tc, config, order), 0);
        assertTrue(ok);
        (address token,, uint256 bought) = abi.decode(ret, (address, uint256, uint256));
        assertEq(before - quote18.balanceOf(relayer), 100 ether);
        assertEq(ERC20(token).balanceOf(signer), bought);
        assertEq(quote18.balanceOf(signer), 0, "the signer pays nothing");
    }
}
