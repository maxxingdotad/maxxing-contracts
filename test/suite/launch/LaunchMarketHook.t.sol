// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {IMarketHook} from "../../../src/hooks/IMarketHook.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev A market hook that records every call it receives.
contract RecordingMarketHook is IMarketHook {
    struct Call {
        address caller;
        address router;
        address token;
        bool isBuy;
        uint256 amountIn;
        bytes hookData;
    }

    Call[] internal _calls;

    function beforeTrade(address router, address token, bool isBuy, uint256 amountIn, bytes calldata hookData) external {
        _calls.push(Call(msg.sender, router, token, isBuy, amountIn, hookData));
    }

    function count() external view returns (uint256) {
        return _calls.length;
    }

    function callAt(uint256 index) external view returns (Call memory) {
        return _calls[index];
    }
}

/// @dev A market hook that refuses every trade.
contract RefusingMarketHook is IMarketHook {
    error Refused(address token, bool isBuy);

    function beforeTrade(address, address token, bool isBuy, uint256, bytes calldata) external pure {
        revert Refused(token, isBuy);
    }
}

/// @dev A market hook that burns all the gas it is given.
contract GasBurningMarketHook is IMarketHook {
    uint256 internal sink;

    function beforeTrade(address, address, bool, uint256, bytes calldata) external {
        while (true) {
            ++sink;
        }
    }
}

