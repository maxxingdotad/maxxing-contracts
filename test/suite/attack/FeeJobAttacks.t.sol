// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev Runs several native-coin buys in one pool manager unlock, from a contract the hook does not trust, to try to make one
///      transaction carry several fee jobs.
contract MultiSwapper is IUnlockCallback {
    IPoolManager public immutable pm;

    constructor(IPoolManager pm_) {
        pm = pm_;
    }

    function buyMany(PoolKey calldata key, uint256 amountEach, uint256 count, address to) external payable {
        pm.unlock(abi.encode(key, amountEach, count, to));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm));
        (PoolKey memory key, uint256 each, uint256 count, address to) = abi.decode(raw, (PoolKey, uint256, uint256, address));
        int256 spent;
        int256 got;
        for (uint256 i; i < count; ++i) {
            BalanceDelta delta = pm.swap(key, SwapParams(true, -int256(each), TickMath.MIN_SQRT_PRICE + 1), "");
            spent += delta.amount0();
            got += delta.amount1();
        }
        pm.settle{value: uint256(-spent)}();
        pm.take(key.currency1, to, uint256(got));
        return "";
    }
}

/// @dev A quote token that refuses to be sent to one chosen account, by anyone, once switched on.
contract RejectingQuote is ERC20 {
    address public rejected;

    constructor() ERC20("Rejecting", "REJ") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function reject(address who) external {
        rejected = who;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (to == rejected && to != address(0)) revert("rejected");
        super._update(from, to, value);
    }
}

