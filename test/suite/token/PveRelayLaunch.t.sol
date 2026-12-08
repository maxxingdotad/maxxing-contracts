// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchRegistry} from "../../../src/core/LaunchRegistry.sol";
import {CreatorLockBox} from "../../../src/market/CreatorLock.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {MaxxingBase} from "../MaxxingBase.sol";
import {PveMockEndpoint} from "./PveBase.sol";

/// @dev The signed omnichain launch (`launchPveAndBuyFor`): the creator signs an order, a relayer submits it and pays the first buy.
///      Two signatures are needed: the creator's order and the factory signer's omnichain approval.
contract PveRelayLaunchTest is MaxxingBase {
    uint32 internal constant ETH_EID = 30_101;
    uint32 internal constant SOL_EID = 30_168;
    uint32 internal constant BASE_EID = 30_184;

    /// @dev Everything `launchPveAndBuyFor` takes.
    struct Request {
        LaunchFactory.TokenConfig tc;
        LaunchFactory.LaunchConfig config;
        uint32[] peerEids;
        bytes32[] peers;
        uint256 pveDeadline;
        bytes pveSig;
        MaxxingRouter.LaunchOrder order;
        bytes orderSig;
    }

    PveMockEndpoint internal endpoint;
    PveTokenDeployer internal pve;
    bytes32 internal solanaPeer = keccak256("solana store account");
    address internal signer;
    uint256 internal signerKey;
    address internal relayer;

    function setUp() public override {
        super.setUp();
        (signer, signerKey) = makeAddrAndKey("omnichain order signer");
        relayer = bob;
        endpoint = new PveMockEndpoint(BASE_EID);
        PvEToken implementation = new PvEToken(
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
        vm.deal(signer, 100 ether);
    }

    // ---------------------------------------------------------------- helpers

    function _pveConfig(uint16 fee) internal pure returns (LaunchFactory.LaunchConfig memory config) {
        config = _cfgFor(address(0), START_CAP, fee, "");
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

    /// @dev The peers a launch by `who` of this coin names: the coin's own address on Ethereum, a store account on Solana.
    function _peers(address who, string memory symbol, uint16 fee) internal view returns (bytes32[] memory peers) {
        LaunchFactory.TokenConfig memory tokenConfig = _token(symbol);
        bytes32 salt = keccak256(abi.encode(who, tokenConfig.name, tokenConfig.symbol, fee));
        peers = new bytes32[](2);
        peers[0] = bytes32(uint256(uint160(pve.predict(tokenConfig.name, tokenConfig.symbol, TOTAL_SUPPLY, _chainEids(), salt))));
        peers[1] = solanaPeer;
    }

    /// @dev The address the coin launched by `signer` gets: it depends only on creator, name, symbol and creator fee.
    function _predicted(string memory symbol, uint16 fee) internal view returns (address) {
        return address(uint160(uint256(_peers(signer, symbol, fee)[0])));
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _order(uint256 amountIn, uint256 minTokensOut, uint256 nonce) internal view returns (MaxxingRouter.LaunchOrder memory) {
        return MaxxingRouter.LaunchOrder(signer, amountIn, minTokensOut, vm.getBlockTimestamp() + 1 hours, nonce, address(0));
    }

    function _pveSign(Request memory r) internal view returns (bytes memory) {
        return _sign(pveSignerKey, d.factory.pveDigest(r.order.creator, r.tc, r.config, r.peerEids, r.peers, r.pveDeadline));
    }

    function _orderSign(Request memory r) internal view returns (bytes memory) {
        return _sign(signerKey, d.router.pveLaunchOrderDigest(r.tc, r.config, r.peerEids, r.peers, r.pveDeadline, r.order));
    }

    /// @dev A request with both signatures correct for the given launch choices and order.
    function _build(string memory symbol, LaunchFactory.LaunchConfig memory config, MaxxingRouter.LaunchOrder memory order)
        internal
        view
        returns (Request memory r)
    {
        r.tc = _token(symbol);
        r.config = config;
        r.peerEids = _peerEids();
        r.peers = _peers(order.creator, symbol, config.projectFeeBps);
        r.pveDeadline = vm.getBlockTimestamp() + 1 hours;
        r.order = order;
        r.pveSig = _pveSign(r);
        r.orderSig = _orderSign(r);
    }

    function _submit(Request memory r, uint256 value) internal returns (bool ok, bytes memory ret) {
        vm.prank(relayer);
        (ok, ret) = address(d.router).call{value: value}(
            abi.encodeCall(
                MaxxingRouter.launchPveAndBuyFor, (r.tc, r.config, r.peerEids, r.peers, r.pveDeadline, r.pveSig, r.order, r.orderSig)
            )
        );
    }

    function _ok(Request memory r, uint256 value) internal returns (address token, uint256 spent, uint256 bought) {
        (bool ok, bytes memory ret) = _submit(r, value);
        assertTrue(ok, "the signed omnichain launch goes through");
        (token, spent, bought) = abi.decode(ret, (address, uint256, uint256));
    }

    function _refused(Request memory r, uint256 value, bytes4 selector, string memory why) internal {
        uint256 markets = d.marketCore.marketCount();
        uint256 nonce = d.router.nonces(signer);
        (bool ok, bytes memory ret) = _submit(r, value);
        assertFalse(ok, why);
        assertEq(bytes4(ret), selector, why);
        assertEq(d.marketCore.marketCount(), markets, "no market was left behind");
        assertEq(d.router.nonces(signer), nonce, "the nonce was not used");
    }

    // ---------------------------------------------------------------- the launch

    function test_aSignedOmnichainOrderLaunchesForTheSignerAndTheRelayerPays() public {
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        order.referrer = alice;
        Request memory r = _build("RL1", _pveConfig(0), order);
        address predicted = _predicted("RL1", 0);
        uint256 relayerBefore = relayer.balance;
        uint256 signerBefore = signer.balance;
        vm.expectEmit(true, true, false, false, address(d.router));
        emit MaxxingRouter.LaunchAndBuy(predicted, signer, 0, 0);
        (address token, uint256 spent, uint256 bought) = _ok(r, 1 ether);

        assertEq(token, predicted, "the coin's address depends on the signer, not on the relayer");
        assertEq(spent, 1 ether);
        assertGt(bought, 0);
        assertEq(relayerBefore - relayer.balance, 1 ether, "the relayer pays the first buy");
        assertEq(signer.balance, signerBefore, "the signer pays nothing");
        assertEq(d.marketCore.market(token).creator, signer, "the creator is the signer");
        assertTrue(d.marketCore.market(token).creator != relayer, "the relayer is not the creator");
        assertEq(d.marketCore.market(token).typeId, TypeIds.OMNICHAIN);
        assertEq(PvEToken(token).balanceOf(signer), bought, "the first buy is delivered to the signer");
        assertEq(PvEToken(token).balanceOf(relayer), 0);
        assertEq(PvEToken(token).totalSupply(), 3 * TOTAL_SUPPLY);
        assertEq(d.router.nonces(signer), 1);
        assertEq(d.referrals.referrerOf(signer), alice, "the order's referrer is bound to the signer");
        assertEq(address(d.router).balance, 0);
        assertEq(PvEToken(token).balanceOf(address(d.router)), 0);
    }

    function test_aSignedOmnichainOrderCanLockTheFirstBuyForTheSigner() public {
        LaunchFactory.LaunchConfig memory config = _pveConfig(0);
        config.lockDuration = 5 days;
        config.vestDuration = 5 days;
        Request memory r = _build("RL2", config, _order(1 ether, 1, 0));
        (address token,, uint256 bought) = _ok(r, 1 ether);
        CreatorLockBox box = CreatorLockBox(payable(d.creatorLock.boxFor(token)));
        assertEq(box.creator(), signer, "the lock pays the signer, not the relayer");
        assertEq(box.amount(), bought);
        assertEq(PvEToken(token).balanceOf(address(box)), bought);
        assertEq(PvEToken(token).balanceOf(signer), 0);
        assertEq(PvEToken(token).balanceOf(relayer), 0);
        assertEq(d.marketCore.market(token).creator, signer);
    }

    function test_aVestWithoutALockIsRefusedAndALockNeedsABuy() public {
        LaunchFactory.LaunchConfig memory config = _pveConfig(0);
        config.vestDuration = 5 days;
        _refused(_build("RL3", config, _order(1 ether, 1, 0)), 1 ether, MaxxingRouter.InvalidAmount.selector, "a vest with no lock");
        config = _pveConfig(0);
        config.lockDuration = 5 days;
        _refused(_build("RL3", config, _order(0, 0, 0)), 0, MaxxingRouter.InvalidAmount.selector, "a lock with no buy");
    }

    function test_aSignedOmnichainOrderWithNoBuyJustLaunches() public {
        MaxxingRouter.LaunchOrder memory order = _order(0, 0, 0);
        order.referrer = carol;
        Request memory r = _build("RL4", _pveConfig(0), order);
        uint256 relayerBefore = relayer.balance;
        (address token, uint256 spent, uint256 bought) = _ok(r, 0);
        assertEq(token, _predicted("RL4", 0));
        assertEq(spent, 0);
        assertEq(bought, 0);
        assertEq(relayerBefore, relayer.balance, "the relayer paid nothing");
        assertEq(d.marketCore.market(token).creator, signer);
        assertEq(PvEToken(token).balanceOf(signer), 0);
        assertEq(d.router.nonces(signer), 1);
        assertEq(d.referrals.referrerOf(signer), carol);
    }

    function test_aNoBuyOrderRefusesStrayNativeCoin() public {
        Request memory r = _build("RL5", _pveConfig(0), _order(0, 0, 0));
        _refused(r, 1 wei, MaxxingRouter.InvalidAmount.selector, "value with no buy");
    }

    function test_theBuyMinimumAppliesAndAmountAndMinimumGoTogether() public {
        _refused(
            _build("RL6", _pveConfig(0), _order(1 ether, type(uint256).max, 0)),
            1 ether,
            MaxxingRouter.MinimumOutput.selector,
            "an unreachable minimum"
        );
        _refused(
            _build("RL6", _pveConfig(0), _order(1 ether, 0, 0)), 1 ether, MaxxingRouter.InvalidOrder.selector, "an amount with no minimum"
        );
        _refused(_build("RL6", _pveConfig(0), _order(0, 1, 0)), 0, MaxxingRouter.InvalidOrder.selector, "a minimum with no amount");
    }

    function test_theValueSentMustMatchTheOrderAmount() public {
        Request memory r = _build("RL7", _pveConfig(0), _order(1 ether, 1, 0));
        _refused(r, 0.5 ether, MaxxingRouter.InvalidValue.selector, "too little");
        _refused(r, 2 ether, MaxxingRouter.InvalidValue.selector, "too much");
        _ok(r, 1 ether);
    }

    // ---------------------------------------------------------------- the creator's order

    function test_aSignedOmnichainOrderCannotBeReplayed() public {
        Request memory r = _build("RL8", _pveConfig(0), _order(1 ether, 1, 0));
        _ok(r, 1 ether);
        uint256 markets = d.marketCore.marketCount();
        (bool ok, bytes memory ret) = _submit(r, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);
        assertEq(d.marketCore.marketCount(), markets);
        assertEq(d.router.nonces(signer), 1);
    }

    function test_aSignedOmnichainOrderNeedsTheCurrentNonce() public {
        _refused(_build("RL9", _pveConfig(0), _order(1 ether, 1, 1)), 1 ether, MaxxingRouter.InvalidOrder.selector, "a nonce ahead");
        _ok(_build("RL9", _pveConfig(0), _order(1 ether, 1, 0)), 1 ether);
        // The next order needs nonce 1; nonce 0 is used up.
        _refused(_build("RLA", _pveConfig(0), _order(1 ether, 1, 0)), 1 ether, MaxxingRouter.InvalidOrder.selector, "a used nonce");
        _ok(_build("RLA", _pveConfig(0), _order(1 ether, 1, 1)), 1 ether);
    }

    function test_cancellingOrdersKillsAnOmnichainOrderBelowTheNewNonce() public {
        Request memory r = _build("RLB", _pveConfig(0), _order(1 ether, 1, 0));
        vm.prank(signer);
        d.router.cancelOrders(1);
        (bool ok, bytes memory ret) = _submit(r, 1 ether);
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);
        _ok(_build("RLB", _pveConfig(0), _order(1 ether, 1, 1)), 1 ether);
    }

    function test_anOrderSignedByAnotherKeyOrWithChangedTermsIsRefused() public {
        Request memory good = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        bytes4 invalid = MaxxingRouter.InvalidOrder.selector;

        // Signed by somebody else.
        Request memory r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        (, uint256 otherKey) = makeAddrAndKey("someone else");
        r.orderSig = _sign(otherKey, d.router.pveLaunchOrderDigest(r.tc, r.config, r.peerEids, r.peers, r.pveDeadline, r.order));
        _refused(r, 1 ether, invalid, "another signer");

        // The relayer swaps the creator in the order: the signature no longer matches the creator.
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.order.creator = alice;
        _refused(r, 1 ether, invalid, "another creator");

        // The relayer changes a launch choice, the token settings, the amount, the minimum, the referrer or the order deadline.
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.config.startingMarketCapUsd += 1;
        _refused(r, 1 ether, invalid, "changed starting market cap");
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.tc = _token("RLD");
        _refused(r, 1 ether, invalid, "changed token settings");
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.order.amountIn = 2 ether;
        _refused(r, 2 ether, invalid, "bigger amount");
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.order.minTokensOut = 2;
        _refused(r, 1 ether, invalid, "other minimum");
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.order.referrer = bob;
        _refused(r, 1 ether, invalid, "other referrer");
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.order.deadline += 1;
        _refused(r, 1 ether, invalid, "later order deadline");

        // A garbage signature.
        r = _build("RLC", _pveConfig(0), _order(1 ether, 1, 0));
        r.orderSig = hex"1234";
        _refused(r, 1 ether, invalid, "garbage signature");

        // The untouched request still works.
        _ok(good, 1 ether);
    }

    function test_anOrderSignedForAnotherRouterIsRefused() public {
        Request memory r = _build("RLE", _pveConfig(0), _order(1 ether, 1, 0));
        MaxxingRouter other = new MaxxingRouter(d.factory, d.marketCore, manager, d.referrals, d.creatorLock, d.adapter);
        r.orderSig = _sign(signerKey, other.pveLaunchOrderDigest(r.tc, r.config, r.peerEids, r.peers, r.pveDeadline, r.order));
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "signed for another router");
    }

    function test_anOmnichainOrderPastItsDeadlineIsRefusedAndTheDeadlineSecondStillCounts() public {
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        order.deadline = vm.getBlockTimestamp() - 1;
        _refused(_build("RLF", _pveConfig(0), order), 1 ether, MaxxingRouter.Expired.selector, "one second late");
        order = _order(1 ether, 1, 0);
        order.deadline = vm.getBlockTimestamp();
        _ok(_build("RLF", _pveConfig(0), order), 1 ether);
    }

    // ---------------------------------------------------------------- the factory signer's approval

    function test_theFactorySignersApprovalIsStillRequired() public {
        // An approval from another key.
        Request memory r = _build("RLG", _pveConfig(0), _order(1 ether, 1, 0));
        (, uint256 otherKey) = makeAddrAndKey("not the factory signer");
        r.pveSig = _sign(otherKey, d.factory.pveDigest(signer, r.tc, r.config, r.peerEids, r.peers, r.pveDeadline));
        _refused(r, 1 ether, LaunchFactory.InvalidPeerSignature.selector, "another key");

        // The factory signer approved a launch by somebody else (here the relayer) for this coin.
        r = _build("RLG", _pveConfig(0), _order(1 ether, 1, 0));
        r.pveSig = _sign(pveSignerKey, d.factory.pveDigest(relayer, r.tc, r.config, r.peerEids, r.peers, r.pveDeadline));
        _refused(r, 1 ether, LaunchFactory.InvalidPeerSignature.selector, "approval for another creator");

        // An empty approval is refused by the signature check itself.
        r = _build("RLG", _pveConfig(0), _order(1 ether, 1, 0));
        r.pveSig = "";
        _refused(r, 1 ether, ECDSA.ECDSAInvalidSignatureLength.selector, "no approval at all");
    }

    function test_anExpiredFactorySignerApprovalIsRefusedEvenWithAValidOrder() public {
        Request memory r = _build("RLH", _pveConfig(0), _order(1 ether, 1, 0));
        r.pveDeadline = vm.getBlockTimestamp() - 1;
        r.pveSig = _pveSign(r);
        r.orderSig = _orderSign(r);
        _refused(r, 1 ether, LaunchFactory.InvalidPeerSignature.selector, "approval one second late");
        // At the deadline second it counts.
        r.pveDeadline = vm.getBlockTimestamp();
        r.pveSig = _pveSign(r);
        r.orderSig = _orderSign(r);
        _ok(r, 1 ether);
    }

    function test_noFactorySignerMeansNoSignedOmnichainLaunch() public {
        Request memory r = _build("RLI", _pveConfig(0), _order(1 ether, 1, 0));
        vm.prank(owner);
        d.factory.setPveSigner(address(0));
        _refused(r, 1 ether, LaunchFactory.InvalidPeerSignature.selector, "no signer set");
    }

    function test_aRelayerCannotSubstitutePeersChainsOrTheStartCap() public {
        // Peers: the relayer has an approval from the factory signer for other peers, but not the creator's order for them.
        Request memory r = _build("RLJ", _pveConfig(0), _order(1 ether, 1, 0));
        r.peers[1] = keccak256("a store account the creator never saw");
        r.pveSig = _pveSign(r);
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "other peers, approval re-signed");

        // Chains: another list of endpoint ids.
        r = _build("RLJ", _pveConfig(0), _order(1 ether, 1, 0));
        r.peerEids[1] = 30_110;
        r.pveSig = _pveSign(r);
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "other chains, approval re-signed");

        // Fewer peers.
        r = _build("RLJ", _pveConfig(0), _order(1 ether, 1, 0));
        uint32[] memory oneEid = new uint32[](1);
        bytes32[] memory onePeer = new bytes32[](1);
        (oneEid[0], onePeer[0]) = (r.peerEids[0], r.peers[0]);
        r.peerEids = oneEid;
        r.peers = onePeer;
        r.pveSig = _pveSign(r);
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "a shorter peer list, approval re-signed");

        // The approval's own deadline is part of the order.
        r = _build("RLJ", _pveConfig(0), _order(1 ether, 1, 0));
        r.pveDeadline += 1;
        r.pveSig = _pveSign(r);
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "later approval deadline");

        // Start cap: twice the signed one, with the approval re-signed, and with the old approval.
        r = _build("RLJ", _pveConfig(0), _order(1 ether, 1, 0));
        r.config.quotePrice = abi.encode(START_CAP * 2);
        r.pveSig = _pveSign(r);
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "other start cap, approval re-signed");
        r = _build("RLJ", _pveConfig(0), _order(1 ether, 1, 0));
        r.config.quotePrice = abi.encode(START_CAP * 2);
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "other start cap, old approval");

        // The creator fee is part of the coin's identity and of the order.
        r = _build("RLJ", _pveConfig(0), _order(1 ether, 1, 0));
        r.config.projectFeeBps = 100;
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "other creator fee");
    }

    // ---------------------------------------------------------------- the quote token

    function test_aSignedErc20OmnichainOrderPullsTheQuoteFromTheRelayer() public {
        LaunchFactory.LaunchConfig memory config = _cfgFor(address(quote18), 5_000 ether, 0, "");
        config.typeId = TypeIds.OMNICHAIN;
        config.startingMarketCapUsd = 1_500 ether;
        Request memory r = _build("RLK", config, _order(100 ether, 1, 0));
        // No allowance yet: the pull from the relayer fails with the quote token's own error.
        uint256 markets = d.marketCore.marketCount();
        (bool ok, bytes memory ret) = _submit(r, 0);
        assertFalse(ok);
        assertEq(bytes4(ret), IERC20Errors.ERC20InsufficientAllowance.selector);
        assertEq(d.marketCore.marketCount(), markets);
        vm.prank(relayer);
        quote18.approve(address(d.router), type(uint256).max);
        // An ERC-20 quote takes no native coin.
        _refused(r, 1 wei, MaxxingRouter.InvalidValue.selector, "native coin with an ERC-20 quote");

        uint256 relayerBefore = quote18.balanceOf(relayer);
        (address token, uint256 spent, uint256 bought) = _ok(r, 0);
        assertEq(spent, 100 ether);
        assertEq(relayerBefore - quote18.balanceOf(relayer), 100 ether, "the relayer pays the quote");
        assertEq(quote18.balanceOf(signer), 0, "the signer pays nothing");
        assertEq(PvEToken(token).balanceOf(signer), bought);
        assertEq(d.marketCore.market(token).quote, address(quote18));
        assertEq(d.marketCore.market(token).creator, signer);
        assertEq(quote18.balanceOf(address(d.router)), 0);
    }

    // ---------------------------------------------------------------- the two entry points are kept apart

    function test_anOmnichainOrderSignatureDoesNotOpenTheSingleChainEntry() public {
        Request memory r = _build("RLL", _pveConfig(0), _order(1 ether, 1, 0));
        vm.prank(relayer);
        (bool ok, bytes memory ret) =
            address(d.router).call{value: 1 ether}(abi.encodeCall(MaxxingRouter.launchAndBuyFor, (r.tc, r.config, r.order, r.orderSig)));
        assertFalse(ok);
        assertEq(bytes4(ret), MaxxingRouter.InvalidOrder.selector);
        assertEq(d.router.nonces(signer), 0);
    }

    function test_aSingleChainOrderSignatureDoesNotOpenTheOmnichainEntry() public {
        Request memory r = _build("RLM", _pveConfig(0), _order(1 ether, 1, 0));
        r.orderSig = _sign(signerKey, d.router.launchOrderDigest(r.tc, r.config, r.order));
        _refused(r, 1 ether, MaxxingRouter.InvalidOrder.selector, "a single-chain order signature");
    }

    function test_aCorrectlySignedOrderOnTheWrongEntryIsRefusedAtTheFactory() public {
        // An omnichain type through the single-chain entry, signed for that entry.
        LaunchFactory.TokenConfig memory tc = _token("RLN");
        LaunchFactory.LaunchConfig memory config = _pveConfig(0);
        // A start inside the single-chain range, so the entry's own rule (not the range) is what refuses it.
        config.startingMarketCapUsd = 3_000 ether;
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        bytes memory sig = _sign(signerKey, d.router.launchOrderDigest(tc, config, order));
        vm.prank(relayer);
        (bool ok, bytes memory ret) =
            address(d.router).call{value: 1 ether}(abi.encodeCall(MaxxingRouter.launchAndBuyFor, (tc, config, order, sig)));
        assertFalse(ok);
        assertEq(bytes4(ret), LaunchFactory.WrongLaunchPath.selector);

        // A single-chain type through the omnichain entry, fully signed.
        LaunchFactory.LaunchConfig memory single = _cfg(0, "");
        single.startingMarketCapUsd = 1_500 ether;
        _refused(_build("RLN", single, _order(1 ether, 1, 0)), 1 ether, LaunchFactory.WrongLaunchPath.selector, "a single-chain type");
    }

    // ---------------------------------------------------------------- one coin, either entry

    function test_theDirectAndTheSignedPathMakeTheSameCoinAtTheSameAddress() public {
        MaxxingRouter.LaunchOrder memory order = _order(1 ether, 1, 0);
        Request memory r = _build("RLO", _pveConfig(0), order);
        address predicted = _predicted("RLO", 0);

        uint256 snap = vm.snapshotState();
        vm.prank(signer);
        (address directToken, uint256 directSpent, uint256 directBought) = d.router.launchPveAndBuy{value: 1 ether}(
            r.tc, r.config, r.peerEids, r.peers, r.pveDeadline, r.pveSig, 1 ether, 1, order.deadline, address(0)
        );
        bytes32 directPool = d.marketCore.market(directToken).marketId;
        vm.revertToState(snap);

        (address signedToken, uint256 signedSpent, uint256 signedBought) = _ok(r, 1 ether);
        assertEq(directToken, predicted, "the direct path gets the predicted address");
        assertEq(signedToken, predicted, "the signed path gets the predicted address");
        assertEq(signedToken, directToken);
        assertEq(signedSpent, directSpent);
        assertEq(signedBought, directBought, "the same terms buy the same amount");
        assertEq(d.marketCore.market(signedToken).marketId, directPool);
        assertEq(d.marketCore.market(signedToken).creator, d.marketCore.market(directToken).creator);
    }
}
