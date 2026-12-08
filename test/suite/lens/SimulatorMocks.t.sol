// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SwapSimulator} from "../../../src/lens/SwapSimulator.sol";

contract SimWrappedNative is ERC20("Wrapped", "WNAT") {
    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        payable(msg.sender).transfer(amount);
    }
}

/// @dev A Uniswap v2 pair's swap, cut to what the simulator touches: constant product, 0.3% fee, balances checked against reserves.
contract SimV2Pair {
    address public token0;
    address public token1;
    uint112 internal r0;
    uint112 internal r1;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (r0, r1, 0);
    }

    function sync() public {
        r0 = uint112(IERC20(token0).balanceOf(address(this)));
        r1 = uint112(IERC20(token1).balanceOf(address(this)));
    }

    function swap(uint256 out0, uint256 out1, address to, bytes calldata) external {
        if (out0 > 0) IERC20(token0).transfer(to, out0);
        if (out1 > 0) IERC20(token1).transfer(to, out1);
        uint256 b0 = IERC20(token0).balanceOf(address(this));
        uint256 b1 = IERC20(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - out0 ? b0 - (r0 - out0) : 0;
        uint256 in1 = b1 > r1 - out1 ? b1 - (r1 - out1) : 0;
        require(in0 > 0 || in1 > 0, "INSUFFICIENT_INPUT");
        require((b0 * 1000 - in0 * 3) * (b1 * 1000 - in1 * 3) >= uint256(r0) * r1 * 1_000_000, "K");
        sync();
    }
}

/// @dev The two fee-on-transfer swaps of the Uniswap v2 router: what arrives at the pair is what trades.
contract SimV2Router {
    SimWrappedNative internal immutable wnat;
    SimV2Pair internal immutable pair;

    constructor(SimWrappedNative w, SimV2Pair p) {
        wnat = w;
        pair = p;
    }

    receive() external payable {}

    function _out(address tokenIn) internal view returns (uint256 amountOut, bool inIs0) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        inIs0 = pair.token0() == tokenIn;
        (uint256 rIn, uint256 rOut) = inIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 amountIn = IERC20(tokenIn).balanceOf(address(pair)) - rIn;
        amountOut = (amountIn * 997 * rOut) / (rIn * 1000 + amountIn * 997);
    }

    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256, address[] calldata path, address to, uint256) external payable {
        wnat.deposit{value: msg.value}();
        wnat.transfer(address(pair), msg.value);
        (uint256 out, bool inIs0) = _out(path[0]);
        pair.swap(inIs0 ? 0 : out, inIs0 ? out : 0, to, "");
    }

    function swapExactTokensForETHSupportingFeeOnTransferTokens(uint256 amountIn, uint256, address[] calldata path, address to, uint256) external {
        IERC20(path[0]).transferFrom(msg.sender, address(pair), amountIn);
        (uint256 out, bool inIs0) = _out(path[0]);
        pair.swap(inIs0 ? 0 : out, inIs0 ? out : 0, address(this), "");
        wnat.withdraw(out);
        payable(to).transfer(out);
    }
}

/// @dev A Uniswap v3 pool cut to an exact-input swap at a fixed price of one, minus 0.3%: it pays out, asks the caller's callback
///      for the input, and checks that the input arrived.
contract SimV3Pool {
    address public token0;
    address public token1;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        uint256 amountIn = uint256(amountSpecified);
        uint256 out = amountIn * 997 / 1000;
        (address tokenIn, address tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 before = IERC20(tokenIn).balanceOf(address(this));
        IERC20(tokenOut).transfer(recipient, out);
        (amount0, amount1) = zeroForOne ? (int256(amountIn), -int256(out)) : (-int256(out), int256(amountIn));
        ISimV3Callback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IERC20(tokenIn).balanceOf(address(this)) >= before + amountIn, "IIA");
    }
}

interface ISimV3Callback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// @dev Lets a direct transfer to the pool through, but keeps everything a router pulls with transferFrom.
contract SimRouterHoneypotToken is ERC20("RouterTrap", "TRAP") {
    address public pair;

    constructor() {
        _mint(msg.sender, 1e30);
    }

    function setPair(address p) external {
        pair = p;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (to == pair && pair != address(0)) {
            _spendAllowance(from, msg.sender, value);
            _update(from, address(0xdead), value);
            return true;
        }
        return super.transferFrom(from, to, value);
    }
}

/// @dev Tops the pair up from its own stash and syncs it while a sell is being transferred in, as fee-swapping tax tokens do.
contract SimSyncingToken is ERC20("Sync", "SYNC") {
    address public pair;

    constructor() {
        _mint(msg.sender, 1e30);
    }

    function setPair(address p) external {
        pair = p;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (to == pair && pair != address(0) && from != address(this) && balanceOf(address(this)) > 0) {
            super._update(address(this), pair, balanceOf(address(this)));
            SimV2Pair(pair).sync();
        }
        super._update(from, to, value);
    }
}

