// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {FuzzBase} from "./FuzzBase.sol";

/// @dev The Creator Wallets payout: one wallet is paid per job, paying `owed - 1` and keeping one unit owed, and a cursor takes the
///      wallets in turn. Random trades and jobs with one to five wallets never pay a wallet more than it is owed less one unit per
///      job, never leave the books unbalanced, and the cursor reaches every wallet within as many jobs as there are wallets. (The
///      module accepts at most five Creator Wallets, so five is the top of the range.)
contract WalletCursorFuzzTest is FuzzBase {
    bytes32 private constant PAYOUT_PAID = keccak256("PayoutPaid(address,address,address,uint256)");
    bytes32 private constant AUTO_PAY_FAILED = keccak256("AutoPayFailed(address,address,address,uint256)");

    function _capOf(uint8 kind) internal pure returns (uint256) {
        return kind == Q6 ? 5_000e6 : (kind == Q18 ? 5_000 ether : 1.689 ether);
    }

    /// @dev Exactly `n` distinct wallets with random non-zero shares that add up to 10,000.
    function _wallets(uint256 n, uint256 seed) internal pure returns (address[] memory r, uint16[] memory s) {
        r = new address[](n);
        s = new uint16[](n);
        uint256 remaining = BPS;
        for (uint256 i; i < n; ++i) {
            r[i] = address(uint160(0xE0000 + i));
            if (i + 1 == n) {
                s[i] = uint16(remaining);
            } else {
                uint256 room = remaining - (n - 1 - i);
                s[i] = uint16(1 + uint256(keccak256(abi.encode(seed, i))) % room);
                remaining -= s[i];
            }
        }
    }

    function _launchWallets(uint8 kind, address[] memory r, uint16[] memory s) internal returns (address token, MarketModule m) {
        token = _launch(creator, "CURSOR", _cfgFor(_quoteOf(kind), _capOf(kind), 200, _laneConfig(10_000, 0, r, s)));
        _pastLaunchLimits();
        m = _module(token);
    }

    /// @dev The payouts and failed payments one action made, from its events: who was paid what, and who failed.
    struct Paid {
        address[] wallets;
        uint256[] amounts;
        uint256 failed;
        address failedWallet;
    }

    function _paid(Vm.Log[] memory logs, address token) internal view returns (Paid memory p) {
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(d.marketCore) && logs[i].topics[0] == PAYOUT_PAID
                    && logs[i].topics[1] == bytes32(uint256(uint160(token)))
            ) ++count;
        }
        p.wallets = new address[](count);
        p.amounts = new uint256[](count);
        uint256 k;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore) || logs[i].topics[1] != bytes32(uint256(uint160(token)))) continue;
            if (logs[i].topics[0] == PAYOUT_PAID) {
                p.wallets[k] = address(uint160(uint256(logs[i].topics[2])));
                p.amounts[k++] = abi.decode(logs[i].data, (uint256));
            } else if (logs[i].topics[0] == AUTO_PAY_FAILED) {
                ++p.failed;
                p.failedWallet = address(uint160(uint256(logs[i].topics[2])));
            }
        }
    }

    function _projectFees(Vm.Log[] memory logs) internal view returns (uint256 total) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook)) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic != BUY_TOPIC && topic != SELL_TOPIC) continue;
            (,,,, uint256 project,) = abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
            total += project;
        }
    }

    function _owedOf(MarketModule m, address[] memory r) internal view returns (uint256[] memory owed) {
        owed = new uint256[](r.length);
        for (uint256 i; i < r.length; ++i) {
            owed[i] = m.payoutOwed(r[i]);
        }
    }

    /// @dev Everything the market's trades and direct credits put in is in exactly one place: the fee ledger (not yet sent), the
    ///      module (all of it owed to the wallets, as the lane is 100% payout), or a wallet that was paid.
    function _assertConserved(address token, MarketModule m, address[] memory r, uint256 fees) internal view {
        uint256 received;
        uint256 owed;
        for (uint256 i; i < r.length; ++i) {
            received += _quoteBalance(m.quote(), r[i]);
            owed += m.payoutOwed(r[i]);
        }
        assertEq(_reserves(m).payout, owed, "the payout reserve is what the wallets are owed");
        assertEq(
            d.ledger.projectOwed(token) + _quoteBalance(m.quote(), address(m)) + received, fees, "total accounted equals total credited"
        );
        assertEq(_quoteBalance(m.quote(), address(m)), owed, "the module holds exactly what the wallets are owed");
    }

    // ---------------------------------------------------------------- random trades and jobs

    /// forge-config: default.fuzz.runs = 48
    function testFuzz_randomTradesAndJobsNeverPayAWalletMoreThanOwedMinusOne(uint8 kindSeed, uint8 walletSeed, uint256[16] memory steps)
        public
    {
        uint8 kind = kindSeed % 3;
        uint256 n = 1 + walletSeed % 5;
        (address[] memory r, uint16[] memory s) = _wallets(n, uint256(keccak256(abi.encode(kindSeed, walletSeed, steps[0]))));
        (address token, MarketModule m) = _launchWallets(kind, r, s);
        uint256 cap = _capOf(kind);
        uint256 minP = m.minPayout();
        uint256 fees;
        bool[] memory everPaid = new bool[](n);
        _fund(kind, alice, cap * 4);
        for (uint256 i; i < steps.length; ++i) {
            uint256 action = steps[i] % 4;
            uint256 value = steps[i] >> 8;
            uint256[] memory owedBefore = _owedOf(m, r);
            vm.recordLogs();
            // The cheat code that records logs keeps the logs of a trade that was refused and rolled back; they are dropped below.
            bool refused;
            if (action == 0) {
                (bool ok,,,) = _tryBuyIn(token, alice, cap / 16 + value % (cap / 3), 1);
                refused = !ok;
                _next();
            } else if (action == 1) {
                uint256 held = ERC20(token).balanceOf(alice);
                if (held != 0) {
                    (bool ok,,,) = _trySellIn(token, alice, 1 + value % held, 1);
                    refused = !ok;
                }
                _next();
            } else if (action == 2) {
                _job(token);
            } else {
                uint256 amount = 1 + value % (minP * 40);
                _credit(token, amount);
                fees += amount;
            }
            Vm.Log[] memory logs = vm.getRecordedLogs();
            if (refused) logs = new Vm.Log[](0);
            fees += _projectFees(logs);
            Paid memory p = _paid(logs, token);
            // Each action carries at most one job, and a job pays at most one wallet.
            assertLe(p.wallets.length, 1, "more than one wallet paid in one job");
            for (uint256 k; k < p.wallets.length; ++k) {
                uint256 at = _indexOf(r, p.wallets[k]);
                assertLt(at, n, "paid an account that is not a wallet");
                // The payment leaves one unit owed and was above the minimum, so it is at least the minimum.
                assertGe(p.amounts[k], minP, "paid less than the minimum");
                assertEq(m.payoutOwed(r[at]), 1, "a paid wallet keeps exactly one unit owed");
                everPaid[at] = true;
                // It got what it was owed before the action plus at most everything the action credited, less the unit kept.
                uint256 credited = _reserves(m).payout + p.amounts[k] - _sum(owedBefore);
                assertLe(p.amounts[k], owedBefore[at] + credited - 1, "paid more than was owed");
            }
            for (uint256 j; j < n; ++j) {
                if (everPaid[j]) assertGe(m.payoutOwed(r[j]), 1, "a wallet that was paid lost its kept unit");
            }
            _assertConserved(token, m, r, fees);
        }
    }

    /// @dev Runs one job and checks that it neither paid nor tried to pay any wallet.
    function _assertJobPaysNobody(address token) internal {
        vm.recordLogs();
        _job(token);
        Paid memory p = _paid(vm.getRecordedLogs(), token);
        assertEq(p.wallets.length, 0, "the job paid a wallet");
        assertEq(p.failed, 0, "the job tried a payment");
    }

    function _indexOf(address[] memory r, address who) internal pure returns (uint256) {
        for (uint256 i; i < r.length; ++i) {
            if (r[i] == who) return i;
        }
        return type(uint256).max;
    }

    function _sum(uint256[] memory a) internal pure returns (uint256 total) {
        for (uint256 i; i < a.length; ++i) {
            total += a[i];
        }
    }

    // ---------------------------------------------------------------- the cursor

    /// @dev With every wallet owed more than the minimum, each job pays exactly one wallet, the amount is exactly `owed - 1`, one unit
    ///      stays owed, and the cursor reaches every wallet in as many jobs as there are wallets, again in the next round.
    function testFuzz_oneWalletIsPaidPerJobAndTheCursorVisitsEveryWallet(uint8 kindSeed, uint8 walletSeed, uint256 amountSeed) public {
        uint8 kind = kindSeed % 3;
        uint256 n = 1 + walletSeed % 5;
        (address[] memory r, uint16[] memory s) = _wallets(n, amountSeed);
        (address token, MarketModule m) = _launchWallets(kind, r, s);
        uint256 minP = m.minPayout();
        uint256 credited;
        for (uint256 round; round < 3; ++round) {
            // Large enough that even a one in ten thousand share is over the minimum.
            uint256 amount = minP * 20_000 + _scaled(amountSeed >> 8, minP * 20_000);
            _credit(token, amount);
            credited += amount;
            for (uint256 i; i < n; ++i) {
                assertGt(m.payoutOwed(r[i]), minP, "every wallet is owed more than the minimum");
            }
            bool[] memory visited = new bool[](n);
            for (uint256 job; job < n; ++job) {
                uint256[] memory before = _owedOf(m, r);
                vm.recordLogs();
                assertTrue(_job(token), "the job made progress");
                Paid memory p = _paid(vm.getRecordedLogs(), token);
                assertEq(p.wallets.length, 1, "exactly one wallet is paid per job");
                assertEq(p.failed, 0, "no payment failed");
                uint256 at = _indexOf(r, p.wallets[0]);
                assertLt(at, n, "the paid account is a wallet");
                assertFalse(visited[at], "no wallet is paid twice in a round");
                visited[at] = true;
                assertEq(p.amounts[0], before[at] - 1, "the payment is the amount owed less one unit");
                for (uint256 j; j < n; ++j) {
                    assertEq(m.payoutOwed(r[j]), j == at ? 1 : before[j], "only the paid wallet's balance changed");
                }
            }
            for (uint256 j; j < n; ++j) {
                assertTrue(visited[j], "the cursor reached every wallet within as many jobs as there are wallets");
            }
            // The module still reports the last payment as work done, so one more job runs: it pays nobody and clears the busy flag.
            _assertJobPaysNobody(token);
            assertFalse(_job(token), "nothing is payable once every wallet keeps one unit");
            uint256 received;
            for (uint256 j; j < n; ++j) {
                received += _quoteBalance(m.quote(), r[j]);
            }
            assertEq(received + n, credited, "paid plus the kept units equals credited");
        }
    }

    // ---------------------------------------------------------------- a wallet that cannot be paid

    /// @dev A wallet that rejects the native coin still takes its turn: the job that tries it fails that one payment, records it,
    ///      the other wallets are paid by the following jobs, and the failed wallet is left owed in full until its cooldown ends.
    function testFuzz_aWalletThatRejectsPaymentTakesItsTurnAndOthersArePaid(uint8 walletSeed, uint256 amountSeed) public {
        uint256 n = 1 + walletSeed % 5;
        (address[] memory r, uint16[] memory s) = _wallets(n, amountSeed);
        uint256 bad = amountSeed % n;
        // A token contract has no way to receive the native coin.
        r[bad] = address(quote18);
        (address token, MarketModule m) = _launchWallets(NATIVE, r, s);
        uint256 minP = m.minPayout();
        _credit(token, minP * 20_000 + _scaled(amountSeed >> 8, minP * 20_000));
        uint256[] memory before = _owedOf(m, r);
        uint256 paidCount;
        uint256 failedCount;
        for (uint256 job; job < n; ++job) {
            vm.recordLogs();
            assertTrue(_job(token), "the job made progress");
            Paid memory p = _paid(vm.getRecordedLogs(), token);
            assertEq(p.wallets.length + p.failed, 1, "exactly one wallet is tried per job");
            paidCount += p.wallets.length;
            failedCount += p.failed;
            if (p.failed == 1) assertEq(p.failedWallet, r[bad], "the failure is the rejecting wallet's");
        }
        assertEq(failedCount, 1, "the rejecting wallet was tried once");
        assertEq(paidCount, n - 1, "every other wallet was paid");
        for (uint256 j; j < n; ++j) {
            assertEq(m.payoutOwed(r[j]), j == bad ? before[j] : 1, "balances after one round");
        }
        // Inside its cooldown the rejecting wallet is not tried again, and nothing else is payable.
        _assertJobPaysNobody(token);
        assertFalse(_job(token), "nothing is tried inside the cooldown");
        _skip(1 hours + 1);
        vm.recordLogs();
        assertTrue(_job(token), "the wallet is tried again after the cooldown");
        Paid memory again = _paid(vm.getRecordedLogs(), token);
        assertEq(again.failed, 1, "and fails again");
        assertEq(m.payoutOwed(r[bad]), before[bad], "its balance is untouched and still claimable");
    }
}
