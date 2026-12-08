// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {LaunchFactory} from "../src/core/LaunchFactory.sol";
import {LaunchRegistry} from "../src/core/LaunchRegistry.sol";
import {MarketCore} from "../src/core/MarketCore.sol";
import {FeeLedger} from "../src/fees/FeeLedger.sol";
import {ReferralRegistry} from "../src/fees/ReferralRegistry.sol";
import {CommunityTakeover} from "../src/governance/CommunityTakeover.sol";
import {LaunchCurve} from "../src/launch/LaunchCurve.sol";
import {PoolDiscoveryValuation} from "../src/launch/PoolDiscoveryValuation.sol";
import {MarketLens} from "../src/lens/MarketLens.sol";
import {MarketQuoter} from "../src/lens/MarketQuoter.sol";
import {ProfileLens} from "../src/lens/ProfileLens.sol";
import {TypeIds} from "../src/libraries/TypeIds.sol";
import {MaxxingHook} from "../src/market/MaxxingHook.sol";
import {CreatorLock} from "../src/market/CreatorLock.sol";
import {MaxxingRouter} from "../src/market/MaxxingRouter.sol";
import {UniswapV4Adapter} from "../src/market/UniswapV4Adapter.sol";
import {MarketModule} from "../src/modules/MarketModule.sol";
import {PvEToken} from "../src/tokens/PvEToken.sol";
import {SameAddress} from "../src/tokens/SameAddress.sol";
import {PveConfirmations} from "../src/tokens/PveConfirmations.sol";
import {PveTokenDeployer} from "../src/tokens/PveTokenDeployer.sol";
import {MarketTokenDeployer} from "../src/tokens/TokenDeployers.sol";
import {PveChains} from "./pve/PveChains.sol";
import {PveRoutes} from "./pve/PveRoutes.sol";

