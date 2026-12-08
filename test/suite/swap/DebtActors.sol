// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";

/// @dev Called by `DebtHookQuote` after it moves tokens to an account it is set to call.
interface IDebtTokenReceiver {
    function onTokenReceived(address from, uint256 amount) external;
}

/// @dev A quote token whose transfers call the receiver afterwards, like a token with a receive hook. Only accounts marked with
///      `setHooked` are called; a failing callback does not fail the transfer.
contract DebtHookQuote is ERC20 {
    mapping(address account => bool) public hooked;

    constructor() ERC20("HOOK", "HOOK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHooked(address account, bool on) external {
        hooked[account] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (hooked[to]) {
            try IDebtTokenReceiver(to).onTokenReceived(from, value) {} catch {}
        }
    }
}

/// @dev A receiver of `DebtHookQuote` that, when armed and called back during a transfer to it, opens a debt in the pool manager (a
///      `take` of one unit) that it never settles. Inside a trade, that debt would revert the whole trade when the pool manager locks
///      again. Disarmed, it only counts the callback.
contract DebtReceiver is IDebtTokenReceiver {
    IPoolManager public immutable manager;
    address public immutable quote;
    /// @dev Whether the next callback opens a debt. Cleared by the callback itself before it takes, so its own `take` (a transfer to
    ///      this contract too) does not call back again.
    bool public armed;
    /// @dev Callbacks that ran to the end.
    uint256 public received;
    /// @dev Debts opened and kept.
    uint256 public debts;

    constructor(IPoolManager manager_, address quote_) {
        manager = manager_;
        quote = quote_;
    }

    function setArmed(bool value) external {
        armed = value;
    }

    function onTokenReceived(address, uint256) external {
        received += 1;
        if (!armed) return;
        armed = false;
        manager.take(Currency.wrap(quote), address(this), 1);
        debts += 1;
    }

    function claimQuotes(FeeLedger ledger, address[] calldata quotes, address to) external returns (uint256[] memory) {
        return ledger.claimQuotes(quotes, to);
    }
}

/// @dev A stand-in market module whose automatic work opens a debt in the pool manager (a `take` of one unit of the native coin)
///      that it never settles, as a payment to a hostile receiver could. It always reports work waiting. Used to test the hook's own
///      job-level check, which the real module's per-payment check makes unreachable through a real market.
contract DebtOpeningModule {
    IPoolManager public immutable manager;
    uint256 public workCalls;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function hasReadyWork() external pure returns (bool) {
        return true;
    }

    function work() external returns (bool) {
        workCalls += 1;
        manager.take(Currency.wrap(address(0)), address(this), 1);
        return true;
    }

    receive() external payable {}
}
