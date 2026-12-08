// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {ModuleBase} from "./ModuleBase.sol";

/// @dev Clone arguments, `initialize`, the constructor and launch-time config validation of `MarketModule`.
contract ModuleSetupTest is ModuleBase {
    function _expectedMinPayout(uint256 startCap) internal view returns (uint256) {
        return startCap * d.factory.holderPayoutMinimumUsd() / 2_800 ether;
    }

    function _checkArgs(uint8 kind, string memory symbol) internal {
        (address token, MarketModule m) = _launchLaneMix(symbol, kind, 10_000, 0);
        Types.Market memory rec = d.marketCore.market(token);
        assertEq(m.market(), token);
        assertEq(m.creator(), creator);
        assertEq(m.quote(), _quoteOf(kind));
        assertEq(m.startCap(), _capOf(kind));
        assertEq(m.startCap(), rec.startCap);
        assertEq(m.launchedAt(), rec.launchTimestamp);
        assertEq(m.minPayout(), _expectedMinPayout(_capOf(kind)), "minimum payout is the USD minimum at the launch price");
        assertGt(m.minPayout(), 0);
        assertEq(m.manager(), creator, "a Creator Wallets lane starts with the creator as manager");
        assertEq(m.PROTOCOL_RELEASE(), 5);
        assertEq(m.MAX_RECIPIENTS(), 5);
    }

    function test_cloneArgumentsNativeQuote() public {
        _checkArgs(NATIVE, "ARGN");
    }

    function test_cloneArgumentsEighteenDecimalQuote() public {
        _checkArgs(ERC18, "ARG18");
    }

    function test_cloneArgumentsSixDecimalQuote() public {
        _checkArgs(ERC6, "ARG6");
    }

    function test_cloneImmutablesAreTheDeployedContracts() public {
        (, MarketModule m) = _launchLaneMix("IMM", NATIVE, 10_000, 0);
        assertEq(address(m.marketCore()), address(d.marketCore));
        assertEq(m.hook(), address(d.hook));
        assertEq(m.feeLedger(), address(d.ledger));
        assertEq(m.takeover(), address(d.takeover));
        assertEq(address(m.adapter()), address(d.adapter));
        assertEq(m.claimWindow(), 3 days);
        assertEq(address(m.governor()), address(d.factory), "the factory's owner governs the verifier");
        assertEq(m.verifier(), verifier);
    }

    function test_cloneArgumentsDifferPerMarket() public {
        (address a, MarketModule ma) = _launchLaneMix("AAA", NATIVE, 10_000, 0);
        (address b, MarketModule mb) = _launchLaneMix("BBB", ERC6, 10_000, 0);
        assertTrue(address(ma) != address(mb));
        assertEq(ma.market(), a);
        assertEq(mb.market(), b);
        assertEq(ma.quote(), address(0));
        assertEq(mb.quote(), address(quote6));
        assertEq(mb.startCap(), START_CAP_6);
    }

    function test_implementationReadsZeroAndCannotBeInitialized() public {
        MarketModule impl = d.marketModule;
        assertEq(impl.market(), address(0));
        assertEq(impl.creator(), address(0));
        assertEq(impl.quote(), address(0));
        assertEq(impl.startCap(), 0);
        assertEq(impl.minPayout(), 0);
        assertEq(impl.launchedAt(), 0);
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        vm.expectRevert(MarketModule.AlreadyInitialized.selector);
        impl.initialize(abi.encode(_wallets(10_000, 0, r, s)));
    }

    function test_initializeASecondTimeIsRefusedEvenFromTheFactory() public {
        (, MarketModule m) = _launchLaneMix("TWICE", NATIVE, 10_000, 0);
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        bytes memory cfg = abi.encode(_wallets(10_000, 0, r, s));
        vm.expectRevert(MarketModule.AlreadyInitialized.selector);
        m.initialize(cfg);
        vm.prank(address(d.factory));
        vm.expectRevert(MarketModule.AlreadyInitialized.selector);
        m.initialize(cfg);
        assertEq(m.recipientAt(0), creatorWallet, "the wallets are unchanged");
    }

    function test_aStrayCloneOfAnExistingMarketCannotBeInitialized() public {
        (address token,) = _launchLaneMix("STRAY", NATIVE, 10_000, 0);
        Types.Market memory rec = d.marketCore.market(token);
        bytes memory args = abi.encode(token, creator, address(0), rec.startCap, uint256(1), rec.launchTimestamp);
        MarketModule stray = MarketModule(payable(Clones.cloneWithImmutableArgs(address(d.marketModule), args)));
        assertEq(stray.market(), token, "the clone reads the arguments it was given");
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        bytes memory cfg = abi.encode(_wallets(10_000, 0, r, s));
        vm.expectRevert(MarketModule.NotMarket.selector);
        stray.initialize(cfg);
        vm.prank(address(d.factory));
        vm.expectRevert(MarketModule.NotMarket.selector);
        stray.initialize(cfg);
    }

    function test_aCloneWithOtherSettingsThanTheRecordIsRefused() public {
        // The record names the real module, so any clone that is not that module fails the same check; the clone must also
        // carry the record's own creator, quote, start cap and launch time.
        (address token, MarketModule real) = _launchLaneMix("OTHER", NATIVE, 10_000, 0);
        Types.Market memory rec = d.marketCore.market(token);
        assertEq(rec.module, address(real));
        bytes memory args = abi.encode(token, alice, address(0), rec.startCap, uint256(1), rec.launchTimestamp);
        MarketModule stray = MarketModule(payable(Clones.cloneWithImmutableArgs(address(d.marketModule), args)));
        (address[] memory r, uint16[] memory s) = _one(wallet1);
        vm.expectRevert(MarketModule.NotMarket.selector);
        stray.initialize(abi.encode(_wallets(10_000, 0, r, s)));
    }

    function test_constructorRefusesEveryZeroArgument() public {
        address[8] memory good = [
            address(d.marketCore),
            address(d.hook),
            address(d.ledger),
            address(d.takeover),
            address(d.adapter),
            verifier,
            address(1),
            address(d.factory)
        ];
        for (uint256 i; i < 8; ++i) {
            address[8] memory a = good;
            uint64 window = 3 days;
            if (i == 6) window = 0;
            else a[i] = address(0);
            vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
            new MarketModule(MarketCore(a[0]), a[1], a[2], a[3], UniswapV4Adapter(payable(a[4])), a[5], window, Ownable(a[7]));
        }
    }

    // ---------------------------------------------------------------- config validation at launch

    function _expectLaunchRefused(MarketModule.Config memory cfg, string memory symbol) internal {
        vm.prank(creator);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        d.factory.launch(_token(symbol), _cfgFor(address(0), START_CAP, 200, abi.encode(cfg)));
    }

    function test_launchRefusesLaneSharesThatDoNotSumTo10000() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectLaunchRefused(_wallets(5_000, 4_999, r, s), "SUMLOW");
        _expectLaunchRefused(_wallets(5_000, 5_001, r, s), "SUMHIGH");
        _expectLaunchRefused(_wallets(0, 0, r, s), "ZEROSUM");
    }

    function test_launchRefusesRecipientsWithNoPayoutShare() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectLaunchRefused(_wallets(0, 10_000, r, s), "RECNOPAY");
        address[] memory r0 = new address[](1);
        r0[0] = creatorWallet;
        _expectLaunchRefused(_wallets(0, 10_000, r0, new uint16[](0)), "RECONLY");
        _expectLaunchRefused(_cfgOf(0, 10_000, keccak256("handle"), r, s), "SOCNOPAY");
    }

    function test_launchRefusesAPayoutShareWithNoRecipients() public {
        (address[] memory r, uint16[] memory s) = _none();
        _expectLaunchRefused(_wallets(10_000, 0, r, s), "NOREC");
    }

    function test_launchRefusesSocialHandleWithRecipients() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        _expectLaunchRefused(_cfgOf(10_000, 0, keccak256("handle"), r, s), "SOCREC");
    }

    function test_launchRefusesBadRecipientLists() public {
        // Length mismatch.
        address[] memory r = new address[](2);
        (r[0], r[1]) = (wallet1, wallet2);
        uint16[] memory one = new uint16[](1);
        one[0] = 10_000;
        _expectLaunchRefused(_wallets(10_000, 0, r, one), "LENMIS");
        // Zero address.
        (address[] memory z, uint16[] memory zs) = _two(wallet1, 5_000, address(0));
        _expectLaunchRefused(_wallets(10_000, 0, z, zs), "ZEROADDR");
        // Zero share.
        (address[] memory p, uint16[] memory ps) = _two(wallet1, 10_000, wallet2);
        _expectLaunchRefused(_wallets(10_000, 0, p, ps), "ZEROSHARE");
        // Duplicate wallet.
        (address[] memory du, uint16[] memory dus) = _two(wallet1, 5_000, wallet1);
        _expectLaunchRefused(_wallets(10_000, 0, du, dus), "DUP");
        // Shares not summing to 10,000.
        (address[] memory lo, uint16[] memory los) = _two(wallet1, 5_000, wallet2);
        los[1] = 4_999;
        _expectLaunchRefused(_wallets(10_000, 0, lo, los), "SHLOW");
        los[1] = 5_001;
        _expectLaunchRefused(_wallets(10_000, 0, lo, los), "SHHIGH");
    }

    function test_launchRefusesMoreThanFiveRecipients() public {
        address[] memory r = new address[](6);
        uint16[] memory s = new uint16[](6);
        for (uint256 i; i < 6; ++i) {
            r[i] = makeAddr(string.concat("many", vm.toString(i)));
            s[i] = i == 5 ? 10_000 - 5 * 1_666 : 1_666;
        }
        _expectLaunchRefused(_wallets(10_000, 0, r, s), "SIX");
    }

    function test_launchAcceptsFiveRecipients() public {
        address[] memory r = new address[](5);
        uint16[] memory s = new uint16[](5);
        for (uint256 i; i < 5; ++i) {
            r[i] = makeAddr(string.concat("five", vm.toString(i)));
            s[i] = 2_000;
        }
        (, MarketModule m) = _launchModule("FIVE", NATIVE, 200, _wallets(10_000, 0, r, s));
        assertEq(m.recipientCount(), 5);
        for (uint256 i; i < 5; ++i) {
            assertEq(m.recipientAt(i), r[i]);
            assertEq(m.payoutShare(r[i]), 2_000);
        }
    }

    function test_launchRefusesAModuleConfigWithAZeroFee() public {
        (address[] memory r, uint16[] memory s) = _one(creatorWallet);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("FEE0"), _cfgFor(address(0), START_CAP, 0, abi.encode(_wallets(10_000, 0, r, s))));
    }

    // ---------------------------------------------------------------- what a launch stores

    function test_launchStoresTheLaneConfig() public {
        (address[] memory r, uint16[] memory s) = _two(wallet1, 7_000, wallet2);
        (, MarketModule m) = _launchModule("STORE", NATIVE, 200, _cfgOf(4_000, 6_000, bytes32(0), r, s));
        MarketModule.LaneConfig memory l = _lanesOf(m);
        assertEq(l.payoutBps, 4_000);
        assertEq(l.rewardBps, 6_000);
        assertTrue(l.hasRewardToken, "a reward share turns the token's reward functions on");
        assertEq(l.creatorTarget, 0);
        assertEq(m.recipientCount(), 2);
        assertEq(m.payoutShare(wallet1), 7_000);
        assertEq(m.payoutShare(wallet2), 3_000);
        assertEq(m.manager(), creator);
        MarketModule.SocialState memory so = _socialOf(m);
        assertEq(so.identityHash, bytes32(0));
        assertEq(so.claimDeadline, 0);
    }

    function test_hasRewardTokenOnlyWithARewardShareOrSocialHandle() public {
        (, MarketModule a) = _launchLaneMix("NOREW", NATIVE, 10_000, 0);
        assertFalse(_lanesOf(a).hasRewardToken);
        (, MarketModule b) = _launchLaneMix("YESREW", NATIVE, 5_000, 5_000);
        assertTrue(_lanesOf(b).hasRewardToken);
        (address[] memory r, uint16[] memory s) = _none();
        (, MarketModule c) = _launchModule("YESSOC", NATIVE, 200, _cfgOf(10_000, 0, keccak256("handle"), r, s));
        assertTrue(_lanesOf(c).hasRewardToken, "a Social Handle also turns it on");
    }

    // ---------------------------------------------------------------- features the config gives the token

    function test_tokenFeatureBitsFollowTheModuleConfig() public {
        (address wallets,) = _launchLaneMix("FWAL", NATIVE, 10_000, 0);
        assertEq(RewardBaseView(wallets).features(), 2, "a Creator Wallets share turns on votes");
        (address rewards,) = _launchLaneMix("FREW", NATIVE, 0, 10_000);
        assertEq(RewardBaseView(rewards).features(), 1, "a reward share turns on rewards");
        (address both,) = _launchLaneMix("FBOTH", NATIVE, 5_000, 5_000);
        assertEq(RewardBaseView(both).features(), 3);
    }

    function test_noModuleWithoutACreatorFee() public {
        address token = _launchPlain("NOMOD");
        assertEq(d.marketCore.market(token).module, address(0));
    }
}

interface RewardBaseView {
    function features() external view returns (uint8);
}
