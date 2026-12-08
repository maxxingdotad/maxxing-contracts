// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchRegistry} from "../../../src/core/LaunchRegistry.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {LaunchCurve} from "../../../src/launch/LaunchCurve.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {MarketTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {Deploy} from "../../../script/Deploy.s.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev An account that runs the deploy script once or more, so a second deploy does not come from the test contract itself.
contract SecondDeployer is Deploy {
    function deploy(ProtocolConfig memory config) external returns (Deployment memory) {
        return _deployAll(config, address(this), address(this));
    }
}

/// @dev The deploy script's result: owners, wiring, hook address bits, the release number, the price guard, the PvE switch and
///      the size of every contract. The fixture itself runs the script, so each test here reads a real deploy.
contract DeployTest is MaxxingBase {
    ProtocolConfig internal used;

    /// @dev Remembers the config the fixture deployed with, so a second deploy starts from the same chain addresses without
    ///      creating the fork again.
    function _protocolConfig() internal override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        used = config;
    }

    /// @dev The deployer of the second deploys, a fresh account every time. Where the omnichain deployer is built (on a fork of a
    ///      real chain), it is placed with CREATE3 at an address fixed by the deploying account and `PVE_DEPLOYER_VERSION`, once per
    ///      chain, so a second deploy from this test contract (which made the first one) would meet that address and fail. It
    ///      is the new account that owns the second deploy while ownership is kept.
    SecondDeployer internal secondDeployer;

    function _second(ProtocolConfig memory config) internal returns (Deployment memory out) {
        secondDeployer = new SecondDeployer();
        out = secondDeployer.deploy(config);
    }

    /// @dev `_requireNear` is internal; this lets a test call it as an external call that can be expected to revert.
    function requireNear(uint256 live, uint256 reviewed) external pure {
        _requireNear(live, reviewed);
    }

    // ---------------------------------------------------------------- owners and release

    function test_ownerHoldsEveryOwnableContract() public view {
        Ownable[8] memory owned = [
            Ownable(address(d.factory)),
            Ownable(address(d.marketCore)),
            Ownable(address(d.registry)),
            Ownable(address(d.valuation)),
            Ownable(address(d.hook)),
            Ownable(address(d.adapter)),
            Ownable(address(d.referrals)),
            Ownable(address(d.ledger))
        ];
        for (uint256 i; i < owned.length; ++i) {
            assertEq(owned[i].owner(), owner, "owner of every ownable contract");
            assertTrue(owned[i].owner() != address(this), "the deployer keeps nothing");
        }
    }

    function test_theDeployerCannotCallOwnerFunctionsAfterTheHandover() public {
        vm.expectRevert();
        d.registry.setOpenQuotes(false);
        vm.expectRevert();
        d.hook.setTrustedRouter(address(0xBEEF), true);
        vm.expectRevert();
        d.ledger.setTreasury(address(0xBEEF));
        vm.expectRevert();
        d.referrals.setAuthorizedBinder(address(0xBEEF), true);
        vm.expectRevert();
        d.marketCore.setRegistrar(address(0xBEEF), true);
        LaunchFactory.Wiring memory empty;
        vm.expectRevert();
        d.factory.configure(empty, address(0xBEEF));
    }

    function test_everyContractReportsReleaseFive() public view {
        assertEq(d.factory.PROTOCOL_RELEASE(), 5);
        assertEq(d.marketCore.PROTOCOL_RELEASE(), 5);
        assertEq(d.hook.PROTOCOL_RELEASE(), 5);
        assertEq(d.router.PROTOCOL_RELEASE(), 5);
        assertEq(d.marketModule.PROTOCOL_RELEASE(), 5);
        assertEq(d.lens.PROTOCOL_RELEASE(), 5);
        assertEq(d.profileLens.PROTOCOL_RELEASE(), 5);
    }

    function test_noDeployedAddressIsZero() public view {
        assertTrue(address(d.factory) != address(0));
        assertTrue(address(d.marketCore) != address(0));
        assertTrue(address(d.registry) != address(0));
        assertTrue(address(d.hook) != address(0));
        assertTrue(address(d.adapter) != address(0));
        assertTrue(address(d.router) != address(0));
        assertTrue(address(d.ledger) != address(0));
        assertTrue(address(d.referrals) != address(0));
        assertTrue(address(d.takeover) != address(0));
        assertTrue(address(d.curves) != address(0));
        assertTrue(address(d.valuation) != address(0));
        assertTrue(address(d.marketTokens) != address(0));
        assertTrue(address(d.marketModule) != address(0));
        assertTrue(address(d.lens) != address(0));
        assertTrue(address(d.profileLens) != address(0));
        assertTrue(address(d.quoter) != address(0));
        assertTrue(address(d.creatorLock) != address(0));
    }

    // ---------------------------------------------------------------- wiring

    function test_hookIsWiredToTheLedgerAdapterAndRouter() public view {
        assertEq(address(d.hook.feeLedger()), address(d.ledger));
        assertEq(d.hook.adapter(), address(d.adapter));
        assertEq(d.hook.launchRouter(), address(d.router));
        assertEq(address(d.hook.marketCore()), address(d.marketCore));
        assertTrue(d.hook.trustedRouter(address(d.router)), "the router is trusted");
        assertFalse(d.hook.trustedRouter(address(swapper)), "a generic swap contract is not");
        assertEq(d.hook.JOB_GAS(), JOB_GAS);
    }

    function test_referralsLedgerAdapterAndFactoryAreWired() public view {
        assertTrue(d.referrals.authorizedBinder(address(d.router)), "the router may bind referrers");
        assertFalse(d.referrals.authorizedBinder(address(d.hook)));
        assertEq(d.ledger.hook(), address(d.hook));
        assertEq(d.ledger.treasury(), treasury);
        assertEq(d.adapter.hook(), address(d.hook));
        assertEq(d.adapter.factory(), address(d.factory));
        assertEq(d.factory.launchRouter(), address(d.router));
        assertTrue(d.marketCore.isRegistrar(address(d.factory)), "the factory registers markets");
        assertFalse(d.marketCore.isRegistrar(address(this)));
        assertFalse(d.marketCore.isRegistrar(address(d.router)));
    }

    function test_registryHoldsTheUnifiedTypeTheAdapterAndTheQuotePolicy() public view {
        (address module, uint16 protocolBps, uint8 mask, uint8 kind, bool ownerOnly, bool enabled, address tokenDeployer) =
            d.registry.tokenTypes(TypeIds.UNIFIED);
        assertEq(module, address(d.marketModule));
        assertEq(protocolBps, 100, "flat 1% protocol fee");
        assertEq(mask, 0x0F, "creator fees of 0, 1, 2 and 3 percent");
        assertEq(kind, d.registry.TOKEN_UNIFIED());
        assertFalse(ownerOnly);
        assertTrue(enabled);
        assertEq(tokenDeployer, address(d.marketTokens));
        assertEq(d.registry.adapters(ADAPTER_ID), address(d.adapter));
        assertTrue(d.registry.openQuotes(), "any pooled token may be a quote");
        assertTrue(d.registry.listedQuote(address(0)), "the native coin is listed");
        assertTrue(d.registry.listedQuote(d.valuation.usdAsset()), "the dollar asset is listed");
        assertTrue(d.registry.quoteAllowed(address(quote18)), "open quotes allow an unlisted token");
    }

    function test_theLaunchFactoryIsConfiguredWithTheDeployedContracts() public {
        // A launch only works when every wiring step took place: it uses the registry, curves, token deployer, hook and adapter.
        address token = _launchPlain("WIRED");
        assertEq(d.marketCore.market(token).adapter, address(d.adapter));
        (
            MarketCore wiredCore,
            LaunchRegistry wiredRegistry,
            LaunchCurve wiredCurves,
            address wiredPoolManager,
            address wiredTokenDeployer
        ) = d.factory.wiring();
        assertEq(address(wiredCore), address(d.marketCore));
        assertEq(address(wiredRegistry), address(d.registry));
        assertEq(address(wiredCurves), address(d.curves));
        assertEq(wiredPoolManager, address(manager));
        assertEq(wiredTokenDeployer, address(d.marketTokens));
    }

    function test_priceFallbackRateIsSetAndNearTheReviewedOne() public view {
        uint256 rate = d.valuation.fallbackQuotePerUsd(address(0));
        assertGt(rate, 0);
        assertGe(rate * 2, used.fallbackNativePerUsd);
        assertLe(rate, used.fallbackNativePerUsd * 3 / 2);
        assertEq(d.valuation.usdAsset(), used.usdAsset);
        if (!forked) assertEq(rate, used.fallbackNativePerUsd, "with no pool on the local chain the reviewed rate is used");
    }

    function test_configuredPeriodsReachTheContracts() public view {
        assertEq(d.takeover.votingPeriod(), 3 days);
        assertEq(d.takeover.executionWindow(), 2 days);
        assertEq(d.takeover.proposerCooldown(), 7 days);
        assertEq(d.marketModule.claimWindow(), 3 days);
        assertEq(d.marketModule.takeover(), address(d.takeover));
        assertEq(d.marketModule.hook(), address(d.hook));
        assertEq(d.marketModule.feeLedger(), address(d.ledger));
        assertEq(address(d.router.marketCore()), address(d.marketCore));
    }

    // ---------------------------------------------------------------- hook address

    function test_hookAddressHasExactlyTheIntendedPermissionBits() public view {
        uint160 intended = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        assertEq(uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK, intended, "no bit more, no bit fewer");
        IHooks hook = IHooks(address(d.hook));
        assertTrue(Hooks.hasPermission(hook, Hooks.BEFORE_SWAP_FLAG));
        assertTrue(Hooks.hasPermission(hook, Hooks.AFTER_SWAP_FLAG));
        assertTrue(Hooks.hasPermission(hook, Hooks.BEFORE_INITIALIZE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_INITIALIZE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.BEFORE_ADD_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_ADD_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_REMOVE_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.BEFORE_DONATE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_DONATE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG));
    }

    function test_aSecondDeployMinesAnotherValidHookAddress() public {
        Deployment memory other = _second(used);
        uint160 intended = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        assertEq(uint160(address(other.hook)) & Hooks.ALL_HOOK_MASK, intended);
        assertTrue(address(other.hook) != address(d.hook));
    }

    /// @dev Where the omnichain deployer exists, its address depends only on the deploying account and the version, so the same
    ///      account cannot deploy it twice with one version. The refused create burns the gas it was given, which is why such a
    ///      second deploy ends in `FailedDeployment` after nearly all of the gas.
    function test_aSecondDeployByTheSameAccountAndPveVersionIsRefused() public {
        if (address(d.pveTokens) == address(0)) return;
        ProtocolConfig memory config = used;
        SecondDeployer account = new SecondDeployer();
        account.deploy(config);
        vm.expectRevert(bytes4(keccak256("FailedDeployment()")));
        account.deploy(config);
    }

    // ---------------------------------------------------------------- price guard of the deploy

    function test_requireNearAcceptsTheReviewedRateAndBothEdgesOfItsBand() public view {
        this.requireNearView(1000, 1000);
        this.requireNearView(500, 1000);
        this.requireNearView(1500, 1000);
        this.requireNearView(2_000_000, 1_999_999);
    }

    /// @dev A view wrapper so the passing cases can be called from a view test.
    function requireNearView(uint256 live, uint256 reviewed) external pure {
        _requireNear(live, reviewed);
    }

    function test_requireNearRefusesAPriceBelowHalfOrAboveOneAndAHalfTimes() public {
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(499, 1000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(1501, 1000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(1, 1_000_000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(0, 1000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(type(uint128).max, 1000);
    }

    function test_requireNearRefusesAnUnsetReviewedRate() public {
        vm.expectRevert(bytes("FALLBACK_NATIVE_PER_USD_WEI is not set"));
        this.requireNear(1000, 0);
    }

    function test_aDeployWithoutAReviewedRateStops() public {
        ProtocolConfig memory config = used;
        config.fallbackNativePerUsd = 0;
        vm.expectRevert();
        this.deploySecond(config);
    }

    function test_aLocalDeployWithNoPoolTakesTheReviewedRateAsGiven() public {
        if (forked) return;
        // Without a pool the live read is not used, so the reviewed rate is accepted as it is; only a pooled price is compared.
        ProtocolConfig memory config = used;
        config.fallbackNativePerUsd = 1;
        Deployment memory other = _second(config);
        assertEq(other.valuation.fallbackQuotePerUsd(address(0)), 1);
    }

    function deploySecond(ProtocolConfig memory config) external returns (Deployment memory) {
        return _second(config);
    }

    // ---------------------------------------------------------------- keepOwnership, payout minimum, periods

    function test_keepOwnershipLeavesEverythingWithTheDeployer() public {
        ProtocolConfig memory config = used;
        config.keepOwnership = true;
        config.owner = address(0);
        Deployment memory other = _second(config);
        address deployer = address(secondDeployer);
        assertEq(other.factory.owner(), deployer);
        assertEq(other.marketCore.owner(), deployer);
        assertEq(other.registry.owner(), deployer);
        assertEq(other.valuation.owner(), deployer);
        assertEq(other.hook.owner(), deployer);
        assertEq(other.adapter.owner(), deployer);
        assertEq(other.referrals.owner(), deployer);
        assertEq(other.ledger.owner(), deployer);
    }

    function test_withoutKeepOwnershipEveryContractMovesToTheOwner() public {
        ProtocolConfig memory config = used;
        config.keepOwnership = false;
        Deployment memory other = _second(config);
        assertEq(other.factory.owner(), owner);
        assertEq(other.ledger.owner(), owner);
        assertEq(other.hook.owner(), owner);
    }

    function test_payoutMinimumReachesTheFactory() public {
        ProtocolConfig memory config = used;
        config.payoutMinimumUsd = 50 ether;
        Deployment memory other = _second(config);
        assertEq(other.factory.holderPayoutMinimumUsd(), 50 ether);
        assertEq(d.factory.holderPayoutMinimumUsd(), 5 ether, "unset keeps the default of 5 dollars");
        assertEq(Types.PAYOUT_MINIMUM_USD, 5 ether);
    }

    /// @dev The script's own default (3 days, `_readConfig`) is private and read from the environment, so it cannot be observed
    ///      here. This pins that the 3 day value the script passes is what the module ends up with, in a fresh deployment and in
    ///      the fixture, which uses the same 3 days.
    function test_socialClaimWindowOfThreeDaysReachesTheModule() public {
        ProtocolConfig memory config = used;
        config.socialClaimWindow = 3 days;
        Deployment memory other = _second(config);
        assertEq(other.marketModule.claimWindow(), 3 days);
        assertEq(d.marketModule.claimWindow(), 3 days, "the fixture config in MaxxingBase uses the 3 day window");
    }

    function test_takeoverAndClaimPeriodsFollowTheConfig() public {
        ProtocolConfig memory config = used;
        config.takeoverVotingPeriod = 5 days;
        config.takeoverExecutionWindow = 4 days;
        config.takeoverProposerCooldown = 9 days;
        config.socialClaimWindow = 3 days;
        Deployment memory other = _second(config);
        assertEq(other.takeover.votingPeriod(), 5 days);
        assertEq(other.takeover.executionWindow(), 4 days);
        assertEq(other.takeover.proposerCooldown(), 9 days);
        assertEq(other.marketModule.claimWindow(), 3 days);
    }

    // ---------------------------------------------------------------- the omnichain type

    function test_theOmnichainTypeIsRegisteredOnlyWhenTheDeployCanBuildIt() public view {
        (address module,,,,,,) = d.registry.tokenTypes(TypeIds.OMNICHAIN);
        if (address(d.pveTokens) == address(0)) {
            assertEq(module, address(0), "no PvE deployer, no omnichain type");
            assertEq(d.factory.pveSigner(), address(0), "and no signer is set");
        } else {
            assertEq(module, address(d.marketModule));
            assertEq(d.factory.pveSigner(), vm.addr(pveSignerKey));
            (,,, uint8 kind,, bool enabled, address tokenDeployer) = d.registry.tokenTypes(TypeIds.OMNICHAIN);
            assertEq(kind, d.registry.TOKEN_PVE());
            assertTrue(enabled);
            assertEq(tokenDeployer, address(d.pveTokens));
        }
    }

    function test_theOmnichainTypeNeedsASigner() public {
        ProtocolConfig memory config = used;
        config.pveSigner = address(0);
        Deployment memory other = _second(config);
        assertEq(address(other.pveTokens), address(0), "no signer, no PvE deployer");
        assertEq(other.factory.pveSigner(), address(0));
        (address module,,,,,,) = other.registry.tokenTypes(TypeIds.OMNICHAIN);
        assertEq(module, address(0));
    }

    // ---------------------------------------------------------------- sizes

    function _size(address account, string memory name) internal returns (uint256 size) {
        size = account.code.length;
        emit log_named_uint(name, size);
        assertGt(size, 0, string.concat(name, " has code"));
        assertLt(size, 24_577, string.concat(name, " is under the 24,576 byte limit"));
    }

    function test_everyDeployedContractIsUnderTheContractSizeLimit() public {
        _size(address(d.factory), "LaunchFactory");
        _size(address(d.marketCore), "MarketCore");
        _size(address(d.registry), "LaunchRegistry");
        _size(address(d.valuation), "PoolDiscoveryValuation");
        _size(address(d.hook), "MaxxingHook");
        _size(address(d.adapter), "UniswapV4Adapter");
        _size(address(d.router), "MaxxingRouter");
        _size(address(d.ledger), "FeeLedger");
        _size(address(d.referrals), "ReferralRegistry");
        _size(address(d.takeover), "CommunityTakeover");
        _size(address(d.curves), "LaunchCurve");
        _size(address(d.marketTokens), "MarketTokenDeployer");
        _size(MarketTokenDeployer(address(d.marketTokens)).implementation(), "MarketToken implementation");
        _size(address(d.marketModule), "MarketModule implementation");
        _size(address(d.lens), "MarketLens");
        _size(address(d.profileLens), "ProfileLens");
        _size(address(d.quoter), "MarketQuoter");
        _size(address(d.creatorLock), "CreatorLock");
        if (address(d.pveTokens) != address(0)) _size(address(d.pveTokens), "PveTokenDeployer");
    }

    function test_aLaunchedMarketsCloneCodeIsSmall() public {
        address token = _launchLanes("CLONES", 5_000, 5_000);
        // A token clone also carries its name, symbol and metadata link in its code.
        assertLt(token.code.length, 1_000, "a market token is a minimal clone with its arguments");
        assertLt(address(_module(token)).code.length, 1_000, "a module is a minimal clone with its arguments");
    }
}
