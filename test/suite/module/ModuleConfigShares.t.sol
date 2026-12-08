// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {ModuleBase} from "./ModuleBase.sol";

/// @dev Launch-time validation of the module `Config`: the two lane shares must add up to 10,000, and exactly one payout form is used
///      (none, a Social Handle, or Creator Wallets whose shares add up to 10,000). Every refusal is `InvalidModuleConfig` from the launch
///      and leaves no market behind; every accepted shape is stored as given.
contract ModuleConfigSharesTest is ModuleBase {
    bytes32 internal constant HANDLE = keccak256("@maxxing");

    function _expectRefused(MarketModule.Config memory cfg, string memory symbol) internal {
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        d.factory.launch(_token(symbol), _cfgFor(address(0), START_CAP, 200, abi.encode(cfg)));
    }

    // ---------------------------------------------------------------- lane shares that do not add up

    function test_laneSharesBelowTenThousandAreRefused() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectRefused(_wallets(3_000, 6_999, r, s), "LOW1");
        _expectRefused(_wallets(1, 1, r, s), "LOW2");
        _expectRefused(_wallets(9_999, 0, r, s), "LOW3");
        _expectRefused(_wallets(0, 9_999, new address[](0), new uint16[](0)), "LOW4");
    }

    function test_laneSharesAboveTenThousandAreRefused() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectRefused(_wallets(3_000, 7_001, r, s), "HIGH1");
        _expectRefused(_wallets(10_000, 1, r, s), "HIGH2");
        _expectRefused(_wallets(10_001, 0, r, s), "HIGH3");
        _expectRefused(_wallets(0, 10_001, new address[](0), new uint16[](0)), "HIGH4");
        _expectRefused(_wallets(type(uint16).max, type(uint16).max, r, s), "HIGH5");
    }

    function test_bothSharesZeroAreRefused() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectRefused(_wallets(0, 0, r, s), "ZERO1");
        _expectRefused(_wallets(0, 0, new address[](0), new uint16[](0)), "ZERO2");
        _expectRefused(_cfgOf(0, 0, HANDLE, new address[](0), new uint16[](0)), "ZERO3");
    }

    // ---------------------------------------------------------------- recipient shares that do not add up

    function test_recipientSharesThatDoNotAddUpToTenThousandAreRefused() public {
        (address[] memory r, uint16[] memory s) = _two(wallet1, 5_000, wallet2);
        s[1] = 4_999;
        _expectRefused(_wallets(10_000, 0, r, s), "RSHLOW");
        s[1] = 5_001;
        _expectRefused(_wallets(10_000, 0, r, s), "RSHHIGH");
        s[0] = 0;
        s[1] = 10_000;
        _expectRefused(_wallets(10_000, 0, r, s), "RSHZERO");
        (address[] memory one, uint16[] memory oneShare) = _one(wallet1);
        oneShare[0] = 9_999;
        _expectRefused(_wallets(4_000, 6_000, one, oneShare), "RSHONE");
        oneShare[0] = 10_001;
        _expectRefused(_wallets(4_000, 6_000, one, oneShare), "RSHONE2");
    }

    function test_recipientAndShareListsOfDifferentLengthAreRefused() public {
        address[] memory r = new address[](2);
        (r[0], r[1]) = (wallet1, wallet2);
        uint16[] memory one = new uint16[](1);
        one[0] = 10_000;
        _expectRefused(_wallets(10_000, 0, r, one), "LEN1");
        uint16[] memory three = new uint16[](3);
        (three[0], three[1], three[2]) = (5_000, 3_000, 2_000);
        _expectRefused(_wallets(10_000, 0, r, three), "LEN2");
        _expectRefused(_wallets(10_000, 0, r, new uint16[](0)), "LEN3");
        _expectRefused(_wallets(10_000, 0, new address[](0), one), "LEN4");
    }

    // ---------------------------------------------------------------- payout 0 with a payout form

    function test_payoutZeroWithRecipientsSharesOrAHandleIsRefused() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectRefused(_wallets(0, 10_000, r, s), "P0REC");
        _expectRefused(_wallets(0, 10_000, r, new uint16[](0)), "P0RECONLY");
        _expectRefused(_wallets(0, 10_000, new address[](0), s), "P0SHARES");
        _expectRefused(_cfgOf(0, 10_000, HANDLE, new address[](0), new uint16[](0)), "P0HANDLE");
        _expectRefused(_cfgOf(0, 10_000, HANDLE, r, s), "P0HANDLEREC");
    }

    function test_aPayoutShareWithNoPayoutFormIsRefused() public {
        _expectRefused(_wallets(10_000, 0, new address[](0), new uint16[](0)), "NOFORM1");
        _expectRefused(_wallets(4_000, 6_000, new address[](0), new uint16[](0)), "NOFORM2");
    }

    function test_aSocialHandleTogetherWithWalletsOrSharesIsRefused() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectRefused(_cfgOf(10_000, 0, HANDLE, r, s), "SOCW1");
        _expectRefused(_cfgOf(4_000, 6_000, HANDLE, r, new uint16[](0)), "SOCW2");
        _expectRefused(_cfgOf(4_000, 6_000, HANDLE, new address[](0), s), "SOCW3");
    }

    function test_zeroAddressDuplicateAndSixthWalletsAreRefused() public {
        (address[] memory z, uint16[] memory zs) = _two(wallet1, 5_000, address(0));
        _expectRefused(_wallets(10_000, 0, z, zs), "WZERO");
        (address[] memory du, uint16[] memory dus) = _two(wallet1, 5_000, wallet1);
        _expectRefused(_wallets(10_000, 0, du, dus), "WDUP");
        address[] memory six = new address[](6);
        uint16[] memory sixShares = new uint16[](6);
        for (uint256 i; i < 6; ++i) {
            six[i] = makeAddr(string.concat("shares six ", vm.toString(i)));
            sixShares[i] = i == 5 ? 10_000 - 5 * 1_666 : 1_666;
        }
        _expectRefused(_wallets(10_000, 0, six, sixShares), "WSIX");
    }

    // ---------------------------------------------------------------- accepted shapes are stored as given

    function _assertStored(MarketModule m, uint16 payout, uint16 reward, bool hasRewardToken) internal view {
        MarketModule.LaneConfig memory l = _lanesOf(m);
        assertEq(l.payoutBps, payout);
        assertEq(l.rewardBps, reward);
        assertEq(l.hasRewardToken, hasRewardToken);
        assertEq(l.creatorTarget, 0);
    }

    function test_everyAcceptedShapeIsStoredAsGiven() public {
        (address[] memory one, uint16[] memory oneShare) = _one(wallet1);
        (, MarketModule a) = _launchModule("OK1", NATIVE, 200, _wallets(10_000, 0, one, oneShare));
        _assertStored(a, 10_000, 0, false);
        (, MarketModule b) = _launchModule("OK2", NATIVE, 200, _wallets(0, 10_000, new address[](0), new uint16[](0)));
        _assertStored(b, 0, 10_000, true);
        (, MarketModule c) = _launchModule("OK3", NATIVE, 200, _wallets(1, 9_999, one, oneShare));
        _assertStored(c, 1, 9_999, true);
        (, MarketModule e) = _launchModule("OK4", NATIVE, 200, _wallets(9_999, 1, one, oneShare));
        _assertStored(e, 9_999, 1, true);
        (, MarketModule f) = _launchModule("OK5", NATIVE, 200, _wallets(3_000, 7_000, one, oneShare));
        _assertStored(f, 3_000, 7_000, true);
        (, MarketModule g) = _launchModule("OK6", NATIVE, 200, _cfgOf(10_000, 0, HANDLE, new address[](0), new uint16[](0)));
        _assertStored(g, 10_000, 0, true);
        (, MarketModule h) = _launchModule("OK7", NATIVE, 200, _cfgOf(2_500, 7_500, HANDLE, new address[](0), new uint16[](0)));
        _assertStored(h, 2_500, 7_500, true);
    }

    function test_aRefusedLaunchLeavesNoMarketAndTheSymbolCanBeLaunchedAfterwards() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectRefused(_wallets(3_000, 6_999, r, s), "RETRY");
        (address token,) = _launchModule("RETRY", NATIVE, 200, _wallets(3_000, 7_000, r, s));
        assertEq(d.marketCore.market(token).creator, creator);
        assertTrue(d.marketCore.market(token).module != address(0));
    }
}
