// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {SetConfigParam} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {
    MessagingFee,
    MessagingParams,
    MessagingReceipt,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {TokenBase} from "./TokenBase.sol";

/// @dev A LayerZero endpoint that records what the token deployer and the tokens set, and accepts sends. Delivery is done by a test
///      calling `lzReceive` as this endpoint. The real endpoint is covered by the fork tests.
contract PveMockEndpoint {
    uint32 public immutable eid;
    mapping(address oapp => address delegate) public delegates;
    uint256 public setConfigCalls;
    uint256 public sends;
    bytes public lastMessage;
    uint32 public lastDstEid;
    bytes32 public lastReceiver;
    uint256 private _nonce;

    constructor(uint32 eid_) {
        eid = eid_;
    }

    function setDelegate(address delegate) external {
        delegates[msg.sender] = delegate;
    }

    function setSendLibrary(address oapp, uint32, address) external view {
        require(msg.sender == oapp || msg.sender == delegates[oapp], "not delegate");
    }

    function setReceiveLibrary(address oapp, uint32, address, uint256) external view {
        require(msg.sender == oapp || msg.sender == delegates[oapp], "not delegate");
    }

    function setConfig(address oapp, address, SetConfigParam[] calldata) external {
        require(msg.sender == oapp || msg.sender == delegates[oapp], "not delegate");
        ++setConfigCalls;
    }

    function quote(MessagingParams calldata, address) external pure returns (MessagingFee memory) {
        return MessagingFee(1, 0);
    }

    function send(MessagingParams calldata params, address) external payable returns (MessagingReceipt memory receipt) {
        lastMessage = params.message;
        lastDstEid = params.dstEid;
        lastReceiver = params.receiver;
        ++sends;
        receipt = MessagingReceipt(keccak256(abi.encode(++_nonce)), uint64(_nonce), MessagingFee(msg.value, 0));
    }
}

/// @dev Fixture of the omnichain token tests that need no launch: this test contract is the deployer's factory. The coin lives on
///      Ethereum, Solana and the mock endpoint's chain (Base), so a deployment here has two peers.
abstract contract PveBase is TokenBase {
    uint32 internal constant ETH_EID = 30_101;
    uint32 internal constant SOL_EID = 30_168;
    uint32 internal constant BASE_EID = 30_184;
    uint256 internal constant CHAIN_SUPPLY = 1_000_000_000 ether;
    uint128 internal constant LZ_RECEIVE_GAS = 500_000;

    PveMockEndpoint internal endpoint;
    PvEToken internal pveImplementation;
    PveTokenDeployer internal pve;
    address internal bridgeFeeTo = makeAddr("bridge fee receiver");
    bytes32 internal solanaPeer = keccak256("solana store account");

    function setUp() public virtual override {
        super.setUp();
        endpoint = new PveMockEndpoint(BASE_EID);
        pveImplementation = _implementation(address(endpoint), address(this));
        pve = _deployer(address(endpoint), address(this), pveImplementation);
    }

    function _implementation(address endpoint_, address factory_) internal returns (PvEToken) {
        return new PvEToken(endpoint_, bridgeFeeTo, factory_, tAdapter, tPoolManager, tHook, tLedger, tRouter, tTakeover);
    }

    function _route(address endpoint_) internal pure returns (PveTokenDeployer.Route memory) {
        address[] memory verifiers = new address[](2);
        verifiers[0] = address(0x11);
        verifiers[1] = address(0x22);
        return PveTokenDeployer.Route(endpoint_, address(0x33), address(0x44), address(0x55), 1, 2, verifiers);
    }

    function _deployer(address endpoint_, address factory_, PvEToken implementation_) internal returns (PveTokenDeployer) {
        return new PveTokenDeployer(factory_, bridgeFeeTo, _route(endpoint_), address(implementation_));
    }

    function _chainEids() internal pure returns (uint32[] memory eids) {
        eids = new uint32[](3);
        (eids[0], eids[1], eids[2]) = (ETH_EID, SOL_EID, BASE_EID);
    }

    function _peerEids() internal pure returns (uint32[] memory eids) {
        eids = new uint32[](2);
        (eids[0], eids[1]) = (ETH_EID, SOL_EID);
    }

    function _selfPeer(string memory name, string memory symbol, bytes32 salt) internal view returns (bytes32) {
        return bytes32(uint256(uint160(pve.predict(name, symbol, CHAIN_SUPPLY, _chainEids(), salt))));
    }

    function _peers(string memory name, string memory symbol, bytes32 salt) internal view returns (bytes32[] memory peers) {
        peers = new bytes32[](2);
        peers[0] = _selfPeer(name, symbol, salt);
        peers[1] = solanaPeer;
    }

    function _pveData(string memory name, string memory symbol, bytes32 salt, uint8 features, string memory uri)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(_peerEids(), _peers(name, symbol, salt), salt, features, uri);
    }

    /// @dev A coin "Omni" / "OMNI" with the whole chain supply minted to `recipient`.
    function _deployPve(uint8 features, address recipient) internal returns (PvEToken) {
        return _deployPveSalted(features, recipient, bytes32(0));
    }

    function _deployPveSalted(uint8 features, address recipient, bytes32 salt) internal returns (PvEToken) {
        return PvEToken(pve.deployToken("Omni", "OMNI", recipient, CHAIN_SUPPLY, _pveData("Omni", "OMNI", salt, features, "ipfs://omni")));
    }

    /// @dev What the OFT message to `to` carrying `amountLD` of this chain's tokens looks like on the wire.
    function _message(bytes32 to, uint256 amountLD) internal pure returns (bytes memory) {
        return abi.encodePacked(to, uint64(amountLD / 1e12));
    }

    /// @dev Delivers a message from the peer on `srcEid`, as the endpoint would.
    function _deliver(PvEToken token, uint32 srcEid, bytes32 to, uint256 amountLD) internal {
        Origin memory origin = Origin(srcEid, token.peers(srcEid), 1);
        bytes memory message = _message(to, amountLD);
        vm.prank(address(endpoint));
        token.lzReceive(origin, keccak256("guid"), message, address(0), "");
    }

    function _send(PvEToken token, address from, uint32 dstEid, bytes32 to, uint256 amount) internal {
        SendParam memory param = SendParam(dstEid, to, amount, 0, "", "", "");
        vm.deal(from, 1 ether);
        vm.prank(from);
        token.send{value: 1}(param, MessagingFee(1, 0), from);
    }

    function _addr(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }
}
