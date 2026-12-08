// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {MaxxingBase} from "../MaxxingBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";

/// @dev A quote token that can be switched into each kind of misbehaviour. Used only as a hostile market quote.
contract HostileQuote is ERC20 {
    enum Mode {
        Honest,
        FeeOnTransfer,
        RevertsTransfers,
        FalseReturn,
        NoReturn,
        BalanceReverts,
        Rebasing,
        Blocklist,
        Callback
    }

    uint8 private immutable _dec;
    Mode public mode;
    /// @dev Fee taken from each transfer, in basis points, in `FeeOnTransfer` mode.
    uint256 public feeBps = 500;
    /// @dev Extra balance every holder appears to have, in `Rebasing` mode, in basis points of the real balance.
    uint256 public rebaseBps;
    mapping(address => bool) public blocked;
    /// @dev Target and data of the call made in `Callback` mode on every transfer, while `armed`.
    address public callbackTarget;
    bytes public callbackData;
    bool public armed;
    bool public callbackSucceeded;

    constructor(uint8 decimals_) ERC20("Hostile", "HOST") {
        _dec = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function setFeeBps(uint256 bps) external {
        feeBps = bps;
    }

    function setRebaseBps(uint256 bps) external {
        rebaseBps = bps;
    }

    function setBlocked(address who, bool value) external {
        blocked[who] = value;
    }

    function setCallback(address target, bytes calldata data, bool armed_) external {
        callbackTarget = target;
        callbackData = data;
        armed = armed_;
    }

    function balanceOf(address account) public view override returns (uint256) {
        if (mode == Mode.BalanceReverts) revert("balance");
        uint256 real = super.balanceOf(account);
        return mode == Mode.Rebasing ? real + real * rebaseBps / 10_000 : real;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (mode == Mode.FalseReturn) return false;
        _beforeMove(msg.sender, to);
        super.transfer(to, value);
        if (mode == Mode.NoReturn) {
            assembly {
                return(0, 0)
            }
        }
        return true;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (mode == Mode.FalseReturn) return false;
        _beforeMove(from, to);
        super.transferFrom(from, to, value);
        if (mode == Mode.NoReturn) {
            assembly {
                return(0, 0)
            }
        }
        return true;
    }

    function _beforeMove(address from, address to) private {
        if (mode == Mode.RevertsTransfers) revert("transfers off");
        if (mode == Mode.Blocklist && (blocked[from] || blocked[to])) revert("blocked");
        if (mode == Mode.Callback && armed) {
            armed = false;
            (callbackSucceeded,) = callbackTarget.call(callbackData);
            armed = true;
        }
    }

    function _update(address from, address to, uint256 value) internal override {
        if (mode == Mode.FeeOnTransfer && from != address(0) && to != address(0)) {
            uint256 cut = value * feeBps / 10_000;
            super._update(from, address(0), cut);
            super._update(from, to, value - cut);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev A wallet whose native receive function does arbitrary work, to test every place the protocol sends the native coin.
contract Reenterer {
    address public target;
    bytes public data;
    bool public armed;
    bool public refuse;
    uint256 public received;
    uint256 public gasSeen;
    bool public lastCallOk;
    bytes public lastReturn;
    bool public burnGas;
    uint256 public calls;

    function arm(address target_, bytes calldata data_) external {
        target = target_;
        data = data_;
        armed = true;
    }

    /// @dev Native coin sent along with the armed call.
    uint256 public callValue;

    function setCallValue(uint256 value) external {
        callValue = value;
    }

    function disarm() external {
        armed = false;
    }

    function setRefuse(bool value) external {
        refuse = value;
    }

    function setBurnGas(bool value) external {
        burnGas = value;
    }

    function callOut(address to, uint256 value, bytes calldata payload) external payable returns (bool ok, bytes memory ret) {
        (ok, ret) = to.call{value: value}(payload);
    }

    receive() external payable {
        gasSeen = gasleft();
        if (refuse) revert("refused");
        if (burnGas) {
            while (true) {}
        }
        ++calls;
        received += msg.value;
        if (armed) {
            armed = false;
            (lastCallOk, lastReturn) = target.call{value: callValue}(data);
            armed = true;
        }
    }
}

/// @dev Returns an enormous reply to any call, to cost a caller that copies return data.
contract ReturnBomb {
    fallback() external payable {
        assembly {
            return(0, 0x3d0900)
        }
    }

    receive() external payable {
        assembly {
            return(0, 0x3d0900)
        }
    }
}

abstract contract AttackBase is MaxxingBase {
    address internal attacker = makeAddr("attacker");
    address internal victim = makeAddr("victim");

    function setUp() public virtual override {
        super.setUp();
        vm.deal(attacker, 1_000_000 ether);
        vm.deal(victim, 1_000_000 ether);
        quote18.mint(attacker, 1e30);
        quote18.mint(victim, 1e30);
        quote6.mint(attacker, 1e24);
    }

    /// @dev Module config with both lanes and explicit payout recipients (shares of the payout lane in basis points).
    function _lanesTo(uint16 payout, uint16 reward, address[] memory recipients, uint16[] memory shares)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(MarketModule.Config(payout, reward, bytes32(0), recipients, shares));
    }

    function _one(address a) internal pure returns (address[] memory r, uint16[] memory s) {
        r = new address[](1);
        s = new uint16[](1);
        (r[0], s[0]) = (a, 10_000);
    }

    /// @dev What a market's module has promised to pay out, in its quote.
    function _moduleOwes(MarketModule module) internal view returns (uint256) {
        // `escrowTotal` is part of `holder`, so it is not added again.
        (uint256 holder, uint256 payout, uint256 rewardWaiting,, uint256 escrowWaiting, uint256 creatorOwed) = module.reserves();
        return holder + payout + rewardWaiting + escrowWaiting + creatorOwed;
    }

    function _moduleBalance(MarketModule module) internal view returns (uint256) {
        address quote = module.quote();
        return quote == address(0) ? address(module).balance : ERC20(quote).balanceOf(address(module));
    }

    /// @dev The module's balance covers everything it still owes.
    function _assertModuleCovers(address token) internal view {
        MarketModule module = _module(token);
        assertGe(_moduleBalance(module), _moduleOwes(module), "module owes more than it holds");
    }

    /// @dev Running total of creator fees the ledger has already paid on to a market's module, by token, as read from the
    ///      ledger's `ProjectFeePaid` events by `_creatorFeeRecorded`.
    mapping(address => uint256) private _paidOnToModule;

    /// @dev All creator fee the ledger has recorded for `token` so far: what still waits in the ledger plus what a fee job has
    ///      already sent to the module. A trade large enough carries the fee job itself (this depends on the payout minimum, which
    ///      comes from the live USD price on a fork), so the waiting amount alone can be zero right after the trade. Call it once
    ///      before the trades under test, so recording has started, and again after them; the difference is the fee they recorded.
    function _creatorFeeRecorded(address token) internal returns (uint256) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 paidTopic = keccak256("ProjectFeePaid(address,address,address,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(d.ledger) && logs[i].topics[0] == paidTopic
                    && address(uint160(uint256(logs[i].topics[1]))) == token
            ) {
                _paidOnToModule[token] += abi.decode(logs[i].data, (uint256));
            }
        }
        vm.recordLogs();
        return d.ledger.projectOwed(token) + _paidOnToModule[token];
    }

    /// @dev A pile of buys and sells so fees accumulate past every job threshold.
    function _trade(address token, uint256 rounds, uint256 size) internal {
        for (uint256 i; i < rounds; ++i) {
            address who = i % 2 == 0 ? alice : bob;
            uint256 out = _buy(token, who, size);
            _next();
            _sell(token, who, out / 3);
            _next();
        }
    }
}
