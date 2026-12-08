// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateView} from "@uniswap/v4-periphery/src/lens/StateView.sol";
import {PveChains} from "../../../script/pve/PveChains.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev Fixture of the three-chain omnichain tests. It forks Ethereum, Base and Robinhood Chain at pinned blocks, runs the real deploy
///      script on each from this test contract, and launches one omnichain coin on all three with the real LayerZero endpoints and
///      message libraries. Tests skip when `ETH_RPC`, `BASE_RPC` or `RH_RPC` is not set. Blocks can be changed with `ETH_BLOCK`,
///      `BASE_BLOCK` and `RH_BLOCK`.
///      Each fork keeps its own clock here (`nets[i].time` and `.number`): `_use` selects a fork and sets that clock, so what one
///      chain does never moves another chain's time.
abstract contract OmniBase is MaxxingBase {
    uint256 internal constant ETH = 0;
    uint256 internal constant BASE = 1;
    uint256 internal constant RH = 2;
    uint256 internal constant CHAINS = 3;

    uint256 internal constant ETH_BLOCK_DEFAULT = 26_538_230;
    uint256 internal constant BASE_BLOCK_DEFAULT = 64_867_660;
    uint256 internal constant RH_BLOCK_DEFAULT = 127_684_150;

    /// @dev Creator fee of the test coin: 2%, split half to a Creator Wallet and half to holder rewards, so the token has the
    ///      REWARDS and VOTES features.
    uint16 internal constant COIN_FEE = 200;
    string internal constant COIN_SYMBOL = "OMNI";

    struct Net {
        uint256 fork;
        uint256 chainId;
        uint32 eid;
        uint256 time;
        uint256 number;
        address endpoint;
        address poolManager;
        address stateView;
    }

    /// @dev Everything `launchPve` takes, for one chain.
    struct Req {
        LaunchFactory.TokenConfig tc;
        LaunchFactory.LaunchConfig cfg;
        uint32[] peerEids;
        bytes32[] peers;
        uint256 deadline;
    }

    Net[3] internal nets;
    Deployment[3] internal deps;
    bytes32[3] internal marketIds;
    /// @dev The coin: one address on all three chains.
    address internal coin;

    function setUp() public virtual override {
        string[3] memory rpcs = [vm.envOr("ETH_RPC", string("")), vm.envOr("BASE_RPC", string("")), vm.envOr("RH_RPC", string(""))];
        for (uint256 i; i < CHAINS; ++i) {
            if (bytes(rpcs[i]).length == 0) vm.skip(true);
        }
        uint256[3] memory blocks =
            [vm.envOr("ETH_BLOCK", ETH_BLOCK_DEFAULT), vm.envOr("BASE_BLOCK", BASE_BLOCK_DEFAULT), vm.envOr("RH_BLOCK", RH_BLOCK_DEFAULT)];
        uint256[3] memory chainIds = [uint256(1), 8453, 4663];
        for (uint256 i; i < CHAINS; ++i) {
            nets[i].fork = vm.createFork(rpcs[i], blocks[i]);
            vm.selectFork(nets[i].fork);
            require(block.chainid == chainIds[i], "the RPC is not the expected chain");
            nets[i].chainId = chainIds[i];
            nets[i].eid = PveChains.eidOf(chainIds[i]);
            nets[i].endpoint = PveChains.endpointOf(chainIds[i]);
            ProtocolConfig memory config = _config(i);
            nets[i].poolManager = config.poolManager;
            nets[i].stateView = config.stateView;
            deps[i] = _deployAll(config, address(this), address(this));
            // Launches are refused in the block the deploy ran in on some paths; start a little later.
            nets[i].time = vm.getBlockTimestamp() + 1 hours;
            nets[i].number = vm.getBlockNumber() + 10;
            _use(i);
            address[4] memory wallets = [creator, alice, bob, carol];
            for (uint256 w; w < wallets.length; ++w) {
                vm.deal(wallets[w], 1_000 ether);
            }
        }
        // One deployer address on every chain is what makes one token address possible.
        require(address(deps[BASE].pveTokens) == address(deps[ETH].pveTokens), "the omnichain deployer differs: Base vs Ethereum");
        require(address(deps[RH].pveTokens) == address(deps[ETH].pveTokens), "the omnichain deployer differs: Robinhood vs Ethereum");
        _launchCoinEverywhere();
    }

    // ---------------------------------------------------------------- per-chain deploy inputs

    /// @dev Chain facts copied from `script/chains/<chain>.env`. The pool manager, state view, USD asset, v3 factory and wrapped
    ///      native coin are Uniswap Labs' deployments on each chain.
    function _config(uint256 i) internal view returns (ProtocolConfig memory c) {
        c.owner = owner;
        c.treasury = treasury;
        c.socialVerifier = verifier;
        c.pveSigner = vm.addr(pveSignerKey);
        c.jobGas = JOB_GAS;
        c.socialClaimWindow = 3 days;
        c.takeoverVotingPeriod = 3 days;
        c.takeoverExecutionWindow = 2 days;
        c.takeoverProposerCooldown = 7 days;
        c.fallbackNativePerUsd = 601_077_000_000_000;
        if (i == ETH) {
            c.poolManager = 0x000000000004444c5dc75cB358380D2e3dE08A90;
            c.stateView = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
            c.usdAsset = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
            c.v3Factory = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
            c.wrappedNative = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
            c.payoutMinimumUsd = 20 ether;
        } else if (i == BASE) {
            c.poolManager = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
            c.stateView = 0xA3c0c9b65baD0b08107Aa264b0f3dB444b867A71;
            c.usdAsset = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
            c.v3Factory = 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;
            c.wrappedNative = 0x4200000000000000000000000000000000000006;
            c.payoutMinimumUsd = 1 ether;
        } else {
            c.poolManager = RH_POOL_MANAGER;
            c.stateView = RH_STATE_VIEW;
            c.usdAsset = RH_USDG;
            c.v3Factory = RH_V3_FACTORY;
            c.wrappedNative = RH_WETH;
            c.payoutMinimumUsd = 1 ether;
        }
    }

    // ---------------------------------------------------------------- forks and clocks

    /// @dev Selects chain `i`'s fork and sets its clock.
    function _use(uint256 i) internal {
        vm.selectFork(nets[i].fork);
        vm.warp(nets[i].time);
        vm.roll(nets[i].number);
    }

    /// @dev Moves chain `i`'s clock forward and selects it.
    function _tick(uint256 i, uint256 secondsAhead) internal {
        nets[i].time += secondsAhead;
        nets[i].number += 1;
        _use(i);
    }

    // ---------------------------------------------------------------- launching the coin

    function _omniConfig(uint16 fee, bytes memory moduleConfig) internal pure returns (LaunchFactory.LaunchConfig memory c) {
        c = _cfgFor(address(0), START_CAP, fee, moduleConfig);
        c.typeId = TypeIds.OMNICHAIN;
        c.startingMarketCapUsd = 1_500 ether;
    }

    function _allEids() internal view returns (uint32[] memory eids) {
        eids = new uint32[](CHAINS);
        for (uint256 i; i < CHAINS; ++i) {
            eids[i] = nets[i].eid;
        }
    }

    /// @dev The address the coin by `creator` with this symbol and fee gets. It depends on the creator, name, symbol, fee, the
    ///      per-chain supply and the list of chains, never on a chain's own addresses.
    function _predict(uint256 i, string memory symbol, uint16 fee) internal returns (address) {
        _use(i);
        LaunchFactory.TokenConfig memory tc = _token(symbol);
        bytes32 salt = keccak256(abi.encode(creator, tc.name, tc.symbol, fee));
        return deps[i].pveTokens.predict(tc.name, tc.symbol, TOTAL_SUPPLY, _allEids(), salt);
    }

    /// @dev The launch of the coin on chain `i`: the other two chains are its peers, each at the coin's own address.
    function _request(uint256 i, string memory symbol, uint16 fee, bytes memory moduleConfig) internal returns (Req memory r) {
        address predicted = _predict(i, symbol, fee);
        r.tc = _token(symbol);
        r.cfg = _omniConfig(fee, moduleConfig);
        r.peerEids = new uint32[](CHAINS - 1);
        r.peers = new bytes32[](CHAINS - 1);
        uint256 k;
        for (uint256 j; j < CHAINS; ++j) {
            if (j == i) continue;
            r.peerEids[k] = nets[j].eid;
            r.peers[k] = bytes32(uint256(uint160(predicted)));
            ++k;
        }
        r.deadline = nets[i].time + 1 hours;
    }

    /// @dev The approval of the factory signer for `r` on chain `i`: it binds that chain's id and factory.
    function _approval(uint256 i, Req memory r) internal returns (bytes memory) {
        _use(i);
        bytes32 digest = deps[i].factory.pveDigest(creator, r.tc, r.cfg, r.peerEids, r.peers, r.deadline);
        (uint8 v, bytes32 rr, bytes32 s) = vm.sign(pveSignerKey, digest);
        return abi.encodePacked(rr, s, v);
    }

    function _submit(uint256 i, Req memory r, bytes memory approval) internal returns (address token, bytes32 marketId) {
        _use(i);
        vm.prank(creator);
        (token, marketId) = deps[i].factory.launchPve(r.tc, r.cfg, r.peerEids, r.peers, r.deadline, approval);
    }

    /// @dev Launches the test coin on each chain with its own approval, then moves each chain past the launch limits.
    function _launchCoinEverywhere() internal {
        bytes memory moduleConfig = _lanes(5_000, 5_000);
        for (uint256 i; i < CHAINS; ++i) {
            Req memory r = _request(i, COIN_SYMBOL, COIN_FEE, moduleConfig);
            (address token, bytes32 marketId) = _submit(i, r, _approval(i, r));
            if (i == 0) coin = token;
            require(token == coin, "the coin got a different address on another chain");
            marketIds[i] = marketId;
            _tick(i, 1 hours);
        }
    }

    // ---------------------------------------------------------------- trading and reading

    function _omniBuy(uint256 i, address who, uint256 amountIn) internal returns (uint256 tokensOut) {
        _use(i);
        uint256 before = PvEToken(coin).balanceOf(who);
        vm.prank(who);
        deps[i].router.buyExactInput{value: amountIn}(coin, amountIn, 1, who, vm.getBlockTimestamp(), address(0));
        tokensOut = PvEToken(coin).balanceOf(who) - before;
        _tick(i, 2);
    }

    function _balanceOn(uint256 i, address who) internal returns (uint256) {
        _use(i);
        return PvEToken(coin).balanceOf(who);
    }

    function _poolSqrtPrice(uint256 i) internal returns (uint160 sqrtPrice) {
        _use(i);
        (sqrtPrice,,,) = StateView(nets[i].stateView).getSlot0(PoolId.wrap(marketIds[i]));
    }

    function _poolLiquidity(uint256 i) internal returns (uint128) {
        _use(i);
        return StateView(nets[i].stateView).getLiquidity(PoolId.wrap(marketIds[i]));
    }

    function _addr(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }
}
