// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {OmniBridge} from "./OmniBridge.sol";

/// @dev The omnichain coin has holder rewards on from launch on every chain, and the one-way switch cannot be used again there.
contract OmniRewardsSwitchTest is OmniBridge {
    function test_rewardsAreOnOnEveryChainAndTheSwitchIsClosed() public {
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            PvEToken t = PvEToken(coin);
            assertTrue(t.rewardsOn(), "rewards are on from launch");
            assertEq(t.streams(), 1, "one holder stream");
            address module = deps[i].marketCore.market(coin).module;
            vm.prank(module);
            vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
            t.activateRewards();
            vm.prank(alice);
            vm.expectRevert(RewardBase.NotModule.selector);
            t.activateRewards();
        }
    }

    /// @dev On the real chains the coin is a small clone of one shared implementation; the implementation and the deployer must fit.
    function test_theDeployedOmnichainCodeFitsTheSizeLimitOnEveryChain() public {
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            assertLe(address(deps[i].pveTokens).code.length, 24_576, "deployer");
            assertLe(deps[i].pveTokens.implementation().code.length, 24_576, "PvEToken implementation");
            assertGt(coin.code.length, 0);
        }
    }
}
