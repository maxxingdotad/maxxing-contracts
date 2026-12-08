// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {FuzzBase} from "./FuzzBase.sol";

/// @dev Guards the invariant runs against being empty: with ordinary trading the payout and holder reward lanes really do run, so
///      the invariants on fee conservation and rewards see those paths.
contract JobsReachTest is FuzzBase {
    function test_payoutAndHolderLanesRunUnderOrdinaryTrading() public {
        address token = _launch(creator, "JOB", _cfg(300, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
        uint256 liquidityBefore = d.adapter.marketLiquidity(token).launch.liquidity;
        uint256 walletBefore = creatorWallet.balance;
        for (uint256 i; i < 40; ++i) {
            _buy(token, i % 2 == 0 ? alice : bob, START_CAP / 8);
            _next();
            if (i % 5 == 4) _sell(token, alice, ERC20(token).balanceOf(alice) / 4);
            _next();
        }
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY, "supply never changes");
        assertGt(creatorWallet.balance, walletBefore, "the payout lane paid the Creator Wallet");
        assertGt(RewardBase(token).accumulated(0, alice), 0, "no reward was shared with holders");
        assertEq(d.adapter.marketLiquidity(token).launch.liquidity, liquidityBefore, "the launch position stays whole");
    }
}
