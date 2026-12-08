// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MessagingFee, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {PveBase} from "./PveBase.sol";

/// @dev Sending and receiving an omnichain token, burns, and the reward and vote features on it.
contract PveBridgeTest is PveBase {
    PvEToken internal token;

    function _plain() internal {
        token = _deployPve(0, alice);
    }

    // ---------------------------------------------------------------- send

    function test_aSendBurnsWhatArrivesAndPaysTheBridgeFee() public {
        _plain();
        _send(token, alice, SOL_EID, _addr(bob), 1_000 ether);
        // 0.2% of 1,000 is 2 tokens to the fee receiver; the other 998 are burned here and minted on the other chain.
        assertEq(token.balanceOf(alice), CHAIN_SUPPLY - 1_000 ether);
        assertEq(token.balanceOf(bridgeFeeTo), 2 ether);
        assertEq(token.localSupply(), CHAIN_SUPPLY - 998 ether);
        assertEq(token.totalSupply(), 3 * CHAIN_SUPPLY, "the coin-wide figure does not move");
        assertEq(token.burned(), 0, "bridge sends are not burns");
        assertEq(endpoint.sends(), 1);
        assertEq(endpoint.lastDstEid(), SOL_EID);
        assertEq(endpoint.lastReceiver(), solanaPeer);
        assertEq(endpoint.lastMessage(), _message(_addr(bob), 998 ether), "the message carries the received amount");
    }

    function test_aSendRemovesDustBelowTheSharedPrecision() public {
        _plain();
        // The wire carries 6 decimals; the 18-decimal amount loses what is below 1e12.
        _send(token, alice, ETH_EID, _addr(bob), 1_000 ether + 123_456_789);
        assertEq(token.balanceOf(alice), CHAIN_SUPPLY - 1_000 ether, "the dust stays with the sender");
        assertEq(token.balanceOf(bridgeFeeTo), 2 ether);
    }

    function test_theFeeIsRoundedDownWithoutDust() public {
        _plain();
        // 0.2% of 1,234.567891 tokens is 2.469135782, kept to 6 decimals: 2.469135.
        uint256 amount = 1_234.567891 ether;
        _send(token, alice, ETH_EID, _addr(bob), amount);
        assertEq(token.balanceOf(bridgeFeeTo), 2.469135 ether);
        assertEq(token.localSupply(), CHAIN_SUPPLY - (amount - 2.469135 ether));
    }

    function test_aSendBelowTheMinimumIsRefused() public {
        _plain();
        SendParam memory param = SendParam(SOL_EID, _addr(bob), 1_000 ether, 999 ether, "", "", "");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("SlippageExceeded(uint256,uint256)", 998 ether, 999 ether));
        token.send{value: 1}(param, MessagingFee(1, 0), alice);
        param.minAmountLD = 998 ether;
        vm.prank(alice);
        token.send{value: 1}(param, MessagingFee(1, 0), alice);
    }

    function test_aSendToAZeroRecipientIsRefused() public {
        _plain();
        SendParam memory param = SendParam(SOL_EID, bytes32(0), 1 ether, 0, "", "", "");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(PvEToken.InvalidRecipient.selector);
        token.send{value: 1}(param, MessagingFee(1, 0), alice);
    }

    function test_anEvmRecipientMustFitIn20Bytes() public {
        _plain();
        bytes32 wide = bytes32(uint256(1) << 200);
        SendParam memory param = SendParam(ETH_EID, wide, 1 ether, 0, "", "", "");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(PvEToken.InvalidRecipient.selector);
        token.send{value: 1}(param, MessagingFee(1, 0), alice);
        // Solana addresses use all 32 bytes.
        _send(token, alice, SOL_EID, wide, 1 ether);
        assertEq(endpoint.lastMessage(), _message(wide, 0.998 ether));
    }

    function test_aSendToAChainWithoutAPeerIsRefused() public {
        _plain();
        SendParam memory param = SendParam(uint32(30_999), _addr(bob), 1 ether, 0, "", "", "");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("NoPeer(uint32)", uint32(30_999)));
        token.send{value: 1}(param, MessagingFee(1, 0), alice);
    }

    function test_aSendOverTheBalanceReverts() public {
        _plain();
        SendParam memory param = SendParam(SOL_EID, _addr(bob), 1 ether, 0, "", "", "");
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        vm.expectRevert();
        token.send{value: 1}(param, MessagingFee(1, 0), bob);
    }

    function test_theQuoteComesFromTheEndpoint() public {
        _plain();
        SendParam memory param = SendParam(SOL_EID, _addr(bob), 1 ether, 0, "", "", "");
        assertEq(token.quoteSend(param, false).nativeFee, 1);
    }

    // ---------------------------------------------------------------- receive

    function test_aDeliveryMintsToTheRecipientOnThisChain() public {
        _plain();
        _send(token, alice, SOL_EID, _addr(bob), 1_000 ether);
        _deliver(token, ETH_EID, _addr(carol), 500 ether);
        assertEq(token.balanceOf(carol), 500 ether);
        assertEq(token.localSupply(), CHAIN_SUPPLY - 998 ether + 500 ether);
        assertEq(token.totalSupply(), 3 * CHAIN_SUPPLY);
    }

    function test_aDeliveryToTheZeroAddressGoesToTheBurnAddress() public {
        _plain();
        _deliver(token, ETH_EID, bytes32(0), 10 ether);
        assertEq(token.balanceOf(DEAD), 10 ether);
    }

    function test_theLocalSupplyNeverPassesTheCap() public {
        _plain();
        // Everything beyond this chain's own supply can be received: the other two chains' share.
        _deliver(token, ETH_EID, _addr(bob), 2 * CHAIN_SUPPLY);
        assertEq(token.localSupply(), token.localCap());
        Origin memory origin = Origin(ETH_EID, token.peers(ETH_EID), 2);
        bytes memory message = _message(_addr(bob), 1e12);
        vm.prank(address(endpoint));
        vm.expectRevert(PvEToken.SupplyCapReached.selector);
        token.lzReceive(origin, keccak256("g"), message, address(0), "");
        // Room appears when tokens leave.
        _send(token, bob, SOL_EID, _addr(carol), 1_000 ether);
        _deliver(token, ETH_EID, _addr(bob), 998 ether);
        assertEq(token.localSupply(), token.localCap());
    }

    function test_onlyTheEndpointDelivers() public {
        _plain();
        Origin memory origin = Origin(ETH_EID, token.peers(ETH_EID), 1);
        bytes memory message = _message(_addr(alice), 1e12);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("OnlyEndpoint(address)", alice));
        token.lzReceive(origin, keccak256("g"), message, address(0), "");
    }

    function test_onlyTheCoinsOwnPeerOnAChainIsAccepted() public {
        _plain();
        bytes32 imposter = _addr(alice);
        vm.prank(address(endpoint));
        vm.expectRevert(abi.encodeWithSignature("OnlyPeer(uint32,bytes32)", ETH_EID, imposter));
        token.lzReceive(Origin(ETH_EID, imposter, 1), keccak256("g"), _message(_addr(alice), 1e12), address(0), "");
        vm.prank(address(endpoint));
        vm.expectRevert(abi.encodeWithSignature("NoPeer(uint32)", uint32(30_999)));
        token.lzReceive(Origin(30_999, imposter, 1), keccak256("g"), _message(_addr(alice), 1e12), address(0), "");
    }

    function test_aDeliveryFromSolanaUsesTheStoreAccountPeer() public {
        _plain();
        vm.prank(address(endpoint));
        token.lzReceive(Origin(SOL_EID, solanaPeer, 1), keccak256("g"), _message(_addr(bob), 7 ether), address(0), "");
        assertEq(token.balanceOf(bob), 7 ether);
    }

    // ---------------------------------------------------------------- burn

    function test_burnsAreCountedAndLeaveTheCoinWideSupplyAlone() public {
        _plain();
        vm.prank(alice);
        token.burn(40 ether);
        assertEq(token.burned(), 40 ether);
        assertEq(token.localSupply(), CHAIN_SUPPLY - 40 ether);
        assertEq(token.totalSupply(), 3 * CHAIN_SUPPLY);
        vm.prank(alice);
        token.approve(bob, 10 ether);
        vm.prank(bob);
        token.burnFrom(alice, 10 ether);
        assertEq(token.burned(), 50 ether);
        assertEq(token.localSupply(), CHAIN_SUPPLY - 50 ether);
    }

    function test_aFailedBurnLeavesTheCounterAlone() public {
        _plain();
        vm.prank(bob);
        vm.expectRevert();
        token.burn(1);
        assertEq(token.burned(), 0);
    }

    // ---------------------------------------------------------------- features on the omnichain token

    function test_theBridgeFeeReceiverEarnsNoRewards() public {
        token = _deployPve(REWARDS, alice);
        token.setModule(tModule);
        assertTrue(token.rewardExcluded(bridgeFeeTo));
        assertEq(token.eligibleSupply(), CHAIN_SUPPLY);
        _send(token, alice, SOL_EID, _addr(bob), 1_000 ether);
        assertEq(token.eligibleSupply(), CHAIN_SUPPLY - 1_000 ether, "the fee left the earning set; the rest was burned");
        _deliver(token, ETH_EID, _addr(bob), 500 ether);
        assertEq(token.eligibleSupply(), CHAIN_SUPPLY - 1_000 ether + 500 ether);
    }

    function test_rewardsOnAnOmnichainTokenUseTheCoinWideSupplyAsTheirCap() public {
        token = _deployPve(REWARDS, alice);
        token.setModule(tModule);
        vm.prank(tModule);
        assertTrue(token.distribute(0, 1_000_000));
        assertGt(token.accumulated(0, alice), 999_000);
        assertLe(token.accumulated(0, alice), 1_000_000);
    }

    function test_voteLocksApplyToABridgeSend() public {
        token = _deployPve(VOTES, alice);
        vm.prank(tTakeover);
        token.lock(alice, CHAIN_SUPPLY - 500 ether);
        SendParam memory param = SendParam(SOL_EID, _addr(bob), 600 ether, 0, "", "", "");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        token.send{value: 1}(param, MessagingFee(1, 0), alice);
        _send(token, alice, SOL_EID, _addr(bob), 500 ether);
        assertEq(token.balanceOf(alice), CHAIN_SUPPLY - 500 ether);
    }

    function test_anOmnichainTokenCanTurnRewardsOnLikeAnyVotesToken() public {
        token = _deployPve(VOTES, alice);
        token.setModule(tModule);
        vm.prank(tModule);
        token.activateRewards();
        assertTrue(token.rewardsOn());
        assertEq(token.eligibleSupply(), CHAIN_SUPPLY);
    }

    function test_aFirstTimeHolderDeliveryFitsTheGasTheDeployerEnforces() public {
        token = _deployPve(REWARDS | VOTES | ESCROW, alice);
        token.setModule(tModule);
        vm.prank(tModule);
        token.distribute(0, 1_000_000);
        _later();
        Origin memory origin = Origin(ETH_EID, token.peers(ETH_EID), 1);
        bytes memory message = _message(_addr(dave), 50_000 ether);
        vm.prank(address(endpoint));
        uint256 before = gasleft();
        token.lzReceive(origin, keccak256("g"), message, address(0), "");
        uint256 used = before - gasleft();
        emit log_named_uint("delivery to a first-time holder with every feature, gas", used);
        assertLe(used, LZ_RECEIVE_GAS, "within the gas given to every delivery");
        assertEq(token.holderIndexPlusOne(dave), 1);
    }
}
