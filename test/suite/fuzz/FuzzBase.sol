// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MaxxingBase, QuoteToken} from "../MaxxingBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {Types} from "../../../src/libraries/Types.sol";

/// @dev What one hook event (`Buy` or `Sell`) of a trade says. `volume` is the gross quote amount both fees were charged on.
struct Fill {
    bool found;
    bool isBuy;
    uint256 volume;
    uint256 tokens;
    uint256 platformFee;
    uint256 projectFee;
    uint160 sqrtPrice;
}

/// @dev Shares of the creator fee for the payout and reward lanes, in basis points of the fee. They add up to 10,000.
struct Lanes {
    uint16 payout;
    uint16 reward;
}

/// @dev Helpers shared by the fuzz and invariant tests of this folder: markets of the three quote kinds, funding, trades through
///      the router that report what the hook emitted, and the fee formulas written out independently of the contracts.
abstract contract FuzzBase is MaxxingBase {
    bytes32 internal constant BUY_TOPIC = keccak256("Buy(address,address,address,bytes32,uint256,uint256,uint256,uint256,uint160)");
    bytes32 internal constant SELL_TOPIC = keccak256("Sell(address,address,address,bytes32,uint256,uint256,uint256,uint256,uint160)");
    uint256 internal constant BPS = 10_000;
    uint256 internal constant MIN_START_CAP = 1_000;

    uint8 internal constant NATIVE = 0;
    uint8 internal constant Q18 = 1;
    uint8 internal constant Q6 = 2;

    /// @dev The quote of a kind: native coin, the 18-decimal token or the 6-decimal token.
    function _quoteOf(uint8 kind) internal view returns (address) {
        kind = kind % 3;
        return kind == NATIVE ? address(0) : (kind == Q18 ? address(quote18) : address(quote6));
    }

    function _decimalsOf(uint8 kind) internal pure returns (uint256) {
        kind = kind % 3;
        return kind == Q6 ? 6 : 18;
    }

    /// @dev One of the creator fees the registry accepts: 0, 1, 2 or 3 percent, in basis points.
    function _creatorFee(uint256 seed) internal pure returns (uint16) {
        return uint16((seed % 4) * 100);
    }

    /// @dev Value between 1 and `maxValue` spread over all magnitudes, so tiny and huge amounts are both common.
    function _scaled(uint256 raw, uint256 maxValue) internal pure returns (uint256 value) {
        if (maxValue <= 1) return 1;
        uint256 bits;
        for (uint256 m = maxValue; m != 0; m >>= 1) {
            ++bits;
        }
        uint256 width = 1 + (raw % bits);
        value = (raw >> 16) % (uint256(1) << width);
        if (value == 0) value = 1;
        if (value > maxValue) value = maxValue;
    }

    /// @dev A start cap spread over the whole range a launch may state, in the quote's base units.
    function _startCapFor(uint256 raw, uint8 kind) internal pure returns (uint256) {
        uint256 high = kind % 3 == Q6 ? 1e17 : 1e27;
        uint256 low = MIN_START_CAP;
        uint256 span = high - low;
        return low + _scaled(raw, span);
    }

    function _fund(uint8 kind, address who, uint256 amount) internal {
        address quote = _quoteOf(kind);
        if (quote == address(0)) {
            vm.deal(who, who.balance + amount);
        } else {
            QuoteToken(quote).mint(who, amount);
            vm.prank(who);
            ERC20(quote).approve(address(d.router), type(uint256).max);
        }
    }

    function _bal(uint8 kind, address who) internal view returns (uint256) {
        return _quoteBalance(_quoteOf(kind), who);
    }

    /// @dev Module configuration with explicit lane shares and Creator Wallets.
    function _laneConfig(uint16 payout, uint16 reward, address[] memory recipients, uint16[] memory shares)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(MarketModule.Config(payout, reward, bytes32(0), recipients, shares));
    }

    /// @dev Two lane shares that add up to 10,000. A quarter of the draws are the edges (all payout or all rewards), the rest are
    ///      spread over the whole range.
    function _randomLanes(uint256 seed) internal pure returns (Lanes memory lanes) {
        uint256 pick = seed % 8;
        uint16 payout = pick == 0 ? 0 : (pick == 1 ? uint16(BPS) : uint16((seed >> 8) % (BPS + 1)));
        lanes = Lanes(payout, uint16(BPS - payout));
    }

    /// @dev One to five distinct wallets with non-zero shares that add up to 10,000.
    function _randomRecipients(uint256 seed) internal pure returns (address[] memory recipients, uint16[] memory shares) {
        uint256 count = 1 + seed % 5;
        recipients = new address[](count);
        shares = new uint16[](count);
        uint256 remaining = BPS;
        for (uint256 i; i < count; ++i) {
            recipients[i] = address(uint160(0xA0000 + i));
            if (i + 1 == count) {
                shares[i] = uint16(remaining);
            } else {
                uint256 room = remaining - (count - 1 - i);
                shares[i] = uint16(1 + uint256(keccak256(abi.encode(seed, i))) % room);
                remaining -= shares[i];
            }
        }
    }

    function _oneRecipient(address wallet) internal pure returns (address[] memory recipients, uint16[] memory shares) {
        recipients = new address[](1);
        shares = new uint16[](1);
        (recipients[0], shares[0]) = (wallet, 10_000);
    }

    /// @dev Launches a market of `kind` that states `startCap`, with the creator fee and lanes given, and moves past launch limits.
    ///      A zero fee launches with no module.
    function _newMarket(uint8 kind, uint256 startCap, uint16 fee, uint16 payout, uint16 reward) internal returns (address token) {
        bytes memory moduleConfig;
        if (fee != 0) {
            (address[] memory recipients, uint16[] memory shares) = _oneRecipient(creatorWallet);
            if (payout == 0) (recipients, shares) = (new address[](0), new uint16[](0));
            moduleConfig = _laneConfig(payout, reward, recipients, shares);
        }
        token = _launch(creator, "FZ", _cfgFor(_quoteOf(kind), startCap, fee, moduleConfig));
        _pastLaunchLimits();
    }

    /// @dev A market whose fee splits evenly over the two lanes (or has no fee module at a zero fee).
    function _evenMarket(uint8 kind, uint256 startCap, uint16 fee) internal returns (address) {
        return _newMarket(kind, startCap, fee, 5_000, 5_000);
    }

    // ---------------------------------------------------------------- module fee income and jobs

    /// @dev Puts exactly `amount` of the market's quote into its module and has the module account it as fee income.
    function _credit(address token, uint256 amount) internal {
        MarketModule m = _module(token);
        address q = d.marketCore.market(token).quote;
        if (q == address(0)) vm.deal(address(m), address(m).balance + amount);
        else QuoteToken(q).mint(address(m), amount);
        m.onProjectFeeReceived(q, amount);
    }

    function _reserves(MarketModule m) internal view returns (MarketModule.Reserves memory r) {
        (r.holder, r.payout, r.rewardWaiting, r.escrowTotal, r.escrowWaiting, r.creatorOwed) = m.reserves();
    }

    /// @dev One hook job for the market, a second after the last. Returns whether it made progress.
    function _job(address token) internal returns (bool) {
        _skip(1);
        return d.hook.poke(token);
    }

    function _bps(address token) internal view returns (uint256 total, uint256 protocol) {
        Types.Market memory m = d.marketCore.market(token);
        return (uint256(m.protocolFeeBps) + m.projectFeeBps, m.protocolFeeBps);
    }

    // ---------------------------------------------------------------- fee formulas, written out here

    /// @dev Smallest `f` with `f * 10,000 >= gross * bps`: the fee contained in `gross`.
    function _feeWithin(uint256 gross, uint256 bps) internal pure returns (uint256) {
        return (gross * bps + BPS - 1) / BPS;
    }

    /// @dev Smallest `f` with `f * (10,000 - bps) >= net * bps`: the fee to add on top of `net` so it is `bps` of the total.
    function _feeOnTop(uint256 net, uint256 bps) internal pure returns (uint256) {
        return (net * BPS + (BPS - bps) - 1) / (BPS - bps) - net;
    }

    /// @dev The platform part of a total fee rounds down; the creator part is the rest.
    function _split(uint256 totalFee, uint256 protocolBps, uint256 bps) internal pure returns (uint256 platform, uint256 project) {
        if (bps != 0) platform = totalFee * protocolBps / bps;
        project = totalFee - platform;
    }

    // ---------------------------------------------------------------- reading the hook's events

    function _lastFill(Vm.Log[] memory logs) internal view returns (Fill memory fill) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook)) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic != BUY_TOPIC && topic != SELL_TOPIC) continue;
            (, uint256 volume, uint256 tokens, uint256 platform, uint256 project, uint160 price) =
                abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
            fill = Fill(true, topic == BUY_TOPIC, volume, tokens, platform, project, price);
            if (topic == SELL_TOPIC) {
                // Sell carries tokensIn first and quoteOut second.
                fill.volume = tokens;
                fill.tokens = volume;
            }
        }
    }

    /// @dev Checks the fees a fill reports against the fee formula of its shape, including that the fee is the smallest that
    ///      satisfies the shape's rounding rule.
    function _assertFees(address token, Fill memory fill, bool exactInput) internal view {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 totalFee = fill.platformFee + fill.projectFee;
        if (exactInput) {
            assertEq(totalFee, _feeWithin(fill.volume, bps), "exact-input fee");
            assertGe(totalFee * BPS, fill.volume * bps, "fee at least bps of volume");
            if (totalFee != 0) assertLt((totalFee - 1) * BPS, fill.volume * bps, "fee is the smallest");
        } else {
            uint256 net = fill.volume - totalFee;
            assertEq(totalFee, _feeOnTop(net, bps), "exact-output fee");
            assertGe(totalFee * (BPS - bps), net * bps, "fee at least bps of total");
            if (totalFee != 0) assertLt((totalFee - 1) * (BPS - bps), net * bps, "fee is the smallest");
        }
        (uint256 platform, uint256 project) = _split(totalFee, protocolBps, bps);
        assertEq(fill.platformFee, platform, "platform part");
        assertEq(fill.projectFee, project, "creator part");
    }

    // ---------------------------------------------------------------- trades through the router

    function _poolSqrtPrice(address token) internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = StateLibrary.getSlot0(manager, PoolId.wrap(d.marketCore.market(token).marketId));
    }

    function _tokenIsCurrency0(address token) internal view returns (bool) {
        return token < d.marketCore.market(token).quote;
    }

    /// @dev Builds the router call data target for a buy of `amountIn`, returning the call's results or the revert selector.
    function _tryBuyIn(address token, address who, uint256 amountIn, uint256 minOut)
        internal
        returns (bool ok, bytes4 selector, uint256 spent, uint256 got)
    {
        address quote = d.marketCore.market(token).quote;
        vm.prank(who);
        try d.router.buyExactInput{value: quote == address(0) ? amountIn : 0}(
            token, amountIn, minOut, who, vm.getBlockTimestamp(), address(0)
        ) returns (
            uint256 s, uint256 t
        ) {
            return (true, bytes4(0), s, t);
        } catch (bytes memory err) {
            return (false, _selector(err), 0, 0);
        }
    }

    function _tryBuyOut(address token, address who, uint256 tokensOut, uint256 maxIn)
        internal
        returns (bool ok, bytes4 selector, uint256 spent, uint256 got)
    {
        address quote = d.marketCore.market(token).quote;
        vm.prank(who);
        try d.router.buyExactOutput{value: quote == address(0) ? maxIn : 0}(
            token, tokensOut, maxIn, who, vm.getBlockTimestamp(), address(0)
        ) returns (
            uint256 s, uint256 t
        ) {
            return (true, bytes4(0), s, t);
        } catch (bytes memory err) {
            return (false, _selector(err), 0, 0);
        }
    }

    function _trySellIn(address token, address who, uint256 amountIn, uint256 minOut)
        internal
        returns (bool ok, bytes4 selector, uint256 spent, uint256 got)
    {
        vm.prank(who);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(who);
        try d.router.sellExactInput(token, amountIn, minOut, who, vm.getBlockTimestamp()) returns (uint256 s, uint256 q) {
            return (true, bytes4(0), s, q);
        } catch (bytes memory err) {
            return (false, _selector(err), 0, 0);
        }
    }

    function _trySellOut(address token, address who, uint256 quoteOut, uint256 maxIn)
        internal
        returns (bool ok, bytes4 selector, uint256 spent, uint256 got)
    {
        vm.prank(who);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(who);
        try d.router.sellExactOutput(token, quoteOut, maxIn, who, vm.getBlockTimestamp()) returns (uint256 s, uint256 q) {
            return (true, bytes4(0), s, q);
        } catch (bytes memory err) {
            return (false, _selector(err), 0, 0);
        }
    }

    function _selector(bytes memory err) internal pure returns (bytes4 sel) {
        if (err.length >= 4) {
            assembly ("memory-safe") {
                sel := mload(add(err, 0x20))
            }
        }
    }
}
