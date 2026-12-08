// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// A quote token that calls its receiver on transfer gives a paid Creator Wallet control inside a router buy. There it can pay one
// unit of the quote into the pool manager on the router's account (`settleFor(router)`). The module's and the hook's "same number
// of open balances" checks cannot see that, because the router already has an open quote balance during a buy. The router
// therefore takes back its whole remaining credit after the swap, so the extra unit cannot leave the trade unsettled.

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MaxxingBase} from "../MaxxingBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {DebtHookQuote, IDebtTokenReceiver} from "../swap/DebtActors.sol";

/// @dev When armed and called back by the quote during a payment to it, credits one unit of the quote to `router` in the pool manager.
contract RouterCreditReceiver is IDebtTokenReceiver {
    IPoolManager public immutable manager;
    address public immutable quote;
    address public immutable router;
    bool public armed;

    constructor(IPoolManager manager_, address quote_, address router_) {
        manager = manager_;
        quote = quote_;
        router = router_;
    }

    function setArmed(bool value) external {
        armed = value;
    }

    function onTokenReceived(address, uint256) external {
        if (!armed) return;
        manager.sync(Currency.wrap(quote));
        ERC20(quote).transfer(address(manager), 1);
        manager.settleFor(router);
    }
}

contract RouterCreditTest is MaxxingBase {
    uint256 internal constant VOLUME = 100 ether;
    uint256 internal constant INCOME = 200 ether;

    DebtHookQuote internal hq;
    RouterCreditReceiver internal bad;
    address internal wallet1 = makeAddr("wallet 1");
    address internal token;
    MarketModule internal m;

    function setUp() public override {
        super.setUp();
        hq = new DebtHookQuote();
        bad = new RouterCreditReceiver(manager, address(hq), address(d.router));
        hq.setHooked(address(bad), true);
        hq.mint(alice, 1e30);
        address[] memory r = new address[](2);
        uint16[] memory s = new uint16[](2);
        (r[0], s[0]) = (address(bad), 5_000);
        (r[1], s[1]) = (wallet1, 5_000);
        bytes memory moduleConfig = abi.encode(MarketModule.Config(10_000, 0, bytes32(0), r, s));
        token = _launch(creator, "RCRED", _cfgFor(address(hq), 5_000 ether, 200, moduleConfig));
        _pastLaunchLimits();
        m = _module(token);
        _buy(token, alice, 5 ether);
        _next();
        hq.mint(address(m), INCOME);
        m.onProjectFeeReceived(address(hq), INCOME);
        vm.prank(alice);
        hq.approve(address(d.router), type(uint256).max);
    }

    function _tryBuys(uint256 n) internal returns (uint256 ok, uint256 reverted, bool lastReverted) {
        for (uint256 i; i < n; ++i) {
            vm.prank(alice);
            try d.router.buyExactInput(token, VOLUME, 1, alice, block.timestamp, address(0)) {
                ++ok;
                lastReverted = false;
            } catch {
                ++reverted;
                lastReverted = true;
            }
            _next();
        }
    }

    /// @dev Control: the same receiver, not armed. Every buy goes through and the receiver is paid.
    function test_everyBuyGoesThroughWhenTheReceiverJustAccepts() public {
        d.hook.wakeModule(token);
        (uint256 ok, uint256 reverted,) = _tryBuys(10);
        assertEq(reverted, 0, "no buy reverted");
        assertEq(ok, 10);
        assertGt(hq.balanceOf(address(bad)), 0, "the receiver was paid automatically");
    }

    /// @dev Armed: the receiver pays a unit onto the router's balance every time it is paid. No buy reverts, the receiver is still
    ///      paid, and the units it gave away end in the router.
    function test_aReceiverCreditingTheRouterCannotRevertRouterBuys() public {
        d.hook.wakeModule(token);
        bad.setArmed(true);
        uint256 routerBefore = hq.balanceOf(address(d.router));
        (uint256 ok, uint256 reverted,) = _tryBuys(10);
        assertEq(reverted, 0, "no router buy was reverted by the paid receiver");
        assertEq(ok, 10);
        assertGt(hq.balanceOf(address(bad)), 0, "the receiver was paid automatically");
        assertGt(hq.balanceOf(address(d.router)), routerBefore, "the unit it paid onto the router's balance went to the router");
    }
}
