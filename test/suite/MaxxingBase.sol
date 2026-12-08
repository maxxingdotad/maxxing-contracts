// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {StateView} from "@uniswap/v4-periphery/src/lens/StateView.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {LaunchFactory} from "../../src/core/LaunchFactory.sol";
import {TypeIds} from "../../src/libraries/TypeIds.sol";
import {MarketModule} from "../../src/modules/MarketModule.sol";

/// @dev A plain quote token anyone can mint, with a chosen number of decimals.
contract QuoteToken is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory symbol_, uint8 decimals_) ERC20(symbol_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Shared fixture of the tests. It runs the real deploy script, so every test exercises what a deploy builds.
///      With `RH_RPC` set the protocol is deployed on a fork of Robinhood Chain against the live PoolManager; without it, on a
///      PoolManager deployed in the test. The same tests run in both modes.
abstract contract MaxxingBase is Deploy, Test {
    address internal constant RH_POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant RH_STATE_VIEW = 0xF3334192D15450CdD385c8B70e03f9A6bD9E673b;
    address internal constant RH_USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant RH_WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant RH_V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;

    bytes32 internal constant ADAPTER_ID = keccak256("MAXXING_V4_ADAPTER");
    /// @dev Default starting market cap, in the quote's base units (native coin: 1.689 of it).
    uint256 internal constant START_CAP = 1.689 ether;
    uint256 internal constant TOTAL_SUPPLY = 1_000_000_000 ether;

    Deployment internal d;
    IPoolManager internal manager;
    PoolSwapTest internal swapper;
    /// @dev An 18-decimal and a 6-decimal quote token, usable as a market's quote (open quotes are on).
    QuoteToken internal quote18;
    QuoteToken internal quote6;
    bool internal forked;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal verifier = makeAddr("verifier");
    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal creatorWallet = makeAddr("creator wallet");
    uint256 internal pveSignerKey = uint256(keccak256("pve signer"));

    function setUp() public virtual {
        _deployProtocol();
    }

    function _deployProtocol() internal {
        ProtocolConfig memory config = _protocolConfig();
        d = _deployAll(config, address(this), address(this));
        manager = IPoolManager(config.poolManager);
        swapper = new PoolSwapTest(manager);
        quote18 = new QuoteToken("Q18", 18);
        quote6 = new QuoteToken("Q6", 6);
        address[4] memory wallets = [creator, alice, bob, carol];
        for (uint256 i; i < wallets.length; ++i) {
            vm.deal(wallets[i], 1_000_000 ether);
            quote18.mint(wallets[i], 1e30);
            quote6.mint(wallets[i], 1e24);
        }
        // Launches are refused in the block the deploy ran in on some paths; start every test a little later.
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.roll(vm.getBlockNumber() + 10);
    }

    /// @dev Override to change the deploy inputs of one test contract.
    function _protocolConfig() internal virtual returns (ProtocolConfig memory config) {
        string memory rpc = vm.envOr("RH_RPC", string(""));
        config.owner = owner;
        config.treasury = treasury;
        config.socialVerifier = verifier;
        config.pveSigner = vm.addr(pveSignerKey);
        config.jobGas = vm.envOr("JOB_GAS", uint256(JOB_GAS));
        config.socialClaimWindow = 3 days;
        config.takeoverVotingPeriod = 3 days;
        config.takeoverExecutionWindow = 2 days;
        config.takeoverProposerCooldown = 7 days;
        if (bytes(rpc).length != 0) {
            // A pinned block (`RH_BLOCK`) lets Foundry keep the fork's state on disk, so a full run does not flood the RPC.
            uint256 pinned = vm.envOr("RH_BLOCK", uint256(0));
            if (pinned == 0) vm.createSelectFork(rpc);
            else vm.createSelectFork(rpc, pinned);
            forked = true;
            config.poolManager = RH_POOL_MANAGER;
            config.stateView = RH_STATE_VIEW;
            config.usdAsset = RH_USDG;
            config.v3Factory = RH_V3_FACTORY;
            config.wrappedNative = RH_WETH;
            config.fallbackNativePerUsd = vm.envOr("RH_NATIVE_PER_USD", uint256(470_000_000_000_000));
        } else {
            PoolManager local = new PoolManager(address(this));
            config.poolManager = address(local);
            config.stateView = address(new StateView(local));
            config.usdAsset = address(new QuoteToken("USD", 6));
            config.fallbackNativePerUsd = 470_000_000_000_000;
        }
    }

    // ---------------------------------------------------------------- launch inputs

    function _token(string memory symbol) internal pure returns (LaunchFactory.TokenConfig memory) {
        return LaunchFactory.TokenConfig("Test Token", symbol, "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi");
    }

    /// @dev A launch that states its start cap directly, so no pool is read to price it.
    function _cfgFor(address quote, uint256 startCap, uint16 fee, bytes memory moduleConfig)
        internal
        pure
        returns (LaunchFactory.LaunchConfig memory)
    {
        return LaunchFactory.LaunchConfig(
            quote, fee, TypeIds.UNIFIED, ADAPTER_ID, 2_800 ether, address(0), "", moduleConfig, 0, 0, abi.encode(startCap), bytes32(0)
        );
    }

    /// @dev A native-coin launch at the default start cap.
    function _cfg(uint16 fee, bytes memory moduleConfig) internal pure returns (LaunchFactory.LaunchConfig memory) {
        return _cfgFor(address(0), START_CAP, fee, moduleConfig);
    }

    /// @dev Module config splitting the creator fee over the two lanes (basis points of the fee, summing to 10,000). A payout
    ///      share is paid to `creatorWallet`.
    function _lanes(uint16 payout, uint16 reward) internal view returns (bytes memory) {
        address[] memory recipients = new address[](payout == 0 ? 0 : 1);
        uint16[] memory shares = new uint16[](payout == 0 ? 0 : 1);
        if (payout != 0) (recipients[0], shares[0]) = (creatorWallet, 10_000);
        return abi.encode(MarketModule.Config(payout, reward, bytes32(0), recipients, shares));
    }

    function _launch(address who, string memory symbol, LaunchFactory.LaunchConfig memory config) internal returns (address token) {
        vm.prank(who);
        (token,) = d.factory.launch(_token(symbol), config);
    }

    /// @dev A plain native-coin market with no creator fee, launched by `creator`, already past the launch block and second.
    function _launchPlain(string memory symbol) internal returns (address token) {
        token = _launch(creator, symbol, _cfg(0, ""));
        _pastLaunchLimits();
    }

    /// @dev A native-coin market with a 2% creator fee split over the two lanes, already past the launch block and second.
    function _launchLanes(string memory symbol, uint16 payout, uint16 reward) internal returns (address token) {
        token = _launch(creator, symbol, _cfg(200, _lanes(payout, reward)));
        _pastLaunchLimits();
    }

    function _module(address token) internal view returns (MarketModule) {
        return MarketModule(payable(d.marketCore.market(token).module));
    }

    // ---------------------------------------------------------------- time

    /// @dev Moves past the launch block and the launch second (the name is kept from when launch limits also ended here).
    function _pastLaunchLimits() internal {
        _skip(1 hours);
    }

    /// @dev Next block, a couple of seconds later.
    function _next() internal {
        _skip(2);
    }

    function _skip(uint256 secondsAhead) internal {
        vm.warp(vm.getBlockTimestamp() + secondsAhead);
        vm.roll(vm.getBlockNumber() + 1);
    }

    // ---------------------------------------------------------------- trades through the router

    function _buy(address token, address who, uint256 amountIn) internal returns (uint256 tokensOut) {
        address quote = d.marketCore.market(token).quote;
        uint256 before = ERC20(token).balanceOf(who);
        if (quote == address(0)) {
            vm.prank(who);
            d.router.buyExactInput{value: amountIn}(token, amountIn, 1, who, block.timestamp, address(0));
        } else {
            vm.prank(who);
            ERC20(quote).approve(address(d.router), type(uint256).max);
            vm.prank(who);
            d.router.buyExactInput(token, amountIn, 1, who, block.timestamp, address(0));
        }
        tokensOut = ERC20(token).balanceOf(who) - before;
    }

    function _sell(address token, address who, uint256 amountIn) internal returns (uint256 quoteOut) {
        address quote = d.marketCore.market(token).quote;
        uint256 before = _quoteBalance(quote, who);
        vm.prank(who);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(who);
        d.router.sellExactInput(token, amountIn, 1, who, block.timestamp);
        quoteOut = _quoteBalance(quote, who) - before;
    }

    function _quoteBalance(address quote, address who) internal view returns (uint256) {
        return quote == address(0) ? who.balance : ERC20(quote).balanceOf(who);
    }

    // ---------------------------------------------------------------- trades through a generic swap contract (native-coin markets)

    function _swapBuy(address token, address who, uint256 amountIn) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        swapper.swap{value: amountIn}(
            key, SwapParams(true, -int256(amountIn), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        );
    }

    function _swapSell(address token, address who, uint256 amountIn) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        ERC20(token).approve(address(swapper), type(uint256).max);
        vm.prank(who);
        swapper.swap(key, SwapParams(false, -int256(amountIn), TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false, false), "");
    }

    function _swapBuyExactOut(address token, address who, uint256 tokensOut, uint256 maxIn) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        swapper.swap{value: maxIn}(
            key, SwapParams(true, int256(tokensOut), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        );
    }

    function _swapSellExactOut(address token, address who, uint256 quoteOut) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        ERC20(token).approve(address(swapper), type(uint256).max);
        vm.prank(who);
        swapper.swap(key, SwapParams(false, int256(quoteOut), TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false, false), "");
    }

    receive() external payable virtual {}
}
