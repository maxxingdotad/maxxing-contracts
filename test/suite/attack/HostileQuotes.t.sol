// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {AttackBase, HostileQuote} from "./AttackBase.sol";

/// @dev Open quotes are on, so anyone can open a market on a misbehaving token. That market may break; nothing else may.
contract HostileQuotesTest is AttackBase {
    uint256 internal constant HOSTILE_CAP = 5_000 ether;

    HostileQuote internal hq;
    address internal hostileToken;
    address internal control;

    function setUp() public override {
        super.setUp();
        control = _launchLanes("CTL", 5_000, 5_000);
        hq = new HostileQuote(18);
        hq.mint(attacker, 1e30);
        hq.mint(alice, 1e30);
        // Honest while the market is created and given its first trades; each test then switches the token.
        hostileToken = _launch(attacker, "HOST", _cfgFor(address(hq), HOSTILE_CAP, 200, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
    }

    function _hostileBuyCall(uint256 amount) internal view returns (bytes memory) {
        return abi.encodeCall(MaxxingRouter.buyExactInput, (hostileToken, amount, 1, attacker, type(uint256).max, address(0)));
    }

    function _approveHostile() internal {
        vm.prank(attacker);
        hq.approve(address(d.router), type(uint256).max);
    }

    /// @dev Trades on the control market and checks that its fees were recorded and its fee work still runs.
    function _assertControlWorks() internal {
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 out = _buy(control, carol, 0.5 ether);
        _next();
        assertGt(_sell(control, carol, out / 2), 0, "control sells");
        _next();
        _trade(control, 4, 0.5 ether);
        assertGt(d.ledger.nativeOwed(treasury) + address(treasury).balance, treasuryBefore, "control platform fees recorded");
        d.hook.poke(control);
        _assertModuleCovers(control);
    }

    function test_feeOnTransferQuoteIsRefusedAtTheRouterAndHarmsNobody() public {
        hq.setMode(HostileQuote.Mode.FeeOnTransfer);
        _approveHostile();
        vm.prank(attacker);
        vm.expectRevert(MaxxingRouter.TaxedQuote.selector);
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        assertEq(hq.balanceOf(address(d.router)), 0, "router keeps nothing");
        _assertControlWorks();
    }

    function test_feeOnTransferQuoteCannotBeSettledThroughAGenericSwapContract() public {
        hq.setMode(HostileQuote.Mode.FeeOnTransfer);
        // A generic swap contract pays the pool manager with `transferFrom`; the pool manager sees less arrive than was owed.
        PoolKey memory key = d.adapter.poolKey(hostileToken);
        bool zeroForOne = Currency.unwrap(key.currency0) == address(hq);
        vm.startPrank(attacker);
        hq.approve(address(swapper), type(uint256).max);
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        swapper.swap(
            key,
            SwapParams(zeroForOne, -int256(100 ether), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        vm.stopPrank();
        _assertControlWorks();
    }

    function test_revertingQuoteBlocksOnlyItsOwnMarket() public {
        _approveHostile();
        vm.prank(attacker);
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        _next();
        hq.setMode(HostileQuote.Mode.RevertsTransfers);
        vm.prank(attacker);
        vm.expectRevert("transfers off");
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        // Fee jobs on the poisoned quote fail inside the job, never in the poke itself.
        d.hook.poke(hostileToken);
        _assertControlWorks();
    }

    function test_falseReturningQuoteIsRefused() public {
        hq.setMode(HostileQuote.Mode.FalseReturn);
        _approveHostile();
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("SafeERC20FailedOperation(address)", address(hq)));
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        _assertControlWorks();
    }

    function test_noReturnQuoteTradesLikeAnHonestOneAndConservesValue() public {
        hq.setMode(HostileQuote.Mode.NoReturn);
        _approveHostile();
        uint256 attackerBefore = hq.balanceOf(attacker);
        vm.prank(attacker);
        (uint256 spent, uint256 got) = d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        assertEq(spent, 100 ether);
        assertGt(got, 0);
        _next();
        vm.startPrank(attacker);
        IERC20(hostileToken).approve(address(d.router), type(uint256).max);
        (, uint256 back) = d.router.sellExactInput(hostileToken, got, 1, attacker, type(uint256).max);
        vm.stopPrank();
        assertLt(attackerBefore - hq.balanceOf(attacker), 100 ether, "selling returned some quote");
        assertLt(back, 100 ether, "a round trip never returns more than was paid");
        assertEq(hq.balanceOf(address(d.router)), 0);
        _assertControlWorks();
    }

    function test_quoteWhoseBalanceReadRevertsStopsOnlyItsOwnMarket() public {
        _approveHostile();
        vm.prank(attacker);
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        _next();
        hq.setMode(HostileQuote.Mode.BalanceReverts);
        vm.prank(attacker);
        vm.expectRevert("balance");
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        // The jobs of this market cannot read the module's balance; the poke still returns and the other market is unaffected.
        d.hook.poke(hostileToken);
        _assertControlWorks();
    }

    function test_rebasingQuoteBreaksOnlyItsOwnMarket() public {
        _approveHostile();
        hq.setMode(HostileQuote.Mode.Rebasing);
        hq.setRebaseBps(1_000);
        vm.prank(attacker);
        vm.expectRevert(MaxxingRouter.TaxedQuote.selector);
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        _assertControlWorks();
    }

    function test_blocklistedModuleMakesJobsFailButNeverTradesOrOtherMarkets() public {
        _approveHostile();
        // The module can receive nothing from the start, so every job that tries to pay it fails.
        hq.setMode(HostileQuote.Mode.Blocklist);
        hq.setBlocked(address(_module(hostileToken)), true);
        vm.recordLogs();
        uint256 bought;
        for (uint256 i; i < 14; ++i) {
            vm.prank(attacker);
            (, uint256 got) = d.router.buyExactInput(hostileToken, 150 ether, 1, attacker, type(uint256).max, address(0));
            bought += got;
            _next();
        }
        assertGt(bought, 0, "every trade went through");
        assertGt(d.ledger.projectOwed(hostileToken), 0, "undelivered project fees stay recorded");
        // Step 0 (the ledger's payment to the module) reverts and is undone on its own: no progress, so no JobFailed event, and
        // nothing was marked paid. `JobFailed` is only for a module whose `work` reverts.
        assertEq(_countJobFailures(hostileToken), 0, "a payment that fails is undone silently");
        assertEq(hq.balanceOf(address(_module(hostileToken))), 0, "the module received nothing");
        _assertControlWorks();
    }

    function test_hugeDecimalQuoteCannotHarmAnotherMarket() public {
        HostileQuote wide = new HostileQuote(255);
        wide.mint(attacker, type(uint128).max);
        vm.prank(attacker);
        (bool ok, bytes memory ret) =
            address(d.factory).call(abi.encodeCall(d.factory.launch, (_token("WIDE"), _cfgFor(address(wide), 1e30, 0, ""))));
        assertTrue(ok, "the launch itself is accepted");
        (address wideToken,) = abi.decode(ret, (address, bytes32));
        assertEq(d.marketCore.market(wideToken).quote, address(wide));
        _assertControlWorks();
    }

    function test_transferCallbackCannotReopenThePoolManagerOrTheRouter() public {
        _approveHostile();
        vm.prank(attacker);
        (, uint256 got) = d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        _next();
        // On the sell, the pool manager pays the quote out inside the router's unlock; the token calls `poke` from that transfer.
        hq.setMode(HostileQuote.Mode.Callback);
        hq.setCallback(address(d.hook), abi.encodeCall(MaxxingHook.poke, (hostileToken)), true);
        vm.startPrank(attacker);
        IERC20(hostileToken).approve(address(d.router), type(uint256).max);
        d.router.sellExactInput(hostileToken, got / 2, 1, attacker, type(uint256).max);
        vm.stopPrank();
        assertFalse(hq.callbackSucceeded(), "poke cannot open a second unlock");
        _assertControlWorks();
    }

    function test_transferCallbackIntoTheRouterIsRefusedByItsGuard() public {
        _approveHostile();
        hq.setMode(HostileQuote.Mode.Callback);
        hq.setCallback(address(d.router), _hostileBuyCall(1 ether), true);
        vm.prank(attacker);
        d.router.buyExactInput(hostileToken, 100 ether, 1, attacker, type(uint256).max, address(0));
        assertFalse(hq.callbackSucceeded(), "the nested router call was refused");
        _assertControlWorks();
    }

    function _countJobFailures(address token) internal returns (uint256 n) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == MaxxingHook.JobFailed.selector && logs[i].topics[1] == bytes32(uint256(uint160(token)))) ++n;
        }
    }
}
