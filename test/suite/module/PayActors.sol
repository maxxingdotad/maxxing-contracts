// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";

/// @dev Called by `HookQuote` after it moves tokens to an account it is set to call.
interface ITokenReceiver {
    function onTokenReceived(address from, uint256 amount) external;
}

/// @dev A quote token whose transfers call the receiver afterwards, like a token with a receive hook. Only accounts marked with
///      `setHooked` are called; a failing callback does not fail the transfer.
contract HookQuote is ERC20 {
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
            try ITokenReceiver(to).onTokenReceived(from, value) {} catch {}
        }
    }
}

/// @dev A quote token whose `transfer` can be switched to answer false without moving anything, like a token that refuses a payment.
contract FalseQuote is ERC20 {
    bool public refusing;

    constructor() ERC20("FALSE", "FALSE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setRefusing(bool on) external {
        refusing = on;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (refusing) return false;
        return super.transfer(to, value);
    }
}

/// @dev A receiver of `HookQuote` that, when armed and called back during a transfer to it, opens a debt in the pool manager (a `take` of
///      one unit of the quote) that it never settles. Inside a trade, that debt would revert the whole trade when the pool manager
///      locks again. Disarmed, it only counts the callback. It can also claim for itself.
contract DebtWallet is ITokenReceiver {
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

    function claim(MarketModule m, address to) external returns (uint256) {
        return m.claimAll(to);
    }
}

/// @dev A recipient that, when it is paid in `HookQuote`, tries every way back into the module it can think of, once. It records
///      which calls succeeded (one bit each) and the first four bytes of each failure, so the test can tell a refusal by the
///      reentrancy guard from any other failure. It can also be the market's creator and manager.
contract ReenteringWallet is ITokenReceiver {
    MarketModule public module;
    address public token;
    address public quote;
    address public attackerWallet;
    bool public armed;
    /// @dev Set once the callback has run to the end.
    bool public ran;
    /// @dev Bit i is set when attempt i succeeded.
    uint256 public succeeded;
    /// @dev Attempt i failed with the selector stored in bytes 4*i to 4*i+3, counted from the most significant byte.
    bytes32 public failures;

    function configure(MarketModule module_, address token_, address quote_, address attackerWallet_) external {
        (module, token, quote, attackerWallet) = (module_, token_, quote_, attackerWallet_);
    }

    function arm() external {
        armed = true;
        ran = false;
        succeeded = 0;
        failures = bytes32(0);
    }

    function claimTo(MarketModule m, address to) external returns (uint256) {
        return m.claimAll(to);
    }

    function onTokenReceived(address, uint256) external {
        if (!armed) return;
        armed = false;
        address[] memory r = new address[](1);
        uint16[] memory s = new uint16[](1);
        (r[0], s[0]) = (attackerWallet, 10_000);
        bytes[7] memory calls_ = [
            abi.encodeCall(MarketModule.claimAll, (address(this))),
            abi.encodeCall(MarketModule.claimAsset, (quote, address(this))),
            abi.encodeCall(MarketModule.payCreator, ()),
            abi.encodeCall(MarketModule.setRecipients, (r, s)),
            abi.encodeCall(MarketModule.giveCreatorShareToHolders, ()),
            abi.encodeCall(MarketModule.onProjectFeeReceived, (quote, 1)),
            abi.encodeCall(MarketModule.work, ())
        ];
        uint256 ok;
        bytes32 errs;
        for (uint256 i; i < 7; ++i) {
            (bool success, bytes memory ret) = address(module).call{gas: 30_000}(calls_[i]);
            if (success) {
                ok |= 1 << i;
            } else if (ret.length >= 4) {
                errs |= bytes32(bytes4(ret)) >> (32 * i);
            }
        }
        succeeded = ok;
        failures = errs;
        ran = true;
    }

    function failureOf(uint256 i) external view returns (bytes4) {
        return bytes4(failures << (32 * i));
    }
}

/// @dev A recipient of the native coin that can be switched between refusing and accepting it, and can claim for itself.
contract ToggleWallet {
    bool public accepting;

    function setAccepting(bool value) external {
        accepting = value;
    }

    function claim(MarketModule m, address to) external returns (uint256) {
        return m.claimAll(to);
    }

    function claimCreator(MarketModule m, uint64 validUntil, bytes calldata signature) external {
        m.claimCreator(validUntil, signature);
    }

    receive() external payable {
        require(accepting, "closed");
    }
}