/// @title Deploy
/// @notice Deploys and wires the MAXXING EVM contracts with the same settings on every chain.
/// @dev Run with Foundry against one chain at a time. The deployer holds ownership during the deploy and, unless
///      `KEEP_OWNERSHIP` is set, hands every owned contract to `OWNER` at the end. Chain-specific inputs are read from the
///      environment (see `_readConfig`); the deployed addresses are written to `deployments/<chain id>.env` on broadcast.
contract Deploy is Script {
    /// @dev Registry id of the Uniswap v4 adapter.
    bytes32 internal constant V4_ADAPTER_ID = keccak256("MAXXING_V4_ADAPTER");
    /// @dev Tick spacing of every market pool.
    int24 internal constant TICK_SPACING = 60;
    /// @dev Gas each market job may use. Identical on every chain; measured from the peak job plus a safety margin.
    uint256 internal constant JOB_GAS = 550_000;
    /// @dev Bits 0..3 allow creator fees of 0%, 1%, 2%, or 3%.
    uint8 internal constant PROJECT_FEES_0_TO_3 = 0x0F;
    /// @dev 1% (100 bps) platform fee on every launch with a creator fee. `FeeLedger` offers 50% of it (0.50%) to the three
    ///      referral levels and credits the rest to the treasury.
    uint16 internal constant PLATFORM_FEE_BPS = 100;
    /// @dev 0.1% (10 bps) platform fee on a launch with a 0% creator fee: the factory's built-in default, checked by `VerifyDeploy`.
    uint16 internal constant NO_CREATOR_FEE_PLATFORM_FEE_BPS = 10;
    /// @dev The hook's permissions, encoded in the low bits of its address.
    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
    /// @dev Salt of the `SameAddress` placer, and the name in the Omnichain deployer's salt (with `PVE_DEPLOYER_VERSION`).
    bytes32 internal constant SAME_ADDRESS_SALT = keccak256("MAXXING_SAME_ADDRESS");
    string internal constant PVE_DEPLOYER_SALT_NAME = "MAXXING_PVE_TOKEN_DEPLOYER";

    /// @dev Chain-specific deployment inputs, read from the environment by `_readConfig`. `payoutMinimumUsd` is in USD with 18
    ///      decimals; zero keeps the factory's default. `socialClaimWindow` is the Social Handle hold time in seconds. The
    ///      takeover periods are in seconds.
    struct ProtocolConfig {
        address owner;
        bool keepOwnership;
        address treasury;
        address socialVerifier;
        address poolManager;
        address stateView;
        address usdAsset;
        address v3Factory;
        address wrappedNative;
        address pveSigner;
        uint256 payoutMinimumUsd;
        uint256 fallbackNativePerUsd;
        uint256 jobGas;
        uint64 socialClaimWindow;
        uint48 takeoverVotingPeriod;
        uint48 takeoverExecutionWindow;
        uint48 takeoverProposerCooldown;
    }

    /// @dev The contracts one deploy creates. `pveTokens` is zero on a chain without Omnichain support.
    struct Deployment {
        LaunchFactory factory;
        MarketCore marketCore;
        LaunchRegistry registry;
        MaxxingHook hook;
        UniswapV4Adapter adapter;
        MaxxingRouter router;
        FeeLedger ledger;
        ReferralRegistry referrals;
        CommunityTakeover takeover;
        LaunchCurve curves;
        PoolDiscoveryValuation valuation;
        PveTokenDeployer pveTokens;
        MarketTokenDeployer marketTokens;
        MarketModule marketModule;
        MarketLens lens;
        ProfileLens profileLens;
        MarketQuoter quoter;
        CreatorLock creatorLock;
    }

    /// @dev Entry point. Broadcasts with `PRIVATE_KEY`, deploys everything and writes the deployment file. Unless
    ///      `KEEP_OWNERSHIP` is set, `OWNER` must be a wallet other than the deployer.
    function run() external returns (Deployment memory d) {
        ProtocolConfig memory config = _readConfig();
        uint256 key = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(key);
        if (!config.keepOwnership) {
            require(config.owner != address(0) && config.owner != deployer, "OWNER must be a wallet other than the deployer");
        }
        vm.startBroadcast(key);
        d = _deployAll(config, deployer, CREATE2_FACTORY);
        vm.stopBroadcast();
        _write(config, d);
    }

    /// @dev Reads the chain's settings from the environment. Defaults: Social Handle hold time 3 days, takeover voting 3 days,
    ///      execution window 2 days and proposer cooldown 7 days. `PAYOUT_MINIMUM_USD` is in whole dollars.
    function _readConfig() internal view returns (ProtocolConfig memory config) {
        config.keepOwnership = vm.envOr("KEEP_OWNERSHIP", false);
        config.owner = config.keepOwnership ? vm.envOr("OWNER", address(0)) : vm.envAddress("OWNER");
        config.treasury = vm.envAddress("TREASURY");
        config.socialVerifier = vm.envAddress("SOCIAL_VERIFIER");
        config.poolManager = vm.envAddress("POOL_MANAGER");
        config.stateView = vm.envAddress("STATE_VIEW");
        config.usdAsset = vm.envAddress("USD_ASSET");
        config.v3Factory = vm.envOr("V3_FACTORY", address(0));
        config.wrappedNative = vm.envOr("WRAPPED_NATIVE", address(0));
        config.pveSigner = vm.envOr("PVE_SIGNER", address(0));
        config.payoutMinimumUsd = vm.envOr("PAYOUT_MINIMUM_USD", uint256(0)) * 1 ether;
        config.fallbackNativePerUsd = vm.envUint("FALLBACK_NATIVE_PER_USD_WEI");
        config.jobGas = JOB_GAS;
        config.socialClaimWindow = uint64(vm.envOr("SOCIAL_CLAIM_WINDOW", uint256(3 days)));
        config.takeoverVotingPeriod = uint48(vm.envOr("TAKEOVER_VOTING_PERIOD", uint256(3 days)));
        config.takeoverExecutionWindow = uint48(vm.envOr("TAKEOVER_EXECUTION_WINDOW", uint256(2 days)));
        config.takeoverProposerCooldown = uint48(vm.envOr("TAKEOVER_PROPOSER_COOLDOWN", uint256(7 days)));
    }

    /// @dev Deploys and wires every contract, registers the launch types, and, unless `keepOwnership` is set, hands ownership to
    ///      `config.owner`. `operator` is the temporary owner; `create2Deployer` mines the hook address.
    function _deployAll(ProtocolConfig memory config, address operator, address create2Deployer)
        internal
        virtual
        returns (Deployment memory d)
    {
        d.factory = new LaunchFactory(operator);
        d.marketCore = new MarketCore(operator, address(d.factory));
        d.registry = new LaunchRegistry(operator);
        d.valuation = new PoolDiscoveryValuation(operator, config.stateView, config.usdAsset);
        if (config.v3Factory != address(0) && config.wrappedNative != address(0)) {
            d.valuation.configureV3(config.v3Factory, config.wrappedNative);
        }
        (uint256 nativePerUsd, bool live) = _liveNativePerUsd(d.valuation);
        if (!live) nativePerUsd = config.fallbackNativePerUsd;
        // The rate is the reference under every native-quote market's payout floor, fixed per market at launch, and a pool read at
        // deploy time can be a dust pool at any price. The live read is used only when it agrees with the reviewed chain file
        // within half either way; otherwise the deploy stops, so the file is refreshed or the pool is looked at first.
        _requireNear(nativePerUsd, config.fallbackNativePerUsd);
        d.valuation.setFallbackRate(address(0), nativePerUsd);
        console2.log(
            live ? "gas coin priced from the chain's pools; wei per dollar:" : "no pool prices the gas coin; chain file's wei per dollar:",
            nativePerUsd
        );
        d.curves = new LaunchCurve(address(d.valuation));

        d.hook = _deployHook(config.poolManager, d.marketCore, operator, create2Deployer, config.jobGas);
        d.adapter = new UniswapV4Adapter(operator, IPoolManager(config.poolManager), address(d.hook), TICK_SPACING);
        d.adapter.configureFactory(address(d.factory));
        d.referrals = new ReferralRegistry(operator);
        d.ledger = new FeeLedger(operator, address(d.hook), d.referrals, config.treasury);
        d.creatorLock = new CreatorLock(d.factory, d.marketCore);
        d.router = new MaxxingRouter(d.factory, d.marketCore, IPoolManager(config.poolManager), d.referrals, d.creatorLock, d.adapter);
        d.hook.configure(d.ledger, address(d.adapter), address(d.router));
        d.hook.setTrustedRouter(address(d.router), true);
        if (config.payoutMinimumUsd != 0) d.factory.setHolderPayoutMinimumUsd(config.payoutMinimumUsd);
        d.referrals.setAuthorizedBinder(address(d.router), true);
        d.takeover = new CommunityTakeover(
            d.marketCore, d.creatorLock, config.takeoverVotingPeriod, config.takeoverExecutionWindow, config.takeoverProposerCooldown
        );
        // The token implementation keeps the protocol addresses in its code, so it is built once everything it names exists.
        d.marketTokens = new MarketTokenDeployer(
            address(d.factory),
            address(d.adapter),
            config.poolManager,
            address(d.hook),
            address(d.ledger),
            address(d.router),
            address(d.takeover)
        );

        d.factory
            .configure(
                LaunchFactory.Wiring({
                    marketCore: d.marketCore,
                    registry: d.registry,
                    curves: d.curves,
                    poolManager: config.poolManager,
                    tokenDeployer: address(d.marketTokens)
                }),
                address(d.router)
            );

        _registerTypes(config, d);
        d.lens = new MarketLens(d.marketCore, d.ledger, d.referrals);
        d.profileLens = new ProfileLens(d.marketCore, d.ledger, d.creatorLock, d.takeover);
        d.quoter = new MarketQuoter(d.router);

        d.pveTokens = _deployPve(config, d, create2Deployer);
        if (address(d.pveTokens) != address(0)) _enablePve(config, d);
        if (!config.keepOwnership) _handOver(config.owner, operator, d);
    }

    /// @dev Stops the deploy when `live` is more than 50% above or below `reviewed`, the chain file's rate.
    function _requireNear(uint256 live, uint256 reviewed) internal pure {
        require(reviewed != 0, "FALLBACK_NATIVE_PER_USD_WEI is not set");
        require(live * 2 >= reviewed && live <= reviewed * 3 / 2, "the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI");
    }

    /// @dev The native coin's price from the chain's pools, in wei per dollar. `live` is true only when a pool or the stable
    ///      price gave it; a failed read leaves both values zero.
    function _liveNativePerUsd(PoolDiscoveryValuation valuation) private view returns (uint256 nativePerUsd, bool live) {
        try valuation.priceInfo(address(0), 1 ether) returns (uint256 amount, PoolDiscoveryValuation.Source source, uint128) {
            live = amount != 0 && (source == PoolDiscoveryValuation.Source.Pool || source == PoolDiscoveryValuation.Source.Stable);
            nativePerUsd = amount;
        } catch {}
    }

    /// @dev Deploys `MaxxingHook` at an address whose low bits encode its permissions, found by mining a CREATE2 salt.
    function _deployHook(address poolManager, MarketCore marketCore, address operator, address create2Deployer, uint256 jobGas)
        private
        returns (MaxxingHook hook)
    {
        bytes memory args = abi.encode(operator, poolManager, marketCore, jobGas);
        (address expected, bytes32 salt) = HookMiner.find(create2Deployer, HOOK_FLAGS, type(MaxxingHook).creationCode, args);
        hook = new MaxxingHook{salt: salt}(operator, IPoolManager(poolManager), marketCore, jobGas);
        require(address(hook) == expected, "hook address mismatch");
    }

    /// @dev Deploys the Omnichain token deployer at the same address on every chain. Returns zero when no signer is set or the
    ///      chain is not in the route table. A test endpoint from the environment replaces the mainnet route.
    function _deployPve(ProtocolConfig memory config, Deployment memory d, address create2Deployer) private returns (PveTokenDeployer) {
        uint32 local = PveChains.eidOf(block.chainid);
        address testEndpoint = vm.envOr("PVE_TEST_ENDPOINT", address(0));
        if (testEndpoint != address(0)) {
            address[] memory testVerifiers = new address[](1);
            testVerifiers[0] = vm.envAddress("PVE_TEST_VERIFIER");
            PveTokenDeployer.Route memory testRoute = PveTokenDeployer.Route(
                testEndpoint,
                vm.envAddress("PVE_TEST_SEND_LIB"),
                vm.envAddress("PVE_TEST_RECEIVE_LIB"),
                vm.envAddress("PVE_TEST_EXECUTOR"),
                1,
                1,
                testVerifiers
            );
            return _samePlace(
                create2Deployer, abi.encode(address(d.factory), config.treasury, testRoute, _pveImplementation(config, d, testEndpoint))
            );
        }
        if (config.pveSigner == address(0) || local == 0) return PveTokenDeployer(address(0));
        PveTokenDeployer.Route memory route = _mainnetRoute(local);
        _checkRoute(route, local);
        return
            _samePlace(
                create2Deployer, abi.encode(address(d.factory), config.treasury, route, _pveImplementation(config, d, route.endpoint))
            );
    }

    /// @dev The Omnichain token implementation, which keeps this chain's protocol addresses in its code.
    function _pveImplementation(ProtocolConfig memory config, Deployment memory d, address endpoint) private returns (address) {
        return address(
            new PvEToken(
                endpoint,
                config.treasury,
                address(d.factory),
                address(d.adapter),
                config.poolManager,
                address(d.hook),
                address(d.ledger),
                address(d.router),
                address(d.takeover)
            )
        );
    }

    /// @dev Builds this chain's LayerZero route from the route table, the confirmation table and the verifier list.
    function _mainnetRoute(uint32 local) internal pure returns (PveTokenDeployer.Route memory out) {
        PveRoutes.Route memory route = PveRoutes.route(local);
        out.endpoint = route.endpoint;
        out.sendLibrary = route.sendLibrary;
        out.receiveLibrary = route.receiveLibrary;
        out.executor = route.executor;
        out.confirmations = PveConfirmations.forChain(local);
        out.verifierThreshold = PveChains.verifierThreshold();
        out.verifiers = PveChains.verifiers(local, 0);
    }

    /// @dev The route table in script/pve is kept by hand, and the PvE deployer it configures is immutable and must sit at one
    ///      address on every chain, so a wrong row cannot be fixed later without moving every chain's tokens. Before anything is
    ///      deployed, the row is checked against this chain: the endpoint has code and is this chain's own (its `eid` matches),
    ///      both libraries are registered with that endpoint, and the executor and every verifier have code.
    function _checkRoute(PveTokenDeployer.Route memory route, uint32 local) private view {
        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(route.endpoint);
        // Zero would mean "LayerZero's default", which LayerZero can change, against the promise that the bridge is fixed.
        require(route.confirmations != 0, "this chain has no PvE block-confirmation count");
        require(route.endpoint.code.length != 0, "PvE endpoint has no code");
        require(endpoint.eid() == local, "PvE endpoint belongs to another chain");
        require(endpoint.isRegisteredLibrary(route.sendLibrary), "PvE send library is not registered with the endpoint");
        require(endpoint.isRegisteredLibrary(route.receiveLibrary), "PvE receive library is not registered with the endpoint");
        require(route.executor.code.length != 0, "PvE executor has no code");
        for (uint256 i; i < route.verifiers.length; ++i) {
            require(route.verifiers[i].code.length != 0, "a PvE verifier has no code");
        }
    }

    /// @dev Deploys the Omnichain token deployer through `SameAddress`, itself placed by CREATE2, so the deployer's address depends
    ///      only on the deploying wallet and the salt, not on its constructor arguments.
    function _samePlace(address create2Deployer, bytes memory args) private returns (PveTokenDeployer) {
        address expected = _sameAddressPlacer(create2Deployer);
        SameAddress same = expected.code.length != 0 ? SameAddress(expected) : new SameAddress{salt: SAME_ADDRESS_SALT}();
        require(address(same) == expected, "same-address deployer mismatch");
        bytes32 salt = _pveDeployerSalt();
        return PveTokenDeployer(same.deploy(salt, abi.encodePacked(type(PveTokenDeployer).creationCode, args)));
    }

    /// @dev Where `SameAddress` sits on every chain: CREATE2 by `create2Deployer` with `SAME_ADDRESS_SALT`.
    function _sameAddressPlacer(address create2Deployer) internal view returns (address) {
        return vm.computeCreate2Address(SAME_ADDRESS_SALT, keccak256(type(SameAddress).creationCode), create2Deployer);
    }

    /// @dev The deploy wallet's salt for the Omnichain deployer, from `PVE_DEPLOYER_VERSION` (default "2").
    function _pveDeployerSalt() internal view returns (bytes32) {
        return keccak256(abi.encode(PVE_DEPLOYER_SALT_NAME, vm.envOr("PVE_DEPLOYER_VERSION", string("2"))));
    }

    /// @dev Deploys the fee module implementation and registers the adapter, the listed quotes (native coin and the chain's USD
    ///      stablecoin, with open quotes on) and the single-chain launch type in the registry.
    function _registerTypes(ProtocolConfig memory config, Deployment memory d) private {
        d.marketModule = new MarketModule(
            d.marketCore,
            address(d.hook),
            address(d.ledger),
            address(d.takeover),
            d.adapter,
            config.socialVerifier,
            config.socialClaimWindow,
            d.factory
        );
        LaunchRegistry registry = d.registry;
        registry.setAdapter(V4_ADAPTER_ID, address(d.adapter));
        registry.setListedQuote(address(0), true);
        registry.setListedQuote(config.usdAsset, true);
        registry.setOpenQuotes(true);
        registry.setTokenType(
            TypeIds.UNIFIED,
            LaunchRegistry.TokenType(
                address(d.marketModule),
                PLATFORM_FEE_BPS,
                PROJECT_FEES_0_TO_3,
                registry.TOKEN_UNIFIED(),
                false,
                true,
                address(d.marketTokens)
            )
        );
    }

    /// @dev Sets the Omnichain signer and registers the Omnichain launch type.
    function _enablePve(ProtocolConfig memory config, Deployment memory d) private {
        d.factory.setPveSigner(config.pveSigner);
        d.registry
            .setTokenType(
                TypeIds.OMNICHAIN,
                LaunchRegistry.TokenType(
                    address(d.marketModule),
                    PLATFORM_FEE_BPS,
                    PROJECT_FEES_0_TO_3,
                    d.registry.TOKEN_PVE(),
                    false,
                    true,
                    address(d.pveTokens)
                )
            );
    }

    /// @dev Transfers every owned contract from `operator` to `owner` and checks each transfer.
    function _handOver(address owner, address operator, Deployment memory d) private {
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
            require(owned[i].owner() == operator, "contract not held by the deployer");
            owned[i].transferOwnership(owner);
            require(owned[i].owner() == owner, "ownership handover failed");
        }
    }

    /// @dev Logs the deployed addresses and, on broadcast, writes them to `<DEPLOYMENTS_DIR>/<chain id>.env`. The directory must
    ///      be `deployments` or below `deployments/rehearsal/`.
    function _write(ProtocolConfig memory config, Deployment memory d) private {
        string memory lines = string.concat(
            _line("CHAIN_ID", address(0), vm.toString(block.chainid)),
            _line("START_BLOCK", address(0), vm.toString(block.number)),
            _line("LAUNCH_FACTORY", address(d.factory), ""),
            _line("LAUNCH_REGISTRY", address(d.registry), ""),
            _line("MARKET_CORE", address(d.marketCore), ""),
            _line("MAXXING_HOOK", address(d.hook), ""),
            _line("MAXXING_ROUTER", address(d.router), ""),
            _line("V4_ADAPTER", address(d.adapter), ""),
            _line("FEE_LEDGER", address(d.ledger), ""),
            _line("REFERRALS", address(d.referrals), "")
        );
        lines = string.concat(
            lines,
            _line("MARKET_MODULE", address(d.marketModule), ""),
            _line("TAKEOVER", address(d.takeover), ""),
            _line("CURVES", address(d.curves), ""),
            _line("VALUATION", address(d.valuation), ""),
            _line("PVE_TOKEN_DEPLOYER", address(d.pveTokens), ""),
            _line("MARKET_TOKEN_DEPLOYER", address(d.marketTokens), ""),
            _line("MARKET_LENS", address(d.lens), ""),
            _line("PROFILE_LENS", address(d.profileLens), ""),
            _line("MARKET_QUOTER", address(d.quoter), ""),
            _line("CREATOR_LOCK", address(d.creatorLock), "")
        );
        lines = string.concat(
            lines,
            _line("POOL_MANAGER", config.poolManager, ""),
            _line("STATE_VIEW", config.stateView, ""),
            _line("USD_ASSET", config.usdAsset, "")
        );
        console2.log(lines);
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            string memory dir = vm.envOr("DEPLOYMENTS_DIR", string("deployments"));
            require(
                keccak256(bytes(dir)) == keccak256("deployments") || _startsWith(dir, "deployments/rehearsal/"),
                "DEPLOYMENTS_DIR must be deployments or under deployments/rehearsal/"
            );
            vm.writeFile(string.concat(dir, "/", vm.toString(block.chainid), ".env"), lines);
        }
    }

    /// @dev True when `text` begins with `prefix` and is longer than it.
    function _startsWith(string memory text, string memory prefix) private pure returns (bool) {
        bytes memory t = bytes(text);
        bytes memory p = bytes(prefix);
        if (t.length <= p.length) return false;
        for (uint256 i; i < p.length; ++i) {
            if (t[i] != p[i]) return false;
        }
        return true;
    }

    /// @dev One `NAME=value` line of the deployment file: `value` when given, otherwise `account`.
    function _line(string memory name, address account, string memory value) private pure returns (string memory) {
        return string.concat(name, "=", bytes(value).length != 0 ? value : vm.toString(account), "\n");
    }
}
