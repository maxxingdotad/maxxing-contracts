// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {AttackBase, Reenterer} from "./AttackBase.sol";

/// @dev Re-entry from the places where the protocol hands control to an outside account: native payouts, claims, refunds.
contract ReentrancyTest is AttackBase {
    /// @dev A market whose whole creator fee is paid to `wallet`.
    function _payoutMarket(string memory symbol, address wallet) internal returns (address token) {
        (address[] memory r, uint16[] memory s) = _one(wallet);
        token = _launch(creator, symbol, _cfg(200, _lanesTo(10_000, 0, r, s)));
        _pastLaunchLimits();
    }

    function _pumpAndPoke(address token) internal {
        _trade(token, 6, 0.5 ether);
        for (uint256 i; i < 4; ++i) {
            d.hook.poke(token);
            _next();
        }
    }

    function _buyCall(address token, address who) internal pure returns (bytes memory) {
        return abi.encodeCall(MaxxingRouter.buyExactInput, (token, 1 ether, 1, who, type(uint256).max, address(0)));
    }

    function test_nativeAutoPayoutGivesRecipientOnlyTheStipend() public {
        Reenterer wallet = new Reenterer();
        address token = _payoutMarket("RE1", address(wallet));
        MarketModule module = _module(token);
        wallet.arm(address(d.router), _buyCall(token, address(wallet)));
        _pumpAndPoke(token);
        // The receive function writes storage, which the 2,300 gas stipend cannot pay: nothing arrived, no code ran, the amount waits.
        assertEq(address(wallet).balance, 0, "stipend payout cannot succeed");
        assertEq(wallet.calls(), 0, "no code ran");
        assertGt(module.payoutOwed(address(wallet)), 0, "amount stays owed");
        _assertModuleCovers(token);
    }

    function test_claimReentryIntoClaimIsRefusedAndPaysOnce() public {
        Reenterer wallet = new Reenterer();
        address token = _payoutMarket("RE2", address(wallet));
        MarketModule module = _module(token);
        _pumpAndPoke(token);
        wallet.arm(address(module), abi.encodeCall(MarketModule.claimAll, (address(wallet))));
        (bool ok,) = wallet.callOut(address(module), 0, abi.encodeCall(MarketModule.claimAll, (address(wallet))));
        assertTrue(ok, "the first claim pays");
        uint256 paid = wallet.received();
        assertGt(paid, 0);
        assertEq(address(wallet).balance, paid, "paid once");
        assertFalse(wallet.lastCallOk(), "the nested claim was refused");
        assertEq(bytes4(wallet.lastReturn()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(module.payoutOwed(address(wallet)), 0);
        _assertModuleCovers(token);
    }

    function test_tradeInsideClaimCallbackDoesNotDoublePay() public {
        Reenterer wallet = new Reenterer();
        address token = _payoutMarket("RE3", address(wallet));
        MarketModule module = _module(token);
        _pumpAndPoke(token);
        vm.deal(address(wallet), 5 ether);
        wallet.setCallValue(1 ether);
        wallet.arm(address(d.router), _buyCall(token, address(wallet)));
        uint256 before = address(wallet).balance;
        (bool ok,) = wallet.callOut(address(module), 0, abi.encodeCall(MarketModule.claimAll, (address(wallet))));
        assertTrue(ok);
        // A buy from inside the payout callback is a normal trade: it succeeds, and its job meets the busy module and does nothing.
        assertTrue(wallet.lastCallOk(), "the buy ran");
        uint256 paid = wallet.received();
        assertGt(paid, 0);
        assertEq(address(wallet).balance, before + paid - 1 ether, "paid once, bought once");
        assertGt(_tokenBalance(token, address(wallet)), 0, "tokens arrived");
        assertEq(module.payoutOwed(address(wallet)), 0);
        _assertModuleCovers(token);
    }

    function test_refundReentryIsRefusedByTheRouterGuard() public {
        address token = _launchPlain("RE4");
        Reenterer buyer = new Reenterer();
        vm.deal(address(buyer), 10 ether);
        buyer.setCallValue(1 ether);
        buyer.arm(address(d.router), _buyCall(token, address(buyer)));
        bytes memory call =
            abi.encodeCall(MaxxingRouter.buyExactOutput, (token, 1_000_000 ether, 1 ether, address(buyer), type(uint256).max, address(0)));
        (bool ok, bytes memory ret) = buyer.callOut(address(d.router), 1 ether, call);
        assertTrue(ok, "the buy itself works");
        (uint256 spent, uint256 got) = abi.decode(ret, (uint256, uint256));
        assertEq(got, 1_000_000 ether);
        assertFalse(buyer.lastCallOk(), "the nested buy from the refund callback was refused");
        assertEq(bytes4(buyer.lastReturn()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(buyer.received(), 1 ether - spent, "refund is exactly what was not needed");
        assertEq(address(buyer).balance, 10 ether - spent);
        assertEq(address(d.router).balance, 0, "router keeps nothing");
    }

    function test_refundRecipientThatRefusesRevertsTheWholeBuy() public {
        address token = _launchPlain("RE5");
        Reenterer buyer = new Reenterer();
        vm.deal(address(buyer), 10 ether);
        buyer.setRefuse(true);
        bytes memory call =
            abi.encodeCall(MaxxingRouter.buyExactOutput, (token, 1_000_000 ether, 1 ether, address(buyer), type(uint256).max, address(0)));
        (bool ok, bytes memory ret) = buyer.callOut(address(d.router), 1 ether, call);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.NativeTransferFailed.selector);
        assertEq(_tokenBalance(token, address(buyer)), 0, "no tokens delivered");
        assertEq(address(buyer).balance, 10 ether, "nothing spent");
        assertEq(address(d.router).balance, 0);
    }

    function test_holderContractInRewardLaneGetsNoGasAndClaimsOnce() public {
        Reenterer holder = new Reenterer();
        address token = _launchLanes("RE6", 0, 10_000);
        MarketModule module = _module(token);
        // A large enough holding to be on the holder list, bought for the contract by alice.
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, address(holder), type(uint256).max, address(0));
        _next();
        holder.arm(address(module), abi.encodeCall(MarketModule.claimAll, (address(holder))));
        _pumpAndPoke(token);
        assertEq(holder.calls(), 0, "automatic reward payout runs no holder code");
        assertEq(address(holder).balance, 0, "the stipend payout could not land");
        (bool ok,) = holder.callOut(address(module), 0, abi.encodeCall(MarketModule.claimAll, (address(holder))));
        assertTrue(ok, "the failed automatic payout is claimable");
        assertFalse(holder.lastCallOk(), "nested claim refused");
        assertGt(holder.received(), 0);
        assertEq(address(holder).balance, holder.received(), "paid once");
        _assertModuleCovers(token);
    }

    function _tokenBalance(address token, address who) internal view returns (uint256) {
        return RewardBalance(token).balanceOf(who);
    }
}

interface RewardBalance {
    function balanceOf(address who) external view returns (uint256);
}
