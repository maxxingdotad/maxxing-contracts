// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ReferralRegistry} from "../../../src/fees/ReferralRegistry.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev Paying less fee than the design asks: another swap contract, hook data tricks, forged referrals, tiny trades.
contract FeeAvoidanceTest is AttackBase {
    uint256 internal victimKey = uint256(keccak256("victim key"));
    address internal victimWallet;

    function setUp() public override {
        super.setUp();
        victimWallet = vm.addr(victimKey);
        vm.deal(victimWallet, 100 ether);
    }

    /// @dev Platform fee credited to the treasury plus all creator fee recorded for `token`, whether it still waits in the ledger or a
    ///      fee job inside a trade has already paid it on to the module.
    function _recorded(address token) internal returns (uint256 platform, uint256 project) {
        platform = d.ledger.nativeOwed(treasury) + treasury.balance;
        project = _creatorFeeRecorded(token);
    }

    function _swapBuyWithData(address token, address who, uint256 amountIn, bytes memory hookData) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        swapper.swap{value: amountIn}(
            key, SwapParams(true, -int256(amountIn), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), hookData
        );
    }

    function _expectedFees(address token, uint256 volume) internal view returns (uint256 platform, uint256 project) {
        uint256 protocolBps = d.marketCore.market(token).protocolFeeBps;
        uint256 bps = protocolBps + d.marketCore.market(token).projectFeeBps;
        uint256 total = (volume * bps + 9_999) / 10_000;
        platform = total * protocolBps / bps;
        project = total - platform;
    }

    function test_tradingThePoolThroughAnotherSwapContractPaysTheSameFees() public {
        address token = _launchLanes("FA1", 5_000, 5_000);
        (uint256 platformBefore, uint256 projectBefore) = _recorded(token);
        _swapBuy(token, alice, 1 ether);
        (uint256 platformAfter, uint256 projectAfter) = _recorded(token);
        (uint256 platform, uint256 project) = _expectedFees(token, 1 ether);
        assertEq(platformAfter - platformBefore, platform, "platform fee to the wei");
        assertEq(projectAfter - projectBefore, project, "creator fee to the wei");
        assertGt(platform + project, 0);
    }

    function test_referralTagInHookDataThroughAnUntrustedContractCreditsNoOne() public {
        address token = _launchLanes("FA2", 5_000, 5_000);
        (uint256 platformBefore,) = _recorded(token);
        _swapBuyWithData(token, alice, 1 ether, abi.encode(d.hook.REFERRAL_TAG(), attacker));
        (uint256 platformAfter,) = _recorded(token);
        (uint256 platform,) = _expectedFees(token, 1 ether);
        assertEq(d.ledger.nativeOwed(attacker), 0, "an untrusted caller cannot name who earns");
        assertEq(platformAfter - platformBefore, platform, "the treasury keeps the whole platform fee");
    }

    function test_selfReferralThroughTheRouterEarnsNothing() public {
        address token = _launchLanes("FA3", 5_000, 5_000);
        (uint256 platformBefore,) = _recorded(token);
        vm.prank(attacker);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, attacker, type(uint256).max, attacker);
        (uint256 platformAfter,) = _recorded(token);
        (uint256 platform,) = _expectedFees(token, 1 ether);
        assertEq(d.referrals.referrerOf(attacker), address(0), "a self-referral is not bound");
        assertEq(d.ledger.nativeOwed(attacker), 0);
        assertEq(platformAfter - platformBefore, platform);
    }

    function test_referralLoopsAreRefused() public {
        vm.prank(alice);
        d.referrals.bind(bob);
        vm.prank(bob);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        d.referrals.bind(alice);
        // A longer loop is refused as well.
        vm.prank(bob);
        d.referrals.bind(carol);
        vm.prank(carol);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        d.referrals.bind(alice);
    }

    function test_forgedAndReplayedSignedReferralsCreditNobodyTwice() public {
        address token = _launchLanes("FA4", 5_000, 5_000);
        bytes32 poolId = d.hook.marketIdByToken(token);
        bytes32 tag = d.hook.SIGNED_REFERRAL_TAG();
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;

        // 1. The attacker signs with their own key but names the victim as the trader: not the victim's signature, so ignored.
        bytes32 forgedDigest = d.hook.referralDigest(victimWallet, attacker, address(swapper), poolId, true, -int256(1 ether), 0, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(uint256(keccak256("attacker key")), forgedDigest);
        _swapBuyWithData(token, alice, 1 ether, abi.encode(tag, victimWallet, attacker, uint256(0), deadline, abi.encodePacked(r, s, v)));
        assertEq(d.hook.referralNonce(victimWallet), 0, "a forged signature does not use up the victim's nonce");
        assertEq(d.ledger.nativeOwed(attacker), 0, "and credits no one");

        // 2. The victim's real signature, for one swap of 1 ether through this swap contract, is honoured once.
        bytes32 digest = d.hook.referralDigest(victimWallet, attacker, address(swapper), poolId, true, -int256(1 ether), 0, deadline);
        (v, r, s) = vm.sign(victimKey, digest);
        bytes memory data = abi.encode(tag, victimWallet, attacker, uint256(0), deadline, abi.encodePacked(r, s, v));
        _next();
        _swapBuyWithData(token, alice, 1 ether, data);
        assertEq(d.hook.referralNonce(victimWallet), 1);
        uint256 credited = d.ledger.nativeOwed(attacker);
        (uint256 platform,) = _expectedFees(token, 1 ether);
        uint256 pool = platform * d.ledger.referralShareBps() / 10_000;
        assertEq(credited, pool * d.ledger.level1Bps() / 10_000, "level 1 share of the referral pool, to the wei");

        // 3. Replaying the same bytes is ignored: the nonce moved on, the swap still happens, nobody is credited again.
        _next();
        _swapBuyWithData(token, alice, 1 ether, data);
        assertEq(d.ledger.nativeOwed(attacker), credited, "replay earns nothing");
        assertEq(d.hook.referralNonce(victimWallet), 1);

        // 4. A fresh nonce signed for 1 ether cannot be reused for another amount.
        digest = d.hook.referralDigest(victimWallet, attacker, address(swapper), poolId, true, -int256(1 ether), 1, deadline);
        (v, r, s) = vm.sign(victimKey, digest);
        _next();
        _swapBuyWithData(token, alice, 2 ether, abi.encode(tag, victimWallet, attacker, uint256(1), deadline, abi.encodePacked(r, s, v)));
        assertEq(d.hook.referralNonce(victimWallet), 1, "a signature for another amount is ignored");
        assertEq(d.ledger.nativeOwed(attacker), credited);
    }

    function test_splitTradesNeverPayLessFeeThanTheSameVolumeInOne() public {
        address token = _launchLanes("FA5", 5_000, 5_000);
        uint256 piece = 33; // the fee on one piece, 0.99 wei, rounds up to 1 wei
        uint256 count = 100;
        (uint256 platformBefore, uint256 projectBefore) = _recorded(token);
        for (uint256 i; i < count; ++i) {
            vm.prank(alice);
            d.router.buyExactInput{value: piece}(token, piece, 1, alice, type(uint256).max, address(0));
            _next();
        }
        (uint256 platformAfter, uint256 projectAfter) = _recorded(token);
        uint256 paid = platformAfter - platformBefore + projectAfter - projectBefore;
        uint256 oneTrade = (piece * count * (d.marketCore.market(token).protocolFeeBps + d.marketCore.market(token).projectFeeBps)) / 10_000;
        assertGe(paid, oneTrade, "splitting never lowers the fee");
        assertEq(paid, count, "each piece paid the rounded-up wei");
    }

    function test_tinyExactOutputTradesAlwaysPayAtLeastOneWeiOfFee() public {
        address token = _launchLanes("FA6", 5_000, 5_000);
        uint256 got = _buy(token, alice, 1 ether);
        _next();
        vm.prank(alice);
        ERC20(token).approve(address(d.router), type(uint256).max);
        (uint256 platformBefore, uint256 projectBefore) = _recorded(token);
        uint256 count = 40;
        for (uint256 i; i < count; ++i) {
            vm.prank(alice);
            d.router.sellExactOutput(token, 1, got / 4, alice, type(uint256).max);
            _next();
        }
        (uint256 platformAfter, uint256 projectAfter) = _recorded(token);
        assertGe(platformAfter - platformBefore + projectAfter - projectBefore, count, "at least one wei of fee per trade");
        // And an exact-output buy of one token unit pays at least a wei of fee as well.
        (platformBefore, projectBefore) = _recorded(token);
        vm.prank(bob);
        d.router.buyExactOutput{value: 1 ether}(token, 1, 1 ether, bob, type(uint256).max, address(0));
        (platformAfter, projectAfter) = _recorded(token);
        assertGe(platformAfter - platformBefore + projectAfter - projectBefore, 1);
    }
}
