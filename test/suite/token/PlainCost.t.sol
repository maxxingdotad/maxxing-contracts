// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {TokenBase} from "./TokenBase.sol";
import {QuoteToken} from "../MaxxingBase.sol";

/// @dev A token with no features costs what a plain ERC-20 costs and keeps nothing extra in storage.
contract TokenPlainCostTest is TokenBase {
    /// @dev A transfer to a new holder on a plain OpenZeppelin ERC-20 costs about 25,300 gas here, measured in the same transaction
    ///      as the deploy (so the token's code is warm). The clone's proxy hop and one code read measured about 1,200 more.
    uint256 internal constant PROXY_MARGIN = 3_000;
    /// @dev Absolute ceiling of a transfer to a new holder on a token without features.
    uint256 internal constant TRANSFER_CEILING = 35_000;

    function _transferCost(address tokenAddress, address from, address to) private returns (uint256 used) {
        vm.prank(from);
        uint256 before = gasleft();
        MarketToken(tokenAddress).transfer(to, 1 ether);
        used = before - gasleft();
    }

    function test_aTransferWithoutFeaturesCostsAboutAPlainErc20() public {
        MarketToken token = _deploy(0, alice);
        QuoteToken plain = new QuoteToken("PLAIN", 18);
        plain.mint(alice, TOTAL_SUPPLY);
        uint256 plainCost = _transferCost(address(plain), alice, bob);
        uint256 tokenCost = _transferCost(address(token), alice, bob);
        emit log_named_uint("plain ERC-20 transfer gas", plainCost);
        emit log_named_uint("feature-less token transfer gas", tokenCost);
        assertLe(tokenCost, plainCost + PROXY_MARGIN, "no feature work on a plain transfer");
        assertLe(tokenCost, TRANSFER_CEILING);
    }

    function test_aTransferWithoutFeaturesWritesOnlyTheTwoBalances() public {
        MarketToken token = _deploy(0, alice);
        vm.record();
        vm.prank(alice);
        token.transfer(bob, 5 ether);
        (, bytes32[] memory writes) = vm.accesses(address(token));
        assertEq(writes.length, 2, "the sender's and the receiver's balance, nothing else");
    }

    function test_aTransferWithoutFeaturesReadsNoModuleSlot() public {
        MarketToken token = _market(0);
        vm.record();
        vm.prank(alice);
        token.transfer(bob, 0);
        (bytes32[] memory reads,) = vm.accesses(address(token));
        // Only the two balance slots are touched (each written slot also shows as read): no feature storage is read.
        assertEq(_distinct(reads), 2);
    }

    function _distinct(bytes32[] memory slots) private pure returns (uint256 count) {
        for (uint256 i; i < slots.length; ++i) {
            bool seen;
            for (uint256 j; j < i; ++j) {
                if (slots[j] == slots[i]) seen = true;
            }
            if (!seen) ++count;
        }
    }

    function test_burnAndTransferFromWithoutFeaturesAlsoWriteLittle() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(alice);
        token.approve(bob, 10 ether);
        vm.record();
        vm.prank(bob);
        token.transferFrom(alice, carol, 3 ether);
        (, bytes32[] memory writes) = vm.accesses(address(token));
        assertEq(writes.length, 3, "two balances and the allowance");
        vm.record();
        vm.prank(alice);
        token.burn(1 ether);
        (, writes) = vm.accesses(address(token));
        assertEq(writes.length, 2, "the balance and the supply");
    }

    function test_aRewardsTransferCostsMoreButStaysBounded() public {
        MarketToken token = _market(REWARDS);
        _give(token, alice, 5 * MIN_INDEX);
        _later();
        uint256 cost = _transferCost(address(token), alice, bob);
        emit log_named_uint("rewards token transfer gas", cost);
        assertLe(cost, 120_000, "a transfer that updates corrections and lists a new holder");
    }
}
