// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Test, Vm} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {LaunchFactory} from "../../src/core/LaunchFactory.sol";
import {TypeIds} from "../../src/libraries/TypeIds.sol";
import {MarketModule} from "../../src/modules/MarketModule.sol";
import {RewardBase} from "../../src/tokens/RewardBase.sol";

interface IOtherFactory {
    struct Socials {
        string twitter;
        string telegram;
        string discord;
        string website;
        string farcaster;
    }

    struct TokenParams {
        string name;
        string symbol;
        string logo;
        string description;
        Socials socials;
        address creatorFeeRecipient;
        uint16 creatorTaxBps;
        bool buybackEnabled;
        bytes32 expectedEconomics;
        bytes32 salt;
    }

    function owner() external view returns (address);
    function setWhitelistedLauncher(address launcher, bool allowed) external;
    function launchFee() external view returns (uint256);
    function hookOf(address token) external view returns (address);
    function launchTokenInstant(
        TokenParams calldata params,
        uint256 launchConfigId,
        address pairToken,
        uint256 devBuyQuote,
        uint256 minDevBuyOut
    ) external payable returns (address token, uint256 positionId);
}

/// @dev MAXXING and another launchpad's live contracts on one fork of Robinhood Chain, every call measured the same way.
///      Run with `--isolate` so each call is its own transaction (cold storage, refunds applied). Both launch at the same
///      starting market cap of 1.689 of the native coin, so both pools follow the same price curve.
contract CompareForkTest is Deploy, Test {
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant STATE_VIEW = 0xF3334192D15450CdD385c8B70e03f9A6bD9E673b;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    bytes32 internal constant ADAPTER_ID = keccak256("MAXXING_V4_ADAPTER");
    IOtherFactory internal constant OTHER = IOtherFactory(0x134216dE473810945cD63d6c874e7a5c42E64ced);
    uint256 internal constant START_CAP = 1.689 ether;
    uint256 internal constant BUY = 0.05 ether;

    Deployment internal d;
    PoolSwapTest internal swapper;
    address internal trader = address(uint160(uint256(keccak256("compare trader"))));
    address internal other = address(uint160(uint256(keccak256("compare other"))));

    function setUp() public {
        string memory rpc = vm.envOr("RH_RPC", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        // A pinned block (`RH_BLOCK`) makes the numbers repeatable and lets Foundry cache the fork state on disk.
        uint256 pinned = vm.envOr("RH_BLOCK", uint256(0));
        if (pinned == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, pinned);
        ProtocolConfig memory config;
        config.owner = makeAddr("owner");
        config.treasury = makeAddr("treasury");
        config.socialVerifier = makeAddr("verifier");
        config.poolManager = POOL_MANAGER;
        config.stateView = STATE_VIEW;
        config.usdAsset = USDG;
        config.v3Factory = V3_FACTORY;
        config.wrappedNative = WETH;
        config.pveSigner = makeAddr("pve signer");
        config.fallbackNativePerUsd = vm.envOr("RH_NATIVE_PER_USD", uint256(470_000_000_000_000));
        config.jobGas = vm.envOr("JOB_GAS", uint256(JOB_GAS));
        config.socialClaimWindow = 3 days;
        config.takeoverVotingPeriod = 3 days;
        config.takeoverExecutionWindow = 2 days;
        config.takeoverProposerCooldown = 7 days;
        d = _deployAll(config, address(this), address(this));
        swapper = new PoolSwapTest(IPoolManager(POOL_MANAGER));
        vm.deal(trader, 1_000 ether);
        vm.deal(other, 1_000 ether);
    }

    function _gas() internal view returns (uint256) {
        return vm.lastCallGas().gasTotalUsed;
    }

    /// @dev A launch that states its start cap directly, so no pool is read to price it (the other launchpad uses a fixed tick).
    function _cfg(uint16 fee, bytes memory moduleConfig) internal pure returns (LaunchFactory.LaunchConfig memory) {
        return LaunchFactory.LaunchConfig(
            address(0), fee, TypeIds.UNIFIED, ADAPTER_ID, 2_800 ether, address(0), "", moduleConfig, 0, 0, abi.encode(START_CAP), bytes32(0)
        );
    }

    function _token(string memory symbol) internal pure returns (LaunchFactory.TokenConfig memory) {
        return LaunchFactory.TokenConfig("Compare Token", symbol, "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi");
    }

    /// @dev Two-lane module config; the payout lane is split evenly over `wallets` Creator Wallets (none when `payout` is 0).
    function _lanesN(uint16 payout, uint16 reward, uint256 wallets, bytes32 identity) internal pure returns (bytes memory) {
        uint256 count = payout == 0 || identity != bytes32(0) ? 0 : wallets;
        address[] memory recipients = new address[](count);
        uint16[] memory shares = new uint16[](count);
        uint16 left = 10_000;
        for (uint256 i; i < count; ++i) {
            recipients[i] = makeAddrFor(string.concat("creator wallet ", vm.toString(i)));
            shares[i] = i + 1 == count ? left : uint16(10_000 / count);
            left -= shares[i];
        }
        return abi.encode(MarketModule.Config(payout, reward, identity, recipients, shares));
    }

    function _lanes(uint16 payout, uint16 reward) internal pure returns (bytes memory) {
        return _lanesN(payout, reward, 1, bytes32(0));
    }

    function makeAddrFor(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(label)))));
    }

    function _swapBuy(PoolKey memory key, address who, uint256 amount) internal returns (uint256) {
        vm.prank(who);
        swapper.swap{value: amount}(
            key, SwapParams(true, -int256(amount), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        );
        return _gas();
    }

    function _swapSell(PoolKey memory key, address who, uint256 amount) internal returns (uint256) {
        vm.prank(who);
        swapper.swap(key, SwapParams(false, -int256(amount), TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false, false), "");
        return _gas();
    }

    function _swapBuyExactOut(PoolKey memory key, address who, uint256 tokensOut, uint256 maxIn) internal returns (uint256) {
        vm.prank(who);
        swapper.swap{value: maxIn}(
            key, SwapParams(true, int256(tokensOut), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        );
        return _gas();
    }

    function _swapSellExactOut(PoolKey memory key, address who, uint256 quoteOut) internal returns (uint256) {
        vm.prank(who);
        swapper.swap(key, SwapParams(false, int256(quoteOut), TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false, false), "");
        return _gas();
    }

    function _buy(address token, address who, uint256 amount) internal returns (uint256) {
        vm.prank(who);
        d.router.buyExactInput{value: amount}(token, amount, 1, who, block.timestamp, address(0));
        return _gas();
    }

    function _next() internal {
        vm.warp(vm.getBlockTimestamp() + 2);
    }

    // ---------------------------------------------------------------- MAXXING

    /// @dev Launches, trades and transfers on one market kind, and prints the gas of each.
    function _run(string memory label, string memory symbol, uint16 fee, bytes memory moduleConfig) internal {
        console.log(label);
        vm.prank(trader);
        (address token,) = d.factory.launch(_token(symbol), _cfg(fee, moduleConfig));
        console.log("   launch                                        ", _gas());

        vm.warp(vm.getBlockTimestamp() + 10);
        console.log("   first buy of the market, our router            ", _buy(token, trader, BUY));
        _next();
        console.log("   repeat buy, existing holder                    ", _buy(token, trader, BUY));
        _next();
        address fresh = makeAddr("first-time buyer");
        vm.deal(fresh, 10 ether);
        console.log("   buy by a first-time holder                     ", _buy(token, fresh, BUY));

        uint256[] memory used = new uint256[](60);
        for (uint256 i; i < 60; ++i) {
            _next();
            used[i] = _buy(token, i % 2 == 0 ? trader : other, BUY);
        }
        _report("   60 buys (fee jobs ride inside)", used);

        uint256 held = ERC20(token).balanceOf(trader);
        vm.prank(trader);
        ERC20(token).approve(address(d.router), type(uint256).max);
        _next();
        vm.prank(trader);
        d.router.sellExactInput(token, held / 10, 1, trader, block.timestamp);
        console.log("   sell, our router                               ", _gas());

        _next();
        vm.prank(trader);
        d.router.buyExactOutput{value: 1 ether}(token, 1_000_000 ether, 1 ether, trader, block.timestamp, address(0));
        console.log("   exact-output buy, our router                   ", _gas());
        _next();
        vm.prank(trader);
        d.router.sellExactOutput(token, 0.01 ether, held / 2, trader, block.timestamp);
        console.log("   exact-output sell, our router                  ", _gas());

        _next();
        vm.prank(trader);
        ERC20(token).transfer(makeAddr("new holder"), held / 20);
        console.log("   transfer to a new holder                       ", _gas());
        _next();
        vm.prank(trader);
        ERC20(token).transfer(makeAddr("new holder"), held / 20);
        console.log("   transfer to an existing holder                 ", _gas());
    }

    function test_maxxing_plain() public {
        _run("MAXXING PLAIN (no creator fee)", "PLAIN", 0, "");
    }

    function test_maxxing_walletsOnly() public {
        _run("MAXXING CREATOR WALLETS ONLY, 1 wallet (2% fee)", "WAL", 200, _lanes(10_000, 0));
    }

    function test_maxxing_wallets5Only() public {
        _run("MAXXING CREATOR WALLETS ONLY, 5 wallets (2% fee)", "WAL5", 200, _lanesN(10_000, 0, 5, bytes32(0)));
    }

    function test_maxxing_rewardsOnly() public {
        _run("MAXXING HOLDER REWARDS ONLY (2% fee)", "REW", 200, _lanes(0, 10_000));
    }

    function test_maxxing_halfWalletsHalfHolders() public {
        _run("MAXXING HALF WALLETS (3), HALF HOLDERS (2% fee)", "HALF", 200, _lanesN(5_000, 5_000, 3, bytes32(0)));
    }

    function test_maxxing_socialHandle() public {
        _run("MAXXING SOCIAL HANDLE 50/50, handle not yet claimed (2% fee)", "SOC", 200, _lanesN(5_000, 5_000, 0, keccak256("@compare")));
    }

    /// @dev A Creator Wallets market whose manager hands the creator share to holders: the token turns its holder rewards
    ///      on at that moment, holders from before the switch earn, and the switch cannot be made twice.
    function test_maxxing_switchToHolders() public {
        console.log("MAXXING CREATOR WALLETS, THEN THE ONE-WAY SWITCH TO HOLDERS");
        vm.prank(trader);
        (address token,) = d.factory.launch(_token("SW"), _cfg(200, _lanes(10_000, 0)));
        MarketModule module = MarketModule(payable(d.marketCore.market(token).module));
        vm.warp(vm.getBlockTimestamp() + 10);
        _buy(token, trader, BUY);
        _next();
        _buy(token, other, 1 ether);
        _next();
        uint256 held = ERC20(token).balanceOf(trader);
        vm.prank(trader);
        ERC20(token).transfer(other, held / 20);
        console.log("   before: transfer to an existing holder         ", _gas());
        _next();
        console.log("   before: repeat buy                             ", _buy(token, trader, BUY));
        assertFalse(RewardBase(token).rewardsOn(), "rewards are off before the switch");

        vm.warp(vm.getBlockTimestamp() + 25 hours);
        vm.prank(trader);
        module.giveCreatorShareToHolders();
        console.log("   the switch itself                              ", _gas());
        assertTrue(RewardBase(token).rewardsOn(), "rewards are on after the switch");
        assertEq(module.manager(), address(0), "nothing is left to manage");
        vm.prank(trader);
        vm.expectRevert();
        module.giveCreatorShareToHolders();

        _next();
        vm.prank(trader);
        ERC20(token).transfer(other, held / 20);
        console.log("   after: transfer to an existing holder          ", _gas());
        uint256 before = other.balance;
        uint256[] memory used = new uint256[](40);
        for (uint256 i; i < 40; ++i) {
            _next();
            used[i] = _buy(token, trader, BUY);
        }
        _report("   after: 40 buys (holder payouts ride inside)", used);
        uint256 earned = other.balance - before + RewardBase(token).withdrawable(0, other);
        console.log("   a holder from before the switch earned (wei)   ", earned);
        assertGt(earned, 0, "a holder who bought before the switch earns after it");
    }

    function test_maxxing_launchAndBuy() public {
        vm.prank(trader);
        d.router.launchAndBuy{value: 0.0015 ether}(_token("LAB"), _cfg(0, ""), 0.0015 ether, 1, block.timestamp, address(0));
        console.log("MAXXING launch + 0.0015 creator buy, plain         ", _gas());
        vm.prank(other);
        d.router.launchAndBuy{value: 0.0015 ether}(
            _token("LABW"), _cfg(200, _lanes(10_000, 0)), 0.0015 ether, 1, block.timestamp, address(0)
        );
        console.log("MAXXING launch + 0.0015 creator buy, creator wallets", _gas());
        vm.prank(other);
        d.router.launchAndBuy{value: 0.0015 ether}(
            _token("LABH"), _cfg(200, _lanes(5_000, 5_000)), 0.0015 ether, 1, block.timestamp, address(0)
        );
        console.log("MAXXING launch + 0.0015 creator buy, half wallets/holders", _gas());
    }

    function test_maxxing_plain_sameSwapContract() public {
        vm.prank(trader);
        (address token,) = d.factory.launch(_token("GEN"), _cfg(0, ""));
        PoolKey memory key = d.adapter.poolKey(token);
        vm.warp(vm.getBlockTimestamp() + 10);
        console.log("MAXXING first buy, generic swap contract             ", _swapBuy(key, trader, BUY));
        _next();
        console.log("MAXXING repeat buy, generic swap contract            ", _swapBuy(key, trader, BUY));
        uint256 held = ERC20(token).balanceOf(trader);
        vm.prank(trader);
        ERC20(token).approve(address(swapper), type(uint256).max);
        _next();
        console.log("MAXXING sell, generic swap contract                  ", _swapSell(key, trader, held / 10));
        _next();
        console.log("MAXXING exact-output buy, generic swap contract      ", _swapBuyExactOut(key, trader, 1_000_000 ether, 1 ether));
        _next();
        console.log("MAXXING exact-output sell, generic swap contract     ", _swapSellExactOut(key, trader, 0.01 ether));
    }

    // ---------------------------------------------------------------- the other launchpad, live contracts

    function _otherParams(bool buyback, uint256 salt) internal pure returns (IOtherFactory.TokenParams memory p) {
        p.name = "Compare Token";
        p.symbol = "CMP";
        p.logo = "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi";
        p.description = "A token launched to compare gas between two launchpads on the same chain fork.";
        p.socials = IOtherFactory.Socials("https://x.com/comparetoken", "https://t.me/comparetoken", "", "https://comparetoken.example", "");
        p.buybackEnabled = buyback;
        p.salt = bytes32(salt);
    }

    function _allow(address launcher) internal {
        address owner_ = OTHER.owner();
        vm.prank(owner_);
        OTHER.setWhitelistedLauncher(launcher, true);
    }

    function test_other_launchAndTrade() public {
        _allow(trader);
        uint256 fee = OTHER.launchFee();
        console.log("OTHER (live contracts)");
        vm.prank(trader);
        (address token,) = OTHER.launchTokenInstant{value: fee}(_otherParams(false, 1), 0, address(0), 0, 0);
        console.log("   launch                                        ", _gas());

        PoolKey memory key = PoolKey(Currency.wrap(address(0)), Currency.wrap(token), 0, 200, IHooks(OTHER.hookOf(token)));
        vm.warp(vm.getBlockTimestamp() + 10);
        console.log("   first buy of the market, generic swap contract ", _swapBuy(key, trader, BUY));
        _next();
        console.log("   repeat buy, existing holder                    ", _swapBuy(key, trader, BUY));
        _next();
        address fresh = makeAddr("first-time buyer");
        vm.deal(fresh, 10 ether);
        console.log("   buy by a first-time holder                     ", _swapBuy(key, fresh, BUY));

        uint256[] memory used = new uint256[](60);
        for (uint256 i; i < 60; ++i) {
            _next();
            used[i] = _swapBuy(key, i % 2 == 0 ? trader : other, BUY);
        }
        _report("   60 buys (fees wait for the operator's sweep)", used);

        uint256 held = ERC20(token).balanceOf(trader);
        vm.prank(trader);
        ERC20(token).approve(address(swapper), type(uint256).max);
        _next();
        console.log("   sell                                           ", _swapSell(key, trader, held / 10));
        _next();
        console.log("   exact-output buy                               ", _swapBuyExactOut(key, trader, 1_000_000 ether, 1 ether));
        _next();
        console.log("   exact-output sell                              ", _swapSellExactOut(key, trader, 0.01 ether));

        _next();
        vm.prank(trader);
        ERC20(token).transfer(makeAddr("new holder"), held / 20);
        console.log("   transfer to a new holder                       ", _gas());
        _next();
        vm.prank(trader);
        ERC20(token).transfer(makeAddr("new holder"), held / 20);
        console.log("   transfer to an existing holder                 ", _gas());
    }

    function test_other_launchWithBuy() public {
        _allow(trader);
        uint256 fee = OTHER.launchFee();
        vm.prank(trader);
        OTHER.launchTokenInstant{value: fee + 0.0015 ether}(_otherParams(false, 2), 0, address(0), 0.0015 ether, 1);
        console.log("OTHER launch + 0.0015 creator buy, buyback off     ", _gas());
        vm.prank(trader);
        OTHER.launchTokenInstant{value: fee + 0.0015 ether}(_otherParams(true, 3), 0, address(0), 0.0015 ether, 1);
        console.log("OTHER launch + 0.0015 creator buy, buyback on      ", _gas());
    }

    function _report(string memory label, uint256[] memory used) internal pure {
        uint256 n = used.length;
        for (uint256 i = 1; i < n; ++i) {
            uint256 v = used[i];
            uint256 j = i;
            while (j > 0 && used[j - 1] > v) {
                used[j] = used[j - 1];
                --j;
            }
            used[j] = v;
        }
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            sum += used[i];
        }
        console.log(label);
        console.log("      min / median", used[0], used[n / 2]);
        console.log("      90th / max  ", used[n * 9 / 10], used[n - 1]);
        console.log("      average     ", sum / n);
    }
}
