// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev Holder rewards are paid in the quote, never in the coin: a claim moves quote to the holder and leaves every coin balance as it was.
contract TokenQuoteRewardsTest is MaxxingBase {
    function _churn(address token, uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            _buy(token, carol, 1 ether);
            _next();
            _sell(token, carol, MarketToken(token).balanceOf(carol) / 3);
            _next();
        }
        for (uint256 i; i < 6; ++i) {
            if (!d.hook.poke(token)) break;
            _next();
        }
    }

    function test_aHolderClaimPaysQuoteAndLeavesEveryCoinBalanceUnchanged() public {
        MarketToken token = MarketToken(_launchLanes("QRW", 0, 10_000));
        MarketModule module = _module(address(token));
        _buy(address(token), alice, 1 ether);
        _next();
        uint256 aliceCoins = token.balanceOf(alice);
        uint256 moduleCoins = token.balanceOf(address(module));
        uint256 quoteBefore = alice.balance;
        _churn(address(token), 4);

        // Part of the reward may already have been paid automatically; a claim pays what is left, or says there is nothing.
        uint256 owed = token.withdrawable(0, alice);
        vm.prank(alice);
        try module.claimAll(alice) returns (uint256 paid) {
            assertEq(paid, owed, "the claim pays what the token says is withdrawable");
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), MarketModule.NothingToClaim.selector);
            assertEq(owed, 0);
        }

        assertGt(token.accumulated(0, alice), 0, "alice earned");
        assertEq(token.withdrawable(0, alice), 0, "nothing is left to claim");
        assertEq(alice.balance - quoteBefore, token.accumulated(0, alice), "everything alice earned arrived in the quote");
        assertEq(token.balanceOf(alice), aliceCoins, "alice's coin balance did not change");
        assertEq(token.balanceOf(address(module)), moduleCoins, "the module's coin balance did not change");
    }

    function test_distributionsOnlyEverRaiseWhatIsOwedInQuoteNotTheCoinSupply() public {
        MarketToken token = MarketToken(_launchLanes("QSP", 0, 10_000));
        _buy(address(token), alice, 1 ether);
        _next();
        uint256 supply = token.totalSupply();
        _churn(address(token), 3);
        assertEq(token.totalSupply(), supply, "sharing fees with holders never changes the coin supply");
        assertGt(token.accumulated(0, alice), 0, "holders did earn");
    }
}
