// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {
    ILayerZeroEndpointV2,
    MessagingFee,
    MessagingReceipt,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {PacketV1Codec} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";
import {IOFT, OFTReceipt, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {PveChains} from "../../../script/pve/PveChains.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {OmniBase} from "./OmniBase.sol";

/// @dev Endpoint reads that are not in LayerZero's endpoint interface.
interface ILzEndpointExtra {
    function inboundPayloadHash(address receiver, uint32 srcEid, bytes32 sender, uint64 nonce) external view returns (bytes32);
    function lazyInboundNonce(address receiver, uint32 srcEid, bytes32 sender) external view returns (uint64);
    function delegates(address oapp) external view returns (address);
}

/// @dev What a message library answers about one pathway of one app.
interface ILzLibrary {
    function getConfig(uint32 eid, address oapp, uint32 configType) external view returns (bytes memory);
}

/// @dev The two calls of the receive library (ReceiveUln302) that move a message towards the endpoint.
interface ILzReceiveLibrary {
    function verify(bytes calldata packetHeader, bytes32 payloadHash, uint64 confirmations) external;
    function commitVerification(bytes calldata packetHeader, bytes32 payloadHash) external;
}

/// @dev Sending a coin from one chain to another through the real endpoints and libraries, and delivering it by hand the way the
///      verifiers and the executor do: each configured verifier (DVN) calls `verify` on the receive library, anyone commits, then the
///      executor calls the endpoint's `lzReceive`. Every step asserts what the contracts must do.
abstract contract OmniBridge is OmniBase {
    /// @dev Tokens move in whole multiples of this (18 local decimals, 6 shared decimals).
    uint256 internal constant DUST = 1e12;

    /// @dev One LayerZero packet, split with LayerZero's own codec.
    struct Parsed {
        uint8 version;
        uint64 nonce;
        uint32 srcEid;
        bytes32 sender;
        uint32 dstEid;
        bytes32 receiver;
        bytes32 guid;
        bytes message;
        bytes header;
        bytes32 payloadHash;
    }

    /// @dev A send that was made on the source chain and has not been delivered yet.
    struct Sent {
        uint256 from;
        uint256 to;
        address holder;
        address recipient;
        uint256 sentLD;
        uint256 feeLD;
        uint256 receivedLD;
        uint256 nativeFee;
        bytes packet;
        bytes options;
        address sendLibrary;
        Parsed parsed;
    }

    /// @dev Balances and pool state of the coin on one chain.
    struct Snap {
        uint256 holder;
        uint256 feeReceiver;
        uint256 local;
        uint256 total;
        uint256 burned;
        uint256 pool;
        uint160 sqrtPrice;
        uint128 liquidity;
        uint256 eligible;
        uint256 nativeHolder;
    }

    // ---------------------------------------------------------------- packet reading

    /// @dev Splits a packet with LayerZero's codec. The codec reads calldata, so this is called through `this`.
    function parsePacket(bytes calldata packet) external pure returns (Parsed memory p) {
        p.version = PacketV1Codec.version(packet);
        p.nonce = PacketV1Codec.nonce(packet);
        p.srcEid = PacketV1Codec.srcEid(packet);
        p.sender = PacketV1Codec.sender(packet);
        p.dstEid = PacketV1Codec.dstEid(packet);
        p.receiver = PacketV1Codec.receiver(packet);
        p.guid = PacketV1Codec.guid(packet);
        p.message = PacketV1Codec.message(packet);
        p.header = PacketV1Codec.header(packet);
        p.payloadHash = PacketV1Codec.payloadHash(packet);
    }

    /// @dev An OFT message with no compose part: the recipient (32 bytes) and the amount in shared decimals (8 bytes).
    function parseMessage(bytes calldata message) external pure returns (bytes32 to, uint64 amountSD) {
        to = bytes32(message[0:32]);
        amountSD = uint64(bytes8(message[32:40]));
    }

    // ---------------------------------------------------------------- reading state

    function _snap(uint256 i, address who) internal returns (Snap memory s) {
        _use(i);
        PvEToken t = PvEToken(coin);
        s.holder = t.balanceOf(who);
        s.feeReceiver = t.balanceOf(treasury);
        s.local = t.localSupply();
        s.total = t.totalSupply();
        s.burned = t.burned();
        s.pool = t.balanceOf(nets[i].poolManager);
        s.sqrtPrice = _poolSqrtPrice(i);
        s.liquidity = _poolLiquidity(i);
        s.eligible = t.eligibleSupply();
        s.nativeHolder = who.balance;
    }

    /// @dev The coin-wide supply is 3,000,000,000 on every chain, and the tokens that exist across the chains are that minus what is
    ///      in flight (burned on a source chain, not minted yet on the destination).
    function _assertSupply(uint256 inFlight) internal {
        uint256 sum;
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            assertEq(PvEToken(coin).totalSupply(), CHAINS * TOTAL_SUPPLY, "coin-wide supply moved");
            sum += PvEToken(coin).localSupply();
        }
        assertEq(sum, CHAINS * TOTAL_SUPPLY - inFlight, "tokens across the chains do not add up");
    }

    // ---------------------------------------------------------------- sending

    function _sendParam(uint256 to, address recipient, uint256 amount) internal view returns (SendParam memory) {
        return SendParam(nets[to].eid, _addr(recipient), amount, 0, "", "", "");
    }

    /// @dev `holder` sends `amount` of the coin from chain `from` to `recipient` on chain `to`, paying the quoted LayerZero fee. Checks
    ///      the source chain: the amount leaves the holder, the bridge fee goes to the fee receiver, the rest is burned, the coin-wide
    ///      supply, the pool and the burn counter do not move, and the packet the endpoint emits says what was sent.
    function _bridgeSend(uint256 from, uint256 to, address holder, address recipient, uint256 amount) internal returns (Sent memory s) {
        s.from = from;
        s.to = to;
        s.holder = holder;
        s.recipient = recipient;
        s.sentLD = amount / DUST * DUST;
        s.feeLD = (s.sentLD * PvEToken(coin).BRIDGE_FEE_BPS() / 10_000) / DUST * DUST;
        s.receivedLD = s.sentLD - s.feeLD;
        Snap memory before = _snap(from, holder);
        _pay(s);
        _checkSource(s, before, _snap(from, holder));
    }

    /// @dev Quotes and sends through the real endpoint, then reads the packet from the logs.
    function _pay(Sent memory s) private {
        _use(s.from);
        SendParam memory sp = _sendParam(s.to, s.recipient, s.sentLD);
        MessagingFee memory fee = PvEToken(coin).quoteSend(sp, false);
        assertGt(fee.nativeFee, 0, "the real libraries quote a fee");
        assertEq(fee.lzTokenFee, 0);
        s.nativeFee = fee.nativeFee;
        vm.deal(s.holder, s.holder.balance + fee.nativeFee);
        vm.recordLogs();
        vm.prank(s.holder);
        (MessagingReceipt memory receipt, OFTReceipt memory oft) = PvEToken(coin).send{value: fee.nativeFee}(sp, fee, s.holder);
        assertEq(oft.amountSentLD, s.sentLD);
        assertEq(oft.amountReceivedLD, s.receivedLD);
        _readLogs(s, receipt);
    }

    function _checkSource(Sent memory s, Snap memory before, Snap memory afterSend) private pure {
        assertEq(before.holder - afterSend.holder, s.sentLD, "the holder gave the whole amount");
        assertEq(afterSend.feeReceiver - before.feeReceiver, s.feeLD, "the fee receiver got the bridge fee");
        assertEq(before.local - afterSend.local, s.receivedLD, "this chain's supply fell by what the recipient gets");
        assertEq(afterSend.total, before.total, "coin-wide supply moved");
        assertEq(afterSend.burned, before.burned, "a bridge send is not counted as a burn");
        assertEq(afterSend.pool, before.pool, "the pool's tokens moved");
        assertEq(afterSend.sqrtPrice, before.sqrtPrice, "the pool's price moved");
        assertEq(afterSend.liquidity, before.liquidity, "the pool's liquidity moved");
        assertEq(before.eligible - afterSend.eligible, s.sentLD, "a holder that earns lost the whole sent amount from the earning supply");
        assertEq(afterSend.nativeHolder, before.nativeHolder, "the holder paid exactly the quote and got no refund");
    }

    /// @dev Finds the endpoint's `PacketSent` and the token's `OFTSent` in the logs, then checks the packet.
    function _readLogs(Sent memory s, MessagingReceipt memory receipt) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool packetFound;
        bool oftFound;
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].emitter == nets[s.from].endpoint && logs[k].topics[0] == keccak256("PacketSent(bytes,bytes,address)")) {
                (s.packet, s.options, s.sendLibrary) = abi.decode(logs[k].data, (bytes, bytes, address));
                packetFound = true;
            }
            if (logs[k].emitter == coin && logs[k].topics[0] == IOFT.OFTSent.selector) {
                _checkOftSent(s, logs[k], receipt.guid);
                oftFound = true;
            }
        }
        assertTrue(packetFound, "the endpoint emitted no PacketSent");
        assertTrue(oftFound, "the token emitted no OFTSent");
        _checkPacket(s, receipt);
    }

    function _checkOftSent(Sent memory s, Vm.Log memory log, bytes32 guid) private view {
        (uint32 dstEid, uint256 sentLD, uint256 receivedLD) = abi.decode(log.data, (uint32, uint256, uint256));
        assertEq(log.topics[1], guid, "OFTSent guid");
        assertEq(address(uint160(uint256(log.topics[2]))), s.holder, "OFTSent sender");
        assertEq(dstEid, nets[s.to].eid);
        assertEq(sentLD, s.sentLD);
        assertEq(receivedLD, s.receivedLD);
    }

    /// @dev Splits the emitted packet with LayerZero's codec and checks every field.
    function _checkPacket(Sent memory s, MessagingReceipt memory receipt) private view {
        Parsed memory p = this.parsePacket(s.packet);
        s.parsed = p;
        assertEq(p.version, 1, "packet version");
        assertEq(p.srcEid, nets[s.from].eid, "packet source chain");
        assertEq(p.dstEid, nets[s.to].eid, "packet destination chain");
        assertEq(p.sender, _addr(coin), "the packet's sender is the coin");
        assertEq(p.receiver, _addr(coin), "the packet's receiver is the coin's peer, the same address");
        assertEq(p.guid, receipt.guid, "packet guid");
        assertEq(p.nonce, receipt.nonce, "packet nonce");
        assertEq(p.message.length, 40, "a plain OFT message is 40 bytes");
        (bytes32 to, uint64 amountSD) = this.parseMessage(p.message);
        assertEq(to, _addr(s.recipient), "the message names the recipient");
        assertEq(uint256(amountSD) * DUST, s.receivedLD, "the message carries what the recipient gets");
        assertEq(p.header.length, 81, "packet header length");
        assertEq(p.payloadHash, keccak256(abi.encodePacked(p.guid, p.message)));
    }

    // ---------------------------------------------------------------- delivering

    /// @dev The receive side of a pathway as the destination chain's endpoint has it for the coin: the library and its resolved
    ///      verifier settings.
    function _receiveSide(uint256 to, uint32 srcEid) internal returns (address lib, PveTokenDeployer.UlnConfig memory uln) {
        _use(to);
        bool isDefault;
        (lib, isDefault) = ILayerZeroEndpointV2(nets[to].endpoint).getReceiveLibrary(coin, srcEid);
        assertFalse(isDefault, "the receive library is the coin's own, not LayerZero's default");
        uln = abi.decode(ILzLibrary(lib).getConfig(srcEid, coin, 2), (PveTokenDeployer.UlnConfig));
    }

    /// @dev Has the first `count` of the pathway's configured verifiers call `verify` on the destination's receive library, each
    ///      saying it saw `confirmations` confirmations.
    function _dvnVerify(uint256 to, Parsed memory p, uint256 count, uint64 confirmations) internal {
        (address lib, PveTokenDeployer.UlnConfig memory uln) = _receiveSide(to, p.srcEid);
        assertGe(uln.optionalDVNs.length, count, "fewer verifiers configured than asked for");
        for (uint256 k; k < count; ++k) {
            vm.prank(uln.optionalDVNs[k]);
            ILzReceiveLibrary(lib).verify(p.header, p.payloadHash, confirmations);
        }
    }

    /// @dev Every configured verifier verifies with exactly the confirmations the pathway needs.
    function _dvnVerifyAll(uint256 to, Parsed memory p) internal {
        (, PveTokenDeployer.UlnConfig memory uln) = _receiveSide(to, p.srcEid);
        _dvnVerify(to, p, uln.optionalDVNs.length, uln.confirmations);
    }

    /// @dev Anyone commits the verified packet to the endpoint through the receive library.
    function _commit(uint256 to, Parsed memory p) internal {
        (address lib,) = _receiveSide(to, p.srcEid);
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);
    }

    function _origin(Parsed memory p) internal pure returns (Origin memory) {
        return Origin(p.srcEid, p.sender, p.nonce);
    }

    /// @dev The configured executor of the destination chain calls the endpoint's `lzReceive`.
    function _execute(uint256 to, Parsed memory p) internal {
        _use(to);
        _executeHere(to, p);
    }

    /// @dev Same as `_execute` on the already selected chain, so a test can set an expectation first.
    function _executeHere(uint256 to, Parsed memory p) internal {
        vm.prank(PveChains.executor(nets[to].eid));
        ILayerZeroEndpointV2(nets[to].endpoint).lzReceive(_origin(p), coin, p.guid, p.message, "");
    }

    /// @dev Delivers a sent packet by hand through verification, commit and execution, and checks the destination chain: the recipient
    ///      gets exactly what the message says, this chain's supply grows by that, the coin-wide supply, the pool and the fee
    ///      receiver do not move, and the endpoint's channel state follows each step.
    function _deliver(Sent memory s) internal {
        Parsed memory p = s.parsed;
        Snap memory before = _snap(s.to, s.recipient);
        ILzEndpointExtra ep = ILzEndpointExtra(nets[s.to].endpoint);
        assertEq(ep.inboundPayloadHash(coin, p.srcEid, p.sender, p.nonce), bytes32(0), "nothing is verified yet");

        _dvnVerifyAll(s.to, p);
        _commit(s.to, p);
        _use(s.to);
        assertEq(ep.inboundPayloadHash(coin, p.srcEid, p.sender, p.nonce), p.payloadHash, "the endpoint holds the payload hash");

        vm.expectEmit(true, true, false, true, coin);
        emit IOFT.OFTReceived(p.guid, p.srcEid, s.recipient, s.receivedLD);
        _executeHere(s.to, p);

        assertEq(ep.inboundPayloadHash(coin, p.srcEid, p.sender, p.nonce), bytes32(0), "the payload is cleared once delivered");
        assertEq(ep.lazyInboundNonce(coin, p.srcEid, p.sender), p.nonce, "the channel nonce advanced");
        Snap memory afterReceive = _snap(s.to, s.recipient);
        assertEq(afterReceive.holder - before.holder, s.receivedLD, "the recipient got what the message says");
        assertEq(afterReceive.local - before.local, s.receivedLD, "this chain's supply grew by what was minted");
        assertEq(afterReceive.total, before.total, "coin-wide supply moved");
        assertEq(afterReceive.burned, before.burned);
        assertEq(afterReceive.feeReceiver, before.feeReceiver, "no bridge fee on the receiving side");
        assertEq(afterReceive.pool, before.pool, "the pool's tokens moved");
        assertEq(afterReceive.sqrtPrice, before.sqrtPrice, "the pool's price moved");
        assertEq(afterReceive.liquidity, before.liquidity, "the pool's liquidity moved");
        assertEq(afterReceive.eligible - before.eligible, s.receivedLD, "the arrived tokens join the earning supply");
    }

    /// @dev A whole bridge trip: send, check supply in flight, deliver, check supply at rest.
    function _bridge(uint256 from, uint256 to, address holder, address recipient, uint256 amount) internal returns (Sent memory s) {
        s = _bridgeSend(from, to, holder, recipient, amount);
        _assertSupply(s.receivedLD);
        _deliver(s);
        _assertSupply(0);
    }

    /// @dev A whole-token amount: about half of `balance`, a multiple of 1e18 so no dust is dropped.
    function _half(uint256 balance) internal pure returns (uint256) {
        return balance / 2 / 1 ether * 1 ether;
    }
}
