// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev An outsider that opens its own unlock on the pool manager and tries to take liquidity out of the adapter's position.
contract PositionRemover is IUnlockCallback {
    IPoolManager internal immutable pm;

    constructor(IPoolManager pm_) {
        pm = pm_;
    }

    function remove(PoolKey memory key, int24 lower, int24 upper, uint128 liquidity, bytes32 salt) external {
        pm.unlock(abi.encode(key, lower, upper, liquidity, salt));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, int24 lower, int24 upper, uint128 liquidity, bytes32 salt) =
            abi.decode(data, (PoolKey, int24, int24, uint128, bytes32));
        pm.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, -int256(uint256(liquidity)), salt), "");
        return "";
    }
}

/// @dev The launch position: the whole supply sits in one locked range, for both token orderings and every quote kind.
contract LaunchPositionTest is LaunchBase {
    using StateLibrary for IPoolManager;

    function _marketFor(uint8 kind, bool wantToken0, string memory symbol) internal returns (address token) {
        token = _launchOrdered(_quoteOf(kind), wantToken0, kind == 2 ? 5_000e6 : 5_000 ether, symbol);
    }

    function _assertSupplyInPosition(address token) internal view {
        ERC20 t = ERC20(token);
        assertEq(t.totalSupply(), TOTAL_SUPPLY, "total supply");
        uint256 inPool = t.balanceOf(address(manager));
        uint256 inAdapter = t.balanceOf(address(d.adapter));
        assertEq(inPool + inAdapter, TOTAL_SUPPLY, "supply is held only by the pool manager and the adapter");
        // The position holds what its liquidity funds, rounded down to whole liquidity units; the rest stays in the adapter.
        assertLe(inAdapter, TOTAL_SUPPLY / 1e9, "rounding leftover in the adapter is below one billionth of the supply");
        assertGt(inPool, TOTAL_SUPPLY - TOTAL_SUPPLY / 1e9, "the pool manager holds the supply");
        address[9] memory others = [
            creator,
            owner,
            address(d.factory),
            address(d.router),
            address(d.hook),
            address(d.ledger),
            address(d.marketCore),
            address(d.creatorLock),
            address(d.takeover)
        ];
        for (uint256 i; i < others.length; ++i) {
            assertEq(t.balanceOf(others[i]), 0, "no other protocol address holds tokens");
        }
    }

    function test_wholeSupplyIsInTheAdaptersPositionNativeQuote() public {
        address token = _launchOrdered(address(0), false, START_CAP, "NAT");
        assertFalse(_tokenIs0(token));
        _assertSupplyInPosition(token);
    }

    function test_wholeSupplyIsInTheAdaptersPositionToken0And18Decimals() public {
        address token = _marketFor(1, true, "T0Q18");
        assertTrue(_tokenIs0(token));
        _assertSupplyInPosition(token);
    }

    function test_wholeSupplyIsInTheAdaptersPositionToken1And18Decimals() public {
        address token = _marketFor(1, false, "T1Q18");
        assertFalse(_tokenIs0(token));
        _assertSupplyInPosition(token);
    }

    function test_wholeSupplyIsInTheAdaptersPositionToken0And6Decimals() public {
        address token = _marketFor(2, true, "T0Q6");
        assertTrue(_tokenIs0(token));
        _assertSupplyInPosition(token);
    }

    function test_wholeSupplyIsInTheAdaptersPositionToken1And6Decimals() public {
        address token = _marketFor(2, false, "T1Q6");
        assertFalse(_tokenIs0(token));
        _assertSupplyInPosition(token);
    }

    function test_poolManagerPositionMatchesTheAdaptersRecord() public {
        address token = _launchOrdered(address(quote18), true, START_CAP, "REC");
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        assertGt(m.launch.liquidity, 0);
        assertEq(_poolLaunchLiquidity(token), m.launch.liquidity, "pool manager liquidity equals the record");
        assertEq(m.quote, address(quote18));
        assertEq(m.marketId, d.marketCore.market(token).marketId);
    }

    function test_rangeRunsFromTheLaunchPriceToTheTickEdgeWhenTokenIsCurrency0() public {
        address token = _launchOrdered(address(quote18), true, START_CAP, "RNG0");
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        assertEq(m.launch.upper, TickMath.maxUsableTick(60), "upper tick is the highest usable tick");
        assertEq(m.launch.lower % 60, 0);
        assertEq(_sqrtPrice(token), TickMath.getSqrtPriceAtTick(m.launch.lower), "pool starts at the lower tick price");
    }

    function test_rangeRunsFromTheTickEdgeToTheLaunchPriceWhenTokenIsCurrency1() public {
        address token = _launchOrdered(address(quote18), false, START_CAP, "RNG1");
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        assertEq(m.launch.lower, TickMath.minUsableTick(60), "lower tick is the lowest usable tick");
        assertEq(m.launch.upper % 60, 0);
        assertEq(_sqrtPrice(token), TickMath.getSqrtPriceAtTick(m.launch.upper), "pool starts at the upper tick price");
    }

    function test_positionIsUnchangedByTradesInBothDirections() public {
        address token = _launchPlain("TRD");
        UniswapV4Adapter.MarketLiquidity memory before_ = d.adapter.marketLiquidity(token);
        uint256 out = _buy(token, alice, 3 ether);
        _next();
        _sell(token, alice, out / 3);
        _next();
        _buy(token, bob, 1 ether);
        UniswapV4Adapter.MarketLiquidity memory after_ = d.adapter.marketLiquidity(token);
        assertEq(after_.launch.liquidity, before_.launch.liquidity);
        assertEq(after_.launch.lower, before_.launch.lower);
        assertEq(after_.launch.upper, before_.launch.upper);
        assertEq(_poolLaunchLiquidity(token), before_.launch.liquidity, "pool manager still holds the full position");
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY);
    }

    function test_outsiderCannotRemoveLiquidityFromTheAdaptersPosition() public {
        address token = _launchPlain("RMV");
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        bytes32 launchSalt = d.adapter.positionSalt(token);
        PositionRemover remover = new PositionRemover(manager);
        PoolKey memory key = d.adapter.poolKey(token);
        // The position is keyed by its owner: the remover's own position with the same ticks and salt is empty, so the removal
        // underflows its liquidity inside the pool manager.
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        remover.remove(key, m.launch.lower, m.launch.upper, m.launch.liquidity, launchSalt);
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        remover.remove(key, m.launch.lower, m.launch.upper, 1, launchSalt);
        assertEq(_poolLaunchLiquidity(token), m.launch.liquidity);
        assertEq(ERC20(token).balanceOf(address(remover)), 0);
    }

    function test_noAdapterCallerCanMoveOrRemoveLiquidity() public {
        address token = _launchPlain("ADP");
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        address[3] memory callers = [owner, creator, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(UniswapV4Adapter.Unauthorized.selector);
            d.adapter.createMarket(token, address(0), START_CAP);
            vm.expectRevert(UniswapV4Adapter.Unauthorized.selector);
            d.adapter.unlockCallback(abi.encode(token));
            vm.stopPrank();
        }
        vm.prank(owner);
        vm.expectRevert(UniswapV4Adapter.InvalidConfig.selector);
        d.adapter.configureFactory(owner);
        assertEq(_poolLaunchLiquidity(token), m.launch.liquidity);
    }

    function test_createMarketTakesThreeArgumentsAndOnlyTheFactoryMayCallIt() public {
        address token = makeAddr("fresh token");
        // The three argument selector is the only one: the old four argument form (with a module) does not exist.
        assertEq(UniswapV4Adapter.createMarket.selector, bytes4(keccak256("createMarket(address,address,uint256)")));
        vm.prank(address(d.router));
        vm.expectRevert(UniswapV4Adapter.Unauthorized.selector);
        d.adapter.createMarket(token, address(0), START_CAP);
        (bool ok,) = address(d.adapter)
            .call(abi.encodeWithSignature("createMarket(address,address,uint256,address)", token, address(0), START_CAP, address(0)));
        assertFalse(ok, "the four argument form is gone");
        // The factory is the one caller: it reaches the market checks (a token equal to its quote is refused).
        vm.prank(address(d.factory));
        vm.expectRevert(UniswapV4Adapter.InvalidMarket.selector);
        d.adapter.createMarket(token, token, START_CAP);
        vm.prank(address(d.factory));
        vm.expectRevert(UniswapV4Adapter.InvalidMarket.selector);
        d.adapter.createMarket(token, address(0), 0);
    }

    function test_positionSaltIsAFixedFunctionOfTheTokenAndDiffersPerToken() public {
        assertEq(d.adapter.positionSalt(address(0xBEEF)), bytes32(0xb4cd6e0a4ca4a68b3653fbbec81e746a3ce9676f99ec4be05be057170f5fc0e6));
        assertEq(d.adapter.positionSalt(address(1)), bytes32(0x9a7fba482b09573ca2ce2503606ca9013152aeb39258a3887eec48e771e1c843));
        assertTrue(d.adapter.positionSalt(address(0xBEEF)) != d.adapter.positionSalt(address(1)));
        // It needs no market: a launched token gets the same kind of salt, and two launched tokens differ.
        address a = _launchPlain("SA");
        address b = _launchPlain("SB");
        assertEq(d.adapter.positionSalt(a), keccak256(abi.encode("LAUNCH", a)));
        assertEq(d.adapter.positionSalt(b), keccak256(abi.encode("LAUNCH", b)));
        assertTrue(d.adapter.positionSalt(a) != d.adapter.positionSalt(b));
        assertGt(_poolLaunchLiquidity(a), 0, "the launch position sits under that salt");
        assertGt(_poolLaunchLiquidity(b), 0);
    }

    function test_adapterHasNoReceiveSoAPlainNativeTransferReverts() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(d.adapter).call{value: 1 ether}("");
        assertFalse(ok, "a direct native transfer to the adapter is refused");
        assertEq(ret.length, 0, "it has no receive or fallback to revert with a reason");
        assertEq(address(d.adapter).balance, 0);
        // Not even the pool manager's account can send it coins.
        vm.deal(address(manager), 1 ether);
        vm.prank(address(manager));
        (ok,) = address(d.adapter).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(address(d.adapter).balance, 0);
    }

    function test_adapterHasNoSupportPositionFunctions() public {
        address token = _launchPlain("NSP");
        bytes[5] memory calls = [
            abi.encodeWithSignature("addSupportLiquidity(address)", token),
            abi.encodeWithSignature("retrySupportLiquidity(address)", token),
            abi.encodeWithSignature("contributePermanentLiquidity(address,uint256,uint256)", token, 1, 1),
            abi.encodeWithSignature("liquidityContributor()"),
            abi.encodeWithSignature("positionSalts(address)", token)
        ];
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(address(d.factory));
            (bool ok,) = address(d.adapter).call(calls[i]);
            assertFalse(ok, "the old support position call does not exist");
        }
    }

    function test_noCallerCanMintTokensAfterLaunch() public {
        address token = _launchPlain("MNT");
        address[5] memory callers = [owner, creator, address(d.factory), address(d.adapter), address(d.router)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            (bool ok,) = token.call(abi.encodeWithSignature("mint(address,uint256)", callers[i], 1));
            assertFalse(ok, "mint(address,uint256) does not exist");
            vm.prank(callers[i]);
            (ok,) = token.call(abi.encodeWithSignature("initialize(address,uint256)", callers[i], 1));
            assertFalse(ok, "the clone cannot be initialized a second time");
        }
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY);
    }

    // ---------------------------------------------------------------- lockedLiquidityAt

    function _assertLockedLiquidity(address token) internal view {
        UniswapV4Adapter.MarketLiquidity memory m = d.adapter.marketLiquidity(token);
        uint128 liquidity = m.launch.liquidity;
        uint160 low = TickMath.getSqrtPriceAtTick(m.launch.lower);
        uint160 high = TickMath.getSqrtPriceAtTick(m.launch.upper);
        UniswapV4Adapter a = d.adapter;
        uint160 mid = low + (high - low) / 2;
        assertEq(a.lockedLiquidityAt(token, mid), liquidity, "inside the range");
        if (m.tokenIsCurrency0) {
            assertEq(a.lockedLiquidityAt(token, low), liquidity, "start price is counted (token is currency0)");
            assertEq(a.lockedLiquidityAt(token, low - 1), 0, "below the start price");
            assertEq(a.lockedLiquidityAt(token, high - 1), liquidity, "just below the far end");
            assertEq(a.lockedLiquidityAt(token, high), 0, "far end is excluded (token is currency0)");
            assertEq(_sqrtPrice(token), low);
            assertEq(a.lockedLiquidityAt(token, _sqrtPrice(token)), liquidity, "current price at launch");
        } else {
            assertEq(a.lockedLiquidityAt(token, high), liquidity, "start price is counted (token is currency1)");
            assertEq(a.lockedLiquidityAt(token, high + 1), 0, "above the start price");
            assertEq(a.lockedLiquidityAt(token, low + 1), liquidity, "just above the far end");
            assertEq(a.lockedLiquidityAt(token, low), 0, "far end is excluded (token is currency1)");
            assertEq(_sqrtPrice(token), high);
            assertEq(a.lockedLiquidityAt(token, _sqrtPrice(token)), liquidity, "current price at launch");
        }
    }

    function test_lockedLiquidityAtWhenTokenIsCurrency0() public {
        _assertLockedLiquidity(_launchOrdered(address(quote18), true, START_CAP, "LK0"));
    }

    function test_lockedLiquidityAtWhenTokenIsCurrency1() public {
        _assertLockedLiquidity(_launchOrdered(address(quote18), false, START_CAP, "LK1"));
        _assertLockedLiquidity(_launchOrdered(address(0), false, START_CAP, "LKN"));
    }

    function test_lockedLiquidityAtIsZeroForUnknownTokenAndZeroPrice() public {
        address token = _launchPlain("LKZ");
        assertEq(d.adapter.lockedLiquidityAt(makeAddr("unknown"), TickMath.MIN_SQRT_PRICE + 1), 0);
        assertEq(d.adapter.lockedLiquidityAt(token, 0), 0);
        assertEq(d.adapter.marketLiquidity(makeAddr("unknown")).marketId, bytes32(0));
        assertEq(d.adapter.poolKey(makeAddr("unknown")).tickSpacing, 0);
    }

    function test_lockedLiquidityFollowsThePriceAsTradesMoveIt() public {
        address token = _launchPlain("LKP");
        uint128 liquidity = d.adapter.marketLiquidity(token).launch.liquidity;
        _buy(token, alice, 5 ether);
        assertEq(d.adapter.lockedLiquidityAt(token, _sqrtPrice(token)), liquidity, "price moved inside the range, liquidity unchanged");
    }

    /// @dev Another account adds liquidity around the current price. The pool then runs on more liquidity, but only the adapter's
    ///      launch position counts as locked.
    function _assertOnlyTheLaunchPositionIsLocked(address token) internal {
        uint128 launchLiquidity = d.adapter.marketLiquidity(token).launch.liquidity;
        _skip(2);
        _buy(token, alice, 0.01 ether);
        (uint160 price, int24 tick,,) = manager.getSlot0(_poolId(token));
        int24 lower = (tick / 60) * 60 - 60;
        PoolModifyLiquidityTest helper = new PoolModifyLiquidityTest(manager);
        vm.startPrank(alice);
        ERC20(token).approve(address(helper), type(uint256).max);
        quote18.approve(address(helper), type(uint256).max);
        helper.modifyLiquidity{value: 100 ether}(d.adapter.poolKey(token), ModifyLiquidityParams(lower, lower + 120, 1e15, bytes32(0)), "");
        vm.stopPrank();
        assertEq(manager.getLiquidity(_poolId(token)), launchLiquidity + 1e15, "the pool's active liquidity includes the outsider");
        assertEq(d.adapter.lockedLiquidityAt(token, price), launchLiquidity, "only the launch position is counted");
        assertEq(d.adapter.marketLiquidity(token).launch.liquidity, launchLiquidity);
    }

    function test_lockedLiquidityIgnoresOutsiderLiquidityWhenTokenIsCurrency0() public {
        _assertOnlyTheLaunchPositionIsLocked(_launchOrdered(address(quote18), true, START_CAP, "LO0"));
    }

    function test_lockedLiquidityIgnoresOutsiderLiquidityWhenTokenIsCurrency1() public {
        _assertOnlyTheLaunchPositionIsLocked(_launchOrdered(address(quote18), false, START_CAP, "LO1"));
        _assertOnlyTheLaunchPositionIsLocked(_launchOrdered(address(0), false, START_CAP, "LON"));
    }
}
