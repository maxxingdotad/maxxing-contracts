// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {FuzzBase} from "./FuzzBase.sol";

/// @dev Random sequences of fee credits, fee jobs, wallet claims and time jumps on a Creator Wallets market with one, three or five
///      wallets. After every step: what the wallets hold plus what they are still owed equals everything credited, the payout reserve
///      equals what the wallets are owed, and the module holds exactly that. After every run of jobs no wallet is owed more than the
///      minimum payout, so none is stuck above the threshold and the module is not kept busy.
contract ModulePayoutFuzzTest is FuzzBase {
    function _capOf(uint8 kind) internal pure returns (uint256) {
        return kind == Q6 ? 5_000e6 : (kind == Q18 ? 5_000 ether : 1.689 ether);
    }

    /// @dev `n` wallets (1, 3 or 5) with distinct non-zero shares that add up to 10,000.
    function _fuzzWallets(uint256 n) internal returns (address[] memory r, uint16[] memory s) {
        r = new address[](n);
        s = new uint16[](n);
        uint16[5] memory five = [3_000, 2_500, 2_000, 1_500, 1_000];
        uint16[3] memory three = [5_000, 3_000, 2_000];
        for (uint256 i; i < n; ++i) {
            r[i] = makeAddr(string.concat("fuzz wallet ", vm.toString(i)));
            s[i] = n == 1 ? 10_000 : (n == 3 ? three[i] : five[i]);
        }
    }

    function _assertBooks(MarketModule m, address[] memory r, uint256 credited) internal view {
        address q = m.quote();
        uint256 received;
        uint256 owed;
        for (uint256 i; i < r.length; ++i) {
            received += _quoteBalance(q, r[i]);
            owed += m.payoutOwed(r[i]);
        }
        assertEq(received + owed, credited, "paid plus still owed equals credited");
        assertEq(_reserves(m).payout, owed, "the payout reserve equals what the wallets are owed");
        assertEq(_quoteBalance(q, address(m)), owed, "the module holds exactly what it owes");
    }

    function _jobsUntilIdle(address token, uint256 max) internal returns (uint256 ran) {
        while (ran < max && _job(token)) ++ran;
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_payoutBooksStayExactUnderRandomActions(uint8 kindSeed, uint8 walletSeed, uint256[14] memory steps) public {
        uint8 kind = kindSeed % 3;
        uint256 n = walletSeed % 3 == 0 ? 1 : (walletSeed % 3 == 1 ? 3 : 5);
        (address[] memory r, uint16[] memory s) = _fuzzWallets(n);
        address token = _launch(creator, "FUZZPAY", _cfgFor(_quoteOf(kind), _capOf(kind), 200, _laneConfig(10_000, 0, r, s)));
        _pastLaunchLimits();
        MarketModule m = _module(token);
        uint256 minP = m.minPayout();
        uint256 credited;
        for (uint256 i; i < steps.length; ++i) {
            uint256 action = steps[i] % 4;
            uint256 value = steps[i] >> 8;
            if (action == 0 || action == 3) {
                uint256 amount = 1 + value % (minP * 30);
                _credit(token, amount);
                credited += amount;
            } else if (action == 1) {
                _jobsUntilIdle(token, 20);
                for (uint256 j; j < n; ++j) {
                    assertLe(m.payoutOwed(r[j]), minP, "nothing payable is left owed after the jobs");
                }
                assertFalse(m.hasReadyWork(), "no work is reported with nothing payable");
                assertFalse(d.hook.moduleBusy(token), "the module is not kept busy");
            } else {
                address who = r[value % n];
                if (m.payoutOwed(who) != 0) {
                    vm.prank(who);
                    m.claimAll(who);
                }
                _skip(value % 2 hours);
            }
            _assertBooks(m, r, credited);
        }
    }
}
