// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapBase} from "./SwapBase.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";

/// @dev A contract that takes tokens and quote but refuses native coin, to make a native refund fail.
contract NoReceiveBuyer {
    function buy(MaxxingRouter router, address token, uint256 tokensOut, uint256 maxIn) external payable {
        router.buyExactOutput{value: maxIn}(token, tokensOut, maxIn, address(this), block.timestamp, address(0));
    }
}

/// @dev A quote token that keeps 1% of every transfer.
contract TaxedQuote is ERC20 {
    constructor() ERC20("Taxed", "TAX") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 cut = value / 100;
            super._update(from, address(0xdead), cut);
            value -= cut;
        }
        super._update(from, to, value);
    }
}

/// @dev Router limits: slippage bounds, deadlines, recipients, wrong value, refunds, and the pool manager only callbacks.
contract RouterGuardsTest is SwapBase {
    address internal token;
    uint256 internal unit;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "GUARD");
        unit = _unitOf(QuoteKind.Native);
    }

    // ---------------------------------------------------------------- slippage

    function test_buyExactInputMinTokensOut() public {
        uint256 amount = unit * 5;
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: amount}(token, amount, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.revertToState(snap);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MaxxingRouter.MinimumOutput.selector, got, got + 1));
        d.router.buyExactInput{value: amount}(token, amount, got + 1, alice, vm.getBlockTimestamp(), address(0));
        // The exact minimum passes.
        vm.prank(alice);
        d.router.buyExactInput{value: amount}(token, amount, got, alice, vm.getBlockTimestamp(), address(0));
    }

    function test_buyExactOutputMaxQuoteIn() public {
        uint256 tokensOut = 2_000_000 ether;
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (uint256 cost,) =
            d.router.buyExactOutput{value: unit * 100}(token, tokensOut, unit * 100, alice, vm.getBlockTimestamp(), address(0));
        vm.revertToState(snap);

        // One wei less than the cost: the pool needs more than the maximum, and the router refuses.
        vm.prank(alice);
        vm.expectRevert(MaxxingRouter.BadAccounting.selector);
        d.router.buyExactOutput{value: cost - 1}(token, tokensOut, cost - 1, alice, vm.getBlockTimestamp(), address(0));
        // The exact cost as the maximum passes and nothing is refunded.
        uint256 balanceBefore = alice.balance;
        vm.prank(alice);
        (uint256 spent,) = d.router.buyExactOutput{value: cost}(token, tokensOut, cost, alice, vm.getBlockTimestamp(), address(0));
        assertEq(spent, cost);
        assertEq(balanceBefore - alice.balance, cost);
    }

    function test_sellExactInputMinQuoteOut() public {
        (, uint256 got) = _buyBy(alice, unit * 10);
        _next();
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (, uint256 out) = d.router.sellExactInput(token, got / 2, 1, alice, vm.getBlockTimestamp());
        vm.revertToState(snap);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MaxxingRouter.MinimumOutput.selector, out, out + 1));
        d.router.sellExactInput(token, got / 2, out + 1, alice, vm.getBlockTimestamp());
        vm.prank(alice);
        d.router.sellExactInput(token, got / 2, out, alice, vm.getBlockTimestamp());
    }

    function test_sellExactOutputMaxTokensIn() public {
        (, uint256 got) = _buyBy(alice, unit * 10);
        _next();
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (uint256 needed,) = d.router.sellExactOutput(token, unit * 2, got, alice, vm.getBlockTimestamp());
        vm.revertToState(snap);

        vm.prank(alice);
        vm.expectRevert(MaxxingRouter.BadAccounting.selector);
        d.router.sellExactOutput(token, unit * 2, needed - 1, alice, vm.getBlockTimestamp());
        vm.prank(alice);
        (uint256 sold,) = d.router.sellExactOutput(token, unit * 2, needed, alice, vm.getBlockTimestamp());
        assertEq(sold, needed);
    }

    // ---------------------------------------------------------------- deadlines

    function test_everyEntryPointRefusesAnExpiredDeadline() public {
        (, uint256 got) = _buyBy(alice, unit * 10);
        uint256 late = vm.getBlockTimestamp() - 1;
        vm.startPrank(alice);
        vm.expectRevert(MaxxingRouter.Expired.selector);
        d.router.buyExactInput{value: unit}(token, unit, 1, alice, late, address(0));
        vm.expectRevert(MaxxingRouter.Expired.selector);
        d.router.buyExactOutput{value: unit}(token, 1 ether, unit, alice, late, address(0));
        vm.expectRevert(MaxxingRouter.Expired.selector);
        d.router.sellExactInput(token, got / 4, 1, alice, late);
        vm.expectRevert(MaxxingRouter.Expired.selector);
        d.router.sellExactOutput(token, unit, got, alice, late);
        vm.expectRevert(MaxxingRouter.Expired.selector);
        d.router.sellExactInputWithPermit(token, got / 4, 1, alice, late, late, 0, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    function test_deadlineEqualToNowPasses() public {
        vm.prank(alice);
        d.router.buyExactInput{value: unit}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
    }

    // ---------------------------------------------------------------- amounts, recipients, value

    function test_zeroRecipientAndZeroAmountsAreRefused() public {
        (, uint256 got) = _buyBy(alice, unit * 10);
        _next();
        vm.startPrank(alice);
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.buyExactInput{value: unit}(token, unit, 1, address(0), vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.buyExactInput(token, 0, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.buyExactOutput{value: unit}(token, 0, unit, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.buyExactOutput(token, 1 ether, 0, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.sellExactInput(token, 0, 1, alice, vm.getBlockTimestamp());
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.sellExactInput(token, got / 4, 0, alice, vm.getBlockTimestamp());
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.sellExactInput(token, got / 4, 1, address(0), vm.getBlockTimestamp());
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.sellExactOutput(token, 0, got, alice, vm.getBlockTimestamp());
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.sellExactOutput(token, unit, 0, alice, vm.getBlockTimestamp());
        vm.stopPrank();
    }

    function test_amountsAboveInt256MaxAreRefused() public {
        vm.startPrank(alice);
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.buyExactOutput(token, uint256(type(int256).max) + 1, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.buyExactInput(token, uint256(type(int256).max) + 1, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.sellExactOutput(token, uint256(type(int256).max) + 1, 1, alice, vm.getBlockTimestamp());
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.sellExactInput(token, uint256(type(int256).max) + 1, 1, alice, vm.getBlockTimestamp());
        vm.stopPrank();
    }

    function test_wrongNativeValueIsRefused() public {
        vm.startPrank(alice);
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.buyExactInput{value: unit - 1}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.buyExactInput{value: unit + 1}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.buyExactInput(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        // Exact output: the value must equal the stated maximum.
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.buyExactOutput{value: unit * 2}(token, 1 ether, unit, alice, vm.getBlockTimestamp(), address(0));
        vm.stopPrank();
    }

    function test_nativeValueWithAnErc20QuoteIsRefused() public {
        address token18 = _marketOf(QuoteKind.Dec18, 0, "VAL18");
        uint256 amount = _unitOf(QuoteKind.Dec18);
        vm.prank(alice);
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.buyExactInput{value: 1}(token18, amount, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.prank(alice);
        vm.expectRevert(MaxxingRouter.InvalidValue.selector);
        d.router.buyExactOutput{value: 1}(token18, 1 ether, amount, alice, vm.getBlockTimestamp(), address(0));
    }

    function test_sellsTakeNoNativeValue() public {
        (, uint256 got) = _buyBy(alice, unit * 10);
        _next();
        // The sell entry points are not payable.
        vm.prank(alice);
        (bool ok,) = address(d.router).call{value: 1}(
            abi.encodeCall(MaxxingRouter.sellExactInput, (token, got / 4, 1, alice, vm.getBlockTimestamp()))
        );
        assertFalse(ok);
    }

    function test_unknownTokenIsRefusedEverywhere() public {
        address nobody = makeAddr("not a market");
        vm.startPrank(alice);
        vm.expectRevert(MaxxingRouter.UnknownMarket.selector);
        d.router.buyExactInput{value: unit}(nobody, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.UnknownMarket.selector);
        d.router.buyExactOutput{value: unit}(nobody, 1 ether, unit, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(MaxxingRouter.UnknownMarket.selector);
        d.router.sellExactInput(nobody, 1 ether, 1, alice, vm.getBlockTimestamp());
        vm.expectRevert(MaxxingRouter.UnknownMarket.selector);
        d.router.sellExactOutput(nobody, 1, 1 ether, alice, vm.getBlockTimestamp());
        vm.expectRevert(MaxxingRouter.UnknownMarket.selector);
        d.router.buyExactInputWithPermit(nobody, unit, 1, alice, vm.getBlockTimestamp(), address(0), 0, 0, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    function test_nativeRefundToAContractThatRefusesCoinReverts() public {
        NoReceiveBuyer buyer = new NoReceiveBuyer();
        vm.deal(address(buyer), 10 ether);
        vm.expectRevert(MaxxingRouter.NativeTransferFailed.selector);
        buyer.buy(d.router, token, 1_000_000 ether, unit * 100);
    }

    function test_nativeRefundGoesToTheCallerNotTheRecipient() public {
        uint256 maxIn = unit * 100;
        uint256 carolBefore = carol.balance;
        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        (uint256 spent,) = d.router.buyExactOutput{value: maxIn}(token, 1_000_000 ether, maxIn, carol, vm.getBlockTimestamp(), address(0));
        assertEq(aliceBefore - alice.balance, spent, "caller pays only what was spent");
        assertEq(carol.balance, carolBefore, "recipient gets no coin");
        assertEq(ERC20(token).balanceOf(carol), 1_000_000 ether);
    }

    function test_aQuoteThatTakesACutOnTransferIsRefused() public {
        TaxedQuote taxed = new TaxedQuote();
        address taxedToken = _launch(creator, "TAXED", _cfgFor(address(taxed), 5_000 ether, 0, ""));
        _pastLaunchLimits();
        taxed.mint(alice, 1_000 ether);
        vm.prank(alice);
        taxed.approve(address(d.router), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(MaxxingRouter.TaxedQuote.selector);
        d.router.buyExactInput(taxedToken, 100 ether, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.prank(alice);
        vm.expectRevert(MaxxingRouter.TaxedQuote.selector);
        d.router.buyExactOutput(taxedToken, 1_000_000 ether, 100 ether, alice, vm.getBlockTimestamp(), address(0));
    }

    // ---------------------------------------------------------------- callbacks and views

    function test_unlockCallbackIsForThePoolManagerOnly() public {
        vm.prank(alice);
        vm.expectRevert(MaxxingRouter.Unauthorized.selector);
        d.router.unlockCallback("");
        vm.prank(address(d.hook));
        vm.expectRevert(MaxxingRouter.Unauthorized.selector);
        d.router.unlockCallback("");
    }

    function test_routerAcceptsNativeCoinFromThePoolManagerOnly() public {
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(d.router).call{value: 1}("");
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.Unauthorized.selector);
        vm.deal(address(manager), 1 ether);
        vm.prank(address(manager));
        (ok,) = address(d.router).call{value: 1}("");
        assertTrue(ok);
    }

    function test_msgSenderAndHolderAreZeroOutsideATrade() public view {
        assertEq(d.router.msgSender(), address(0));
        assertEq(d.router.holder(), address(0));
    }

    function test_publicConstantsAndWiring() public view {
        assertEq(d.router.PROTOCOL_RELEASE(), 5);
        assertEq(address(d.router.poolManager()), address(manager));
        assertEq(address(d.router.marketCore()), address(d.marketCore));
        assertEq(address(d.router.referrals()), address(d.referrals));
        assertEq(d.router.defaultAdapter(), address(d.adapter));
        assertEq(d.router.defaultHook(), address(d.hook));
        assertEq(d.router.defaultTickSpacing(), d.adapter.tickSpacing());
    }

    function _buyBy(address who, uint256 amount) internal returns (uint256 spent, uint256 got) {
        vm.prank(who);
        return d.router.buyExactInput{value: amount}(token, amount, 1, who, vm.getBlockTimestamp(), address(0));
    }
}
