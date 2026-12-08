// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev The router has no per-wallet size limit and no gift guard: one wallet may take more than 2% of the supply in a single
///      trade, and a buy may name any recipient without that recipient authorizing anything.
contract RouterNoWalletCapTest is SwapBase {
    uint256 internal constant TWO_PERCENT = TOTAL_SUPPLY * 2 / 100;

    // ---------------------------------------------------------------- no wallet cap

    function test_aWalletBuysMoreThanTwoPercentOfTheSupplyInOneTradeOnEveryQuoteKind() public {
        for (uint256 k; k < 3; ++k) {
            QuoteKind kind = QuoteKind(k);
            address token = _marketOf(kind, 200, string.concat("CAP", vm.toString(k)));
            // A quarter of the start cap buys about a tenth of the supply on the curve.
            uint256 amount = _startCapOf(kind) / 4;
            uint256 value = _nativeFor(token, amount);
            vm.prank(alice);
            (uint256 spent, uint256 got) = d.router.buyExactInput{value: value}(token, amount, 1, alice, vm.getBlockTimestamp(), address(0));
            assertEq(spent, amount);
            assertGt(got, TWO_PERCENT, "more than 2% of the supply in one trade");
            assertEq(ERC20(token).balanceOf(alice), got);
        }
    }

    function test_aWalletThatAlreadyHoldsMoreThanTwoPercentKeepsBuying() public {
        address token = _marketOf(QuoteKind.Native, 0, "CAPMORE");
        uint256 amount = _startCapOf(QuoteKind.Native) / 4;
        vm.prank(alice);
        (, uint256 first) = d.router.buyExactInput{value: amount}(token, amount, 1, alice, vm.getBlockTimestamp(), address(0));
        _next();
        vm.prank(alice);
        (, uint256 second) = d.router.buyExactInput{value: amount}(token, amount, 1, alice, vm.getBlockTimestamp(), address(0));
        assertGt(first, TWO_PERCENT);
        assertGt(second, 0);
        assertEq(ERC20(token).balanceOf(alice), first + second);
    }

    function test_anExactOutputBuyOfMoreThanTwoPercentWorks() public {
        address token = _marketOf(QuoteKind.Dec6, 100, "CAPEXACT");
        uint256 want = TOTAL_SUPPLY * 3 / 100;
        uint256 maxIn = _startCapOf(QuoteKind.Dec6) / 2;
        vm.prank(alice);
        (uint256 spent, uint256 got) = d.router.buyExactOutput(token, want, maxIn, alice, vm.getBlockTimestamp(), address(0));
        assertEq(got, want);
        assertLe(spent, maxIn);
        assertEq(ERC20(token).balanceOf(alice), want);
    }

    function test_theBiggestHolderCanSellItsWholeBalanceAfterBuyingMoreThanTwoPercent() public {
        address token = _marketOf(QuoteKind.Native, 0, "CAPSELL");
        uint256 amount = _startCapOf(QuoteKind.Native) / 4;
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: amount}(token, amount, 1, alice, vm.getBlockTimestamp(), address(0));
        _next();
        vm.prank(alice);
        (uint256 sold, uint256 out) = d.router.sellExactInput(token, got, 1, alice, vm.getBlockTimestamp());
        assertEq(sold, got);
        assertGt(out, 0);
        assertEq(ERC20(token).balanceOf(alice), 0);
    }

    // ---------------------------------------------------------------- no gift guard

    function test_aBuyForAnotherRecipientWorksWithNoAuthorizationFromTheRecipient() public {
        address token = _marketOf(QuoteKind.Native, 0, "GIFT");
        uint256 amount = _unitOf(QuoteKind.Native) * 5;
        assertEq(ERC20(token).balanceOf(carol), 0);
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: amount}(token, amount, 1, carol, vm.getBlockTimestamp(), address(0));
        assertGt(got, 0);
        assertEq(ERC20(token).balanceOf(carol), got, "the recipient got the tokens");
        assertEq(ERC20(token).balanceOf(alice), 0, "the payer got none");
    }

    function test_aBuyForARecipientThatIsAFreshAddressOrAContractWorks() public {
        address token = _marketOf(QuoteKind.Dec18, 100, "GIFT2");
        uint256 amount = _unitOf(QuoteKind.Dec18) * 5;
        address fresh = makeAddr("never seen before");
        address[2] memory recipients = [fresh, address(this)];
        for (uint256 i; i < recipients.length; ++i) {
            vm.prank(alice);
            (, uint256 got) = d.router.buyExactInput(token, amount, 1, recipients[i], vm.getBlockTimestamp(), address(0));
            assertGt(got, 0);
            assertGe(ERC20(token).balanceOf(recipients[i]), got);
            _next();
        }
    }

    function test_anExactOutputBuyForAnotherRecipientWorksToo() public {
        address token = _marketOf(QuoteKind.Native, 200, "GIFT3");
        uint256 unit = _unitOf(QuoteKind.Native);
        vm.prank(alice);
        (, uint256 got) =
            d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, bob, vm.getBlockTimestamp(), address(0));
        assertEq(got, 1_000_000 ether);
        assertEq(ERC20(token).balanceOf(bob), 1_000_000 ether);
    }
}
