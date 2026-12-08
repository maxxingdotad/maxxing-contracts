// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {OmniBridge} from "./OmniBridge.sol";

/// @dev Real message delivery between Ethereum, Base and Robinhood Chain. Each message is sent with the token's `send`, picked up from
///      the real endpoint's `PacketSent`, verified by the pathway's own verifiers on the real receive library, committed, and executed
///      through the real endpoint.
contract OmniDeliveryTest is OmniBridge {
    /// @dev What each wallet should hold on each chain after the moves made so far.
    mapping(uint256 chain => mapping(address who => uint256 amount)) internal expected;

    function setUp() public override {
        super.setUp();
        _omniBuy(ETH, alice, 0.2 ether);
        _omniBuy(BASE, bob, 0.2 ether);
        _omniBuy(RH, carol, 0.2 ether);
    }

    // ---------------------------------------------------------------- one leg at a time

    function test_ethereumToBaseDeliversWithTheRealEndpointAndLibraries() public {
        _oneLeg(ETH, BASE, alice, bob);
    }

    function test_baseToRobinhoodDeliversWithTheRealEndpointAndLibraries() public {
        _oneLeg(BASE, RH, bob, carol);
    }

    function test_robinhoodToEthereumDeliversWithTheRealEndpointAndLibraries() public {
        _oneLeg(RH, ETH, carol, alice);
    }

    function _oneLeg(uint256 from, uint256 to, address sender, address receiver) private {
        uint256 amount = _half(_balanceOn(from, sender));
        uint256 senderBefore = _balanceOn(from, sender);
        uint256 receiverBefore = _balanceOn(to, receiver);
        uint256 feeReceiverBefore = _balanceOn(from, treasury);

        Sent memory s = _bridge(from, to, sender, receiver, amount);

        assertEq(s.feeLD, amount / 500, "the bridge fee is 0.2% of the amount, here without dust");
        assertEq(s.receivedLD, amount - amount / 500, "the receiver gets the amount minus the fee");
        assertEq(_balanceOn(from, sender), senderBefore - amount, "the sender lost the amount");
        assertEq(_balanceOn(to, receiver), receiverBefore + amount - amount / 500, "the receiver gained the amount minus the fee");
        assertEq(_balanceOn(from, treasury) - feeReceiverBefore, amount / 500, "the fee receiver on the source chain got the fee");
        assertEq(s.parsed.nonce, 1, "the first message of the pathway");
        assertEq(s.sendLibrary, _sendLibraryOf(from), "the packet went through the pinned send library");
    }

    function _sendLibraryOf(uint256 chain) private view returns (address) {
        return deps[chain].pveTokens.sendLibrary();
    }

    // ---------------------------------------------------------------- the ring and the way back

    function test_ringAndRoundTripLeaveEveryBalanceReconciled() public {
        _syncLedger();
        // Ethereum -> Base -> Robinhood -> Ethereum.
        _move(ETH, BASE, alice, bob, _half(_balanceOn(ETH, alice)));
        _move(BASE, RH, bob, carol, _half(_balanceOn(BASE, bob)));
        _move(RH, ETH, carol, alice, _half(_balanceOn(RH, carol)));
        _assertLedger();
        _assertSupply(0);
        // And back: Ethereum -> Robinhood -> Base -> Ethereum, each leg the other way round.
        _move(ETH, RH, alice, carol, _half(_balanceOn(ETH, alice)));
        _move(RH, BASE, carol, bob, _half(_balanceOn(RH, carol)));
        _move(BASE, ETH, bob, alice, _half(_balanceOn(BASE, bob)));
        _assertLedger();
        _assertSupply(0);
    }

    function test_aTripThereAndBackLosesExactlyTwoBridgeFees() public {
        uint256 start = _balanceOn(ETH, alice);
        uint256 amount = _half(start);
        Sent memory out = _bridge(ETH, BASE, alice, alice, amount);
        uint256 onBase = _balanceOn(BASE, alice);
        assertEq(onBase, out.receivedLD);
        Sent memory back = _bridge(BASE, ETH, alice, alice, onBase);
        assertEq(_balanceOn(BASE, alice), 0, "everything left Base");
        assertEq(_balanceOn(ETH, alice), start - amount + back.receivedLD, "Alice is short exactly the two fees");
        assertEq(start - _balanceOn(ETH, alice), out.feeLD + back.feeLD, "the loss is the two bridge fees");
        assertEq(back.parsed.nonce, 1, "the way back is its own pathway with its own nonce");
        _assertSupply(0);
    }

    function test_messagesOnOnePathwayAreNumberedInOrderAndCanBeDeliveredInOrder() public {
        uint256 amount = _half(_balanceOn(ETH, alice)) / 2;
        Sent memory first = _bridgeSend(ETH, BASE, alice, bob, amount);
        Sent memory second = _bridgeSend(ETH, BASE, alice, bob, amount);
        assertEq(first.parsed.nonce, 1);
        assertEq(second.parsed.nonce, 2);
        assertTrue(first.parsed.guid != second.parsed.guid, "each message has its own guid");
        _assertSupply(first.receivedLD + second.receivedLD);
        uint256 bobBefore = _balanceOn(BASE, bob);
        _deliver(first);
        _deliver(second);
        assertEq(_balanceOn(BASE, bob), bobBefore + first.receivedLD + second.receivedLD);
        _assertSupply(0);
    }

    function test_theRecipientCanBeAnyAddressNotJustAHolder() public {
        address stranger = makeAddr("a wallet with no tokens");
        uint256 amount = _half(_balanceOn(BASE, bob));
        Sent memory s = _bridge(BASE, ETH, bob, stranger, amount);
        assertEq(_balanceOn(ETH, stranger), s.receivedLD);
    }

    function test_theSendersAmountIsRoundedDownToWholeSharedDecimals() public {
        // A send of 1,000 tokens plus 5e11 wei sends 1,000 tokens: the last digits (below 6 shared decimals) stay with the sender.
        uint256 before = _balanceOn(ETH, alice);
        Sent memory s = _bridge(ETH, RH, alice, carol, 1_000 ether + 5e11);
        assertEq(s.sentLD, 1_000 ether);
        assertEq(before - _balanceOn(ETH, alice), 1_000 ether, "only the dust-free part left the sender");
    }

    // ---------------------------------------------------------------- ledger helpers

    function _wallets() private view returns (address[4] memory) {
        return [alice, bob, carol, treasury];
    }

    function _syncLedger() private {
        address[4] memory who = _wallets();
        for (uint256 i; i < CHAINS; ++i) {
            for (uint256 w; w < who.length; ++w) {
                expected[i][who[w]] = _balanceOn(i, who[w]);
            }
        }
    }

    function _move(uint256 from, uint256 to, address sender, address receiver, uint256 amount) private {
        Sent memory s = _bridge(from, to, sender, receiver, amount);
        expected[from][sender] -= s.sentLD;
        expected[from][treasury] += s.feeLD;
        expected[to][receiver] += s.receivedLD;
    }

    function _assertLedger() private {
        address[4] memory who = _wallets();
        for (uint256 i; i < CHAINS; ++i) {
            for (uint256 w; w < who.length; ++w) {
                assertEq(_balanceOn(i, who[w]), expected[i][who[w]], "a balance does not match the moves made");
            }
        }
    }
}
