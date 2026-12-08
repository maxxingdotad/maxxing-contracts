// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev Block 0 Shield: no buys in the launch second by any caller except the launch router's own launch buy; buys are open one
///      second later; sells are never restricted.
contract Block0ShieldTest is SwapBase {
    uint256 internal unit;

    function setUp() public override {
        super.setUp();
        unit = _unitOf(QuoteKind.Native);
    }

    function _closedError(uint256 launchedAt) internal view returns (bytes memory) {
        return _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(MaxxingHook.Block0Closed.selector, uint64(launchedAt + 1)));
    }

    /// @dev Launches through the router with a first buy, which passes the shield once.
    function _launchWithBuy(string memory symbol, uint256 amount) internal returns (address token, uint256 got) {
        vm.prank(creator);
        (token,, got) = d.router.launchAndBuy{value: amount}(_token(symbol), _cfg(0, ""), amount, 1, vm.getBlockTimestamp(), address(0));
        _approveAll(token);
    }

    // ---------------------------------------------------------------- buys in the launch second

    function test_buysInTheLaunchSecondAreRefusedAndTheNextSecondIsOpen() public {
        address token = _launch(creator, "BLOCK0", _cfg(0, ""));
        uint256 launchedAt = d.marketCore.market(token).launchTimestamp;
        assertEq(launchedAt, vm.getBlockTimestamp());
        _approveAll(token);
        bytes memory expected = _closedError(launchedAt);

        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, -int256(unit), unit);
        vm.prank(alice);
        vm.expectRevert(expected);
        d.router.buyExactInput{value: unit}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.prank(alice);
        vm.expectRevert(expected);
        d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, alice, vm.getBlockTimestamp(), address(0));

        // The shield is by timestamp: a new block in the same second is still closed.
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, -int256(unit), unit);

        // One second later anyone may buy.
        vm.warp(launchedAt + 1);
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: unit}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        assertGt(got, 0);
    }

    function test_theGenericSwapContractCannotBuyInTheLaunchSecondInAnyShape() public {
        address token = _launch(creator, "BLOCK0G", _cfg(0, ""));
        uint256 launchedAt = d.marketCore.market(token).launchTimestamp;
        bytes memory expected = _closedError(launchedAt);
        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, -int256(unit), unit);
        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, int256(1_000_000 ether), unit * 10);
        // The refusal comes before any other check, so even a tiny buy is closed.
        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, -int256(1), 1);
    }

    function test_theShieldBlocksBuysButNotSells() public {
        // A wallet that already holds the token can sell in the launch second: sells are never restricted by the shield.
        address token = _launch(creator, "BLOCK0S", _cfg(0, ""));
        _approveAll(token);
        deal(token, alice, 1_000_000 ether);
        // The pool has no liquidity below the start price, so the sell swaps nothing and is refused as a part fill, which is the
        // sell rule and not the shield's.
        vm.expectRevert(_wrapped(IHooks.afterSwap.selector, abi.encodeWithSelector(MaxxingHook.PartialFill.selector)));
        this._swapExternal(token, alice, false, -int256(1_000_000 ether), 0);
    }

    // ---------------------------------------------------------------- the launch router's own buy

    function test_theRoutersLaunchBuyPassesTheShieldInTheLaunchSecond() public {
        (address token, uint256 got) = _launchWithBuy("LBUY", unit * 20);
        assertEq(d.marketCore.market(token).launchTimestamp, vm.getBlockTimestamp());
        assertGt(got, 0);
        assertEq(IERC20Like(token).balanceOf(creator), got);
    }

    function test_afterTheLaunchBuyNoOtherBuyPassesInTheSameSecond() public {
        (address token,) = _launchWithBuy("LBUY2", unit * 20);
        uint256 launchedAt = d.marketCore.market(token).launchTimestamp;
        bytes memory expected = _closedError(launchedAt);

        // The launch router itself is not exempt for later buys: the pass was used up by the launch buy.
        vm.prank(alice);
        vm.expectRevert(expected);
        d.router.buyExactInput{value: unit}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        vm.prank(creator);
        vm.expectRevert(expected);
        d.router.buyExactInput{value: unit}(token, unit, 1, creator, vm.getBlockTimestamp(), address(0));
        vm.prank(alice);
        vm.expectRevert(expected);
        d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, alice, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, -int256(unit), unit);
        vm.expectRevert(expected);
        this._swapExternal(token, alice, true, int256(1_000_000 ether), unit * 10);
    }

    function test_theLaunchBuyDoesNotOpenTheNextSecondEarlyAndTheNextSecondIsOpen() public {
        (address token,) = _launchWithBuy("LBUY3", unit * 20);
        uint256 launchedAt = d.marketCore.market(token).launchTimestamp;
        vm.warp(launchedAt + 1);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: unit}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
        assertGt(got, 0);
        _gswap(token, bob, true, -int256(unit), unit);
        vm.prank(alice);
        (, got) = d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, alice, vm.getBlockTimestamp(), address(0));
        assertEq(got, 1_000_000 ether);
    }

    function test_aLaunchWithNoBuyArmsNothingSoTheNextBuyInTheSecondIsClosed() public {
        vm.prank(creator);
        (address token,,) = d.router.launchAndBuy(_token("LNOBUY"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        uint256 launchedAt = d.marketCore.market(token).launchTimestamp;
        vm.prank(alice);
        vm.expectRevert(_closedError(launchedAt));
        d.router.buyExactInput{value: unit}(token, unit, 1, alice, vm.getBlockTimestamp(), address(0));
    }

    // ---------------------------------------------------------------- sells in the launch second

    function test_sellsInTheLaunchSecondAreNotRestrictedByTheShield() public {
        (address token, uint256 got) = _launchWithBuy("LSELL", unit * 20);
        // Exact-input sell through the router, in the launch second.
        vm.prank(creator);
        (uint256 sold,) = d.router.sellExactInput(token, got / 4, 1, creator, vm.getBlockTimestamp());
        assertEq(sold, got / 4);
        // Exact-output sell through the router, and both sells through the generic swap contract.
        vm.prank(creator);
        (, uint256 quoteGot) = d.router.sellExactOutput(token, unit / 100, got / 4, creator, vm.getBlockTimestamp());
        assertEq(quoteGot, unit / 100);
        _gswap(token, creator, false, -int256(got / 8), 0);
        _gswap(token, creator, false, int256(unit / 100), 0);
    }

    function _swapExternal(address token, address who, bool isBuy, int256 amountSpecified, uint256 value) external {
        require(msg.sender == address(this));
        _rawSwap(token, who, isBuy, amountSpecified, 0, value);
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}
