// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MessagingFee} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {OmniBridge} from "./OmniBridge.sol";

/// @dev Holder rewards and vote locks of the omnichain coin across chains: bridged-in tokens earn on the destination chain only from
///      the moment they arrive, tokens sent away stop earning on the source chain but keep what they earned, and tokens locked behind
///      a takeover vote cannot be bridged out.
contract OmniRewardsTest is OmniBridge {
    uint256 internal constant MAGNITUDE = 2 ** 128;

    function _moduleOf(uint256 i) internal view returns (MarketModule) {
        return MarketModule(payable(deps[i].marketCore.market(coin).module));
    }

    /// @dev One round of fees on chain `i`: `buyer` buys for `amountIn`, then the Creator Wallet claims, which makes the module collect
    ///      the creator fee and share its reward part with the holders. Returns the sum of the reward-per-token increases of every
    ///      distribution on the holder stream in that time (scaled by 2^128), and how much was shared.
    function _round(uint256 i, address buyer, uint256 amountIn) internal returns (uint256 rpt, uint256 shared) {
        _use(i);
        vm.recordLogs();
        _omniBuy(i, buyer, amountIn);
        _use(i);
        // The trade's own job may already have collected and paid the fee; a claim with nothing left is refused and changes nothing.
        MarketModule module = _moduleOf(i);
        vm.prank(creatorWallet);
        try module.claimAll(creatorWallet) returns (uint256) {} catch {}
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 k; k < logs.length; ++k) {
            if (
                logs[k].emitter == coin && logs[k].topics[0] == keccak256("RewardsDistributed(uint8,uint256,uint256)")
                    && logs[k].topics[1] == bytes32(0)
            ) {
                (uint256 amount, uint256 supply) = abi.decode(logs[k].data, (uint256, uint256));
                rpt += Math.mulDiv(amount, MAGNITUDE, supply);
                shared += amount;
            }
        }
        assertGt(shared, 0, "the round shared nothing with holders");
        _tick(i, 2);
    }

    function _accumulated(uint256 i, address who) internal returns (uint256) {
        _use(i);
        return PvEToken(coin).accumulated(0, who);
    }

    // ---------------------------------------------------------------- bridged-in tokens earn from arrival only

    function test_tokensBridgedInEarnOnTheDestinationChainOnlyFromArrival() public {
        _omniBuy(BASE, bob, 0.3 ether);
        _omniBuy(ETH, alice, 0.3 ether);

        // Round 1 on Base, before Alice's tokens exist there.
        (uint256 rpt1,) = _round(BASE, carol, 0.3 ether);
        uint256 bobEarned1 = _accumulated(BASE, bob);
        assertGt(bobEarned1, 0, "Bob earned from round 1");
        assertEq(bobEarned1, rpt1 * _balanceOn(BASE, bob) / MAGNITUDE, "Bob's share of round 1");
        assertEq(_accumulated(BASE, alice), 0, "Alice holds nothing on Base yet");

        // Alice's tokens arrive on Base through the real endpoint.
        Sent memory s = _bridge(ETH, BASE, alice, alice, _half(_balanceOn(ETH, alice)));
        uint256 aliceOnBase = _balanceOn(BASE, alice);
        assertEq(aliceOnBase, s.receivedLD);
        assertEq(_accumulated(BASE, alice), 0, "arriving tokens earn nothing from rounds before they arrived");
        _use(BASE);
        assertEq(PvEToken(coin).withdrawable(0, alice), 0);
        assertEq(_accumulated(BASE, bob), bobEarned1, "Bob's earnings did not change when tokens arrived");
        assertEq(
            PvEToken(coin).holderIndexPlusOne(alice) != 0,
            aliceOnBase >= PvEToken(coin).MIN_INDEX_BALANCE(),
            "listed as a holder on arrival"
        );

        // Round 2: Alice's tokens are in the earning supply.
        (uint256 rpt2,) = _round(BASE, carol, 0.3 ether);
        assertEq(_accumulated(BASE, alice), rpt2 * aliceOnBase / MAGNITUDE, "Alice earns only from round 2, on her arrived balance");
        assertGt(_accumulated(BASE, alice), 0);
        assertEq(_accumulated(BASE, bob), (rpt1 + rpt2) * _balanceOn(BASE, bob) / MAGNITUDE, "Bob earns from both rounds");

        // Alice claims her round 2 share on Base: she is paid exactly that, in Base's quote (the native coin).
        uint256 owed = _accumulated(BASE, alice);
        _use(BASE);
        // The payout goes to a fresh address: the well-known test addresses (alice and the others) hold code on the live chains, and
        // some forward any native coin they receive.
        address sink = vm.addr(uint256(keccak256("omni rewards claim receiver")));
        assertEq(sink.code.length, 0);
        MarketModule module = _moduleOf(BASE);
        vm.prank(alice);
        uint256 paid = module.claimAll(sink);
        assertEq(paid, owed, "the claim pays the earned amount");
        assertEq(sink.balance, owed, "the payout arrived");
        assertEq(PvEToken(coin).withdrawable(0, alice), 0, "nothing left to claim");
        assertEq(_accumulated(BASE, alice), owed, "earned is kept, only the payout is recorded");
    }

    // ---------------------------------------------------------------- tokens sent away stop earning but keep what they earned

    function test_tokensSentAwayLeaveTheSendersEarningSupplyButKeepEarnedRewards() public {
        _omniBuy(ETH, alice, 0.3 ether);
        _round(ETH, carol, 0.3 ether);
        uint256 earned = _accumulated(ETH, alice);
        assertGt(earned, 0, "Alice earned on Ethereum");

        Sent memory s = _bridge(ETH, RH, alice, bob, _half(_balanceOn(ETH, alice)));
        assertEq(_accumulated(ETH, alice), earned, "what Alice earned stays hers after she sends tokens away");
        _use(ETH);
        assertEq(PvEToken(coin).withdrawable(0, alice), earned);

        // From now on she earns on what she kept, not on what she sent.
        uint256 kept = _balanceOn(ETH, alice);
        (uint256 rpt,) = _round(ETH, carol, 0.3 ether);
        assertApproxEqAbs(_accumulated(ETH, alice), earned + rpt * kept / MAGNITUDE, 1, "new rounds pay on the balance that stayed");

        // The bridge fee receiver holds fee tokens on Ethereum and earns nothing.
        _use(ETH);
        assertTrue(PvEToken(coin).rewardExcluded(treasury));
        assertGe(PvEToken(coin).balanceOf(treasury), s.feeLD);
        assertEq(_accumulated(ETH, treasury), 0, "the bridge fee receiver earns no rewards");
        // And Bob on Robinhood has the arrived tokens but no earlier round there.
        assertEq(_accumulated(RH, bob), 0);
    }

    // ---------------------------------------------------------------- vote locks

    function test_tokensLockedBehindAVoteCannotBeBridgedOut() public {
        uint256 held = _omniBuy(BASE, bob, 0.3 ether);
        uint256 free = 100 ether;
        uint256 locked = held - free;
        _use(BASE);
        PvEToken t = PvEToken(coin);
        assertEq(t.takeover(), address(deps[BASE].takeover), "the coin takes votes from this chain's takeover contract");
        vm.prank(address(deps[BASE].takeover));
        t.lock(bob, locked);
        assertEq(t.lockedOf(bob), locked);

        // One whole shared-decimal step over the free part is refused with the token's own error, before anything is sent.
        _expectLockedSend(bob, free + 1e12);
        assertEq(t.balanceOf(bob), held, "nothing left");
        assertEq(t.localSupply(), TOTAL_SUPPLY, "nothing burned");

        // Exactly the free part goes through the real endpoint and arrives.
        Sent memory s = _bridge(BASE, ETH, bob, alice, free);
        assertEq(s.sentLD, free);
        assertEq(_balanceOn(BASE, bob), locked, "only the locked tokens remain");
        _use(BASE);
        assertEq(t.lockedOf(bob), locked, "the lock did not change");

        // The smallest send is refused now.
        _expectLockedSend(bob, 1e12);

        // When the takeover contract releases the lock, the rest can go.
        _use(BASE);
        vm.prank(address(deps[BASE].takeover));
        t.unlock(bob, locked);
        _bridge(BASE, RH, bob, bob, _half(locked));
    }

    /// @dev `holder` sends `amount` from Base to Ethereum, which the token refuses because the tokens are locked.
    function _expectLockedSend(address holder, uint256 amount) internal {
        _use(BASE);
        SendParam memory sp = _sendParam(ETH, holder, amount);
        MessagingFee memory fee = PvEToken(coin).quoteSend(sp, false);
        vm.deal(holder, holder.balance + fee.nativeFee);
        vm.expectRevert(RewardBase.TokensLocked.selector);
        vm.prank(holder);
        PvEToken(coin).send{value: fee.nativeFee}(sp, fee, holder);
    }
}
