// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Vm} from "forge-std/Vm.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev What the hook's `Buy` or `Sell` event reported for one trade.
struct TradeLog {
    bool isBuy;
    uint256 first; // Buy: quote paid, fees included. Sell: tokens sold.
    uint256 second; // Buy: tokens received. Sell: quote out of the pool before fees.
    uint256 platformFee;
    uint256 projectFee;
    uint160 sqrtPrice;
}

/// @dev Helpers shared by the lens tests: markets of every quote kind, trades with their hook event, exact-output trades.
abstract contract LensBase is MaxxingBase {
    using StateLibrary for IPoolManager;

    /// @dev Quote kinds: 0 native coin, 1 an 18-decimal token, 2 a 6-decimal token.
    uint8 internal constant NATIVE = 0;
    uint8 internal constant ERC18 = 1;
    uint8 internal constant ERC6 = 2;

    function _quoteAddress(uint8 kind) internal view returns (address) {
        return kind == NATIVE ? address(0) : kind == ERC18 ? address(quote18) : address(quote6);
    }

    /// @dev Starting market cap used for each quote kind, in that quote's base units.
    function _startCapOf(uint8 kind) internal pure returns (uint256) {
        return kind == NATIVE ? START_CAP : kind == ERC18 ? 5_000 ether : 5_000e6;
    }

    /// @dev A market of the given quote kind. With a creator fee, the whole fee goes to the Creator Wallet payout lane, so no job
    ///      trades in the pool and a quote taken before a trade is exact for it. Launch limits are already over.
    function _market(uint8 kind, uint16 fee, string memory symbol) internal returns (address token) {
        token = _launch(creator, symbol, _cfgFor(_quoteAddress(kind), _startCapOf(kind), fee, fee == 0 ? bytes("") : _lanes(10_000, 0)));
        _pastLaunchLimits();
    }

    function _poolId(address token) internal view returns (PoolId) {
        return PoolId.wrap(d.marketCore.market(token).marketId);
    }

    function _sqrtPrice(address token) internal view returns (uint160 sqrtPrice) {
        (sqrtPrice,,,) = manager.getSlot0(_poolId(token));
    }

    // ---------------------------------------------------------------- hook events

    function _recordLogs() internal {
        vm.recordLogs();
    }

    /// @dev The last `Buy` or `Sell` event the hook emitted since `_recordLogs`.
    function _tradeLog() internal returns (TradeLog memory log) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory entry = logs[i - 1];
            if (entry.emitter != address(d.hook) || entry.topics.length == 0) continue;
            bool isBuy = entry.topics[0] == MaxxingHook.Buy.selector;
            if (!isBuy && entry.topics[0] != MaxxingHook.Sell.selector) continue;
            (, uint256 first, uint256 second, uint256 platformFee, uint256 projectFee, uint160 sqrtPrice) =
                abi.decode(entry.data, (bytes32, uint256, uint256, uint256, uint256, uint160));
            log = TradeLog(isBuy, first, second, platformFee, projectFee, sqrtPrice);
            found = true;
            break;
        }
        assertTrue(found, "the hook emitted no Buy or Sell event");
    }

    // ---------------------------------------------------------------- exact-output trades through the router

    function _approveQuote(address token, address who) internal {
        address quote = d.marketCore.market(token).quote;
        if (quote != address(0)) {
            vm.prank(who);
            ERC20(quote).approve(address(d.router), type(uint256).max);
        }
    }

    function _buyExactOut(address token, address who, uint256 tokensOut, uint256 maxIn) internal returns (uint256 spent, uint256 got) {
        address quote = d.marketCore.market(token).quote;
        _approveQuote(token, who);
        vm.prank(who);
        (spent, got) = d.router.buyExactOutput{value: quote == address(0) ? maxIn : 0}(
            token, tokensOut, maxIn, who, vm.getBlockTimestamp(), address(0)
        );
    }

    function _sellExactOut(address token, address who, uint256 quoteOut, uint256 maxTokensIn)
        internal
        returns (uint256 spent, uint256 got)
    {
        vm.prank(who);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(who);
        (spent, got) = d.router.sellExactOutput(token, quoteOut, maxTokensIn, who, vm.getBlockTimestamp());
    }

    function _buyIn(address token, address who, uint256 amountIn) internal returns (uint256 spent, uint256 got) {
        address quote = d.marketCore.market(token).quote;
        _approveQuote(token, who);
        vm.prank(who);
        (spent, got) =
            d.router.buyExactInput{value: quote == address(0) ? amountIn : 0}(token, amountIn, 1, who, vm.getBlockTimestamp(), address(0));
    }

    function _sellIn(address token, address who, uint256 amountIn) internal returns (uint256 spent, uint256 got) {
        vm.prank(who);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(who);
        (spent, got) = d.router.sellExactInput(token, amountIn, 1, who, vm.getBlockTimestamp());
    }

    // ---------------------------------------------------------------- arithmetic named in the design

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return (a + b - 1) / b;
    }

    /// @dev Fee of an exact-input trade: `ceil(amount * bps / 10,000)`.
    function _feeWithin(uint256 amount, uint256 bps) internal pure returns (uint256) {
        return _ceilDiv(amount * bps, 10_000);
    }

    /// @dev Fee of an exact-output trade: `ceil(net * 10,000 / (10,000 - bps)) - net`.
    function _feeOnTop(uint256 net, uint256 bps) internal pure returns (uint256) {
        return _ceilDiv(net * 10_000, 10_000 - bps) - net;
    }

    function _platformPart(uint256 total, uint256 protocolBps, uint256 bps) internal pure returns (uint256) {
        return total * protocolBps / bps;
    }

    /// @dev True when `data` contains `selector` at any offset: a hook error reaches the caller wrapped by the pool manager.
    function _contains(bytes memory data, bytes4 selector) internal pure returns (bool) {
        if (data.length < 4) return false;
        for (uint256 i; i + 4 <= data.length; ++i) {
            if (data[i] == selector[0] && data[i + 1] == selector[1] && data[i + 2] == selector[2] && data[i + 3] == selector[3]) {
                return true;
            }
        }
        return false;
    }
}
