// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MarketModule} from "../../src/modules/MarketModule.sol";
import {MaxxingBase} from "./MaxxingBase.sol";

/// @dev Measures what each kind of automatic fee job costs on top of a plain trade, per market kind. Each market gets ~150 trades of
///      four shapes through the router, every trade its own transaction (run with `--isolate`), and each trade is classified by the
///      events it emitted. A trace run (`test_trace`, env `GJ_MARKET` and `GJ_IDX`) replays one market up to one trade and prints a
///      storage summary of that trade; run it with `-vvvv` and read the call tree.
contract GasJobsTest is MaxxingBase {
    uint256 internal constant N = 152;
    /// @dev Trades after the main run that are too small to carry a job: the baseline each job kind is measured against.
    uint256 internal constant SMALL = 16;
    string internal constant BASE = "baseline: small trade, no job can ride";
    uint256 internal constant HOLDERS = 25;
    uint256 internal constant NO_TRACE = type(uint256).max;

    bytes32 internal constant T_LEDGER = keccak256("ProjectFeePaid(address,address,address,uint256)");
    bytes32 internal constant T_PAYOUT = keccak256("PayoutPaid(address,address,address,uint256)");
    bytes32 internal constant T_CREATOR = keccak256("CreatorPaid(address,address,uint256)");
    bytes32 internal constant T_HOLD = keccak256("HoldersPaid(address,address,address[],uint256[])");
    bytes32 internal constant T_APF = keccak256("AutoPayFailed(address,address,address,uint256)");
    bytes32 internal constant T_DIST = keccak256("RewardsDistributed(uint8,uint256,uint256)");
    bytes32 internal constant T_FAIL = keccak256("JobFailed(address)");

    uint16 internal constant M_LEDGER = 1;
    /// @dev A Creator Wallet payout (one wallet per job).
    uint16 internal constant M_PAYOUT = 4;
    /// @dev A Social Handle payout.
    uint16 internal constant M_SOCIAL = 8;
    uint16 internal constant M_HOLD = 32;
    uint16 internal constant M_DIST = 64;
    uint16 internal constant M_FAIL = 128;
    uint16 internal constant M_APF = 256;
    uint16 internal constant M_PRIMARY = 1 | 4 | 8 | 32;
    uint256 internal constant SOCIAL_KEY = uint256(keccak256("gas social verifier key"));
    bytes32 internal constant HANDLE = keccak256("@gasjobs");

    struct Run {
        uint256[] gas;
        uint8[] shape;
        uint16[] mask;
        bool[] busy;
        bool[] ok;
        uint16[] paid;
        string[] labels;
        uint256 fails;
    }

    address internal token_;
    address internal module_;

    // ---------------------------------------------------------------- markets

    function _cfgLanes(uint16 payout, uint16 reward, bytes32 identity, uint256 wallets) internal returns (bytes memory) {
        address[] memory recipients = new address[](wallets);
        uint16[] memory shares = new uint16[](wallets);
        uint16 left = 10_000;
        for (uint256 i; i < wallets; ++i) {
            recipients[i] = makeAddr(string.concat("gj wallet ", vm.toString(i)));
            shares[i] = i + 1 == wallets ? left : uint16(10_000 / wallets);
            left -= shares[i];
        }
        return abi.encode(MarketModule.Config(payout, reward, identity, recipients, shares));
    }

    function _spec(uint256 k) internal returns (string memory label, uint16 fee, bytes memory mc) {
        fee = 200;
        if (k == 0) (label, mc) = ("A half creator wallets, half holders 50/50, 3 wallets", _cfgLanes(5_000, 5_000, bytes32(0), 3));
        else if (k == 1) (label, mc) = ("B1 creator wallets only, 1 wallet", _cfgLanes(10_000, 0, bytes32(0), 1));
        else if (k == 2) (label, mc) = ("B5 creator wallets only, 5 wallets (the maximum)", _cfgLanes(10_000, 0, bytes32(0), 5));
        else if (k == 3) (label, mc) = ("C holder rewards only, paid in the quote", _cfgLanes(0, 10_000, bytes32(0), 0));
        else if (k == 4) (label, mc) = ("D Social Handle 50/50, handle claimed", _cfgLanes(5_000, 5_000, HANDLE, 0));
        else (label, fee, mc) = ("E plain, no creator fee", 0, bytes(""));
    }

    // ---------------------------------------------------------------- tests

    function test_m0_halfWalletsHalfHolders() public {
        _scenario(0, N + SMALL, NO_TRACE);
    }

    function test_m1_wallets1() public {
        _scenario(1, N + SMALL, NO_TRACE);
    }

    function test_m2_wallets5() public {
        _scenario(2, N + SMALL, NO_TRACE);
    }

    function test_m3_holdersOnly() public {
        _scenario(3, N + SMALL, NO_TRACE);
    }

    function test_m4_socialHandle() public {
        _scenario(4, N + SMALL, NO_TRACE);
    }

    function test_m5_plain() public {
        _scenario(5, N + SMALL, NO_TRACE);
    }

    /// @dev Replays market `GJ_MARKET` (0-5) up to and including trade `GJ_IDX` and prints that trade's storage summary.
    function test_trace() public {
        uint256 idx = vm.envOr("GJ_IDX", NO_TRACE);
        if (idx == NO_TRACE) vm.skip(true);
        _scenario(vm.envOr("GJ_MARKET", uint256(0)), idx + 1, idx);
    }

    // ---------------------------------------------------------------- scenario

    function _scenario(uint256 k, uint256 n, uint256 traceIdx) internal {
        (string memory label, uint16 fee, bytes memory mc) = _spec(k);
        console.log("==================================================================");
        console.log(label);
        address token = _launch(creator, "GJ", _cfg(fee, mc));
        _pastLaunchLimits();
        token_ = token;
        module_ = d.marketCore.market(token).module;
        if (k == 4) _claimHandle();
        _printConstants(token);

        address[] memory holders = new address[](HOLDERS);
        for (uint256 i; i < HOLDERS; ++i) {
            holders[i] = makeAddr(string.concat("gj holder ", vm.toString(i)));
            vm.deal(holders[i], 1_000_000 ether);
            vm.prank(holders[i]);
            ERC20(token).approve(address(d.router), type(uint256).max);
        }
        // Warm-up: every holder buys a little, so rewards and the holder list have real content.
        for (uint256 i; i < HOLDERS; ++i) {
            _skip(3);
            _buy(token, holders[i], 0.05 ether);
        }
        console.log("   holders on the token list:", RewardCount(token));

        Run memory r;
        r.gas = new uint256[](n);
        r.shape = new uint8[](n);
        r.mask = new uint16[](n);
        r.busy = new bool[](n);
        r.ok = new bool[](n);
        r.paid = new uint16[](n);
        r.labels = new string[](n);

        uint256 lastT = ERC20(token).balanceOf(holders[HOLDERS - 1]);
        uint256[4] memory sizes = [uint256(0.3 ether), 0.5 ether, 0.7 ether, 1 ether];
        uint256 scale = vm.envOr("GJ_SCALE", uint256(100));
        bool list = vm.envOr("GJ_LIST", false);
        // State-diff recording makes the traced call run warm (about 100k less gas), so it is a separate run from the -vvvv trace.
        bool diff = vm.envOr("GJ_DIFF", false);
        vm.recordLogs();
        for (uint256 i; i < n; ++i) {
            _skip(3);
            bool small = i >= N;
            uint256 v = small ? 0.002 ether : sizes[(i / 4) % 4] * scale / 100;
            address h = holders[(i / 4) % HOLDERS];
            address h2 = holders[((i / 4) + 9) % HOLDERS];
            uint8 shape = uint8(i % 4);
            r.shape[i] = shape;
            r.busy[i] = d.hook.moduleBusy(token);
            vm.getRecordedLogs();
            if (i == traceIdx) {
                console.log("TRACE-START trade", i);
                if (diff) vm.startStateDiffRecording();
            }
            bool ok;
            uint256 g;
            if (shape == 0) {
                uint256 before = ERC20(token).balanceOf(h);
                vm.prank(h);
                try d.router.buyExactInput{value: v}(token, v, 1, h, block.timestamp, address(0)) {
                    ok = true;
                } catch {}
                g = vm.lastCallGas().gasTotalUsed;
                if (ok) lastT = ERC20(token).balanceOf(h) - before;
            } else if (shape == 1) {
                vm.prank(h);
                try d.router.sellExactInput(token, lastT * 6 / 10, 1, h, block.timestamp) {
                    ok = true;
                } catch {}
                g = vm.lastCallGas().gasTotalUsed;
            } else if (shape == 2) {
                vm.prank(h2);
                try d.router.buyExactOutput{value: 2 ether}(token, lastT / 2, 2 ether, h2, block.timestamp, address(0)) {
                    ok = true;
                } catch {}
                g = vm.lastCallGas().gasTotalUsed;
            } else {
                uint256 bal = ERC20(token).balanceOf(h2);
                vm.prank(h2);
                try d.router.sellExactOutput(token, v / 4, bal, h2, block.timestamp) {
                    ok = true;
                } catch {}
                g = vm.lastCallGas().gasTotalUsed;
            }
            Vm.AccountAccess[] memory acc;
            if (i == traceIdx && diff) acc = vm.stopAndReturnStateDiff();
            r.ok[i] = ok;
            r.gas[i] = g;
            Vm.Log[] memory logs = vm.getRecordedLogs();
            (r.mask[i], r.paid[i]) = _classify(logs);
            r.labels[i] = !ok ? "REVERTED" : small ? BASE : _label(r.mask[i], r.busy[i]);
            if (!ok) r.fails++;
            if (list) {
                console.log(
                    string.concat(
                        "   T ",
                        vm.toString(i),
                        " s",
                        vm.toString(shape),
                        " ",
                        r.labels[i],
                        " gas ",
                        vm.toString(g),
                        " paid ",
                        vm.toString(r.paid[i])
                    )
                );
            }
            if (i == traceIdx) {
                console.log("TRACE-END trade", i, "shape", shape);
                console.log("   label:", r.labels[i]);
                console.log("   gas of the trade:", g);
                if (diff) _summarize(acc, logs);
            }
        }
        if (traceIdx == NO_TRACE) _report(r, k);
    }

    /// @dev Verifies a payout account for the Social Handle market with a signature from a verifier the test sets.
    function _claimHandle() internal {
        vm.prank(owner);
        d.marketModule.setVerifier(vm.addr(SOCIAL_KEY));
        address account = makeAddr("gj social account");
        uint64 validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SOCIAL_KEY, MarketModule(payable(module_)).verificationDigest(account, validUntil));
        vm.prank(account);
        MarketModule(payable(module_)).claimCreator(validUntil, abi.encodePacked(r, s, v));
    }

    // ---------------------------------------------------------------- classification

    function _classify(Vm.Log[] memory logs) internal view returns (uint16 mask, uint16 paid) {
        for (uint256 i; i < logs.length; ++i) {
            bytes32 t = logs[i].topics[0];
            address e = logs[i].emitter;
            if (e == address(d.ledger)) {
                if (t == T_LEDGER) mask |= M_LEDGER;
            } else if (e == address(d.marketCore)) {
                if (t == T_PAYOUT) {
                    mask |= M_PAYOUT;
                    ++paid;
                } else if (t == T_CREATOR) {
                    mask |= M_SOCIAL;
                    ++paid;
                } else if (t == T_HOLD) {
                    mask |= M_HOLD;
                    (address[] memory accounts,) = abi.decode(logs[i].data, (address[], uint256[]));
                    paid += uint16(accounts.length);
                } else if (t == T_APF) {
                    mask |= M_APF;
                }
            } else if (e == token_) {
                if (t == T_DIST) mask |= M_DIST;
            } else if (e == address(d.hook)) {
                if (t == T_FAIL) mask |= M_FAIL;
            }
        }
    }

    function _label(uint16 mask, bool busy) internal pure returns (string memory s) {
        if (mask & M_LEDGER != 0) s = "step 0: payModule (ledger->module)";
        if (mask & M_PAYOUT != 0) s = _join(s, "creator wallet payout");
        if (mask & M_SOCIAL != 0) s = _join(s, "Social Handle payout");
        if (mask & M_HOLD != 0) s = _join(s, "holder round");
        if (bytes(s).length == 0) {
            if (mask & M_FAIL != 0) s = "JOB FAILED";
            else if (mask & M_DIST != 0) s = "work: distribute only";
            else if (busy) s = "work: no event (busy, nothing paid)";
            else s = "no job";
        }
    }

    function _join(string memory a, string memory b) internal pure returns (string memory) {
        return bytes(a).length == 0 ? b : string.concat(a, " + ", b);
    }

    // ---------------------------------------------------------------- report

    function _shapeName(uint256 s) internal pure returns (string memory) {
        if (s == 0) return "exact-in buy ";
        if (s == 1) return "exact-in sell";
        if (s == 2) return "exact-out buy";
        if (s == 3) return "exact-out sell";
        return "all shapes";
    }

    function _report(Run memory r, uint256) internal view {
        uint256 n = r.gas.length;
        // distinct labels
        string[] memory distinct = new string[](n);
        uint256 nd;
        for (uint256 i; i < n; ++i) {
            bool seen;
            for (uint256 j; j < nd; ++j) {                if (keccak256(bytes(distinct[j])) == keccak256(bytes(r.labels[i]))) {
                    seen = true;
                    break;
                }
            }
            if (!seen) distinct[nd++] = r.labels[i];
        }
        console.log("   reverted trades (excluded from gas):", r.fails);
        uint256 multi;
        for (uint256 i; i < n; ++i) {
            if (r.ok[i] && _pop(r.mask[i] & M_PRIMARY) > 1) {
                ++multi;
                console.log("   MULTI-KIND trade", i, r.labels[i]);
            }
        }
        console.log("   trades showing more than one job kind:", multi);
        console.log("   [label | shape | count | min | median | max | median extra over same shape without a job]");
        for (uint256 li; li < nd; ++li) {
            for (uint256 s; s < 5; ++s) {
                uint256 base = _median(r, BASE, s);
                uint256[] memory vals = _collect(r, distinct[li], s);
                if (vals.length == 0) continue;
                uint256 med = vals[vals.length / 2];
                string memory extra = (base == 0 || keccak256(bytes(distinct[li])) == keccak256(bytes(BASE)))
                    ? "-"
                    : (med >= base ? vm.toString(med - base) : string.concat("-", vm.toString(base - med)));
                console.log(
                    string.concat(
                        "   ",
                        distinct[li],
                        " | ",
                        _shapeName(s),
                        " | n=",
                        vm.toString(vals.length),
                        " | min ",
                        vm.toString(vals[0]),
                        " | med ",
                        vm.toString(med),
                        " | max ",
                        vm.toString(vals[vals.length - 1]),
                        " | extra ",
                        extra
                    )
                );
            }
            // index of the dearest trade of this kind, for a trace run
            uint256 maxG;
            uint256 maxI;
            for (uint256 i; i < n; ++i) {
                if (r.ok[i] && keccak256(bytes(r.labels[i])) == keccak256(bytes(distinct[li])) && r.gas[i] >= maxG) {
                    maxG = r.gas[i];
                    maxI = i;
                }
            }
            console.log(string.concat("   -> dearest '", distinct[li], "': trade ", vm.toString(maxI), " gas ", vm.toString(maxG)));
            uint256[] memory all = _collect(r, distinct[li], 4);
            if (all.length != 0) {
                uint256 med = all[all.length / 2];
                uint256 medI;
                for (uint256 i; i < n; ++i) {
                    if (r.ok[i] && r.gas[i] == med && keccak256(bytes(r.labels[i])) == keccak256(bytes(distinct[li]))) {
                        medI = i;
                        break;
                    }
                }
                console.log(string.concat("   -> median '", distinct[li], "': trade ", vm.toString(medI), " gas ", vm.toString(med)));
            }
        }
        // accounts paid per round: holder rounds, then creator-wallet payout rounds
        for (uint256 pass; pass < 2; ++pass) {
            uint16 bit = pass == 0 ? M_HOLD : M_PAYOUT;
            uint256 rounds;
            uint256 sum;
            uint256 lo = type(uint256).max;
            uint256 hi;
            for (uint256 i; i < n; ++i) {
                if (r.ok[i] && r.mask[i] & bit != 0) {
                    ++rounds;
                    sum += r.paid[i];
                    if (r.paid[i] < lo) lo = r.paid[i];
                    if (r.paid[i] > hi) hi = r.paid[i];
                }
            }
            if (rounds != 0) {
                console.log(pass == 0 ? "   holder rounds:" : "   creator payout rounds:", rounds);
                console.log(
                    pass == 0 ? "   holders paid per round min / avg*100 / max:" : "   wallets paid per round min / avg*100 / max:",
                    lo,
                    sum * 100 / rounds,
                    hi
                );
            }
        }
    }

    function _pop(uint16 x) internal pure returns (uint256 c) {
        while (x != 0) {
            c += x & 1;
            x >>= 1;
        }
    }

    /// @dev Sorted gas values of the ok trades with this label and shape (shape 4 = all).
    function _collect(Run memory r, string memory label, uint256 shape) internal pure returns (uint256[] memory out) {
        uint256 n = r.gas.length;
        uint256 c;
        for (uint256 i; i < n; ++i) {
            if (r.ok[i] && (shape == 4 || r.shape[i] == shape) && keccak256(bytes(r.labels[i])) == keccak256(bytes(label))) ++c;
        }
        out = new uint256[](c);
        c = 0;
        for (uint256 i; i < n; ++i) {
            if (r.ok[i] && (shape == 4 || r.shape[i] == shape) && keccak256(bytes(r.labels[i])) == keccak256(bytes(label))) {
                out[c++] = r.gas[i];
            }
        }
        for (uint256 i = 1; i < c; ++i) {
            uint256 v = out[i];
            uint256 j = i;
            while (j > 0 && out[j - 1] > v) {
                out[j] = out[j - 1];
                --j;
            }
            out[j] = v;
        }
    }

    function _median(Run memory r, string memory label, uint256 shape) internal pure returns (uint256) {
        uint256[] memory v = _collect(r, label, shape);
        return v.length == 0 ? 0 : v[v.length / 2];
    }

    // ---------------------------------------------------------------- constants and sizes

    function RewardCount(address token) internal view returns (uint256) {
        try this.holderCountOf(token) returns (uint256 c) {
            return c;
        } catch {
            return 0;
        }
    }

    function holderCountOf(address token) external view returns (uint256) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("holderCount()"));
        require(ok, "no holderCount");
        return abi.decode(data, (uint256));
    }

    /// @dev Finds the hook's pool record by scanning mapping slots, then reads the threshold in its slot 5 (the pool record has no
    ///      payout minimum any more).
    function _hookPool(address token) internal view returns (bool found, uint256 threshold) {
        bytes32 id = d.marketCore.market(token).marketId;
        for (uint256 s; s < 60; ++s) {
            bytes32 base = keccak256(abi.encode(id, s));
            bytes32 w0 = vm.load(address(d.hook), base);
            if (address(uint160(uint256(w0))) == token) {
                bytes32 w5 = vm.load(address(d.hook), bytes32(uint256(base) + 5));
                return (true, uint256(uint128(uint256(w5))));
            }
        }
    }

    function _printConstants(address token) internal view {
        console.log("   JOB_GAS (hook immutable, fixture):", d.hook.JOB_GAS());
        console.log("   TRADE_GAS_RESERVE:", d.hook.TRADE_GAS_RESERVE());
        console.log("   JOB_TRADE_DIVISOR:", d.hook.JOB_TRADE_DIVISOR());
        (bool found, uint256 threshold) = _hookPool(token);
        if (found) {
            console.log("   hook threshold (wei), ledger pays module at:", threshold);
            console.log("   a trade carries a job from volume (wei):", threshold / d.hook.JOB_TRADE_DIVISOR());
        } else {
            console.log("   hook pool slot not found");
        }
        console.log("   start cap (wei):", START_CAP);
        if (module_ != address(0)) {
            MarketModule m = MarketModule(payable(module_));
            console.log("   module minPayout (wei):", m.minPayout());
        } else {
            console.log("   no module on this market");
        }
    }

    // ---------------------------------------------------------------- trace summary

    /// @dev The implementation behind an ERC-1167 clone: bytes 10 to 30 of its code.
    function _implOf(address clone) internal view returns (address impl) {
        bytes memory code = clone.code;
        if (code.length < 30) return address(0);
        bytes20 raw;
        assembly ("memory-safe") {
            raw := mload(add(code, 0x2a))
        }
        impl = address(raw);
    }

    function _name(address a) internal view returns (string memory) {
        if (a == address(d.hook)) return "hook";
        if (a == address(d.ledger)) return "feeLedger";
        if (a == address(d.marketCore)) return "marketCore";
        if (a == module_) return "module (clone)";
        if (a == address(d.marketModule) || (module_ != address(0) && a == _implOf(module_))) {
            return "module (impl: storage of the clone shows here)";
        }
        if (token_ != address(0) && a == _implOf(token_)) return "token (impl: storage of the clone shows here)";
        if (a == token_) return "token";
        if (a == address(d.adapter)) return "adapter";
        if (a == address(d.router)) return "router";
        if (a == address(manager)) return "poolManager";
        if (a == treasury) return "treasury";
        return vm.toString(a);
    }

    function _summarize(Vm.AccountAccess[] memory acc, Vm.Log[] memory logs) internal view {
        address[] memory seen = new address[](64);
        uint256[] memory writes = new uint256[](64);
        uint256[] memory distinct = new uint256[](64);
        uint256[] memory z2nz = new uint256[](64);
        uint256[] memory nz2z = new uint256[](64);
        uint256[] memory same = new uint256[](64);
        uint256[] memory reads = new uint256[](64);
        uint256[] memory calls = new uint256[](64);
        uint256[] memory emits = new uint256[](64);
        bytes32[] memory keys = new bytes32[](4000);
        uint256 nk;
        uint256 ns;
        for (uint256 a; a < acc.length; ++a) {
            uint256 ix = type(uint256).max;
            for (uint256 j; j < ns; ++j) {
                if (seen[j] == acc[a].account) {
                    ix = j;
                    break;
                }
            }
            if (ix == type(uint256).max) {
                ix = ns++;
                seen[ix] = acc[a].account;
            }
            if (acc[a].kind == VmSafe.AccountAccessKind.Call && !acc[a].reverted) ++calls[ix];
            for (uint256 s; s < acc[a].storageAccesses.length; ++s) {
                Vm.StorageAccess memory sa = acc[a].storageAccesses[s];
                if (sa.reverted) continue;
                if (!sa.isWrite) {
                    ++reads[ix];
                    continue;
                }
                ++writes[ix];
                if (sa.previousValue == bytes32(0) && sa.newValue != bytes32(0)) ++z2nz[ix];
                else if (sa.previousValue != bytes32(0) && sa.newValue == bytes32(0)) ++nz2z[ix];
                else if (sa.previousValue == sa.newValue) ++same[ix];
                bytes32 key = keccak256(abi.encode(sa.account, sa.slot));
                bool dup;
                for (uint256 q; q < nk; ++q) {
                    if (keys[q] == key) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    keys[nk++] = key;
                    ++distinct[ix];
                }
            }
        }
        for (uint256 l; l < logs.length; ++l) {
            for (uint256 j; j < ns; ++j) {
                if (seen[j] == logs[l].emitter) ++emits[j];
            }
        }
        console.log(
            "   STORAGE SUMMARY of this trade (per contract): writes | distinct slots | zero->nonzero | nonzero->zero | same-value writes"
        );
        for (uint256 j; j < ns; ++j) {
            if (writes[j] == 0 && reads[j] == 0 && calls[j] == 0 && emits[j] == 0) continue;
            console.log(
                string.concat(
                    "   ",
                    _name(seen[j]),
                    ": writes ",
                    vm.toString(writes[j]),
                    " | distinct ",
                    vm.toString(distinct[j]),
                    " | 0->x ",
                    vm.toString(z2nz[j]),
                    " | x->0 ",
                    vm.toString(nz2z[j]),
                    " | same ",
                    vm.toString(same[j]),
                    " | reads ",
                    vm.toString(reads[j]),
                    " | calls in ",
                    vm.toString(calls[j]),
                    " | events ",
                    vm.toString(emits[j])
                )
            );
        }
        console.log("   events emitted by this trade:", logs.length);
        for (uint256 l; l < logs.length; ++l) {
            console.log(string.concat("     ", _name(logs[l].emitter), " topic0 ", vm.toString(logs[l].topics[0])));
        }
        if (vm.envOr("GJ_SLOTS", false)) {
            console.log("   EVERY STORAGE WRITE, in order: contract | slot | previous -> new");
            for (uint256 a; a < acc.length; ++a) {
                for (uint256 s; s < acc[a].storageAccesses.length; ++s) {
                    VmSafe.StorageAccess memory sa = acc[a].storageAccesses[s];
                    if (sa.reverted || !sa.isWrite || sa.account == address(manager)) continue;
                    console.log(
                        string.concat(
                            "     ",
                            _name(sa.account),
                            " | ",
                            vm.toString(sa.slot),
                            " | ",
                            vm.toString(uint256(sa.previousValue)),
                            " -> ",
                            vm.toString(uint256(sa.newValue))
                        )
                    );
                }
            }
        }
    }
}
