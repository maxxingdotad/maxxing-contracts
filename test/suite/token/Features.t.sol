// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {RewardBase, TokenFeatures} from "../../../src/tokens/RewardBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {TokenBase} from "./TokenBase.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev The feature bits of a token made straight from the deployer.
contract TokenFeatureBitsTest is TokenBase {
    function test_bitValues() public pure {
        assertEq(TokenFeatures.REWARDS, 1);
        assertEq(TokenFeatures.VOTES, 2);
        assertEq(TokenFeatures.ESCROW_STREAM, 4);
        assertEq(TokenFeatures.ALL, 7);
    }

    function test_everyValidCombinationReadsBack() public {
        uint8[6] memory valid = [0, 1, 2, 3, 5, 7];
        for (uint256 i; i < valid.length; ++i) {
            MarketToken token = _deployNamed("T", "T", "", valid[i], alice, bytes32(0));
            assertEq(token.features(), valid[i]);
            assertEq(token.rewardsOn(), valid[i] & REWARDS != 0);
            assertEq(token.takeover(), valid[i] & VOTES != 0 ? tTakeover : address(0));
            uint8 expectedStreams = valid[i] & REWARDS == 0 ? 0 : (valid[i] & ESCROW != 0 ? 2 : 1);
            assertEq(token.streams(), expectedStreams);
        }
    }

    function test_theEscrowStreamNeedsRewards() public {
        uint8[2] memory invalid = [ESCROW, ESCROW | VOTES];
        for (uint256 i; i < invalid.length; ++i) {
            vm.expectRevert(RewardBase.InvalidValue.selector);
            tokens.deployToken("T", "T", alice, TOTAL_SUPPLY, abi.encode(invalid[i], "", bytes32(0)));
        }
    }

    function test_unknownBitsAreRefused() public {
        for (uint256 set = 8; set <= 255; ++set) {
            vm.expectRevert(RewardBase.InvalidValue.selector);
            tokens.deployToken("T", "T", alice, TOTAL_SUPPLY, abi.encode(uint8(set), "", bytes32(0)));
        }
    }

    function test_featuresStayWhateverTheModuleDoes() public {
        MarketToken token = _market(VOTES);
        vm.prank(tModule);
        token.activateRewards();
        assertEq(token.features(), VOTES, "the launch feature set never changes");
        assertTrue(token.rewardsOn());
    }

    function test_featureConstantsOfTheTokenMatchTheLibrary() public {
        MarketToken token = _deploy(0, alice);
        assertEq(token.FEATURE_REWARDS(), TokenFeatures.REWARDS);
        assertEq(token.FEATURE_VOTES(), TokenFeatures.VOTES);
        assertEq(token.FEATURE_ESCROW_STREAM(), TokenFeatures.ESCROW_STREAM);
        assertEq(token.MAX_CONTRACT_URI_BYTES(), 512);
        assertEq(token.MIN_INDEX_BALANCE(), 10_000e18);
        assertEq(token.MIN_ELIGIBLE_SUPPLY(), 1e18);
    }

    function test_takeoverIsReportedOnlyWithTheVotesBit() public {
        assertEq(_deploy(REWARDS, alice).takeover(), address(0));
        assertEq(_deploy(VOTES, alice).takeover(), tTakeover);
        assertEq(_deploy(REWARDS | VOTES, alice).takeover(), tTakeover);
    }
}

