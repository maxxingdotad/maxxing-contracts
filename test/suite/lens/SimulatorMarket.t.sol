// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SwapSimulator} from "../../../src/lens/SwapSimulator.sol";
import {LensBase} from "./LensBase.sol";

contract MarketWrappedNative is ERC20("Wrapped coin", "WCOIN") {
    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }
}

/// @dev `SwapSimulator` against real MAXXING markets: its buy and its sell give what the same trades give through the swap
///      contract of the fixture, to the wei. Each comparison runs the simulation, rolls the chain back, then trades for real.
contract SimulatorMarketTest is LensBase {
    SwapSimulator internal sim;
    MarketWrappedNative internal wcoin;

    function setUp() public override {
        super.setUp();
        sim = new SwapSimulator();
        vm.deal(address(sim), 100 ether);
        wcoin = new MarketWrappedNative();
    }

    function _nativeTarget(address token, uint256 amountIn) internal view returns (SwapSimulator.Target memory t) {
        t.kind = SwapSimulator.Kind.V4;
        t.token = token;
        t.quote = address(0);
        t.wrappedNative = address(wcoin);
        t.amountIn = amountIn;
        t.poolManager = manager;
        t.key = d.adapter.poolKey(token);
    }

    function _simulateAndRollBack(SwapSimulator.Target memory t) internal returns (SwapSimulator.Result memory r) {
        uint256 id = vm.snapshotState();
        r = sim.simulate(t);
        vm.revertToState(id);
    }

    function _checkNativeMarket(uint16 fee, uint256 amountIn) internal {
        address token = _market(NATIVE, fee, "SIMN");
        _buyIn(token, bob, 1 ether);
        _next();
        SwapSimulator.Result memory r = _simulateAndRollBack(_nativeTarget(token, amountIn));
        assertTrue(r.buyOk && r.sellOk && r.transferOk, "simulation runs every step");
        assertEq(r.tokensReceived, r.tokensExpected, "the pool delta is what arrives");

        (, uint256 got) = _buyIn(token, alice, amountIn);
        assertEq(got, r.tokensReceived, "simulated buy equals the real buy");
        assertEq(r.transferSent, got / 100);
        assertEq(r.transferArrived, r.transferSent, "a market token has no transfer tax");
        assertEq(r.transferTaken, r.transferSent, "a market token charges the sender nothing extra");
        uint256 toSell = got - got / 100;
        (, uint256 out) = _sellIn(token, alice, toSell);
        assertEq(out, r.quoteReceived, "simulated sell equals the real sell");
        assertEq(r.quoteExpected, r.quoteReceived);
        assertGt(r.buyGas, 0);
        assertGt(r.sellGas, 0);
    }

    function test_simulationEqualsRealTradesNoCreatorFee() public {
        _checkNativeMarket(0, 1 ether);
    }

    function test_simulationEqualsRealTradesThreePercentFee() public {
        _checkNativeMarket(300, 0.5 ether);
    }

    function test_simulationEqualsRealTradesOnASmallBuy() public {
        _checkNativeMarket(100, 0.01 ether);
    }

    function test_simulationOnAWrappedCoinQuoteEqualsRealTrades() public {
        address token = _launch(creator, "SIMW", _cfgFor(address(wcoin), START_CAP, 200, _lanes(10_000, 0)));
        _pastLaunchLimits();
        SwapSimulator.Target memory t = _nativeTarget(token, 1 ether);
        t.quote = address(wcoin);
        SwapSimulator.Result memory r = _simulateAndRollBack(t);
        assertTrue(r.buyOk && r.sellOk, "buys and sells through a wrapped-coin pool");

        vm.deal(alice, 10 ether);
        vm.prank(alice);
        wcoin.deposit{value: 1 ether}();
        (, uint256 got) = _buyIn(token, alice, 1 ether);
        assertEq(got, r.tokensReceived);
        (, uint256 out) = _sellIn(token, alice, got - got / 100);
        assertEq(out, r.quoteReceived);
    }

    function test_simulationInTheLaunchBlockReportsTheBlockZeroShield() public {
        address token = _launch(creator, "SIMSHIELD", _cfg(0, ""));
        SwapSimulator.Result memory r = _simulateAndRollBack(_nativeTarget(token, 1 ether));
        assertFalse(r.buyOk, "a buy in the launch block is refused by the shield");
        assertGt(r.buyError.length, 0);
        assertFalse(r.sellOk);
        assertEq(r.tokensReceived, 0);
    }

    function test_simulationOfAnAddressWithNoPoolReportsABuyError() public {
        SwapSimulator.Target memory t = _nativeTarget(address(quote18), 1 ether);
        SwapSimulator.Result memory r = _simulateAndRollBack(t);
        assertFalse(r.buyOk);
        assertGt(r.buyError.length, 0);
    }
}
