// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MaxxingBase} from "./MaxxingBase.sol";

/// @dev The fixture itself: a deploy, a launch of each common kind, and a trade each way.
contract SmokeTest is MaxxingBase {
    function test_deployHandsEveryContractToTheOwner() public view {
        assertEq(d.factory.owner(), owner);
        assertEq(d.marketCore.owner(), owner);
        assertEq(d.registry.owner(), owner);
        assertEq(d.hook.owner(), owner);
        assertEq(d.adapter.owner(), owner);
        assertEq(d.ledger.owner(), owner);
        assertEq(d.factory.PROTOCOL_RELEASE(), 5);
    }

    function test_plainMarketTradesBothWaysThroughTheRouter() public {
        address token = _launchPlain("PLAIN");
        uint256 out = _buy(token, alice, 1 ether);
        assertGt(out, 0);
        _next();
        assertGt(_sell(token, alice, out / 2), 0);
    }

    function test_twoLanesMarketTradesBothWays() public {
        address token = _launchLanes("TWO", 5_000, 5_000);
        uint256 out = _buy(token, alice, 1 ether);
        _next();
        _buy(token, bob, 1 ether);
        _next();
        assertGt(_sell(token, alice, out / 2), 0);
    }

    /// @dev The fee ledger only credits: a trade pays nobody, the treasury is paid by its own `claimQuote`, and a second claim
    ///      with nothing owed reverts.
    function test_platformFeeIsClaimOnly() public {
        address token = _launchPlain("CLAIM");
        uint256 treasuryBefore = treasury.balance;
        _buy(token, alice, 1 ether);
        _next();
        assertEq(treasury.balance, treasuryBefore, "nothing is paid inside a trade");
        uint256 owed = d.ledger.quoteOwed(address(0), treasury);
        assertGt(owed, 0, "the platform fee is credited");
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), owed);
        assertEq(treasury.balance, treasuryBefore + owed);
        vm.prank(treasury);
        vm.expectRevert();
        d.ledger.claimQuote(address(0), treasury);
    }

    function test_erc20QuoteMarketTrades() public {
        address token = _launch(creator, "Q18", _cfgFor(address(quote18), 5_000 ether, 0, ""));
        _pastLaunchLimits();
        uint256 out = _buy(token, alice, 100 ether);
        _next();
        assertGt(_sell(token, alice, out / 2), 0);
        address token6 = _launch(creator, "Q6", _cfgFor(address(quote6), 5_000e6, 0, ""));
        _pastLaunchLimits();
        assertGt(_buy(token6, alice, 100e6), 0);
    }

    function test_genericSwapContractTradesAllFourShapes() public {
        address token = _launchPlain("GEN");
        _swapBuy(token, alice, 1 ether);
        _next();
        _swapSell(token, alice, ERC20(token).balanceOf(alice) / 10);
        _next();
        _swapBuyExactOut(token, alice, 1_000_000 ether, 1 ether);
        _next();
        _swapSellExactOut(token, alice, 0.01 ether);
    }
}
