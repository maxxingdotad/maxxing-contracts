// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MarketCore} from "../../../src/core/MarketCore.sol";
import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {ReferralRegistry} from "../../../src/fees/ReferralRegistry.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {CreatorLock} from "../../../src/market/CreatorLock.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev Every entry point that is meant for one caller only, called by someone else.
contract FakeCallersTest is AttackBase {
    address internal token;
    MarketModule internal module;
    PoolKey internal key;

    function setUp() public override {
        super.setUp();
        token = _launchLanes("FAKE", 5_000, 5_000);
        module = _module(token);
        key = d.adapter.poolKey(token);
    }

    function test_routerAndHookUnlockCallbacksAreForThePoolManagerOnly() public {
        vm.startPrank(attacker);
        vm.expectRevert(MaxxingRouter.Unauthorized.selector);
        d.router.unlockCallback("");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.unlockCallback("");
        vm.expectRevert(UniswapV4Adapter.Unauthorized.selector);
        d.adapter.unlockCallback("");
        vm.stopPrank();
    }

    function test_hookCallbacksRefuseEveryoneButThePoolManager() public {
        SwapParams memory params = SwapParams(true, -1 ether, 0);
        vm.startPrank(attacker);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        IHooks(address(d.hook)).beforeInitialize(attacker, key, 1);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        IHooks(address(d.hook)).beforeSwap(attacker, key, params, "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        IHooks(address(d.hook)).afterSwap(attacker, key, params, BalanceDelta.wrap(0), "");
        vm.stopPrank();
    }

    function test_hookInternalEntryPointsRefuseOutsiders() public {
        bytes32 marketId = d.hook.marketIdByToken(token);
        vm.startPrank(attacker);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.runJob(token, marketId);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.registerOfficialPool(token, address(0), key);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.configurePool(token, marketId, address(0), address(0), 0, 0, 1, 1, false);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.redeem(address(0), 1, attacker);
        address[] memory quotes = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        vm.expectRevert(MaxxingHook.Unauthorized.selector);
        d.hook.redeemManyUnlocking(quotes, amounts, attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.hook.setTrustedRouter(attacker, true);
        vm.stopPrank();
    }

    function test_ledgerRefusesEveryoneButTheHook() public {
        vm.startPrank(attacker);
        vm.expectRevert(FeeLedger.NotHook.selector);
        d.ledger.record(token, address(0), attacker, attacker, 1 ether, 1 ether, 1);
        vm.expectRevert(FeeLedger.NotHook.selector);
        d.ledger.payModule(token, address(0), attacker, 0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.ledger.setTreasury(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.ledger.setReferralSplit(5_000, 6_000, 2_500);
        vm.stopPrank();
    }

    function test_moduleEntryPointsRefuseOutsiders() public {
        vm.startPrank(attacker);
        vm.expectRevert(MarketModule.NotHook.selector);
        module.work();
        vm.expectRevert(MarketModule.AlreadyInitialized.selector);
        module.initialize("");
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setManagerFromTakeover(attacker);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setManager(attacker);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.renounceManager();
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        module.claimCreator(type(uint64).max, new bytes(65));
        vm.expectRevert(MarketModule.Unauthorized.selector);
        module.setVerifier(attacker);
        vm.stopPrank();
        // The takeover contract is the only account that may change the manager from outside, and only through a vote.
        vm.prank(address(d.takeover));
        module.setManagerFromTakeover(bob);
        assertEq(module.manager(), bob);
        // The implementation itself can never be set up as a market's module.
        vm.expectRevert(MarketModule.AlreadyInitialized.selector);
        d.marketModule.initialize("");
    }

    function test_tokenInternalEntryPointsRefuseOutsiders() public {
        RewardBase t = RewardBase(token);
        vm.startPrank(attacker);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        MarketToken(token).initialize(attacker, 1 ether);
        vm.expectRevert(RewardBase.NotTakeover.selector);
        t.lock(attacker, 1);
        vm.expectRevert(RewardBase.NotTakeover.selector);
        t.unlock(attacker, 1);
        vm.expectRevert(RewardBase.NotModule.selector);
        t.distribute(0, 1 ether);
        vm.expectRevert(RewardBase.NotModule.selector);
        t.recordPayout(0, attacker, 1);
        vm.expectRevert(RewardBase.NotModule.selector);
        t.activateRewards();
        vm.expectRevert(RewardBase.NotFactory.selector);
        t.setModule(attacker);
        vm.stopPrank();
        // Not even the module owner or the hook's owner can use them.
        vm.prank(owner);
        vm.expectRevert(RewardBase.NotTakeover.selector);
        t.lock(owner, 1);
    }

    function test_coreRegistriesRefuseOutsiders() public {
        Types.Market memory record = d.marketCore.market(token);
        vm.startPrank(attacker);
        vm.expectRevert(MarketCore.NotModule.selector);
        d.marketCore.emitHoldersPaid(token, address(0), new address[](0), new uint256[](0));
        vm.expectRevert(MarketCore.NotModule.selector);
        d.marketCore.emitManagerChanged(token, attacker, attacker);
        vm.expectRevert(MarketCore.NotModule.selector);
        d.marketCore.emitPayoutPaid(token, attacker, attacker, 1);
        vm.expectRevert(MarketCore.NotRegistrar.selector);
        d.marketCore.register(record);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.marketCore.setRegistrar(attacker, true);
        vm.expectRevert(UniswapV4Adapter.Unauthorized.selector);
        d.adapter.createMarket(token, address(0), 1 ether);
        vm.expectRevert(CreatorLock.Unauthorized.selector);
        d.creatorLock.lock(token, attacker, 1, 1, 0);
        vm.expectRevert(CreatorLock.Unauthorized.selector);
        d.creatorLock.emitClaimed(token, attacker, 1);
        vm.expectRevert(ReferralRegistry.Unauthorized.selector);
        d.referrals.tryBind(victim, attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.referrals.setAuthorizedBinder(attacker, true);
        vm.stopPrank();
    }

    function test_factorySetupIsOneTimeAndOwnerOnly() public {
        LaunchFactory.Wiring memory empty;
        bytes memory notOwner = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker);
        vm.prank(attacker);
        vm.expectRevert(notOwner);
        d.factory.configure(empty, attacker);
        vm.prank(owner);
        vm.expectRevert(LaunchFactory.AlreadyConfigured.selector);
        d.factory.configure(empty, attacker);
        vm.prank(attacker);
        vm.expectRevert(notOwner);
        d.factory.setPveSigner(attacker);
        vm.prank(attacker);
        vm.expectRevert(notOwner);
        d.factory.setLaunchesPaused(true);
    }
}
