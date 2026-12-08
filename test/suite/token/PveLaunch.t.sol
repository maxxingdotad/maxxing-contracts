// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MessagingFee} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchRegistry} from "../../../src/core/LaunchRegistry.sol";
import {LaunchCurve} from "../../../src/launch/LaunchCurve.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {MaxxingBase} from "../MaxxingBase.sol";
import {PveMockEndpoint} from "./PveBase.sol";

/// @dev The signed omnichain launch through the real factory, with a mock LayerZero endpoint on the Base chain id.
contract PveLaunchTest is MaxxingBase {
    uint32 internal constant ETH_EID = 30_101;
    uint32 internal constant SOL_EID = 30_168;
    uint32 internal constant BASE_EID = 30_184;

    PveMockEndpoint internal endpoint;
    PveTokenDeployer internal pve;
    PvEToken internal implementation;
    bytes32 internal solanaPeer = keccak256("solana store account");

    function setUp() public override {
        super.setUp();
        endpoint = new PveMockEndpoint(BASE_EID);
        implementation = new PvEToken(
            address(endpoint),
            treasury,
            address(d.factory),
            address(d.adapter),
            address(manager),
            address(d.hook),
            address(d.ledger),
            address(d.router),
            address(d.takeover)
        );
        address[] memory verifiers = new address[](2);
        verifiers[0] = address(0x11);
        verifiers[1] = address(0x22);
        PveTokenDeployer.Route memory route =
            PveTokenDeployer.Route(address(endpoint), address(0x33), address(0x44), address(0x55), 1, 2, verifiers);
        pve = new PveTokenDeployer(address(d.factory), treasury, route, address(implementation));
        vm.startPrank(owner);
        d.factory.setPveSigner(vm.addr(pveSignerKey));
        d.registry
            .setTokenType(
                TypeIds.OMNICHAIN,
                LaunchRegistry.TokenType(address(d.marketModule), 100, 0x0F, d.registry.TOKEN_PVE(), false, true, address(pve))
            );
        vm.stopPrank();
    }

    function _pveConfig(uint16 fee, bytes memory moduleConfig) internal pure returns (LaunchFactory.LaunchConfig memory config) {
        config = _cfgFor(address(0), START_CAP, fee, moduleConfig);
        config.typeId = TypeIds.OMNICHAIN;
        config.startingMarketCapUsd = 1_500 ether;
    }

    function _chainEids() internal pure returns (uint32[] memory eids) {
        eids = new uint32[](3);
        (eids[0], eids[1], eids[2]) = (ETH_EID, SOL_EID, BASE_EID);
    }

    function _peerEids() internal pure returns (uint32[] memory eids) {
        eids = new uint32[](2);
        (eids[0], eids[1]) = (ETH_EID, SOL_EID);
    }

    /// @dev The peers a launch by `who` of this coin must name: the coin's own address on Ethereum, a store account on Solana.
    function _peers(address who, string memory symbol, uint16 fee) internal view returns (bytes32[] memory peers) {
        LaunchFactory.TokenConfig memory tokenConfig = _token(symbol);
        bytes32 salt = keccak256(abi.encode(who, tokenConfig.name, tokenConfig.symbol, fee));
        peers = new bytes32[](2);
        peers[0] = bytes32(uint256(uint160(pve.predict(tokenConfig.name, tokenConfig.symbol, TOTAL_SUPPLY, _chainEids(), salt))));
        peers[1] = solanaPeer;
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signed(address who, string memory symbol, LaunchFactory.LaunchConfig memory config, uint256 deadline, uint256 key)
        internal
        view
        returns (bytes memory)
    {
        return _sign(
            key, d.factory.pveDigest(who, _token(symbol), config, _peerEids(), _peers(who, symbol, config.projectFeeBps), deadline)
        );
    }

    /// @dev Signs and sends a launch by `who`, and returns whether it went through with the raw return or revert data.
    function _tryLaunchPve(address who, string memory symbol, LaunchFactory.LaunchConfig memory config)
        internal
        returns (bool ok, bytes memory data)
    {
        return _tryLaunchPveBy(who, symbol, config, vm.getBlockTimestamp() + 60);
    }

    function _tryLaunchPveBy(address who, string memory symbol, LaunchFactory.LaunchConfig memory config, uint256 deadline)
        internal
        returns (bool ok, bytes memory data)
    {
        bytes memory signature = _signed(who, symbol, config, deadline, pveSignerKey);
        bytes32[] memory peers = _peers(who, symbol, config.projectFeeBps);
        bytes memory call = abi.encodeCall(LaunchFactory.launchPve, (_token(symbol), config, _peerEids(), peers, deadline, signature));
        vm.prank(who);
        (ok, data) = address(d.factory).call(call);
    }

    /// @dev A launch that must succeed; the raw revert data is bubbled up when it does not.
    function _launchPve(address who, string memory symbol, LaunchFactory.LaunchConfig memory config) internal returns (PvEToken) {
        (bool ok, bytes memory data) = _tryLaunchPve(who, symbol, config);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(data, 0x20), mload(data))
            }
        }
        (address token,) = abi.decode(data, (address, bytes32));
        return PvEToken(token);
    }

    /// @dev An omnichain token reports the coin-wide supply (the chain supply times the number of chains), so the factory checks
    ///      only the amount minted to the adapter for it (`LaunchFactory._deployToken`). The launch must go through although
    ///      `totalSupply()` is three times the launch supply, and the adapter must receive exactly the launch supply. The same
    ///      check on a single-chain token (total supply equal to the launch supply) is not tested here: it needs a token
    ///      deployer that mints a different supply, and the factory takes its single-chain deployer from its fixed wiring.
    function test_anOmnichainLaunchPassesTheSupplyCheckWithTheCoinWideSupply() public {
        LaunchFactory.TokenConfig memory tokenConfig = _token("PVD0");
        bytes32 salt = keccak256(abi.encode(creator, tokenConfig.name, tokenConfig.symbol, uint16(0)));
        address predicted = pve.predict(tokenConfig.name, tokenConfig.symbol, TOTAL_SUPPLY, _chainEids(), salt);
        vm.expectEmit(true, true, false, true, predicted);
        emit IERC20.Transfer(address(0), address(d.adapter), TOTAL_SUPPLY);
        (bool ok, bytes memory data) = _tryLaunchPve(creator, "PVD0", _pveConfig(0, ""));
        assertTrue(ok, "a correctly signed omnichain launch goes through");
        (address token,) = abi.decode(data, (address, bytes32));
        assertEq(token, predicted);
        assertEq(PvEToken(token).totalSupply(), 3 * TOTAL_SUPPLY, "the token reports the coin-wide supply");
        assertEq(PvEToken(token).localSupply(), TOTAL_SUPPLY);
        assertEq(PvEToken(token).balanceOf(address(manager)) + PvEToken(token).balanceOf(address(d.adapter)), TOTAL_SUPPLY);
    }

    // ---------------------------------------------------------------- a signed launch

    function test_omnichainLaunchMakesATokenWithTheBridgeFixed() public {
        PvEToken token = _launchPve(creator, "PVE", _pveConfig(0, ""));
        assertEq(token.peers(ETH_EID), _peers(creator, "PVE", 0)[0]);
        assertEq(token.peers(ETH_EID), bytes32(uint256(uint160(address(token)))), "an EVM peer is the coin itself");
        assertEq(token.peers(SOL_EID), solanaPeer);
        assertEq(token.owner(), address(0));
        assertEq(endpoint.delegates(address(token)), address(0));
        assertEq(token.totalSupply(), 3 * TOTAL_SUPPLY);
        assertEq(token.localSupply(), TOTAL_SUPPLY);
        assertEq(token.chainCount(), 3);
        assertEq(d.marketCore.market(address(token)).typeId, TypeIds.OMNICHAIN);
        assertEq(d.marketCore.market(address(token)).creator, creator);
        assertEq(token.features(), 0);
        assertEq(token.module(), address(0));
    }

    function test_omnichainLaunchSupplyGoesToThePoolAndTheFeesPickTheFeatures() public {
        PvEToken wallets = _launchPve(creator, "PVW", _pveConfig(200, _lanes(10_000, 0)));
        assertEq(wallets.features(), 2);
        assertEq(wallets.takeover(), address(d.takeover));
        assertEq(wallets.module(), d.marketCore.market(address(wallets)).module);
        PvEToken rewards = _launchPve(creator, "PVR", _pveConfig(200, _lanes(0, 10_000)));
        assertEq(rewards.features(), 1);
        assertTrue(rewards.rewardsOn());
        assertEq(rewards.balanceOf(address(manager)) + rewards.balanceOf(address(d.adapter)), TOTAL_SUPPLY);
        assertEq(rewards.eligibleSupply(), 0);
    }

    function test_omnichainBridgeFeeReceiverIsTheTreasuryAndEarnsNothing() public {
        PvEToken token = _launchPve(creator, "PVT", _pveConfig(200, _lanes(0, 10_000)));
        assertEq(token.bridgeFeeTo(), treasury);
        assertTrue(token.rewardExcluded(treasury));
    }

    function test_omnichainMarketTradesAndItsTokensCanBeBridged() public {
        PvEToken token = _launchPve(creator, "PVB", _pveConfig(0, ""));
        _pastLaunchLimits();
        uint256 out = _buy(address(token), alice, 1 ether);
        assertGt(out, 0);
        SendParam memory param = SendParam(SOL_EID, bytes32(uint256(uint160(bob))), out / 2, 0, "", "", "");
        vm.prank(alice);
        token.send{value: 1}(param, MessagingFee(1, 0), alice);
        assertEq(endpoint.sends(), 1);
        assertEq(token.balanceOf(treasury), (out / 2 / 1e12 * 1e12 * 20 / 10_000) / 1e12 * 1e12);
        _next();
        assertGt(_sell(address(token), alice, token.balanceOf(alice)), 0);
    }

    function test_omnichainCoinCannotBeLaunchedTwiceByTheSameCreator() public {
        _launchPve(creator, "PVD", _pveConfig(0, ""));
        LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
        uint256 deadline = vm.getBlockTimestamp() + 60;
        bytes memory signature = _signed(creator, "PVD", config, deadline, pveSignerKey);
        bytes32[] memory peers = _peers(creator, "PVD", 0);
        vm.prank(creator);
        vm.expectRevert();
        d.factory.launchPve(_token("PVD"), config, _peerEids(), peers, deadline, signature);
    }

    function test_omnichainAnotherCreatorGetsAnotherAddressForTheSameNameAndSymbol() public {
        PvEToken mine = _launchPve(creator, "PVN", _pveConfig(0, ""));
        PvEToken yours = _launchPve(alice, "PVN", _pveConfig(0, ""));
        assertTrue(address(mine) != address(yours));
    }

    // ---------------------------------------------------------------- the signature

    function test_aSignatureFromAnotherKeyIsRefused() public {
        LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
        uint256 deadline = vm.getBlockTimestamp() + 60;
        bytes memory signature = _signed(creator, "PVS", config, deadline, uint256(keccak256("not the signer")));
        bytes32[] memory peers = _peers(creator, "PVS", 0);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidPeerSignature.selector);
        d.factory.launchPve(_token("PVS"), config, _peerEids(), peers, deadline, signature);
    }

    function test_theDeadlineIsInclusiveAndAnExpiredSignatureIsRefused() public {
        LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
        // At the deadline second the signature still counts: whatever stops the launch afterwards is not the signature.
        (bool ok, bytes memory data) = _tryLaunchPveBy(creator, "PVE1", config, vm.getBlockTimestamp());
        assertTrue(ok || bytes4(data) != LaunchFactory.InvalidPeerSignature.selector, "accepted at the deadline");
        // One second later it does not.
        (ok, data) = _tryLaunchPveBy(creator, "PVE2", config, vm.getBlockTimestamp() - 1);
        assertFalse(ok);
        assertEq(bytes4(data), LaunchFactory.InvalidPeerSignature.selector);
    }

    function test_aSignatureCannotBeUsedForAnotherCreatorOrChangedPeers() public {
        LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
        uint256 deadline = vm.getBlockTimestamp() + 60;
        bytes memory signature = _signed(creator, "PVC", config, deadline, pveSignerKey);
        bytes32[] memory peers = _peers(creator, "PVC", 0);
        vm.prank(alice);
        vm.expectRevert(LaunchFactory.InvalidPeerSignature.selector);
        d.factory.launchPve(_token("PVC"), config, _peerEids(), peers, deadline, signature);
        peers[1] = keccak256("a store account the signer never saw");
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidPeerSignature.selector);
        d.factory.launchPve(_token("PVC"), config, _peerEids(), peers, deadline, signature);
    }

    function test_noSignerMeansNoOmnichainLaunch() public {
        vm.prank(owner);
        d.factory.setPveSigner(address(0));
        LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
        uint256 deadline = vm.getBlockTimestamp() + 60;
        bytes memory signature = _signed(creator, "PVZ", config, deadline, pveSignerKey);
        bytes32[] memory peers = _peers(creator, "PVZ", 0);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidPeerSignature.selector);
        d.factory.launchPve(_token("PVZ"), config, _peerEids(), peers, deadline, signature);
    }

    // ---------------------------------------------------------------- launch rules of the omnichain type

    function test_everyChainStartsAtTheOneFixedStartingMarketCap() public {
        uint256[3] memory others = [uint256(3_000 ether), 1_499 ether, 50_000 ether];
        for (uint256 i; i < others.length; ++i) {
            LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
            config.startingMarketCapUsd = others[i];
            uint256 deadline = vm.getBlockTimestamp() + 60;
            bytes memory signature = _signed(creator, "PVM", config, deadline, pveSignerKey);
            bytes32[] memory peers = _peers(creator, "PVM", 0);
            vm.prank(creator);
            vm.expectRevert(LaunchCurve.InvalidStartingMarketCap.selector);
            d.factory.launchPve(_token("PVM"), config, _peerEids(), peers, deadline, signature);
        }
    }

    function test_anOmnichainLaunchMustStateItsStartCap() public {
        LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
        config.quotePrice = "";
        config.targetPin = abi.encode(uint256(type(uint128).max), uint256(10_000));
        uint256 deadline = vm.getBlockTimestamp() + 60;
        bytes memory signature = _signed(creator, "PVP", config, deadline, pveSignerKey);
        bytes32[] memory peers = _peers(creator, "PVP", 0);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.StartCapNotStated.selector);
        d.factory.launchPve(_token("PVP"), config, _peerEids(), peers, deadline, signature);
    }

    function test_theTwoLaunchPathsAreKeptApart() public {
        // A start inside the single-chain range, so the entry's own rule (not the range) is what refuses it.
        LaunchFactory.LaunchConfig memory omnichain = _pveConfig(0, "");
        omnichain.startingMarketCapUsd = 3_000 ether;
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.WrongLaunchPath.selector);
        d.factory.launch(_token("PVX"), omnichain);

        LaunchFactory.LaunchConfig memory single = _cfg(0, "");
        single.startingMarketCapUsd = 1_500 ether;
        uint256 deadline = vm.getBlockTimestamp() + 60;
        bytes memory signature = _signed(creator, "PVX", single, deadline, pveSignerKey);
        bytes32[] memory peers = _peers(creator, "PVX", 0);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.WrongLaunchPath.selector);
        d.factory.launchPve(_token("PVX"), single, _peerEids(), peers, deadline, signature);
    }

    function test_theDirectOmnichainPathRefusesLockAndVestDurations() public {
        LaunchFactory.LaunchConfig memory config = _pveConfig(0, "");
        config.lockDuration = 1 days;
        uint256 deadline = vm.getBlockTimestamp() + 60;
        bytes memory signature = _signed(creator, "PVL", config, deadline, pveSignerKey);
        bytes32[] memory peers = _peers(creator, "PVL", 0);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launchPve(_token("PVL"), config, _peerEids(), peers, deadline, signature);
    }

    function test_theDeployerRefusesEveryCallerButTheFactory() public {
        bytes memory data = abi.encode(_peerEids(), _peers(creator, "PVY", 0), bytes32(0), uint8(0), "");
        address[3] memory callers = [owner, creator, address(d.router)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(PveTokenDeployer.NotFactory.selector);
            pve.deployToken("N", "S", callers[i], TOTAL_SUPPLY, data);
        }
    }
}