/// @dev Attacks on the two-step fee job (step 0: the ledger pays the market's creator fees to its module; step 1: the module's
///      work) and on the rule that a trade pays at most one Creator Wallet.
contract FeeJobAttacksTest is AttackBase {
    uint256 internal constant TRADE_GAS_CEILING = 800_000;

    address[5] internal wallets;
    address internal token;
    MarketModule internal module;

    function _walletMarket(string memory symbol) internal {
        address[] memory r = new address[](5);
        uint16[] memory s = new uint16[](5);
        for (uint256 i; i < 5; ++i) {
            wallets[i] = makeAddr(string.concat("wallet ", vm.toString(i)));
            (r[i], s[i]) = (wallets[i], 2_000);
        }
        token = _launch(creator, symbol, _cfg(200, _lanesTo(10_000, 0, r, s)));
        _pastLaunchLimits();
        module = _module(token);
    }

    /// @dev `amount` of creator fee arrives at the module directly (accounted as fee income), and the hook is told it has work.
    function _fundModule(uint256 amount) internal {
        vm.prank(victim);
        (bool ok,) = address(module).call{value: amount}("");
        assertTrue(ok);
        module.onProjectFeeReceived(address(0), 0);
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token), "the module has work");
    }

    /// @dev The revert data without its selector, for decoding the pool manager's wrapped errors.
    function tail(bytes calldata data) external pure returns (bytes memory) {
        return data[4:];
    }

    /// @dev Pokes until a Creator Wallet is paid (a job whose first step is the ledger's payment pays no wallet).
    function _pokeUntilAWalletIsPaid() internal {
        for (uint256 i; i < 4 && _paidCount() == 0; ++i) {
            d.hook.poke(token);
            _next();
        }
        assertEq(_paidCount(), 1);
    }

    function _paidCount() internal view returns (uint256 n) {
        for (uint256 i; i < 5; ++i) {
            if (wallets[i].balance != 0) ++n;
        }
    }

    /// @dev Every creator fee the market has collected, in the three places it can be: waiting in the ledger, held by the
    ///      module, or already paid to a Creator Wallet.
    function _creatorFeesSeen() internal view returns (uint256 total) {
        total = d.ledger.projectOwed(token) + address(module).balance;
        for (uint256 i; i < 5; ++i) {
            total += wallets[i].balance;
        }
    }

    // ---------------------------------------------------------------- several Creator Wallet payments in one trade

    function test_aTradeThroughTheRouterNeverPaysMoreThanOneCreatorWallet() public {
        _walletMarket("ONE1");
        _fundModule(5 ether);
        uint256 paid;
        for (uint256 i; i < 14; ++i) {
            uint256 before = _paidCount();
            if (i % 2 == 0) _buy(token, alice, 1 ether);
            else _sell(token, alice, ERC20(token).balanceOf(alice) / 4);
            uint256 after_ = _paidCount();
            assertLe(after_ - before, 1, "one trade pays at most one wallet");
            paid += after_ - before;
            _next();
        }
        assertEq(paid, 5, "over several trades every wallet is paid");
        _assertModuleCovers(token);
    }

    function test_aPokePaysAtMostOneCreatorWalletToo() public {
        _walletMarket("ONE2");
        _fundModule(5 ether);
        for (uint256 i; i < 5; ++i) {
            uint256 before = _paidCount();
            d.hook.poke(token);
            assertLe(_paidCount() - before, 1, "one poke pays at most one wallet");
            _next();
        }
    }

    function test_severalSwapsInOneUnlockPayAtMostOneWalletEachAndTheCallerPaysForEach() public {
        _walletMarket("ONE3");
        _fundModule(5 ether);
        MultiSwapper multi = new MultiSwapper(manager);
        PoolKey memory key = d.adapter.poolKey(token);
        // One swap: at most one wallet.
        uint256 before = _paidCount();
        multi.buyMany{value: 1 ether}(key, 1 ether, 1, attacker);
        assertLe(_paidCount() - before, 1, "one swap carries at most one wallet payment");
        _next();
        // Three swaps in one unlock are three trades, each with its own fee, so at most three wallets, never all five at once.
        uint256 attackerBefore = attacker.balance;
        uint256 feeBefore = _creatorFeesSeen();
        before = _paidCount();
        vm.prank(attacker);
        multi.buyMany{value: 3 ether}(key, 1 ether, 3, attacker);
        uint256 paid = _paidCount() - before;
        assertLe(paid, 3, "each swap carries at most one wallet payment");
        assertEq(attackerBefore - attacker.balance, 3 ether, "the three trades cost their full input");
        // The 2% creator fee of the three 1-coin buys, wherever a job has moved it by now. Counting all three places keeps the
        // check true whichever step a swap's job ran: the ledger's payment to the module, or a wallet's payout.
        assertGe(_creatorFeesSeen() + 3, feeBefore + 3 ether * 200 / 10_000, "and each paid its creator fee in");
        assertGt(ERC20(token).balanceOf(attacker), 0);
        _assertModuleCovers(token);
    }

    function test_tradesBelowAQuarterOfTheThresholdCarryNoFeeWorkAtAll() public {
        _walletMarket("ONE4");
        _fundModule(5 ether);
        for (uint256 i; i < 20; ++i) {
            vm.prank(alice);
            d.router.buyExactInput{value: 0.0001 ether}(token, 0.0001 ether, 1, alice, type(uint256).max, address(0));
            _next();
        }
        assertEq(_paidCount(), 0, "dust trades pay nobody");
        assertTrue(d.hook.moduleBusy(token), "and the work waits for a real trade or a poke");
        d.hook.poke(token);
        assertEq(_paidCount(), 1);
    }

    // ---------------------------------------------------------------- griefing step 0 (the ledger's payment to the module)

    function test_aModuleThatCannotReceiveStopsStepZeroOnlyAndStepOneKeepsPaying() public {
        RejectingQuote rq = new RejectingQuote();
        rq.mint(alice, 1e30);
        address[] memory r = new address[](5);
        uint16[] memory s = new uint16[](5);
        for (uint256 i; i < 5; ++i) {
            wallets[i] = makeAddr(string.concat("rwallet ", vm.toString(i)));
            (r[i], s[i]) = (wallets[i], 2_000);
        }
        token = _launch(attacker, "REJ", _cfgFor(address(rq), 5_000 ether, 200, _lanesTo(10_000, 0, r, s)));
        _pastLaunchLimits();
        module = _module(token);
        vm.prank(alice);
        rq.approve(address(d.router), type(uint256).max);
        // Honest at first: fees reach the module and wallets are owed.
        for (uint256 i; i < 8; ++i) {
            vm.prank(alice);
            d.router.buyExactInput(token, 500 ether, 1, alice, type(uint256).max, address(0));
            _next();
        }
        for (uint256 i; i < 4; ++i) {
            d.hook.poke(token);
            _next();
        }
        // Now the module can receive nothing more: step 0 reverts on every job.
        rq.reject(address(module));
        uint256 ledgerBefore = d.ledger.projectOwed(token);
        uint256 worst;
        for (uint256 i; i < 10; ++i) {
            vm.prank(alice);
            uint256 start = gasleft();
            d.router.buyExactInput(token, 500 ether, 1, alice, type(uint256).max, address(0));
            uint256 used = start - gasleft();
            if (used > worst) worst = used;
            _next();
            d.hook.poke(token);
        }
        assertLt(worst, TRADE_GAS_CEILING, "trades stay affordable while step 0 fails");
        assertGt(d.ledger.projectOwed(token), ledgerBefore, "creator fee keeps being recorded, undelivered");
        // Step 1 still runs from what the module already holds: some wallet was paid out of it after the block.
        uint256 paidWallets;
        for (uint256 i; i < 5; ++i) {
            if (rq.balanceOf(wallets[i]) != 0) ++paidWallets;
        }
        assertGt(paidWallets, 0, "step 1 kept paying from the module's balance");
        _assertModuleCovers(token);
        // The block lifts: the next jobs deliver everything that waited.
        rq.reject(address(0));
        for (uint256 i; i < 6; ++i) {
            d.hook.poke(token);
            _next();
        }
        assertEq(d.ledger.projectOwed(token), 0, "nothing was lost, everything reached the module");
        _assertModuleCovers(token);
    }

    // ---------------------------------------------------------------- griefing step 1 (the module's work)

    function test_aLowGasPokeCannotMakeTheJobFailOrClearTheBusyMark() public {
        _walletMarket("GAS1");
        _fundModule(5 ether);
        uint256[4] memory gases = [uint256(300_000), 500_000, 700_000, 800_000];
        for (uint256 i; i < gases.length; ++i) {
            (bool ok,) = address(d.hook).call{gas: gases[i]}(abi.encodeCall(MaxxingHook.poke, (token)));
            assertFalse(ok, "with work waiting, a poke without the full job gas refuses instead of failing the job");
            assertTrue(d.hook.moduleBusy(token), "the module is still marked busy");
        }
        assertEq(_paidCount(), 0);
        assertTrue(d.hook.poke(token), "a poke with enough gas works");
        assertEq(_paidCount(), 1);
    }

    function test_aTradeFromAnUntrustedContractWithLittleGasSkipsTheJobAndKeepsTheBusyMark() public {
        _walletMarket("GAS2");
        _fundModule(5 ether);
        MultiSwapper multi = new MultiSwapper(manager);
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(attacker);
        multi.buyMany{value: 1 ether, gas: 600_000}(key, 1 ether, 1, attacker);
        assertGt(ERC20(token).balanceOf(attacker), 0, "the trade itself went through");
        assertEq(_paidCount(), 0, "the job was skipped for lack of gas, not run half way");
        assertTrue(d.hook.moduleBusy(token), "the busy mark is untouched, so the work is still found later");
        _pokeUntilAWalletIsPaid();
    }

    function test_aTradeThroughTheRouterWithLittleGasRefusesInsteadOfSkippingTheJob() public {
        _walletMarket("GAS3");
        _fundModule(5 ether);
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(d.router).call{value: 1 ether, gas: 700_000}(
            abi.encodeWithSignature("buyExactInput(address,uint256,uint256,address,uint256,address)", token, 1 ether, 1, alice, type(uint256).max, address(0))
        );
        assertFalse(ok, "a trade that cannot carry the waiting job is refused");
        // The pool manager wraps a hook's revert; the reason inside is the hook's own.
        assertEq(bytes4(ret), CustomRevert.WrappedError.selector);
        (, , bytes memory reason,) = abi.decode(this.tail(ret), (address, bytes4, bytes, bytes));
        assertEq(bytes4(reason), MaxxingHook.GasLimitTooLow.selector, "refused for lack of gas");
        assertEq(ERC20(token).balanceOf(alice), 0, "no tokens, no coin spent");
        assertTrue(d.hook.moduleBusy(token));
    }

    // ---------------------------------------------------------------- keeping the module busy, or flipping the step order

    function test_dustFedEveryBlockKeepsTradesAffordableAndWalletsPaid() public {
        _walletMarket("DUST");
        _fundModule(5 ether);
        uint256 worst;
        for (uint256 i; i < 14; ++i) {
            // The attacker's dust makes the module look busy again before every trade.
            vm.prank(attacker);
            (bool ok,) = address(module).call{value: 1}("");
            assertTrue(ok);
            vm.prank(alice);
            uint256 start = gasleft();
            d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, address(0));
            uint256 used = start - gasleft();
            if (used > worst) worst = used;
            _next();
        }
        assertLt(worst, TRADE_GAS_CEILING, "no trade became unaffordable");
        assertEq(_paidCount(), 5, "every wallet was paid regardless");
        _assertModuleCovers(token);
    }

    function test_pokingBetweenEveryTradeCannotStarveTheWallets() public {
        _walletMarket("FLIP");
        _fundModule(5 ether);
        for (uint256 i; i < 14; ++i) {
            vm.prank(attacker);
            d.hook.poke(token);
            _buy(token, alice, 1 ether);
            _next();
        }
        assertEq(_paidCount(), 5, "alternating the step order does not keep any wallet from being paid");
        _assertModuleCovers(token);
    }
}
