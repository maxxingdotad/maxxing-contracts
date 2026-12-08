// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {FuzzBase} from "./FuzzBase.sol";

/// @dev `MarketModule.Config` validity at launch: a payout and reward share that do not add up to 10,000 are refused, whatever the
///      two numbers are; Creator Wallet shares that do not add up to 10,000 are refused; every valid pair and valid wallet list
///      launches and is stored as given. Refusals are checked against the exact error selector.
contract ModuleConfigFuzzTest is FuzzBase {
    function _launchWith(uint16 fee, bytes memory moduleConfig) internal returns (address token) {
        vm.prank(creator);
        (token,) = d.factory.launch(_token("CFG"), _cfgFor(address(0), START_CAP, fee, moduleConfig));
    }

    function _expectRefused(uint16 fee, bytes memory moduleConfig) internal {
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        _launchWith(fee, moduleConfig);
    }

    /// @dev `count` distinct wallets with shares of 1 to 65,535 drawn from `seed`, which add up to something other than 10,000.
    function _wrongShares(uint256 seed, uint256 count) internal pure returns (address[] memory r, uint16[] memory s) {
        r = new address[](count);
        s = new uint16[](count);
        uint256 total;
        for (uint256 i; i < count; ++i) {
            r[i] = address(uint160(0xF0000 + i));
            // Mostly small shares, so sums just above and below 10,000 are common; sometimes the whole uint16 range.
            uint256 draw = uint256(keccak256(abi.encode(seed, i)));
            s[i] = uint16(1 + (draw % 4 == 0 ? (draw >> 8) % 65_535 : (draw >> 8) % (2 * BPS / count)));
            total += s[i];
        }
        if (total == BPS) s[count - 1] = s[count - 1] > 1 ? s[count - 1] - 1 : 2;
    }

    // ---------------------------------------------------------------- refused

    /// @dev Any pair of lane shares that does not add up to 10,000 is refused, with valid wallets or none, over the whole uint16 range.
    function testFuzz_laneSharesNotSummingTo10000AreRefused(uint16 payout, uint16 reward, uint8 shape) public {
        if (uint256(payout) + reward == BPS) reward = reward == type(uint16).max ? reward - 1 : reward + 1;
        (address[] memory r, uint16[] memory s) = _oneRecipient(creatorWallet);
        if (shape % 2 == 0) (r, s) = (new address[](0), new uint16[](0));
        _expectRefused(100 * uint16(1 + shape % 3), _laneConfig(payout, reward, r, s));
    }

    /// @dev Any Creator Wallet shares that do not add up to 10,000 are refused, with one to five wallets and a valid lane pair.
    function testFuzz_walletSharesNotSummingTo10000AreRefused(uint256 seed, uint16 payoutRaw) public {
        uint16 payout = uint16(1 + payoutRaw % BPS);
        (address[] memory r, uint16[] memory s) = _wrongShares(seed, 1 + seed % 5);
        _expectRefused(100 * uint16(1 + (seed >> 8) % 3), _laneConfig(payout, uint16(BPS - payout), r, s));
    }

    /// @dev A payout lane needs wallets, and wallets need a payout lane: either alone is refused whatever the other share is.
    function testFuzz_payoutLaneAndWalletsGoTogether(uint16 payoutRaw, uint256 seed) public {
        uint16 payout = uint16(1 + payoutRaw % BPS);
        _expectRefused(200, _laneConfig(payout, uint16(BPS - payout), new address[](0), new uint16[](0)));
        (address[] memory r, uint16[] memory s) = _randomRecipients(seed);
        _expectRefused(200, _laneConfig(0, uint16(BPS), r, s));
    }

    // ---------------------------------------------------------------- accepted

    /// @dev Every valid lane pair (payout 0 to 10,000, rewards the rest) with valid Creator Wallets launches, and the module stores the
    ///      pair, the wallets and their shares as given.
    function testFuzz_everyValidConfigLaunches(uint256 seed) public {
        uint16 payout = _randomLanes(seed).payout;
        uint16 reward = uint16(BPS - payout);
        uint16 fee = 100 * uint16(1 + (seed >> 8) % 3);
        (address[] memory r, uint16[] memory s) = _randomRecipients(seed >> 16);
        if (payout == 0) (r, s) = (new address[](0), new uint16[](0));

        address token = _launchWith(fee, _laneConfig(payout, reward, r, s));

        MarketModule m = _module(token);
        (uint16 gotPayout, uint16 gotReward, bool hasRewardToken, uint8 target) = m.laneConfig();
        assertEq(gotPayout, payout, "payout share");
        assertEq(gotReward, reward, "reward share");
        assertEq(hasRewardToken, reward != 0, "the token's reward functions are used exactly when rewards have a share");
        assertEq(target, 0, "the payout lane starts with the Creator Wallets");
        assertEq(m.recipientCount(), r.length, "wallet count");
        assertEq(m.manager(), payout == 0 ? address(0) : creator, "only a payout lane has a manager");
        for (uint256 i; i < r.length; ++i) {
            assertEq(m.recipientAt(i), r[i], "wallet");
            assertEq(m.payoutShare(r[i]), s[i], "wallet share");
        }
    }

    /// @dev The edges of the config space launch: all payout, all rewards, and five wallets with one share of a single basis point.
    function test_edgesOfTheConfigSpaceLaunch() public {
        (address[] memory one, uint16[] memory oneShare) = _oneRecipient(creatorWallet);
        assertTrue(_launchWith(100, _laneConfig(10_000, 0, one, oneShare)) != address(0), "all payout");
        assertTrue(_launchWith(300, _laneConfig(0, 10_000, new address[](0), new uint16[](0))) != address(0), "all rewards");
        assertTrue(_launchWith(200, _laneConfig(1, 9_999, one, oneShare)) != address(0), "one basis point of payout");
        assertTrue(_launchWith(200, _laneConfig(9_999, 1, one, oneShare)) != address(0), "one basis point of rewards");
        address[] memory five = new address[](5);
        uint16[] memory fiveShares = new uint16[](5);
        for (uint256 i; i < 5; ++i) {
            five[i] = address(uint160(0xF1000 + i));
            fiveShares[i] = i == 4 ? 9_996 : 1;
        }
        assertTrue(_launchWith(200, _laneConfig(5_000, 5_000, five, fiveShares)) != address(0), "five wallets, one with 1 basis point");
    }
}
