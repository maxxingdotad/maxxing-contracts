// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IMarketHook} from "../../../src/hooks/IMarketHook.sol";

/// @dev What a router reports during a trade.
interface IRouterReport {
    function msgSender() external view returns (address);
    function holder() external view returns (address);
}

/// @dev A custom market hook that accepts every trade and records what it was shown, including the wallets the router reports
///      while the trade runs.
contract RecordingMarketHook is IMarketHook {
    uint256 public calls;
    address public lastCaller;
    address public lastRouter;
    address public lastToken;
    bool public lastIsBuy;
    uint256 public lastAmountIn;
    address public lastTrader;
    address public lastHolder;

    function beforeTrade(address router, address token, bool isBuy, uint256 amountIn, bytes calldata) external {
        ++calls;
        lastCaller = msg.sender;
        lastRouter = router;
        lastToken = token;
        lastIsBuy = isBuy;
        lastAmountIn = amountIn;
        try IRouterReport(router).msgSender() returns (address who) {
            lastTrader = who;
        } catch {
            lastTrader = address(0xdead);
        }
        try IRouterReport(router).holder() returns (address who) {
            lastHolder = who;
        } catch {
            lastHolder = address(0xdead);
        }
    }
}
