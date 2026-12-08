// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {ModuleBase} from "./ModuleBase.sol";

/// @dev Helpers for the tests of the module's bounded holder rounds and wallet cursor: what one hook job did (read from its events),
///      the module's private bookkeeping (read from storage), and a price push that carries no job.
///      The private slots are those of `forge inspect MarketModule storage-layout`; every test that reads one also checks it against
///      something public (the holders paid, the wallets paid), so a moved slot fails loudly.
abstract contract PendingBase is ModuleBase {
    bytes32 internal constant HOLDERS_PAID_EVENT = keccak256("HoldersPaid(address,address,address[],uint256[])");

    /// @dev Slot of the mapping of next holder-list index per reward stream.
    uint256 internal constant CURSOR_SLOT = 19;
    /// @dev Slot of the mapping of holder-list entries scanned in a row with nothing payable, per stream.
    uint256 internal constant QUIET_SLOT = 20;
    /// @dev Slot of the mapping of rewards distributed per stream since its scan was last restarted.
    uint256 internal constant FRESH_SLOT = 21;
    /// @dev Slot holding `_nextLane` (byte 0), `_walletCursor` (byte 1), `_payEscrowNext` (byte 2) and `_initialized` (byte 3).
    uint256 internal constant FLAGS_SLOT = 13;
    address internal constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;
    uint256 internal constant GAS_OF_A_TRADE_JOB = 1_000_000;
    uint256 internal constant GAS_OF_A_LARGE_POKE = 6_000_000;

    /// @dev What one job or trade did to the market, from its events.
    struct Facts {
        uint256 rounds;
        address[] paid;
        uint256[] paidAmounts;
    }

    // ---------------------------------------------------------------- private bookkeeping

    function _mapSlot(uint8 stream, uint256 base) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(stream), base));
    }

    function _cursor(MarketModule m, uint8 stream) internal view returns (uint256) {
        return uint256(vm.load(address(m), _mapSlot(stream, CURSOR_SLOT)));
    }

    function _quiet(MarketModule m, uint8 stream) internal view returns (uint256) {
        return uint256(vm.load(address(m), _mapSlot(stream, QUIET_SLOT)));
    }

    function _fresh(MarketModule m, uint8 stream) internal view returns (uint256) {
        return uint256(vm.load(address(m), _mapSlot(stream, FRESH_SLOT)));
    }

    /// @dev Index of the Creator Wallet the payout lane looks at first on its next call (`_walletCursor`).
    function _walletCursor(MarketModule m) internal view returns (uint256) {
        return (uint256(vm.load(address(m), bytes32(FLAGS_SLOT))) >> 8) & 0xff;
    }

    /// @dev The lane `work` tries first on its next call (`_nextLane`): 0 payout, 1 rewards.
    function _nextLane(MarketModule m) internal view returns (uint256) {
        return uint256(vm.load(address(m), bytes32(FLAGS_SLOT))) & 0xff;
    }

    // ---------------------------------------------------------------- jobs

    function _facts(Vm.Log[] memory logs, address token) internal view returns (Facts memory f) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || address(uint160(uint256(logs[i].topics[1]))) != token) continue;
            if (logs[i].emitter == address(d.marketCore) && logs[i].topics[0] == HOLDERS_PAID_EVENT) {
                (address[] memory accounts, uint256[] memory amounts) = abi.decode(logs[i].data, (address[], uint256[]));
                ++f.rounds;
                f.paid = _join(f.paid, accounts);
                f.paidAmounts = _joinAmounts(f.paidAmounts, amounts);
            }
        }
    }

    function _join(address[] memory a, address[] memory b) internal pure returns (address[] memory r) {
        r = new address[](a.length + b.length);
        for (uint256 i; i < a.length; ++i) {
            r[i] = a[i];
        }
        for (uint256 i; i < b.length; ++i) {
            r[a.length + i] = b[i];
        }
    }

    function _joinAmounts(uint256[] memory a, uint256[] memory b) internal pure returns (uint256[] memory r) {
        r = new uint256[](a.length + b.length);
        for (uint256 i; i < a.length; ++i) {
            r[i] = a[i];
        }
        for (uint256 i; i < b.length; ++i) {
            r[a.length + i] = b[i];
        }
    }

    /// @dev One poke with all the gas the test has, a second after the last block: a round inside it uses the large limits.
    function _runJob(address token) internal returns (bool worked, Facts memory f) {
        _skip(1);
        vm.recordLogs();
        worked = d.hook.poke(token);
        f = _facts(vm.getRecordedLogs(), token);
    }

    /// @dev One poke with `gasLimit`, a second after the last block.
    function _runJobWithGas(address token, uint256 gasLimit) internal returns (bool worked, Facts memory f) {
        _skip(1);
        vm.recordLogs();
        worked = d.hook.poke{gas: gasLimit}(token);
        f = _facts(vm.getRecordedLogs(), token);
    }

    // ---------------------------------------------------------------- accounting

    function _sumReserves(MarketModule m) internal view returns (uint256) {
        MarketModule.Reserves memory r = _reserves(m);
        return r.holder + r.payout + r.rewardWaiting + r.escrowWaiting + r.creatorOwed;
    }

    /// @dev The module's quote balance equals the sum of its reserves to the unit: nothing is unaccounted, so none of it would be
    ///      split as new fee income.
    function _assertQuoteExact(MarketModule m) internal view {
        assertEq(_quoteBalance(m.quote(), address(m)), _sumReserves(m), "module quote balance equals its reserves exactly");
    }

    // ---------------------------------------------------------------- price push

    /// @dev A buy through the generic swap contract with 600,000 gas: too little for the hook to run a job inside it, so only the price
    ///      moves. Works for every quote kind.
    function _pushPrice(address token, address who, uint256 amount) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        address quote = d.marketCore.market(token).quote;
        bool zeroForOne = Currency.unwrap(key.currency0) == quote;
        SwapParams memory params =
            SwapParams(zeroForOne, -int256(amount), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
        vm.startPrank(who);
        if (quote == address(0)) {
            swapper.swap{value: amount, gas: 600_000}(key, params, PoolSwapTest.TestSettings(false, false), "");
        } else {
            ERC20(quote).approve(address(swapper), type(uint256).max);
            swapper.swap{gas: 600_000}(key, params, PoolSwapTest.TestSettings(false, false), "");
        }
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- holder community

    /// @dev Pokes until a poke has nothing to do, so the fee ledger's payout queue (platform fee beneficiaries) is empty and no job
    ///      step other than the module's can take a later job's turn. Call it while the module has no work.
    function _drainLedgerQueue(address token) internal {
        for (uint256 i; i < 10; ++i) {
            _skip(1);
            if (!d.hook.poke(token)) return;
        }
        revert("the ledger queue did not drain");
    }

    /// @dev Alice buys, then gives `dust` accounts exactly the listing minimum each (so each is on the holder list but owed almost
    ///      nothing), then `rich` accounts `richBalance` each, keeps `aliceKeeps` and sends the rest to the dead address, which earns
    ///      nothing. The holder list is then alice, the dust accounts, the rich accounts, in that order. No job runs here: the
    ///      fees of alice's buy wait in the fee ledger, below the job threshold, so the module is still untouched.
    function _buildCommunity(address token, uint256 dust, uint256 rich, uint256 richBalance, uint256 aliceKeeps)
        internal
        returns (address[] memory list)
    {
        uint256 listed = RewardBase(token).MIN_INDEX_BALANCE();
        assertGe(aliceKeeps, listed);
        _buy(token, alice, d.marketCore.market(token).startCap / 5);
        _next();
        list = new address[](1 + dust + rich);
        list[0] = alice;
        for (uint256 i; i < dust + rich; ++i) {
            address holder = makeAddr(string.concat(i < dust ? "dust holder " : "rich holder ", vm.toString(i)));
            list[1 + i] = holder;
            vm.prank(alice);
            ERC20(token).transfer(holder, i < dust ? listed : richBalance);
        }
        uint256 spare = ERC20(token).balanceOf(alice) - aliceKeeps;
        vm.prank(alice);
        ERC20(token).transfer(DEAD_ADDRESS, spare);
        _next();
        assertEq(ERC20(token).balanceOf(alice), aliceKeeps);
        assertEq(RewardBase(token).holderCount(), list.length, "every community member is on the holder list");
        for (uint256 i; i < list.length; ++i) {
            assertEq(RewardBase(token).holderAt(i), list[i]);
        }
    }

    /// @dev The setup's own fee (alice's buy) is handed to the module and paid out by the drain jobs, which leaves the stream's scan
    ///      position, quiet count and fresh count wherever those jobs put them. Tests that count rounds from a fresh module set them
    ///      back to zero here (the holders already paid stay paid; their owed amounts are zero).
    function _resetScan(MarketModule m, uint8 stream) internal {
        vm.store(address(m), _mapSlot(stream, CURSOR_SLOT), bytes32(0));
        vm.store(address(m), _mapSlot(stream, QUIET_SLOT), bytes32(0));
        vm.store(address(m), _mapSlot(stream, FRESH_SLOT), bytes32(0));
    }

    function _min3(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        uint256 x = a < b ? a : b;
        return x < c ? x : c;
    }
}