/// @dev Custom market hooks: approval at launch, calls on trades, and the effect of a hook that refuses or burns gas.
contract LaunchMarketHookTest is LaunchBase {
    RecordingMarketHook internal recorder;

    function setUp() public override {
        super.setUp();
        recorder = new RecordingMarketHook();
    }

    function _approve(address hook_) internal {
        vm.prank(owner);
        d.registry.setMarketHook(hook_, true);
    }

    function _hooked(address hook_) internal pure returns (LaunchFactory.LaunchConfig memory config) {
        config = _cfg(0, "");
        config.marketHook = hook_;
    }

    function _launchHooked(string memory symbol, address hook_) internal returns (address token) {
        _approve(hook_);
        token = _launch(creator, symbol, _hooked(hook_));
        _skip(1);
    }

    // ---------------------------------------------------------------- approval

    function test_anUnapprovedMarketHookIsRefusedAtLaunch() public {
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("HK0"), _hooked(address(recorder)));
        _approve(address(recorder));
        address token = _launch(creator, "HK1", _hooked(address(recorder)));
        assertEq(d.marketCore.market(token).marketHook, address(recorder));
    }

    function test_aMarketHookCannotBeAttachedWithoutApprovalThroughTheRouterEither() public {
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.router.launchAndBuy{value: 1 ether}(_token("HK2"), _hooked(address(recorder)), 1 ether, 1, vm.getBlockTimestamp(), address(0));
    }

    function test_aMarketWithoutAHookHasNoneRecorded() public {
        address token = _launchPlain("HK3");
        assertEq(d.marketCore.market(token).marketHook, address(0));
    }

    // ---------------------------------------------------------------- calls on trades

    function test_theHookIsCalledOnABuyWithTheInputBeforeFees() public {
        address token = _launchHooked("HB1", address(recorder));
        _buy(token, alice, 1 ether);
        assertEq(recorder.count(), 1);
        RecordingMarketHook.Call memory c = recorder.callAt(0);
        assertEq(c.caller, address(d.hook), "the market's swap hook calls it");
        assertEq(c.router, address(d.router), "the contract that opened the swap");
        assertEq(c.token, token);
        assertTrue(c.isBuy);
        assertEq(c.amountIn, 1 ether, "the quote the buyer pays, before the fee");
        assertEq(c.hookData.length, 0);
    }

    function test_theHookIsCalledOnASellWithTheTokensSold() public {
        address token = _launchHooked("HS1", address(recorder));
        uint256 out = _buy(token, alice, 1 ether);
        _next();
        _sell(token, alice, out / 2);
        assertEq(recorder.count(), 2);
        RecordingMarketHook.Call memory c = recorder.callAt(1);
        assertFalse(c.isBuy);
        assertEq(c.amountIn, out / 2, "the tokens sold");
        assertEq(c.token, token);
        assertEq(c.router, address(d.router));
    }

    function test_theHookSeesTheSwapContractAndHookDataOfAGenericSwap() public {
        address token = _launchHooked("HG1", address(recorder));
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(alice);
        swapper.swap{value: 0.5 ether}(
            key, SwapParams(true, -0.5 ether, TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), hex"abcd"
        );
        RecordingMarketHook.Call memory c = recorder.callAt(0);
        assertEq(c.router, address(swapper));
        assertEq(c.hookData, hex"abcd");
        assertEq(c.amountIn, 0.5 ether);
    }

    function test_theHookIsOnlyCalledForItsOwnMarket() public {
        address hooked = _launchHooked("HO1", address(recorder));
        address plain = _launchPlain("HO2");
        _buy(plain, alice, 1 ether);
        assertEq(recorder.count(), 0);
        _next();
        _buy(hooked, alice, 1 ether);
        assertEq(recorder.count(), 1);
    }

    function test_theBlock0ShieldRunsBeforeTheHookSoARefusedBuyNeverReachesIt() public {
        _approve(address(recorder));
        address token = _launch(creator, "HL1", _hooked(address(recorder)));
        (bool ok, bytes memory ret) = _tryBuy(token, alice, 1 ether);
        _assertHookRevert(ok, ret, MaxxingHook.Block0Closed.selector);
        assertEq(recorder.count(), 0, "a buy the shield refuses never reaches the hook");
        _skip(1);
        (ok,) = _tryBuy(token, alice, 0.01 ether);
        assertTrue(ok);
        assertEq(recorder.count(), 1);
    }

    function test_unapprovingAHookLeavesLiveMarketsCallingIt() public {
        address token = _launchHooked("HU1", address(recorder));
        vm.prank(owner);
        d.registry.setMarketHook(address(recorder), false);
        _buy(token, alice, 1 ether);
        assertEq(recorder.count(), 1, "the live market keeps its hook");
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("HU2"), _hooked(address(recorder)));
    }

    // ---------------------------------------------------------------- exact output

    function test_exactOutputWorksOnAMarketWithNoCustomHook() public {
        address token = _launchPlain("HX0");
        _poolBuyExactOut(token, alice, 5_000_000 ether);
        assertEq(ERC20(token).balanceOf(alice), 5_000_000 ether, "an exact-output buy delivers exactly the tokens asked for");
        _next();
        _swapSellExactOut(token, alice, 0.001 ether);
    }

    function test_exactOutputIsRefusedOnAMarketWithACustomHook() public {
        address token = _launchHooked("HX1", address(recorder));
        bytes memory expected = _wrappedBeforeSwap(abi.encodeWithSelector(MaxxingHook.ExactInputOnly.selector));
        vm.expectRevert(expected);
        this.poolBuyExactOutExternal(token, alice, 1_000 ether);
        _buy(token, bob, 1 ether);
        _next();
        vm.expectRevert(expected);
        this.swapSellExactOutExternal(token, bob, 0.01 ether);
        assertEq(recorder.count(), 1, "the refused exact-output trades never reached the hook");
    }

    function test_routerExactOutputIsRefusedOnAMarketWithACustomHook() public {
        address token = _launchHooked("HX2", address(recorder));
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(d.router).call{value: 1 ether}(
            abi.encodeCall(MaxxingRouter.buyExactOutput, (token, 1_000 ether, 1 ether, alice, vm.getBlockTimestamp(), address(0)))
        );
        _assertHookRevert(ok, ret, MaxxingHook.ExactInputOnly.selector);
    }

    function test_exactInputTradesKeepWorkingOnAMarketWithACustomHook() public {
        address token = _launchHooked("HX3", address(recorder));
        uint256 out = _buy(token, alice, 1 ether);
        assertGt(out, 0);
        _next();
        assertGt(_sell(token, alice, out), 0);
    }

    function poolBuyExactOutExternal(address token, address who, uint256 tokensOut) external {
        _poolBuyExactOut(token, who, tokensOut);
    }

    function swapSellExactOutExternal(address token, address who, uint256 quoteOut) external {
        _swapSellExactOut(token, who, quoteOut);
    }

    // ---------------------------------------------------------------- hooks that fail

    function test_aRefusingHookStopsEveryTradeOfItsMarketAndNoOther() public {
        RefusingMarketHook refusing = new RefusingMarketHook();
        address bad = _launchHooked("HR1", address(refusing));
        address good = _launchPlain("HR2");
        (bool ok, bytes memory ret) = _tryBuy(bad, alice, 1 ether);
        assertFalse(ok);
        (,,, bytes memory reason) = this.decodeWrapped(ret);
        assertEq(reason, abi.encodeWithSelector(RefusingMarketHook.Refused.selector, bad, true), "the hook's own error is carried");
        assertGt(_buy(good, alice, 1 ether), 0, "other markets trade as usual");
        assertEq(ERC20(bad).balanceOf(alice), 0);
    }

    function test_aRefusingHookAlsoStopsSellsSoItsMarketCanFreezeForGood() public {
        // The hook is chosen at launch from the owner's approved list and cannot change: a hook that stops refusing trades is the
        // only way out, so this records what a refusing hook does to a holder.
        NotYetRefusingHook late = new NotYetRefusingHook();
        address token = _launchHooked("HR3", address(late));
        uint256 out = _buy(token, alice, 1 ether);
        late.refuse();
        _next();
        (bool ok, bytes memory ret) = _trySell(token, alice, out / 2);
        assertFalse(ok);
        (,,, bytes memory reason) = this.decodeWrapped(ret);
        assertEq(bytes4(reason), NotYetRefusingHook.Refused.selector);
        late.allow();
        _next();
        (ok,) = _trySell(token, alice, out / 2);
        assertTrue(ok, "a hook that allows trades again unfreezes the market");
    }

    function test_aGasBurningHookMakesTradesOnItsMarketFailWithoutHarmingOthers() public {
        GasBurningMarketHook burner = new GasBurningMarketHook();
        address bad = _launchHooked("HG2", address(burner));
        address good = _launchPlain("HG3");
        vm.prank(alice);
        (bool ok,) = address(d.router).call{gas: 4_000_000, value: 1 ether}(
            abi.encodeCall(MaxxingRouter.buyExactInput, (bad, 1 ether, 1, alice, vm.getBlockTimestamp(), address(0)))
        );
        assertFalse(ok, "the trade fails when the hook uses all its gas");
        assertEq(ERC20(bad).balanceOf(alice), 0);
        vm.prank(alice);
        (ok,) = address(d.router).call{gas: 4_000_000, value: 1 ether}(
            abi.encodeCall(MaxxingRouter.buyExactInput, (good, 1 ether, 1, alice, vm.getBlockTimestamp(), address(0)))
        );
        assertTrue(ok, "another market trades inside the same gas limit");
    }
}

/// @dev A hook that allows trades until told to refuse them, and can be told to allow them again.
contract NotYetRefusingHook is IMarketHook {
    error Refused();

    bool internal refusing;

    function refuse() external {
        refusing = true;
    }

    function allow() external {
        refusing = false;
    }

    function beforeTrade(address, address, bool, uint256, bytes calldata) external view {
        if (refusing) revert Refused();
    }
}
