// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ILayerZeroEndpointV2, MessagingFee, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Packet} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {PacketV1Codec} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";
import {SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {PveChains} from "../../../script/pve/PveChains.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {ILzReceiveLibrary, OmniBridge} from "./OmniBridge.sol";

/// @dev What the real LayerZero endpoint, libraries and the token refuse: replays, tampering, missing or partial verification,
///      senders and chains that are not peers, sends to chains that are not peers, and messages over the message cap.
contract OmniRefusalsTest is OmniBridge {
    uint32 internal constant POLYGON_EID = 30_109;
    uint32 internal constant SOLANA_EID = 30_168;

    function setUp() public override {
        super.setUp();
        _omniBuy(ETH, alice, 0.2 ether);
        _omniBuy(BASE, bob, 0.2 ether);
    }

    function _libOf(uint256 to, uint32 srcEid) internal returns (address lib) {
        _use(to);
        (lib,) = ILayerZeroEndpointV2(nets[to].endpoint).getReceiveLibrary(coin, srcEid);
    }

    /// @dev A packet that goes through the pinned pathway from Ethereum to Base, sent but not verified.
    function _pending() internal returns (Sent memory) {
        return _bridgeSend(ETH, BASE, alice, bob, _half(_balanceOn(ETH, alice)));
    }

    // ---------------------------------------------------------------- replay and tampering

    function test_aPacketReplayedAfterDeliveryIsRefusedByTheEndpoint() public {
        Sent memory s = _bridge(ETH, BASE, alice, bob, _half(_balanceOn(ETH, alice)));
        Parsed memory p = s.parsed;
        uint256 bobBefore = _balanceOn(BASE, bob);

        // The executor calls `lzReceive` again with the same packet: the endpoint cleared the payload, so it finds no hash.
        _use(BASE);
        vm.expectRevert(abi.encodeWithSignature("LZ_PayloadHashNotFound(bytes32,bytes32)", bytes32(0), p.payloadHash));
        _executeHere(BASE, p);

        // The verifiers sign the same packet again and it is committed again: the endpoint refuses to reopen a delivered nonce.
        _dvnVerifyAll(BASE, p);
        address lib = _libOf(BASE, p.srcEid);
        vm.expectRevert(abi.encodeWithSignature("LZ_PathNotVerifiable()"));
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);

        assertEq(_balanceOn(BASE, bob), bobBefore, "nothing was minted by the replays");
        _assertSupply(0);
    }

    function test_aTamperedMessageIsRefusedEvenAfterTheRealOneWasVerified() public {
        Sent memory s = _pending();
        Parsed memory p = s.parsed;
        _dvnVerifyAll(BASE, p);
        _commit(BASE, p);

        // The executor tries to deliver a message that names more tokens than were burned.
        bytes memory inflated = abi.encodePacked(_addr(bob), uint64(uint256(uint64(s.receivedLD / DUST)) * 10));
        bytes32 inflatedHash = keccak256(abi.encodePacked(p.guid, inflated));
        _use(BASE);
        vm.expectRevert(abi.encodeWithSignature("LZ_PayloadHashNotFound(bytes32,bytes32)", p.payloadHash, inflatedHash));
        vm.prank(PveChains.executor(nets[BASE].eid));
        ILayerZeroEndpointV2(nets[BASE].endpoint).lzReceive(_origin(p), coin, p.guid, inflated, "");

        // The same for a message that names another recipient.
        bytes memory redirected = abi.encodePacked(_addr(carol), uint64(s.receivedLD / DUST));
        vm.expectRevert(
            abi.encodeWithSignature(
                "LZ_PayloadHashNotFound(bytes32,bytes32)", p.payloadHash, keccak256(abi.encodePacked(p.guid, redirected))
            )
        );
        vm.prank(PveChains.executor(nets[BASE].eid));
        ILayerZeroEndpointV2(nets[BASE].endpoint).lzReceive(_origin(p), coin, p.guid, redirected, "");

        // The real message still goes through, once.
        uint256 bobBefore = _balanceOn(BASE, bob);
        _executeHere(BASE, p);
        assertEq(_balanceOn(BASE, bob) - bobBefore, s.receivedLD);
        _assertSupply(0);
    }

    // ---------------------------------------------------------------- verification

    function test_executingAMessageNoVerifierHasSeenIsRefused() public {
        Sent memory s = _pending();
        _use(BASE);
        vm.expectRevert(abi.encodeWithSignature("LZ_InvalidNonce(uint64)", s.parsed.nonce));
        _executeHere(BASE, s.parsed);
        _assertSupply(s.receivedLD);
    }

    function test_oneVerifierIsNotEnoughButTwoAre() public {
        Sent memory s = _pending();
        Parsed memory p = s.parsed;
        (address lib, PveTokenDeployer.UlnConfig memory uln) = _receiveSide(BASE, p.srcEid);
        assertEq(uln.optionalDVNThreshold, 2);

        _dvnVerify(BASE, p, 1, uln.confirmations);
        vm.expectRevert(abi.encodeWithSignature("LZ_ULN_Verifying()"));
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);

        // The second verifier completes it. The first one signing again changes nothing.
        _dvnVerify(BASE, p, 2, uln.confirmations);
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);
        uint256 bobBefore = _balanceOn(BASE, bob);
        _execute(BASE, p);
        assertEq(_balanceOn(BASE, bob) - bobBefore, s.receivedLD);
        _assertSupply(0);
    }

    function test_addressesThatAreNotThePathwaysVerifiersDoNotCount() public {
        Sent memory s = _pending();
        Parsed memory p = s.parsed;
        (address lib, PveTokenDeployer.UlnConfig memory uln) = _receiveSide(BASE, p.srcEid);
        // One real verifier, plus three strangers that all claim to have verified.
        _dvnVerify(BASE, p, 1, uln.confirmations);
        for (uint256 k; k < 3; ++k) {
            vm.prank(makeAddr(string.concat("stranger ", vm.toString(k))));
            ILzReceiveLibrary(lib).verify(p.header, p.payloadHash, uln.confirmations);
        }
        vm.expectRevert(abi.encodeWithSignature("LZ_ULN_Verifying()"));
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);
        _assertSupply(s.receivedLD);
    }

    function test_verifiersThatSawTooFewConfirmationsDoNotCount() public {
        Sent memory s = _pending();
        Parsed memory p = s.parsed;
        (address lib, PveTokenDeployer.UlnConfig memory uln) = _receiveSide(BASE, p.srcEid);
        assertGt(uln.confirmations, 0, "the pathway waits for confirmations");
        _dvnVerify(BASE, p, 4, uln.confirmations - 1);
        vm.expectRevert(abi.encodeWithSignature("LZ_ULN_Verifying()"));
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);
        // Two of them saying they saw enough finishes it.
        _dvnVerify(BASE, p, 2, uln.confirmations);
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);
        _execute(BASE, p);
        _assertSupply(0);
    }

    function test_aLaterMessageCannotRunBeforeAnEarlierOneIsVerifiedAndBothDeliverAfterwards() public {
        uint256 amount = _half(_balanceOn(ETH, alice)) / 2;
        Sent memory first = _bridgeSend(ETH, BASE, alice, bob, amount);
        Sent memory second = _bridgeSend(ETH, BASE, alice, bob, amount);
        _dvnVerifyAll(BASE, second.parsed);
        _commit(BASE, second.parsed);
        // The second is verified, the first is not: the endpoint refuses to run the second ahead of a gap.
        _use(BASE);
        vm.expectRevert(abi.encodeWithSignature("LZ_InvalidNonce(uint64)", first.parsed.nonce));
        _executeHere(BASE, second.parsed);
        // Once the first is verified, both can be delivered.
        _dvnVerifyAll(BASE, first.parsed);
        _commit(BASE, first.parsed);
        uint256 bobBefore = _balanceOn(BASE, bob);
        _execute(BASE, second.parsed);
        _execute(BASE, first.parsed);
        assertEq(_balanceOn(BASE, bob) - bobBefore, first.receivedLD + second.receivedLD);
        _assertSupply(0);
    }

    // ---------------------------------------------------------------- senders and chains that are not peers

    function test_aMessageFromASenderThatIsNotThePeerIsRefusedAtCommit() public {
        address attacker = makeAddr("attacker contract on Ethereum");
        Packet memory forged = Packet({
            nonce: 1,
            srcEid: nets[ETH].eid,
            sender: attacker,
            dstEid: nets[BASE].eid,
            receiver: _addr(coin),
            guid: keccak256("forged guid"),
            message: abi.encodePacked(_addr(attacker), uint64(1_000_000_000))
        });
        Parsed memory p = this.parsePacket(PacketV1Codec.encode(forged));
        // Every real verifier of the pathway signs the forged packet.
        _dvnVerifyAll(BASE, p);
        address lib = _libOf(BASE, p.srcEid);
        vm.expectRevert(abi.encodeWithSignature("LZ_PathNotInitializable()"));
        ILzReceiveLibrary(lib).commitVerification(p.header, p.payloadHash);
        // And the executor cannot deliver it either: nothing was committed.
        _use(BASE);
        vm.expectRevert(abi.encodeWithSignature("LZ_InvalidNonce(uint64)", uint64(1)));
        _executeHere(BASE, p);
        assertEq(_balanceOn(BASE, attacker), 0);
        _assertSupply(0);
    }

    function test_aMessageFromAChainThatIsNotAPeerIsRefused() public {
        // A packet that claims to come from Polygon, which this coin does not live on.
        Packet memory forged = Packet({
            nonce: 1,
            srcEid: POLYGON_EID,
            sender: coin,
            dstEid: nets[BASE].eid,
            receiver: _addr(coin),
            guid: keccak256("forged from Polygon"),
            message: abi.encodePacked(_addr(carol), uint64(1_000_000_000))
        });
        Parsed memory p = this.parsePacket(PacketV1Codec.encode(forged));
        _use(BASE);
        (address lib, bool isDefault) = ILayerZeroEndpointV2(nets[BASE].endpoint).getReceiveLibrary(coin, POLYGON_EID);
        assertTrue(isDefault, "no pathway was pinned for Polygon, so LayerZero's default library would carry it");
        // The coin's endpoint-level door for the path stays shut, whatever the verifiers say: the OApp does not allow the path.
        assertFalse(ILayerZeroEndpointV2(nets[BASE].endpoint).initializable(_origin(p), coin), "the path cannot be initialised");
        vm.expectRevert(abi.encodeWithSignature("LZ_InvalidNonce(uint64)", uint64(1)));
        _executeHere(BASE, p);
        assertEq(lib != address(0), true);
        assertEq(_balanceOn(BASE, carol), 0);
        _assertSupply(0);
    }

    function test_theCoinItselfRefusesACallThatIsNotFromTheEndpointOrNotFromThePeer() public {
        _use(BASE);
        Origin memory fromEth = Origin(nets[ETH].eid, _addr(coin), 1);
        bytes memory message = abi.encodePacked(_addr(bob), uint64(1_000_000));
        // Not the endpoint.
        vm.expectRevert(abi.encodeWithSignature("OnlyEndpoint(address)", address(this)));
        PvEToken(coin).lzReceive(fromEth, keccak256("guid"), message, address(0), "");
        // The endpoint itself, with a sender that is not the peer on that chain.
        Origin memory wrongSender = Origin(nets[ETH].eid, _addr(alice), 1);
        vm.expectRevert(abi.encodeWithSignature("OnlyPeer(uint32,bytes32)", wrongSender.srcEid, wrongSender.sender));
        vm.prank(nets[BASE].endpoint);
        PvEToken(coin).lzReceive(wrongSender, keccak256("guid"), message, address(0), "");
        // The endpoint, a chain with no peer.
        Origin memory wrongChain = Origin(POLYGON_EID, _addr(coin), 1);
        vm.expectRevert(abi.encodeWithSignature("NoPeer(uint32)", POLYGON_EID));
        vm.prank(nets[BASE].endpoint);
        PvEToken(coin).lzReceive(wrongChain, keccak256("guid"), message, address(0), "");
        assertFalse(PvEToken(coin).allowInitializePath(wrongSender));
        assertFalse(PvEToken(coin).allowInitializePath(wrongChain));
        assertTrue(PvEToken(coin).allowInitializePath(fromEth));
    }

    function test_noOneCanChangeThePeersLibrariesOrDelegateAfterLaunch() public {
        _use(BASE);
        PvEToken t = PvEToken(coin);
        address[3] memory callers = [creator, owner, address(this)];
        for (uint256 k; k < callers.length; ++k) {
            vm.prank(callers[k]);
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", callers[k]));
            t.setPeer(POLYGON_EID, _addr(callers[k]));
            vm.prank(callers[k]);
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", callers[k]));
            t.setPeer(nets[ETH].eid, _addr(callers[k]));
            vm.prank(callers[k]);
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", callers[k]));
            t.setDelegate(callers[k]);
            // The endpoint only lets the app or its delegate change its libraries, and the app has no delegate.
            vm.prank(callers[k]);
            vm.expectRevert(abi.encodeWithSignature("LZ_Unauthorized()"));
            ILayerZeroEndpointV2(nets[BASE].endpoint).setSendLibrary(coin, nets[ETH].eid, address(0));
            vm.prank(callers[k]);
            vm.expectRevert(abi.encodeWithSignature("LZ_Unauthorized()"));
            ILayerZeroEndpointV2(nets[BASE].endpoint).setReceiveLibrary(coin, nets[ETH].eid, address(0), 0);
        }
    }

    // ---------------------------------------------------------------- sends that are refused

    function test_aSendToAChainThatIsNotAPeerIsRefused() public {
        _use(ETH);
        uint32[3] memory notPeers = [POLYGON_EID, SOLANA_EID, nets[ETH].eid];
        for (uint256 k; k < notPeers.length; ++k) {
            SendParam memory sp = SendParam(notPeers[k], _addr(bob), 1_000 ether, 0, "", "", "");
            vm.expectRevert(abi.encodeWithSignature("NoPeer(uint32)", notPeers[k]));
            PvEToken(coin).quoteSend(sp, false);
            vm.deal(alice, 1 ether);
            vm.expectRevert(abi.encodeWithSignature("NoPeer(uint32)", notPeers[k]));
            vm.prank(alice);
            PvEToken(coin).send{value: 0.1 ether}(sp, MessagingFee(0.1 ether, 0), alice);
        }
        assertEq(PvEToken(coin).balanceOf(alice), _balanceOn(ETH, alice));
        _assertSupply(0);
    }

    function test_aRecipientThatIsZeroOrDoesNotFitInTwentyBytesIsRefused() public {
        _use(ETH);
        vm.deal(alice, 1 ether);
        SendParam memory zero = SendParam(nets[BASE].eid, bytes32(0), 1_000 ether, 0, "", "", "");
        vm.expectRevert(PvEToken.InvalidRecipient.selector);
        vm.prank(alice);
        PvEToken(coin).send{value: 0.1 ether}(zero, MessagingFee(0.1 ether, 0), alice);
        SendParam memory wide = SendParam(nets[BASE].eid, bytes32(uint256(1) << 200), 1_000 ether, 0, "", "", "");
        vm.expectRevert(PvEToken.InvalidRecipient.selector);
        vm.prank(alice);
        PvEToken(coin).send{value: 0.1 ether}(wide, MessagingFee(0.1 ether, 0), alice);
        _assertSupply(0);
    }

    function test_aMessageAboveTheMessageCapIsRefusedByTheRealSendLibrary() public {
        // The token adds nothing of its own to the cap: the send library's executor setting, `messageCap` (10,000 bytes), is what
        // refuses. A plain send is 40 bytes. A compose part adds the sender (32 bytes) and the compose bytes to the 40.
        uint32 cap = PveChains.messageCap(nets[BASE].eid);
        assertEq(cap, 10_000);
        // Type-3 option with 200,000 gas for `lzReceive`: a compose send has no enforced options of its own to borrow.
        bytes memory options = abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), uint128(200_000));

        _use(ETH);
        SendParam memory atCap = SendParam(nets[BASE].eid, _addr(bob), 1_000 ether, 0, options, new bytes(cap - 72), "");
        MessagingFee memory fee = PvEToken(coin).quoteSend(atCap, false);
        assertGt(fee.nativeFee, 0, "a message of exactly the cap is quoted");

        SendParam memory overCap = SendParam(nets[BASE].eid, _addr(bob), 1_000 ether, 0, options, new bytes(cap - 72 + 1), "");
        vm.expectRevert(abi.encodeWithSignature("LZ_MessageLib_InvalidMessageSize(uint256,uint256)", uint256(cap) + 1, uint256(cap)));
        PvEToken(coin).quoteSend(overCap, false);
        vm.deal(alice, 10 ether);
        vm.expectRevert(abi.encodeWithSignature("LZ_MessageLib_InvalidMessageSize(uint256,uint256)", uint256(cap) + 1, uint256(cap)));
        vm.prank(alice);
        PvEToken(coin).send{value: 5 ether}(overCap, MessagingFee(5 ether, 0), alice);
        _assertSupply(0);
    }
}
