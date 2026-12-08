// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Create3} from "@openzeppelin/contracts/utils/Create3.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SetConfigParam} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {EnforcedOptionParam} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppOptionsType3.sol";
import {PveConfirmations} from "./PveConfirmations.sol";
import {PvEToken} from "./PvEToken.sol";
import {ITokenDeployer} from "./TokenDeployers.sol";

/// @title PveTokenDeployer
/// @notice Deploys one chain's PvE token and fixes its whole bridge in the same transaction: peers, message libraries, verifiers,
///         executor and delivery gas. It then gives up control of the token.
/// @dev Only the launch factory may deploy. While deploying, this contract is the token's owner and LayerZero delegate. It ends with
///      no owner and no delegate, and the token has no other function that changes its messaging, so no one, including the
///      protocol owner, can change the bridge afterwards.
///      The route (endpoint, libraries, executor, verifiers and threshold) is this chain's, fixed when this contract was deployed.
///      Tokens are minimal-proxy clones of one implementation, placed with CREATE3, so a token's address depends only on this
///      contract's address and the coin's setup salt: a coin has one address on every chain where this contract has one address.
///      The salt covers the coin's whole list of chains, so the same coin set up for a different list of chains is a different
///      token at a different address, and can never be taken for a peer of this one.
contract PveTokenDeployer is ITokenDeployer {
    /// @notice Gas, in units, that the destination executor must give each delivery's `lzReceive`: enough to mint to a first-time
    ///         holder, including holder-list and reward bookkeeping.
    uint128 public constant LZ_RECEIVE_GAS = 500_000;
    /// @notice Largest message to Solana, in bytes.
    uint32 public constant SOLANA_MESSAGE_CAP = 256;
    /// @notice Largest message to an EVM chain, in bytes.
    uint32 public constant EVM_MESSAGE_CAP = 10_000;
    /// @notice Fewest chains a coin may live on, this one included.
    uint256 public constant MIN_CHAINS = 2;

    /// @dev LayerZero ULN302 configuration type of the executor configuration.
    uint32 private constant CONFIG_TYPE_EXECUTOR = 1;
    /// @dev LayerZero ULN302 configuration type of the verifier (ULN) configuration.
    uint32 private constant CONFIG_TYPE_ULN = 2;
    /// @dev The OFT message type of a plain send, which the enforced delivery gas applies to.
    uint16 private constant SEND = 1;
    /// @dev LayerZero endpoint id of Solana.
    uint32 private constant SOLANA_EID = 30_168;

    /// @notice LayerZero's ULN verifier configuration, laid out as the message libraries decode it.
    /// @dev `confirmations` is the block count to wait. `requiredDVNCount` and `optionalDVNCount` are the lengths of
    ///      `requiredDVNs` and `optionalDVNs`; a count of `type(uint8).max` means an explicitly empty list.
    ///      `optionalDVNThreshold` says how many of `optionalDVNs` must verify. Every address in `requiredDVNs` must verify.
    struct UlnConfig {
        uint64 confirmations;
        uint8 requiredDVNCount;
        uint8 optionalDVNCount;
        uint8 optionalDVNThreshold;
        address[] requiredDVNs;
        address[] optionalDVNs;
    }

    /// @notice LayerZero's executor configuration, laid out as the send library decodes it.
    /// @dev `maxMessageSize` is in bytes. `executor` is the executor that delivers the messages.
    struct ExecutorConfig {
        uint32 maxMessageSize;
        address executor;
    }

    /// @notice This chain's LayerZero route, given at deployment.
    /// @dev `endpoint` is the LayerZero endpoint; `sendLibrary`, `receiveLibrary` and `executor` are the message libraries and
    ///      executor every token is pinned to. `confirmations` is this chain's block count before a message it sends is
    ///      verified. Any `verifierThreshold` of `verifiers` must verify each message; `verifiers` must be sorted strictly
    ///      ascending.
    struct Route {
        address endpoint;
        address sendLibrary;
        address receiveLibrary;
        address executor;
        uint64 confirmations;
        uint8 verifierThreshold;
        address[] verifiers;
    }

    /// @notice The launch factory, the only allowed caller of `deployToken`.
    address public immutable factory;
    /// @notice Receives every token's bridge fee on this chain.
    address public immutable bridgeFeeTo;
    /// @notice This chain's LayerZero endpoint.
    address public immutable endpoint;
    /// @notice The LayerZero send library every token uses.
    address public immutable sendLibrary;
    /// @notice The LayerZero receive library every token uses.
    address public immutable receiveLibrary;
    /// @notice The LayerZero executor that delivers every token's messages.
    address public immutable executor;
    /// @notice Block confirmations this chain waits for before a message it sends is verified.
    uint64 public immutable confirmations;
    /// @notice How many of the verifiers must verify each message.
    uint8 public immutable verifierThreshold;
    /// @notice The implementation every PvE token on this chain runs. It cannot be initialized or used as a token itself.
    address public immutable implementation;

    /// @dev The verifiers (LayerZero DVNs) of this chain's route, sorted strictly ascending.
    address[] private _verifiers;

    /// @notice A PvE token was created and its bridge fixed.
    /// @param token The new token.
    /// @param chainCount Chains the coin lives on, this one included.
    event PveTokenDeployed(address indexed token, uint256 chainCount);

    /// @notice Thrown when a caller other than the factory calls `deployToken`.
    error NotFactory();
    /// @notice Thrown when the constructor's route or a deployment's peer list is not valid.
    error InvalidConfig();

    /// @notice Creates the deployer for this chain with its fixed LayerZero route.
    /// @dev Reverts when the factory, fee receiver or endpoint is zero, the verifier list is empty or not strictly ascending, the
    ///      threshold is zero or above the number of verifiers, or the implementation has no code or does not use this endpoint,
    ///      fee receiver and factory. The libraries and executor are not checked here.
    /// @param factory_ The launch factory.
    /// @param bridgeFeeTo_ Receives the bridge fee. Must match the implementation's.
    /// @param route This chain's LayerZero route.
    /// @param implementation_ The `PvEToken` implementation every clone runs.
    constructor(address factory_, address bridgeFeeTo_, Route memory route, address implementation_) {
        if (
            factory_ == address(0) || bridgeFeeTo_ == address(0) || route.endpoint == address(0) || route.verifiers.length == 0
                || route.verifierThreshold == 0 || route.verifierThreshold > route.verifiers.length
        ) revert InvalidConfig();
        for (uint256 i = 1; i < route.verifiers.length; ++i) {
            // The message library rejects a verifier list that is not strictly ascending, so fail here instead of at every launch.
            if (route.verifiers[i - 1] >= route.verifiers[i]) revert InvalidConfig();
        }
        if (
            implementation_.code.length == 0 || address(PvEToken(implementation_).endpoint()) != route.endpoint
                || PvEToken(implementation_).bridgeFeeTo() != bridgeFeeTo_ || PvEToken(implementation_).factory() != factory_
        ) revert InvalidConfig();
        implementation = implementation_;
        factory = factory_;
        bridgeFeeTo = bridgeFeeTo_;
        endpoint = route.endpoint;
        sendLibrary = route.sendLibrary;
        receiveLibrary = route.receiveLibrary;
        executor = route.executor;
        confirmations = route.confirmations;
        verifierThreshold = route.verifierThreshold;
        _verifiers = route.verifiers;
    }

    /// @notice The address a token with this setup lands on. The same on every chain where this contract has the same address.
    /// @dev Reverts with `InvalidConfig` when `chainEids` is not strictly ascending, since no deployment can have that list.
    /// @param name The token name.
    /// @param symbol The token symbol.
    /// @param chainSupply Tokens minted on each chain, in base units.
    /// @param chainEids LayerZero endpoint ids of every chain the coin lives on, the asking chain included, strictly ascending.
    /// @param salt The coin's salt.
    /// @return The predicted address.
    function predict(string calldata name, string calldata symbol, uint256 chainSupply, uint32[] calldata chainEids, bytes32 salt)
        external
        view
        returns (address)
    {
        for (uint256 i = 1; i < chainEids.length; ++i) {
            if (chainEids[i - 1] >= chainEids[i]) revert InvalidConfig();
        }
        return Create3.computeAddress(_tokenSalt(name, symbol, chainSupply, chainEids, salt));
    }

    /// @notice Deploys this chain's token of a PvE coin, fixes its bridge to the coin's other chains, and gives up control of it.
    /// @dev Only the factory, the one address that may later set the token's module; any other caller gets `NotFactory`.
    ///      Reverts with `InvalidConfig` when the coin has fewer than `MIN_CHAINS` chains, the peer lists differ in length, the
    ///      endpoint ids are not strictly ascending or include this chain's, Solana's peer is zero, or a peer on any other chain
    ///      is not the coin's own address. Reverts when a token with the same setup already exists, and when the token refuses
    ///      the feature set, the supply or the metadata pointer. The number of chains has no upper limit. Each pathway gets the
    ///      route's libraries, executor, verifiers and enforced delivery gas before any peer is set, because setting a peer
    ///      opens that pathway.
    /// @param name The token name.
    /// @param symbol The token symbol.
    /// @param recipient Receives this chain's supply.
    /// @param chainSupply Tokens minted on this chain, in base units.
    /// @param data `abi.encode(uint32[] peerEids, bytes32[] peers, bytes32 salt, uint8 features, string contractURI)`: the other
    ///        chains' LayerZero endpoint ids in strictly ascending order, the coin's token on each of them in the same order, the
    ///        coin's salt, the token's feature set (see `TokenFeatures`) and its metadata pointer, empty for none.
    /// @return tokenAddress The new token.
    function deployToken(string calldata name, string calldata symbol, address recipient, uint256 chainSupply, bytes calldata data)
        external
        returns (address tokenAddress)
    {
        if (msg.sender != factory) revert NotFactory();
        uint32[] memory peerEids;
        bytes32[] memory peers;
        bytes32 salt;
        uint8 features;
        string memory contractURI;
        // `data` must hold all five fields.
        (peerEids, peers, salt, features, contractURI) = abi.decode(data, (uint32[], bytes32[], bytes32, uint8, string));
        uint256 count = peerEids.length;
        // No upper limit is enforced on the number of chains.
        if (count + 1 < MIN_CHAINS || peers.length != count) revert InvalidConfig();
        // Each other chain once, and never this one: the chain count sets the supply cap, so a repeated id would raise it. The
        // ids must ascend, so the coin's whole chain list, with this chain in its place, reads the same on every chain.
        uint32 localEid = ILayerZeroEndpointV2(endpoint).eid();
        uint32[] memory chainEids = new uint32[](count + 1);
        uint256 filled;
        for (uint256 i; i < count; ++i) {
            uint32 eid = peerEids[i];
            if (eid == localEid || (i != 0 && eid <= peerEids[i - 1])) revert InvalidConfig();
            // `filled == i` until this chain's id has been placed.
            if (filled == i && localEid < eid) chainEids[filled++] = localEid;
            chainEids[filled++] = eid;
        }
        if (filled == count) chainEids[filled] = localEid;

        tokenAddress = Create3.deploy(0, _tokenSalt(name, symbol, chainSupply, chainEids, salt), _cloneCode());
        PvEToken token = PvEToken(tokenAddress);
        token.initialize(name, symbol, recipient, chainSupply, address(this), count + 1, features, contractURI);

        EnforcedOptionParam[] memory options = new EnforcedOptionParam[](count);
        // Type-3 options: executor worker (1), 17-byte option, lzReceive option (1), then the uint128 gas amount.
        bytes memory gasOption = abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), LZ_RECEIVE_GAS);
        // The coin has this same address on every EVM chain, so the peer on any chain but Solana must be the coin itself. Solana's
        // peer is the coin's own bridge store account, a different address for every coin and not the bridge program's address.
        // It cannot be derived here, so it only has to be set. The bridge is frozen below, so a wrong peer could never be
        // corrected.
        bytes32 self = bytes32(uint256(uint160(tokenAddress)));
        for (uint256 i; i < count; ++i) {
            bytes32 peer = peers[i];
            if (peerEids[i] == SOLANA_EID ? peer == bytes32(0) : peer != self) revert InvalidConfig();
            _pin(tokenAddress, peerEids[i]);
            options[i] = EnforcedOptionParam(peerEids[i], SEND, gasOption);
        }
        token.setEnforcedOptions(options);
        // Peers come last, because setting one opens that pathway.
        for (uint256 i; i < count; ++i) {
            token.setPeer(peerEids[i], peers[i]);
        }

        // Clearing the delegate and owner makes the bridge configuration final.
        token.setDelegate(address(0));
        token.renounceOwnership();
        emit PveTokenDeployed(tokenAddress, count + 1);
    }

    /// @dev A CREATE3 address does not depend on the deployed code, so the name, symbol, per-chain supply and the coin's list of
    ///      chains go in the salt and the address commits to them. None of these differ between chains, so a coin lands on one
    ///      address everywhere, and a token only ever names peers that were set up for the same list of chains. The recipient is
    ///      always the factory, whose address can differ between chains, so it stays out. The peer addresses, the feature set
    ///      and the metadata pointer are not part of the salt.
    /// @param name The token name.
    /// @param symbol The token symbol.
    /// @param chainSupply Tokens minted on each chain, in base units.
    /// @param chainEids LayerZero endpoint ids of every chain the coin lives on, strictly ascending.
    /// @param salt The coin's salt.
    /// @return The CREATE3 salt of the token.
    function _tokenSalt(string calldata name, string calldata symbol, uint256 chainSupply, uint32[] memory chainEids, bytes32 salt)
        private
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(name, symbol, chainSupply, chainEids, salt));
    }

    /// @dev Creation code of an EIP-1167 minimal proxy to `implementation`.
    /// @return The creation code.
    function _cloneCode() private view returns (bytes memory) {
        return abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", implementation, hex"5af43d82803e903d91602b57fd5bf3");
    }

    /// @dev Pins the libraries, executor and verifier configuration of one pathway, so the token never falls back to LayerZero's
    ///      changeable defaults. The receive library is set with no grace period.
    /// @param oapp The token being configured.
    /// @param eid The other chain's LayerZero endpoint id.
    function _pin(address oapp, uint32 eid) private {
        ILayerZeroEndpointV2 lz = ILayerZeroEndpointV2(endpoint);
        lz.setSendLibrary(oapp, eid, sendLibrary);
        lz.setReceiveLibrary(oapp, eid, receiveLibrary, 0);

        // Sending waits for this chain's blocks; receiving needs the other chain's blocks to have settled, so each side uses the
        // count of the chain the message leaves. A chain the table does not know (a testnet) uses this route's own count.
        uint64 remote = PveConfirmations.forChain(eid);
        uint32 cap = eid == SOLANA_EID ? SOLANA_MESSAGE_CAP : EVM_MESSAGE_CAP;

        SetConfigParam[] memory sendConfig = new SetConfigParam[](2);
        sendConfig[0] = SetConfigParam(eid, CONFIG_TYPE_EXECUTOR, abi.encode(ExecutorConfig(cap, executor)));
        sendConfig[1] = SetConfigParam(eid, CONFIG_TYPE_ULN, _uln(confirmations));
        lz.setConfig(oapp, sendLibrary, sendConfig);

        SetConfigParam[] memory receiveConfig = new SetConfigParam[](1);
        receiveConfig[0] = SetConfigParam(eid, CONFIG_TYPE_ULN, _uln(remote == 0 ? confirmations : remote));
        lz.setConfig(oapp, receiveLibrary, receiveConfig);
    }

    /// @dev The verifier configuration with `count` block confirmations, encoded for the libraries. Any `verifierThreshold` of the
    ///      verifiers must verify and none is individually required: the required count is `type(uint8).max`, LayerZero's
    ///      explicit empty list. A count of zero would instead mean the chain's default, which can be a verifier that never signs.
    /// @param count Block confirmations.
    /// @return The encoded configuration.
    function _uln(uint64 count) private view returns (bytes memory) {
        address[] memory verifiers = _verifiers;
        return abi.encode(UlnConfig(count, type(uint8).max, uint8(verifiers.length), verifierThreshold, new address[](0), verifiers));
    }
}