contract SimPlainToken is ERC20("Plain", "PLN") {
    constructor() {
        _mint(msg.sender, 1e30);
    }
}

/// @dev Takes `bps` of every transfer to or from `pair`: a buy tax and a sell tax.
contract SimTaxToken is ERC20("Taxed", "TAX") {
    address public pair;
    uint256 public immutable bps;

    constructor(uint256 bps_) {
        bps = bps_;
        _mint(msg.sender, 1e30);
    }

    function setPair(address p) external {
        pair = p;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (pair != address(0) && (from == pair || to == pair)) {
            uint256 fee = (value * bps) / 10_000;
            super._update(from, address(0xFEE), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @dev Taxes every transfer between ordinary wallets, not trades with the pair.
contract SimTransferTaxToken is ERC20("WalletTax", "WTAX") {
    constructor() {
        _mint(msg.sender, 1e30);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to == address(0xdEaD)) {
            uint256 fee = value / 10;
            super._update(from, address(0xFEE), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @dev Charges the sender on top of the amount for a transfer to the probe address: the receiver gets the full amount, the
///      sender loses a tenth more.
contract SimSenderChargeToken is ERC20("SenderCharge", "SCHG") {
    constructor() {
        _mint(msg.sender, 1e30);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to == address(0xdEaD)) super._update(from, address(0xFEE), value / 10);
        super._update(from, to, value);
    }
}

/// @dev The classic honeypot: anyone can buy from the pool; only the owner can send tokens back to it.
contract SimHoneypotToken is ERC20("Honey", "HONEY") {
    address public pool;
    address public immutable owner;

    constructor() {
        owner = msg.sender;
        _mint(msg.sender, 1e30);
    }

    function setPool(address p) external {
        pool = p;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!(to == pool && from != owner && pool != address(0)), "TRADING_DISABLED");
        super._update(from, to, value);
    }
}

/// @dev `SwapSimulator` against mock v2, v3 and v4 pools. These tests use no MAXXING contracts, so they do not use the deploy
///      fixture.
contract SwapSimulatorMocksTest is Test {
    SimWrappedNative internal wnat;
    SwapSimulator internal sim;

    function setUp() public {
        wnat = new SimWrappedNative();
        sim = new SwapSimulator();
        vm.deal(address(sim), 100 ether);
    }

    function _v2(address token) internal returns (SimV2Pair pair) {
        pair = new SimV2Pair(token, address(wnat));
        IERC20(token).transfer(address(pair), 1_000_000e18);
        wnat.mint(address(pair), 100 ether);
        pair.sync();
    }

    function _target(SwapSimulator.Kind kind, address pool, address token) internal view returns (SwapSimulator.Target memory t) {
        t.kind = kind;
        t.pool = pool;
        t.token = token;
        t.quote = address(wnat);
        t.wrappedNative = address(wnat);
        t.amountIn = 1 ether;
    }

    // ---- v2 ----

    function test_v2PlainTokenBuysAndSellsWithNoTax() public {
        SimPlainToken token = new SimPlainToken();
        SimV2Pair pair = _v2(address(token));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(r.buyOk && r.sellOk && r.transferOk);
        assertEq(r.tokensReceived, r.tokensExpected, "no buy tax");
        assertEq(r.quoteReceived, r.quoteExpected, "no sell tax");
        assertEq(r.transferSent, r.tokensReceived / 100, "the probe is 1% of the buy");
        assertEq(r.transferArrived, r.transferSent, "no transfer tax");
        assertGt(r.quoteReceived, 0.98 ether, "a round trip loses only the two 0.3% fees and the price impact");
        assertGt(r.buyGas, 0);
        assertGt(r.sellGas, 0);
        assertEq(r.buyError.length, 0);
        assertEq(r.sellError.length, 0);
    }

    function test_v2TaxTokenShowsItsBuyAndSellTax() public {
        SimTaxToken token = new SimTaxToken(1_000);
        SimV2Pair pair = _v2(address(token));
        token.setPair(address(pair));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(r.buyOk && r.sellOk);
        assertApproxEqRel(r.tokensReceived, (r.tokensExpected * 9) / 10, 1e14, "10% buy tax");
        assertApproxEqRel(r.quoteReceived, (r.quoteExpected * 9) / 10, 1e15, "10% sell tax");
        assertEq(r.transferArrived, r.transferSent, "ordinary transfers are not taxed");
    }

    function test_v2TransferTaxShowsInTheTransferProbe() public {
        SimTransferTaxToken token = new SimTransferTaxToken();
        SimV2Pair pair = _v2(address(token));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(r.buyOk && r.transferOk);
        assertEq(r.transferArrived, r.transferSent - r.transferSent / 10, "10% of the probe is taken");
        assertEq(r.transferTaken, r.transferSent, "a receiver-side tax leaves the sender's balance short by exactly the amount");
    }

    function test_v2NormalTokenTransferTakenEqualsTransferSent() public {
        SimPlainToken token = new SimPlainToken();
        SimV2Pair pair = _v2(address(token));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(r.transferOk);
        assertGt(r.transferSent, 0);
        assertEq(r.transferTaken, r.transferSent, "nothing extra leaves the simulator");
        assertEq(r.transferArrived, r.transferSent);
    }

    function test_v2SenderChargeShowsAsTransferTakenAboveTransferSent() public {
        SimSenderChargeToken token = new SimSenderChargeToken();
        SimV2Pair pair = _v2(address(token));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(r.buyOk && r.transferOk);
        assertEq(r.transferArrived, r.transferSent, "the receiver gets the full amount");
        assertGt(r.transferTaken, r.transferSent, "but the sender is charged on top");
        assertEq(r.transferTaken, r.transferSent + r.transferSent / 10, "a tenth extra");
    }

    function test_transferProbeReturnsArrivedAndTakenForADirectCall() public {
        SimSenderChargeToken token = new SimSenderChargeToken();
        token.transfer(address(sim), 1_000 ether);
        vm.prank(address(sim));
        (uint256 arrived, uint256 taken) = sim.transferProbe(address(token), 100 ether);
        assertEq(arrived, 100 ether);
        assertEq(taken, 110 ether);
        SimPlainToken plain = new SimPlainToken();
        plain.transfer(address(sim), 1_000 ether);
        vm.prank(address(sim));
        (arrived, taken) = sim.transferProbe(address(plain), 100 ether);
        assertEq(arrived, 100 ether);
        assertEq(taken, 100 ether);
    }

    function test_v2HoneypotBuysButCannotSell() public {
        SimHoneypotToken token = new SimHoneypotToken();
        SimV2Pair pair = _v2(address(token));
        token.setPool(address(pair));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(r.buyOk, "the buy goes through");
        assertGt(r.tokensReceived, 0);
        assertFalse(r.sellOk, "the sell does not");
        assertGt(r.sellError.length, 0);
        assertEq(r.quoteReceived, 0);
    }

    function test_v2HoneypotThatOnlyTrapsTheRouterIsCaughtThroughTheRouter() public {
        SimRouterHoneypotToken token = new SimRouterHoneypotToken();
        SimV2Pair pair = _v2(address(token));
        token.setPair(address(pair));
        SwapSimulator.Result memory direct = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(direct.sellOk);
        assertEq(direct.quoteReceived, direct.quoteExpected);
        SimV2Router router = new SimV2Router(wnat, pair);
        SwapSimulator.Target memory t = _target(SwapSimulator.Kind.V2, address(pair), address(token));
        t.v2Router = address(router);
        SwapSimulator.Result memory routed = sim.simulate(t);
        assertTrue(routed.buyOk);
        assertTrue(!routed.sellOk || routed.quoteReceived == 0, "selling through the router gets nothing");
    }

    function test_v2PlainTokenThroughTheRouterHasNoTax() public {
        SimPlainToken token = new SimPlainToken();
        SimV2Pair pair = _v2(address(token));
        SwapSimulator.Target memory t = _target(SwapSimulator.Kind.V2, address(pair), address(token));
        t.v2Router = address(new SimV2Router(wnat, pair));
        SwapSimulator.Result memory r = sim.simulate(t);
        assertTrue(r.buyOk && r.sellOk);
        assertEq(r.tokensReceived, r.tokensExpected);
        assertEq(r.quoteReceived, r.quoteExpected);
    }

    function test_v2TokenThatSyncsThePairDuringASellIsNotReadAsBroken() public {
        SimSyncingToken token = new SimSyncingToken();
        SimV2Pair pair = _v2(address(token));
        token.transfer(address(token), 1_000e18);
        token.setPair(address(pair));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertTrue(r.buyOk && r.sellOk, "the sell fills");
    }

    function test_v2PoolThatCannotBeBoughtFromReportsTheBuyError() public {
        SimPlainToken token = new SimPlainToken();
        SimV2Pair pair = new SimV2Pair(address(token), address(wnat));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V2, address(pair), address(token)));
        assertFalse(r.buyOk);
        assertFalse(r.sellOk);
        assertGt(r.buyError.length, 0);
        assertEq(r.buyGas, 0, "a failed buy reports no gas");
    }

    // ---- v3 ----

    function _v3(address token) internal returns (SimV3Pool pool) {
        pool = new SimV3Pool(token, address(wnat));
        IERC20(token).transfer(address(pool), 1_000_000e18);
        wnat.mint(address(pool), 1_000_000 ether);
    }

    function test_v3PlainTokenRoundTripAtTheMockPrice() public {
        SimPlainToken token = new SimPlainToken();
        SimV3Pool pool = _v3(address(token));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V3, address(pool), address(token)));
        assertTrue(r.buyOk && r.sellOk && r.transferOk);
        assertEq(r.tokensExpected, 0.997 ether, "the mock pays 99.7% of the input");
        assertEq(r.tokensReceived, r.tokensExpected);
        assertEq(r.quoteExpected, r.quoteReceived);
        assertGt(r.quoteReceived, 0);
    }

    function test_v3TaxTokenShowsLessThanTheMockPaid() public {
        SimTaxToken token = new SimTaxToken(1_000);
        SimV3Pool pool = _v3(address(token));
        token.setPair(address(pool));
        SwapSimulator.Result memory r = sim.simulate(_target(SwapSimulator.Kind.V3, address(pool), address(token)));
        assertTrue(r.buyOk);
        assertEq(r.tokensReceived, r.tokensExpected * 9 / 10, "10% buy tax");
    }

    function test_v3CallbacksOnlyAcceptTheNamedPool() public {
        bytes memory data = abi.encode(address(0xBEEF), address(wnat));
        vm.expectRevert(SwapSimulator.OnlySelf.selector);
        sim.uniswapV3SwapCallback(1, 0, data);
        vm.expectRevert(SwapSimulator.OnlySelf.selector);
        sim.pancakeV3SwapCallback(1, 0, data);
    }

    // ---- steps and callbacks ----

    function test_onlyTheSimulatorCanRunItsSteps() public {
        SimPlainToken token = new SimPlainToken();
        SwapSimulator.Target memory t = _target(SwapSimulator.Kind.V2, address(_v2(address(token))), address(token));
        vm.expectRevert(SwapSimulator.OnlySelf.selector);
        sim.buy(t);
        vm.expectRevert(SwapSimulator.OnlySelf.selector);
        sim.sell(t, 1);
        vm.expectRevert(SwapSimulator.OnlySelf.selector);
        sim.transferProbe(address(token), 1);
        vm.expectRevert(SwapSimulator.OnlySelf.selector);
        sim.unlockCallback("");
    }

    // ---- v4, against the real PoolManager, quoted in native coin ----

    function _v4(address token) internal returns (PoolManager manager, PoolKey memory key) {
        manager = new PoolManager(address(this));
        PoolModifyLiquidityTest router = new PoolModifyLiquidityTest(manager);
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(token), 3000, 60, IHooks(address(0)));
        manager.initialize(key, 79228162514264337593543950336);
        IERC20(token).approve(address(router), type(uint256).max);
        vm.deal(address(this), 1_000 ether);
        router.modifyLiquidity{value: 500 ether}(key, ModifyLiquidityParams(-6000, 6000, 1_000e18, 0), "");
    }

    function _v4Target(PoolManager manager, PoolKey memory key, address token) internal view returns (SwapSimulator.Target memory t) {
        t.kind = SwapSimulator.Kind.V4;
        t.token = token;
        t.quote = address(0);
        t.wrappedNative = address(wnat);
        t.amountIn = 1 ether;
        t.poolManager = IPoolManager(address(manager));
        t.key = key;
    }

    function test_v4PlainTokenRoundTrip() public {
        SimPlainToken token = new SimPlainToken();
        (PoolManager manager, PoolKey memory key) = _v4(address(token));
        SwapSimulator.Result memory r = sim.simulate(_v4Target(manager, key, address(token)));
        assertTrue(r.buyOk && r.sellOk, "buys and sells");
        assertEq(r.tokensReceived, r.tokensExpected);
        assertEq(r.quoteReceived, r.quoteExpected);
        assertGt(r.quoteReceived, 0.98 ether);
    }

    function test_v4HoneypotCannotBeSoldBackToThePoolManager() public {
        SimHoneypotToken token = new SimHoneypotToken();
        (PoolManager manager, PoolKey memory key) = _v4(address(token));
        token.setPool(address(manager));
        SwapSimulator.Result memory r = sim.simulate(_v4Target(manager, key, address(token)));
        assertTrue(r.buyOk);
        assertFalse(r.sellOk);
    }

    function test_v4UnlockCallbackRefusesAnyCallerOutsideAnUnlock() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(SwapSimulator.OnlySelf.selector);
        sim.unlockCallback("");
    }

    receive() external payable {}
}
