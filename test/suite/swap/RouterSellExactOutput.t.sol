// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Vm} from "forge-std/Vm.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev `sellExactOutput` swaps first and then pulls only the tokens the swap used, straight from the seller to the pool manager. The
///      seller needs the balance and the allowance of the tokens actually sold, not of `maxTokensIn`; nothing is refunded because
///      nothing was taken; tokens locked behind takeover votes only have to stay behind.
contract RouterSellExactOutputTest is SwapBase {
    bytes32 internal constant TRANSFER = keccak256("Transfer(address,address,uint256)");

    function _sellOut(address token, address who, address to, uint256 quoteOut, uint256 maxTokens)
        internal
        returns (uint256 sold, uint256 received)
    {
        vm.prank(who);
        return d.router.sellExactOutput(token, quoteOut, maxTokens, to, vm.getBlockTimestamp());
    }

    function _buyFor(address token, address who, uint256 amount) internal returns (uint256 got) {
        uint256 value = _nativeFor(token, amount);
        vm.prank(who);
        (, got) = d.router.buyExactInput{value: value}(token, amount, 1, who, vm.getBlockTimestamp(), address(0));
    }

    function _tokenTransfers(Vm.Log[] memory logs, address token)
        internal
        pure
        returns (uint256 n, address from, address to, uint256 value)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != token || logs[i].topics[0] != TRANSFER) {
                continue;
            }
            ++n;
            from = address(uint160(uint256(logs[i].topics[1])));
            to = address(uint160(uint256(logs[i].topics[2])));
            value = abi.decode(logs[i].data, (uint256));
        }
    }

    /// @dev The tokens a sell for `quoteOut` uses, found by selling in a state that is then undone.
    function _referenceSpend(address token, address who, uint256 quoteOut, uint256 maxTokens) internal returns (uint256 spent) {
        uint256 snap = vm.snapshotState();
        (spent,) = _sellOut(token, who, who, quoteOut, maxTokens);
        vm.revertToState(snap);
    }

    // ---------------------------------------------------------------- only the spent tokens are needed

    function _exactAllowanceAndBalance(QuoteKind kind) internal {
        address token = _marketOf(kind, 200, "XOUT");
        (uint256 bps, uint256 protocolBps) = _bps(token);
        address quote = _quoteOf(token);
        uint256 got = _buyFor(token, alice, _unitOf(kind) * 30);
        _next();
        uint256 quoteOut = _unitOf(kind) * 4;
        uint256 spent = _referenceSpend(token, alice, quoteOut, got);
        assertGt(spent, 0);
        assertLt(spent, got);

        // Alice keeps exactly the tokens the sale needs, and approves exactly that.
        vm.startPrank(alice);
        ERC20(token).transfer(bob, got - spent);
        ERC20(token).approve(address(d.router), spent);
        vm.stopPrank();
        assertEq(ERC20(token).balanceOf(alice), spent);

        uint256 carolBefore = _quoteBalance(quote, carol);
        vm.recordLogs();
        (uint256 sold, uint256 received) = _sellOut(token, alice, carol, quoteOut, got * 10);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        TradeEvent memory e = _lastTradeEvent(logs);

        assertEq(sold, spent, "the same tokens as in the reference sale");
        assertEq(received, quoteOut);
        assertEq(_quoteBalance(quote, carol) - carolBefore, quoteOut, "exactly the asked quote reached the recipient");
        assertEq(ERC20(token).balanceOf(alice), 0, "the seller's balance fell by exactly what was sold");
        assertEq(ERC20(token).allowance(alice, address(d.router)), 0, "the allowance was used up to the unit");
        assertEq(ERC20(token).balanceOf(address(d.router)), 0, "the router held nothing");

        (uint256 transfers, address from, address to, uint256 value) = _tokenTransfers(logs, token);
        assertEq(transfers, 1, "one token transfer: no pull of the maximum, no refund");
        assertEq(from, alice);
        assertEq(to, address(manager));
        assertEq(value, spent);

        uint256 fee = _feeOnTop(quoteOut, bps);
        assertEq(e.platformFee + e.projectFee, fee, "fee is ceil(N*1e4/(1e4-bps)) - N");
        assertEq(e.platformFee, _platformPart(fee, protocolBps, bps));
        assertEq(e.quote, quoteOut + fee);
        assertEq(e.tokens, spent);
    }

    function test_sellExactOutputNeedsOnlyTheSpentTokensNative() public {
        _exactAllowanceAndBalance(QuoteKind.Native);
    }

    function test_sellExactOutputNeedsOnlyTheSpentTokens18Decimals() public {
        _exactAllowanceAndBalance(QuoteKind.Dec18);
    }

    function test_sellExactOutputNeedsOnlyTheSpentTokens6Decimals() public {
        _exactAllowanceAndBalance(QuoteKind.Dec6);
    }

    function test_oneUnitLessAllowanceOrBalanceThanSpentFails() public {
        address token = _marketOf(QuoteKind.Native, 200, "XOUT2");
        uint256 got = _buyFor(token, alice, _unitOf(QuoteKind.Native) * 30);
        _next();
        uint256 quoteOut = _unitOf(QuoteKind.Native) * 4;
        uint256 spent = _referenceSpend(token, alice, quoteOut, got);

        vm.prank(alice);
        ERC20(token).approve(address(d.router), spent - 1);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(d.router), spent - 1, spent));
        _sellOut(token, alice, alice, quoteOut, got);
        assertEq(ERC20(token).balanceOf(alice), got, "nothing moved");

        vm.startPrank(alice);
        ERC20(token).approve(address(d.router), type(uint256).max);
        ERC20(token).transfer(bob, got - (spent - 1));
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, spent - 1, spent));
        _sellOut(token, alice, alice, quoteOut, got);
    }

    function test_theUnsoldTokensNeverLeaveTheSellersWallet() public {
        address token = _marketOf(QuoteKind.Native, 200, "XOUT3");
        uint256 got = _buyFor(token, alice, _unitOf(QuoteKind.Native) * 30);
        _next();
        vm.recordLogs();
        (uint256 sold,) = _sellOut(token, alice, alice, _unitOf(QuoteKind.Native) * 4, got);
        (uint256 transfers,, address to, uint256 value) = _tokenTransfers(vm.getRecordedLogs(), token);
        assertEq(transfers, 1, "no pull of the maximum and no refund of the rest");
        assertEq(to, address(manager));
        assertEq(value, sold);
        assertEq(ERC20(token).balanceOf(alice), got - sold);
    }

    function test_theFeeIsUnchangedToTheWeiAcrossSizes() public {
        address token = _marketOf(QuoteKind.Native, 300, "XOUT4");
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 got = _buyFor(token, alice, _unitOf(QuoteKind.Native) * 200);
        uint256 unit = _unitOf(QuoteKind.Native);
        uint256[5] memory sizes = [uint256(1_000), unit / 100, unit / 3, unit, unit * 7];
        for (uint256 i; i < sizes.length; ++i) {
            _next();
            vm.recordLogs();
            (uint256 sold, uint256 received) = _sellOut(token, alice, alice, sizes[i], got);
            TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
            uint256 fee = _feeOnTop(sizes[i], bps);
            assertEq(received, sizes[i], "exactly the asked quote");
            assertEq(e.platformFee + e.projectFee, fee, "total fee");
            assertEq(e.platformFee, _platformPart(fee, protocolBps, bps), "platform part rounds down");
            assertEq(e.projectFee, fee - e.platformFee, "the creator part is the rest");
            assertEq(e.tokens, sold);
        }
    }

    // ---------------------------------------------------------------- tokens locked behind votes

    function _lock(address token, address who, uint256 amount) internal {
        // A takeover vote locks tokens through exactly this call.
        vm.prank(address(d.takeover));
        RewardBase(token).lock(who, amount);
    }

    function _lockedSale(QuoteKind kind) internal {
        address token = _marketOf(kind, 200, "XLOCK");
        address quote = _quoteOf(token);
        uint256 got = _buyFor(token, alice, _unitOf(kind) * 30);
        _next();
        uint256 quoteOut = _unitOf(kind) * 4;
        uint256 spent = _referenceSpend(token, alice, quoteOut, got);
        uint256 locked = got - spent;
        _lock(token, alice, locked + 1);

        // One unit too much is locked: the tokens that would stay do not cover it.
        vm.expectRevert(RewardBase.TokensLocked.selector);
        _sellOut(token, alice, alice, quoteOut, got);
        assertEq(ERC20(token).balanceOf(alice), got);

        // Exactly the free balance is sold: allowed, though `maxTokensIn` is the whole balance.
        vm.prank(address(d.takeover));
        RewardBase(token).unlock(alice, 1);
        uint256 quoteBefore = _quoteBalance(quote, alice);
        (uint256 sold, uint256 received) = _sellOut(token, alice, alice, quoteOut, got);
        assertEq(sold, spent);
        assertEq(received, quoteOut);
        assertEq(ERC20(token).balanceOf(alice), locked, "the locked tokens are all that is left");
        assertEq(RewardBase(token).lockedOf(alice), locked);
        assertGt(_quoteBalance(quote, alice), quoteBefore - 1, "the quote arrived");
    }

    function test_aSellerWithLockedTokensCanSellWhatIsLeftOverTheLockNative() public {
        _lockedSale(QuoteKind.Native);
    }

    function test_aSellerWithLockedTokensCanSellWhatIsLeftOverTheLock18Decimals() public {
        _lockedSale(QuoteKind.Dec18);
    }

    function test_aSellerWithLockedTokensCanSellWhatIsLeftOverTheLock6Decimals() public {
        _lockedSale(QuoteKind.Dec6);
    }

    function test_aSellerWhoLockedEverythingCannotSellAnything() public {
        address token = _marketOf(QuoteKind.Native, 200, "XLOCK2");
        uint256 got = _buyFor(token, alice, _unitOf(QuoteKind.Native) * 30);
        _next();
        _lock(token, alice, got);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        _sellOut(token, alice, alice, _unitOf(QuoteKind.Native), got);
    }
}
