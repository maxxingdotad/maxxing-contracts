// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title V4PoolDiscovery
/// @notice Finds the deepest initialized Uniswap v4 pool for a pair with non-zero in-range liquidity.
/// @dev Searches a fixed list of eight fee and tick-spacing pairs under three hooks: none, `RH_STOCK_HOOK` and `CLOUD_HOOK`.
///      Dynamic-fee pools (fee exactly `0x800000`) are not searched; a launch can still name one in its own price route. A hook
///      address with no code on the current chain is skipped. Stores no pool: callers look the pool up again each time they
///      use it.
library V4PoolDiscovery {
    /// @notice A known third-party v4 hook whose pools are searched. The same address is used on every chain; where it has no
    ///         code, its pools are skipped.
    address internal constant CLOUD_HOOK = 0x535e42FD163cE2D612E46eb98f1ddBce9F5960C4;
    /// @notice A known third-party v4 hook whose pools are searched. The same address is used on every chain; where it has no
    ///         code, its pools are skipped.
    address internal constant RH_STOCK_HOOK = 0xc52fc52698479E42F0dA9a8a75296EC3871454c0;

    /// @notice Whether `hook` is no hook or one of the known hooks.
    /// @param hook The pool's hook address.
    /// @return True when the hook is zero, `RH_STOCK_HOOK` or `CLOUD_HOOK`.
    function isKnownHook(address hook) internal pure returns (bool) {
        return hook == address(0) || hook == RH_STOCK_HOOK || hook == CLOUD_HOOK;
    }

    /// @notice Whether a pool with this fee, tick spacing and hook is one the search would consider.
    /// @dev Does not check that the hook has code on the current chain.
    /// @param fee The pool's fee, in hundredths of a basis point.
    /// @param tickSpacing The pool's tick spacing.
    /// @param hook The pool's hook address.
    /// @return True when the hook is known and the fee and tick spacing pair is in the searched list.
    function isCandidate(uint24 fee, int24 tickSpacing, address hook) internal pure returns (bool) {
        if (!isKnownHook(hook)) return false;
        uint24[8] memory fees = [uint24(100), 400, 500, 1000, 3000, 10000, 0, 100];
        int24[8] memory spacings = [int24(1), 1000, 10, 1000, 60, 200, 1200, 10];
        for (uint256 i; i < 8; ++i) {
            if (fees[i] == fee && spacings[i] == tickSpacing) return true;
        }
        return false;
    }

    /// @notice Every searched pool of the pair that is initialized and has in-range liquidity.
    /// @param stateView The Uniswap v4 `StateView` contract.
    /// @param assetA One currency of the pair. Zero is the native coin.
    /// @param assetB The other currency of the pair.
    /// @return keys The pool keys, in search order. Empty when the two currencies are the same or no pool qualifies.
    function candidates(address stateView, address assetA, address assetB) internal view returns (PoolKey[] memory keys) {
        if (assetA == assetB) return keys;
        address token0 = assetA < assetB ? assetA : assetB;
        address token1 = assetA < assetB ? assetB : assetA;
        address[3] memory hooks = [address(0), RH_STOCK_HOOK, CLOUD_HOOK];
        uint24[8] memory fees = [uint24(100), 400, 500, 1000, 3000, 10000, 0, 100];
        int24[8] memory spacings = [int24(1), 1000, 10, 1000, 60, 200, 1200, 10];
        PoolKey[] memory found = new PoolKey[](24);
        uint256 count;
        for (uint256 h; h < 3; ++h) {
            if (hooks[h] != address(0) && hooks[h].code.length == 0) continue;
            for (uint256 i; i < 8; ++i) {
                PoolKey memory candidate = PoolKey(Currency.wrap(token0), Currency.wrap(token1), fees[i], spacings[i], IHooks(hooks[h]));
                PoolId id = PoolIdLibrary.toId(candidate);
                (uint160 sqrtPrice,,,) = IStateView(stateView).getSlot0(id);
                if (sqrtPrice == 0 || IStateView(stateView).getLiquidity(id) == 0) continue;
                found[count++] = candidate;
            }
        }
        keys = new PoolKey[](count);
        for (uint256 i; i < count; ++i) {
            keys[i] = found[i];
        }
    }

    /// @notice The searched pool of the pair with the most in-range liquidity.
    /// @dev On equal liquidity the pool found first in search order wins. In-range liquidity is a spot reading and can be moved
    ///      within a block.
    /// @param stateView The Uniswap v4 `StateView` contract.
    /// @param assetA One currency of the pair. Zero is the native coin.
    /// @param assetB The other currency of the pair.
    /// @return found Whether any searched pool is initialized and has in-range liquidity.
    /// @return key The chosen pool's key.
    /// @return liquidity The chosen pool's in-range liquidity.
    /// @return sqrtPrice The chosen pool's square root price as a Q64.96 number (currency1 per currency0).
    function best(address stateView, address assetA, address assetB)
        internal
        view
        returns (bool found, PoolKey memory key, uint128 liquidity, uint160 sqrtPrice)
    {
        if (assetA == assetB) return (false, key, 0, 0);
        address token0 = assetA < assetB ? assetA : assetB;
        address token1 = assetA < assetB ? assetB : assetA;
        address[3] memory hooks = [address(0), RH_STOCK_HOOK, CLOUD_HOOK];
        uint24[8] memory fees = [uint24(100), 400, 500, 1000, 3000, 10000, 0, 100];
        int24[8] memory spacings = [int24(1), 1000, 10, 1000, 60, 200, 1200, 10];
        for (uint256 h; h < 3; ++h) {
            if (hooks[h] != address(0) && hooks[h].code.length == 0) continue;
            for (uint256 i; i < 8; ++i) {
                PoolKey memory candidate = PoolKey(Currency.wrap(token0), Currency.wrap(token1), fees[i], spacings[i], IHooks(hooks[h]));
                PoolId id = PoolIdLibrary.toId(candidate);
                (uint160 price,,,) = IStateView(stateView).getSlot0(id);
                if (price == 0) continue;
                uint128 liq = IStateView(stateView).getLiquidity(id);
                if (liq == 0) continue;
                if (!found || liq > liquidity) {
                    found = true;
                    key = candidate;
                    liquidity = liq;
                    sqrtPrice = price;
                }
            }
        }
    }
}
