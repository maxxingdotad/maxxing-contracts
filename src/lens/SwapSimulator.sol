// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @title IWrappedNative
/// @notice The chain's wrapped native coin.
interface IWrappedNative {
    /// @notice Wraps the attached native coin 1:1.
    function deposit() external payable;
}

/// @title IUniswapV2PairLike
/// @notice The calls the simulator makes on a Uniswap v2-style pair.
interface IUniswapV2PairLike {
    /// @notice The pair's token0.
    /// @return The token address.
    function token0() external view returns (address);
    /// @notice The pair's stored reserves.
    /// @return Reserve of token0.
    /// @return Reserve of token1.
    /// @return Time of the last reserve update, modulo 2^32.
    function getReserves() external view returns (uint112, uint112, uint32);
    /// @notice Sends out the requested amounts, given the input was already transferred to the pair.
    /// @param amount0Out Token0 to send out.
    /// @param amount1Out Token1 to send out.
    /// @param to The receiver.
    /// @param data Flash-swap callback data. Empty for a plain swap.
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title IUniswapV2RouterLike
/// @notice The two fee-on-transfer swap calls the simulator makes on a Uniswap v2-style router.
interface IUniswapV2RouterLike {
    /// @notice Swaps the attached native coin for tokens along `path`.
    /// @param amountOutMin Least output accepted.
    /// @param path The swap path, starting with the wrapped native coin.
    /// @param to The receiver.
    /// @param deadline Latest block time at which the swap may run.
    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline)
        external
        payable;
    /// @notice Swaps `amountIn` tokens for native coin along `path`, pulling the tokens with `transferFrom`.
    /// @param amountIn Tokens to sell.
    /// @param amountOutMin Least output accepted.
    /// @param path The swap path, ending with the wrapped native coin.
    /// @param to The receiver.
    /// @param deadline Latest block time at which the swap may run.
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

/// @title IUniswapV3PoolLike
/// @notice The calls the simulator makes on a Uniswap v3-style pool.
interface IUniswapV3PoolLike {
    /// @notice The pool's token0.
    /// @return The token address.
    function token0() external view returns (address);
    /// @notice Swaps against the pool. The pool pulls the input through the swap callback.
    /// @param recipient The receiver of the output.
    /// @param zeroForOne True to sell token0 for token1.
    /// @param amountSpecified Exact input when positive.
    /// @param sqrtPriceLimitX96 Price limit of the swap, as Q64.96.
    /// @param data Data passed back to the swap callback.
    /// @return amount0 The pool's token0 delta: positive is paid in, negative is paid out.
    /// @return amount1 The pool's token1 delta: positive is paid in, negative is paid out.
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

/// @title SwapSimulator
/// @notice Buys a token through one of its real pools and sells it straight back, measuring what each step actually delivered, to
///         detect transfer taxes and blocked sells.
/// @dev Never deployed. A caller places this contract's runtime code at a throwaway address with a native coin balance through
///      an `eth_call` state override and calls `simulate`, so nothing is sent on-chain. Its v3 swap callbacks trust a
///      caller-supplied pool address and would let anyone pull its tokens, so it must not be deployed.
///      Each step runs in its own self-call, so a buy or a sell that reverts is reported, with its revert data, instead of failing
///      the whole call. Taxes are read from balances: what the pool math says a swap returns against what actually arrived.
///      v2 trades go through the pair's own router when one is given, the way people and aggregators trade: some tokens tax or
///      block only the router's `transferFrom` path and would pass a direct transfer to the pair. Supports Uniswap v2-style pairs,
///      v3-style pools and v4 pools, quoted in wrapped native (v2 and v3) or in native or wrapped native (v4).
contract SwapSimulator is IUnlockCallback {
    /// @notice The kind of pool to trade through.
    enum Kind {
        // A Uniswap v2-style pair.
        V2,
        // A Uniswap v3-style pool.
        V3,
        // A Uniswap v4 pool, traded through its pool manager.
        V4
    }

    /// @notice What to simulate.
    struct Target {
        Kind kind; // the kind of pool to trade through
        address pool; // v2 pair or v3 pool; unused for v4
        address token; // the token being checked
        address quote; // wrapped native for v2 and v3; for v4, address(0) when the pool is quoted in native coin, else wrapped native
        address wrappedNative; // the chain's wrapped native coin
        address v2Router; // v2 only: the router that trades through the pair's factory; address(0) trades with the pair directly
        uint256 amountIn; // native coin to spend on the buy, in wei
        IPoolManager poolManager; // v4 only: the pool manager that holds the pool
        PoolKey key; // v4 only: the pool's key
    }

    /// @notice What the simulation measured. Token amounts are in token base units; quote amounts in wei of native or wrapped
    ///         native coin. A field of a step that did not run or failed stays zero or empty.
    struct Result {
        bool buyOk; // the buy succeeded and delivered tokens
        bool sellOk; // the sell did not revert; `quoteReceived` can still be zero
        bool transferOk; // the transfer probe did not revert; false also when the probe was skipped
        uint256 tokensExpected; // tokens the pool math said the buy returns
        uint256 tokensReceived; // tokens that arrived from the buy
        uint256 quoteExpected; // quote the pool would pay for the tokens sold, with no tax
        uint256 quoteReceived; // quote the sell actually paid
        uint256 transferSent; // tokens sent by the transfer probe: 1% of `tokensReceived`
        uint256 transferArrived; // tokens that arrived from the transfer probe
        uint256 buyGas; // gas used by the buy, including its self-call; zero when the buy failed
        uint256 sellGas; // gas used by the sell, including its self-call, whether or not it succeeded
        bytes buyError; // the buy's revert data, when it failed
        bytes sellError; // the sell's revert data, when it failed
        uint256 transferTaken; // tokens the probe took from this contract; above `transferSent` for a sender-side charge
    }

    /// @notice Thrown when a self-call step is called by another account, when a v3 swap callback is not called by the pool named
    ///         in its data, or when `unlockCallback` is not called by the pool manager of the unlock in progress.
    error OnlySelf();
    /// @notice Thrown when a token's `transfer` returns false. The name is historical: it is not raised for an unknown step.
    error UnknownStep();
    /// @notice Thrown when the buy returned nothing: no liquidity, or a pool that keeps what it is paid.
    error NoOutput();

    /// @dev The ordinary address the transfer probe sends to.
    address internal constant TRANSFER_PROBE = 0x000000000000000000000000000000000000dEaD;
    /// @dev The v4 pool manager of the unlock in progress, the only caller `unlockCallback` accepts. Zero outside one.
    IPoolManager internal activeManager;

    /// @dev Restricts a step to the contract's own self-calls.
    modifier onlySelf() {
        if (msg.sender != address(this)) revert OnlySelf();
        _;
    }

    /// @notice Accepts native coin from sells and from the v4 pool manager.
    receive() external payable {}

    /// @notice Runs the buy, a plain transfer of 1% of what was bought, and the sell of the rest. Never reverts on a failed step.
    /// @dev Stops after the buy when it fails or delivers nothing. The transfer probe is skipped when 1% rounds to zero. The sell
    ///      uses the whole token balance left after the probe. Not a view: it must be run through `eth_call`, with the contract
    ///      holding at least `t.amountIn` of native coin.
    /// @param t What to simulate.
    /// @return r What the simulation measured.
    function simulate(Target calldata t) external returns (Result memory r) {
        uint256 gasStart = gasleft();
        try this.buy(t) returns (uint256 expected, uint256 received) {
            r.buyOk = true;
            r.tokensExpected = expected;
            r.tokensReceived = received;
        } catch (bytes memory reason) {
            r.buyError = reason;
            return r;
        }
        r.buyGas = gasStart - gasleft();
        if (r.tokensReceived == 0) return r;

        // A plain transfer of 1% between two ordinary addresses: a tax or a block that applies to every transfer, not only to sells.
        uint256 probe = r.tokensReceived / 100;
        if (probe > 0) {
            try this.transferProbe(t.token, probe) returns (uint256 arrived, uint256 taken) {
                r.transferOk = true;
                r.transferSent = probe;
                r.transferArrived = arrived;
                r.transferTaken = taken;
            } catch {}
        }

        uint256 toSell = IERC20(t.token).balanceOf(address(this));
        gasStart = gasleft();
        try this.sell(t, toSell) returns (uint256 expected, uint256 received) {
            r.sellOk = true;
            r.quoteExpected = expected;
            r.quoteReceived = received;
        } catch (bytes memory reason) {
            r.sellError = reason;
        }
        r.sellGas = gasStart - gasleft();
    }

    /// @notice Buys the token with `t.amountIn` of native coin. Only callable by the contract itself.
    /// @dev Wraps the native coin first, except for a v2 router buy or a v4 pool quoted in native coin. Reverts with `NoOutput`
    ///      when the pool math or the balance change gives zero.
    /// @param t What to simulate.
    /// @return expected Tokens the pool math said the buy returns.
    /// @return received Tokens that arrived.
    function buy(Target calldata t) external onlySelf returns (uint256 expected, uint256 received) {
        uint256 before = IERC20(t.token).balanceOf(address(this));
        if (t.kind == Kind.V2 && t.v2Router != address(0)) {
            expected = _v2Out(t.pool, t.wrappedNative, t.amountIn);
            IUniswapV2RouterLike(t.v2Router).swapExactETHForTokensSupportingFeeOnTransferTokens{value: t.amountIn}(
                0, _path(t.wrappedNative, t.token), address(this), block.timestamp
            );
        } else if (t.kind == Kind.V2) {
            IWrappedNative(t.wrappedNative).deposit{value: t.amountIn}();
            expected = _v2Swap(t.pool, t.wrappedNative, t.token, t.amountIn);
        } else if (t.kind == Kind.V3) {
            IWrappedNative(t.wrappedNative).deposit{value: t.amountIn}();
            expected = _v3Swap(t.pool, t.wrappedNative, t.amountIn);
        } else {
            if (t.quote != address(0)) IWrappedNative(t.wrappedNative).deposit{value: t.amountIn}();
            expected = _v4Swap(t, true, t.amountIn);
        }
        received = IERC20(t.token).balanceOf(address(this)) - before;
        if (expected == 0 || received == 0) revert NoOutput();
    }

    /// @notice Sells `amount` tokens back into the pool. Only callable by the contract itself.
    /// @dev Reverts when the pool, the router or the token refuses the sell. A sell that pays nothing does not revert.
    /// @param t What to simulate.
    /// @param amount Tokens to sell, in token base units.
    /// @return expected Quote the pool math would pay for `amount` with no tax.
    /// @return received Quote that arrived: native coin for a v2 router or a native v4 pool, otherwise wrapped native (v2, v3) or
    ///         `t.quote` (v4).
    function sell(Target calldata t, uint256 amount) external onlySelf returns (uint256 expected, uint256 received) {
        if (t.kind == Kind.V2 && t.v2Router != address(0)) {
            // What the pair would pay for every token, with no tax; the router's transferFrom is where a sell tax or block bites.
            expected = _v2Out(t.pool, t.token, amount);
            _approve(t.token, t.v2Router, amount);
            uint256 before = address(this).balance;
            IUniswapV2RouterLike(t.v2Router)
                .swapExactTokensForETHSupportingFeeOnTransferTokens(
                    amount, 0, _path(t.token, t.wrappedNative), address(this), block.timestamp
                );
            received = address(this).balance - before;
        } else if (t.kind == Kind.V2) {
            // What the pair would pay for every token sent, measured before the transfer: a sell tax lowers what arrives at the pair.
            expected = _v2Out(t.pool, t.token, amount);
            uint256 before = IERC20(t.wrappedNative).balanceOf(address(this));
            _v2SwapIn(t.pool, t.token, t.wrappedNative, amount);
            received = IERC20(t.wrappedNative).balanceOf(address(this)) - before;
        } else if (t.kind == Kind.V3) {
            uint256 before = IERC20(t.wrappedNative).balanceOf(address(this));
            expected = _v3Swap(t.pool, t.token, amount);
            received = IERC20(t.wrappedNative).balanceOf(address(this)) - before;
        } else {
            bool native = t.quote == address(0);
            uint256 before = native ? address(this).balance : IERC20(t.quote).balanceOf(address(this));
            expected = _v4Swap(t, false, amount);
            received = (native ? address(this).balance : IERC20(t.quote).balanceOf(address(this))) - before;
        }
    }

    /// @notice Sends `amount` tokens to an ordinary address, to detect a tax or block on every transfer, not only on sells. Only
    ///         callable by the contract itself.
    /// @dev Measures both sides: a receiver-side tax shows as `arrived` below `amount`, a sender-side charge as `taken` above it.
    /// @param token The token being checked.
    /// @param amount Tokens to send, in token base units.
    /// @return arrived Tokens that arrived at `TRANSFER_PROBE`, in token base units.
    /// @return taken Tokens that left this contract's balance, in token base units.
    function transferProbe(address token, uint256 amount) external onlySelf returns (uint256 arrived, uint256 taken) {
        uint256 receiverBefore = IERC20(token).balanceOf(TRANSFER_PROBE);
        uint256 senderBefore = IERC20(token).balanceOf(address(this));
        _transfer(token, TRANSFER_PROBE, amount);
        arrived = IERC20(token).balanceOf(TRANSFER_PROBE) - receiverBefore;
        uint256 senderAfter = IERC20(token).balanceOf(address(this));
        taken = senderBefore > senderAfter ? senderBefore - senderAfter : 0;
    }

    // ---- v2: pay the pair first, then ask for what the reserves say it owes ----

    /// @dev The v2 constant-product output for `amountIn` at the pair's stored reserves, with a 0.3% fee.
    function _v2Out(address pair, address tokenIn, uint256 amountIn) internal view returns (uint256) {
        (uint112 r0, uint112 r1,) = IUniswapV2PairLike(pair).getReserves();
        bool inIs0 = IUniswapV2PairLike(pair).token0() == tokenIn;
        (uint256 rIn, uint256 rOut) = inIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        // The common 0.3% fee. Pairs that charge less (0.25%) still fill; asking a little less never breaks the pair's invariant.
        uint256 withFee = amountIn * 997;
        return (withFee * rOut) / (rIn * 1000 + withFee);
    }

    /// @dev Buys with `amountIn` of `tokenIn` already held. Returns the tokens the reserves promised.
    function _v2Swap(address pair, address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256 expected) {
        expected = _v2Out(pair, tokenIn, amountIn);
        _transfer(tokenIn, pair, amountIn);
        _v2Take(pair, tokenOut, expected);
    }

    /// @dev Sends `amount` to the pair and takes the output that the part which arrived there is worth, so a transfer tax shows as
    ///      less quote out. The reserves are read after the transfer: a token that swaps its collected fees into the pair during
    ///      a transfer moves them.
    function _v2SwapIn(address pair, address tokenIn, address tokenOut, uint256 amount) internal {
        bool inIs0 = IUniswapV2PairLike(pair).token0() == tokenIn;
        _transfer(tokenIn, pair, amount);
        (uint112 r0, uint112 r1,) = IUniswapV2PairLike(pair).getReserves();
        uint256 arrived = IERC20(tokenIn).balanceOf(pair) - (inIs0 ? uint256(r0) : uint256(r1));
        _v2Take(pair, tokenOut, _v2Out(pair, tokenIn, arrived));
    }

    /// @dev Asks the pair to send `amountOut` of `tokenOut` to this contract, for input already transferred to the pair.
    function _v2Take(address pair, address tokenOut, uint256 amountOut) internal {
        bool outIs0 = IUniswapV2PairLike(pair).token0() == tokenOut;
        IUniswapV2PairLike(pair).swap(outIs0 ? amountOut : 0, outIs0 ? 0 : amountOut, address(this), "");
    }

    // ---- v3: exact input, the pool pulls what it is owed through the callback ----

    /// @dev Exact-input swap with no price limit. Returns what the pool says it paid out, before any transfer tax.
    function _v3Swap(address pool, address tokenIn, uint256 amountIn) internal returns (uint256 expected) {
        bool zeroForOne = IUniswapV3PoolLike(pool).token0() == tokenIn;
        (int256 a0, int256 a1) = IUniswapV3PoolLike(pool)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                abi.encode(pool, tokenIn)
            );
        int256 out = zeroForOne ? a1 : a0;
        expected = out < 0 ? uint256(-out) : 0;
    }