/// @dev Which feature set a real launch produces, and what the token and the market record afterwards.
contract TokenLaunchFeaturesTest is MaxxingBase {
    function _social(uint16 payout, uint16 reward) private pure returns (bytes memory) {
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        return abi.encode(MarketModule.Config(payout, reward, keccak256("handle"), none, noShares));
    }

    function _featuresOf(address token) private view returns (uint8) {
        return MarketToken(token).features();
    }

    function test_noCreatorFeeGivesNoFeaturesAndNoModule() public {
        address token = _launchPlain("NOFEE");
        assertEq(_featuresOf(token), 0);
        assertFalse(MarketToken(token).rewardsOn());
        assertEq(MarketToken(token).streams(), 0);
        assertEq(MarketToken(token).takeover(), address(0));
        assertEq(d.marketCore.market(token).module, address(0));
        assertEq(MarketToken(token).module(), address(0));
    }

    function test_creatorWalletsOnlyGiveTheVotesBitOnly() public {
        address token = _launchLanes("WALLET", 10_000, 0);
        assertEq(_featuresOf(token), TokenFeatures.VOTES);
        assertEq(_featuresOf(token), 2);
        assertEq(MarketToken(token).module(), d.marketCore.market(token).module);
        assertFalse(MarketToken(token).rewardsOn());
        assertEq(MarketToken(token).streams(), 0);
        assertEq(MarketToken(token).takeover(), address(d.takeover));
    }

    function test_holdersOnlyGiveTheRewardsBitOnly() public {
        address token = _launchLanes("REWARD", 0, 10_000);
        assertEq(_featuresOf(token), TokenFeatures.REWARDS);
        assertEq(_featuresOf(token), 1);
        assertTrue(MarketToken(token).rewardsOn());
        assertEq(MarketToken(token).takeover(), address(0));
        assertEq(MarketToken(token).streams(), 1);
        assertEq(MarketToken(token).module(), d.marketCore.market(token).module);
    }

    function test_halfWalletsHalfHoldersGiveRewardsAndVotes() public {
        address token = _launchLanes("BOTH", 5_000, 5_000);
        assertEq(_featuresOf(token), TokenFeatures.REWARDS | TokenFeatures.VOTES);
        assertEq(_featuresOf(token), 3);
        assertTrue(MarketToken(token).rewardsOn());
        assertEq(MarketToken(token).streams(), 1);
        assertEq(MarketToken(token).takeover(), address(d.takeover));
    }

    function test_everyMixOfTheTwoLanesFollowsTheModuleConfig() public {
        uint16[4] memory payouts = [uint16(1), 2_500, 7_500, 9_999];
        for (uint256 i; i < payouts.length; ++i) {
            address token = _launchLanes(string.concat("MIX", vm.toString(i)), payouts[i], 10_000 - payouts[i]);
            assertEq(_featuresOf(token), TokenFeatures.REWARDS | TokenFeatures.VOTES);
        }
    }

    function test_theSwitchToHoldersTurnsRewardsOnOnceForAWalletsOnlyMarket() public {
        address token = _launchLanes("SWITCH", 10_000, 0);
        MarketToken market = MarketToken(token);
        MarketModule module = _module(token);
        assertEq(module.manager(), creator);
        assertFalse(market.rewardsOn());
        assertEq(market.streams(), 0);
        _skip(1 days + 1);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertTrue(market.rewardsOn(), "rewards are on after the switch");
        assertEq(market.streams(), 1);
        assertEq(market.features(), TokenFeatures.VOTES, "the launch feature bits never change");
        assertEq(module.manager(), address(0), "the switch clears the manager");
        // It cannot be done again, and the module cannot turn rewards on a second time.
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.giveCreatorShareToHolders();
        vm.prank(address(module));
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        market.activateRewards();
    }

    function test_theSwitchLeavesRewardsAsTheyAreOnAMarketThatAlreadyHasThem() public {
        address token = _launchLanes("SWITCH2", 5_000, 5_000);
        MarketToken market = MarketToken(token);
        MarketModule module = _module(token);
        assertTrue(market.rewardsOn());
        _skip(1 days + 1);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        assertTrue(market.rewardsOn());
        assertEq(market.features(), TokenFeatures.REWARDS | TokenFeatures.VOTES);
        assertEq(market.streams(), 1);
    }

    function test_holdersOnlyMarketHasNoManagerSoNoSwitch() public {
        address token = _launchLanes("NOSWITCH", 0, 10_000);
        MarketModule module = _module(token);
        assertEq(module.manager(), address(0));
        _skip(1 days + 1);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.giveCreatorShareToHolders();
        assertEq(_featuresOf(token), TokenFeatures.REWARDS);
    }

    function test_aSocialHandlePayoutGivesRewardsAndTheEscrowStreamButNoVotes() public {
        address token = _launch(creator, "SOCIAL", _cfg(200, _social(10_000, 0)));
        assertEq(_featuresOf(token), TokenFeatures.REWARDS | TokenFeatures.ESCROW_STREAM);
        assertEq(_featuresOf(token), 5);
        assertTrue(MarketToken(token).rewardsOn());
        assertEq(MarketToken(token).streams(), 2);
        assertEq(MarketToken(token).takeover(), address(0), "a social payout cannot be taken over");
    }

    function test_aSocialHandleWithRewardsGivesTheSameFeatures() public {
        address token = _launch(creator, "SOCIALR", _cfg(300, _social(5_000, 5_000)));
        assertEq(_featuresOf(token), TokenFeatures.REWARDS | TokenFeatures.ESCROW_STREAM);
    }

    function test_theWholeSupplyStartsWithTheProtocolAndNobodyEarnsYet() public {
        address plain = _launchPlain("P0");
        address reward = _launchLanes("P1", 0, 10_000);
        address wallets = _launchLanes("P2", 10_000, 0);
        address[3] memory all = [plain, reward, wallets];
        for (uint256 i; i < all.length; ++i) {
            MarketToken token = MarketToken(all[i]);
            assertEq(token.totalSupply(), TOTAL_SUPPLY);
            // The position is sized by rounding down, so the adapter keeps a few thousand wei of the supply.
            uint256 dust = token.balanceOf(address(d.adapter));
            assertLt(dust, 1e9, "the adapter passed the supply to the pool");
            assertEq(token.balanceOf(address(manager)) + dust, TOTAL_SUPPLY);
            assertEq(token.eligibleSupply(), 0);
        }
    }

    function test_eligibleSupplyFollowsABuyOnEveryFeatureSet() public {
        address[3] memory all = [_launchPlain("E0"), _launchLanes("E1", 0, 10_000), _launchLanes("E2", 10_000, 0)];
        for (uint256 i; i < all.length; ++i) {
            uint256 out = _buy(all[i], alice, 1 ether);
            assertGt(out, 0);
            assertEq(MarketToken(all[i]).eligibleSupply(), out, "the buyer's tokens are the whole eligible supply");
            _next();
            uint256 half = out / 2;
            _sell(all[i], alice, half);
            assertEq(MarketToken(all[i]).eligibleSupply(), out - half);
        }
    }
}