    /// @notice Pays a v3 pool what a swap owes it.
    /// @dev Reverts with `OnlySelf` when the caller is not the pool named in `data`. That data comes from the caller, so this
    ///      check is safe only because the contract is never deployed.
    /// @param amount0Delta The pool's token0 delta: positive is owed to it.
    /// @param amount1Delta The pool's token1 delta: positive is owed to it.
    /// @param data The pool and the input token, ABI-encoded.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        (address pool, address tokenIn) = abi.decode(data, (address, address));
        if (msg.sender != pool) revert OnlySelf();
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        _transfer(tokenIn, pool, owed);
    }

    /// @notice The same as `uniswapV3SwapCallback`, under the callback name that PancakeSwap v3 and several other v3 forks call.
    /// @dev Reverts with `OnlySelf` when the caller is not the pool named in `data`.
    /// @param amount0Delta The pool's token0 delta: positive is owed to it.
    /// @param amount1Delta The pool's token1 delta: positive is owed to it.
    /// @param data The pool and the input token, ABI-encoded.
    function pancakeV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        (address pool, address tokenIn) = abi.decode(data, (address, address));
        if (msg.sender != pool) revert OnlySelf();
        _transfer(tokenIn, pool, uint256(amount0Delta > 0 ? amount0Delta : amount1Delta));
    }

    // ---- v4: one unlock per step; pay what the swap owes, take what it pays ----

    /// @dev Unlocks the v4 pool manager for one swap. `activeManager` is set only for the unlock, so only that manager can enter
    ///      `unlockCallback`.
    function _v4Swap(Target calldata t, bool isBuy, uint256 amountIn) internal returns (uint256 expected) {
        activeManager = t.poolManager;
        expected = abi.decode(t.poolManager.unlock(abi.encode(t, isBuy, amountIn)), (uint256));
        activeManager = IPoolManager(address(0));
    }

    /// @notice Runs one exact-input v4 swap with no price limit and no hook data, pays what it owes, and takes what it pays.
    /// @dev Reverts with `OnlySelf` unless the caller is the pool manager of the unlock in progress.
    /// @param data The target, the direction (true for the buy) and the input amount, ABI-encoded.
    /// @return The output paid by the swap, before any transfer tax, ABI-encoded as a `uint256`.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(activeManager)) revert OnlySelf();
        (Target memory t, bool isBuy, uint256 amountIn) = abi.decode(data, (Target, bool, uint256));
        Currency input = isBuy ? Currency.wrap(t.quote) : Currency.wrap(t.token);
        Currency output = isBuy ? Currency.wrap(t.token) : Currency.wrap(t.quote);
        bool zeroForOne = Currency.unwrap(t.key.currency0) == Currency.unwrap(input);
        BalanceDelta delta = t.poolManager
            .swap(
                t.key,
                SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1),
                bytes("")
            );
        int128 inDelta = zeroForOne ? delta.amount0() : delta.amount1();
        int128 outDelta = zeroForOne ? delta.amount1() : delta.amount0();
        uint256 owed = inDelta < 0 ? uint256(uint128(-inDelta)) : 0;
        uint256 paid = outDelta > 0 ? uint256(uint128(outDelta)) : 0;
        t.poolManager.sync(input);
        if (input.isAddressZero()) {
            t.poolManager.settle{value: owed}();
        } else {
            _transfer(Currency.unwrap(input), address(t.poolManager), owed);
            t.poolManager.settle();
        }
        if (paid > 0) t.poolManager.take(output, address(this), paid);
        return abi.encode(paid);
    }

    /// @dev The two-token swap path from `a` to `b` for a v2 router.
    function _path(address a, address b) internal pure returns (address[] memory path) {
        path = new address[](2);
        path[0] = a;
        path[1] = b;
    }

    /// @dev Approval that accepts tokens returning nothing. Reverts with the token's own reason on failure; a `false` return is
    ///      not checked, since a refused approval shows up as a failed sell.
    function _approve(address token, address spender, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    /// @dev Plain transfer that accepts tokens returning nothing. Reverts with the token's own reason when the call fails, and
    ///      with `UnknownStep` when the token returns false.
    function _transfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
        if (ret.length > 0 && !abi.decode(ret, (bool))) revert UnknownStep();
    }
}
