// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ReferralRegistry} from "../../../src/fees/ReferralRegistry.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev A contract wallet that approves one passport digest.
contract PassportWallet is IERC1271 {
    bytes32 public approved;

    function approve(bytes32 digest) external {
        approved = digest;
    }

    function isValidSignature(bytes32 digest, bytes calldata) external view returns (bytes4) {
        return digest == approved ? IERC1271.isValidSignature.selector : bytes4(0xffffffff);
    }
}

/// @dev Binding once, self-referral, cycles, who may bind for whom, passports, and how the three levels resolve.
contract ReferralRegistryTest is SwapBase {
    ReferralRegistry internal registry;
    address internal a;
    address internal b;
    address internal c;
    uint256 internal aKey;

    function setUp() public override {
        super.setUp();
        registry = d.referrals;
        (a, aKey) = makeAddrAndKey("a");
        b = makeAddr("b");
        c = makeAddr("c");
    }

    // ---------------------------------------------------------------- bind

    function test_bindOnceAndForGood() public {
        vm.expectEmit(true, true, false, true, address(registry));
        emit ReferralRegistry.ReferralBound(a, b);
        vm.prank(a);
        registry.bind(b);
        assertEq(registry.referrerOf(a), b);
        vm.prank(a);
        vm.expectRevert(ReferralRegistry.AlreadyBound.selector);
        registry.bind(c);
        assertEq(registry.referrerOf(a), b, "nobody can change a binding");
    }

    function test_bindRefusesZeroSelfAndLoops() public {
        vm.startPrank(a);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bind(address(0));
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bind(a);
        vm.stopPrank();
        // a -> b, then b -> a would close a loop of two.
        vm.prank(a);
        registry.bind(b);
        vm.prank(b);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bind(a);
        // a -> b -> c, then c -> a would close a loop of three.
        vm.prank(b);
        registry.bind(c);
        vm.prank(c);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bind(a);
        assertEq(registry.referrerOf(c), address(0));
    }

    function test_loopCheckWalksSixteenLevelsOnly() public {
        // A chain of 17 accounts: account i binds account i+1. Closing it from the end is a loop of 17, beyond the walk.
        address[] memory chain = new address[](17);
        for (uint256 i; i < chain.length; ++i) {
            chain[i] = address(uint160(0x1000 + i));
        }
        for (uint256 i; i + 1 < chain.length; ++i) {
            vm.prank(chain[i]);
            registry.bind(chain[i + 1]);
        }
        // The last account binding the first would close a loop of 17: the walk of 16 does not see it.
        vm.prank(chain[16]);
        registry.bind(chain[0]);
        assertEq(registry.referrerOf(chain[16]), chain[0]);
        // The three levels a payout reads still resolve without repeating anyone.
        (address l1, address l2, address l3) = registry.resolveLevels(chain[0], address(0));
        assertEq(l1, chain[1]);
        assertEq(l2, chain[2]);
        assertEq(l3, chain[3]);
        // A short loop is still seen.
        address x = address(0x2000);
        address y = address(0x2001);
        vm.prank(x);
        registry.bind(y);
        vm.prank(y);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bind(x);
    }

    // ---------------------------------------------------------------- tryBind

    function test_tryBindIsForTheTraderOrAnAuthorizedBinder() public {
        vm.prank(alice);
        vm.expectRevert(ReferralRegistry.Unauthorized.selector);
        registry.tryBind(a, b);
        // The trader binds for itself.
        vm.prank(a);
        assertTrue(registry.tryBind(a, b));
        assertEq(registry.referrerOf(a), b);
        // The router is an authorized binder.
        vm.prank(address(d.router));
        assertTrue(registry.tryBind(c, b));
        assertEq(registry.referrerOf(c), b);
    }

    function test_tryBindReturnsFalseInsteadOfRevertingOnBadInput() public {
        vm.startPrank(address(d.router));
        assertFalse(registry.tryBind(address(0), b), "zero trader");
        assertFalse(registry.tryBind(a, address(0)), "zero referrer");
        assertFalse(registry.tryBind(a, a), "self");
        assertTrue(registry.tryBind(a, b));
        assertFalse(registry.tryBind(a, c), "already bound");
        assertFalse(registry.tryBind(b, a), "loop");
        vm.stopPrank();
        assertEq(registry.referrerOf(a), b);
        assertEq(registry.referrerOf(b), address(0));
    }

    function test_authorizedBindersAreSetByTheOwnerOnly() public {
        assertTrue(registry.authorizedBinder(address(d.router)));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        registry.setAuthorizedBinder(alice, true);
        vm.startPrank(owner);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.setAuthorizedBinder(address(0), true);
        vm.expectEmit(true, false, false, true, address(registry));
        emit ReferralRegistry.AuthorizedBinderSet(alice, true);
        registry.setAuthorizedBinder(alice, true);
        vm.stopPrank();
        vm.prank(alice);
        assertTrue(registry.tryBind(a, b));
        vm.prank(owner);
        registry.setAuthorizedBinder(alice, false);
        vm.prank(alice);
        vm.expectRevert(ReferralRegistry.Unauthorized.selector);
        registry.tryBind(c, b);
    }

    // ---------------------------------------------------------------- passports

    function test_passportBindsFromAnySubmitterOnce() public {
        bytes memory signature = _passport(aKey, a, b);
        vm.prank(alice);
        assertTrue(registry.bindWithPassport(a, b, signature));
        assertEq(registry.referrerOf(a), b);
        assertFalse(registry.bindWithPassport(a, b, signature), "already bound: no revert, no change");
        bytes memory forC = _passport(aKey, a, c);
        assertFalse(registry.bindWithPassport(a, c, forC), "a second passport cannot rebind");
        assertEq(registry.referrerOf(a), b);
    }

    function test_passportRefusesBadSignaturesAndBadAddresses() public {
        (, uint256 otherKey) = makeAddrAndKey("other");
        bytes memory fromOther = _passport(otherKey, a, b);
        bytes memory forB = _passport(aKey, a, b);
        vm.expectRevert(ReferralRegistry.InvalidPassport.selector);
        registry.bindWithPassport(a, b, fromOther);
        // A passport for one referrer does not bind another.
        vm.expectRevert(ReferralRegistry.InvalidPassport.selector);
        registry.bindWithPassport(a, c, forB);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bindWithPassport(address(0), b, hex"00");
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bindWithPassport(a, address(0), hex"00");
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bindWithPassport(a, a, hex"00");
        assertEq(registry.referrerOf(a), address(0));
    }

    function test_passportDoesNotBindALoop() public {
        vm.prank(b);
        registry.bind(a);
        assertFalse(registry.bindWithPassport(a, b, _passport(aKey, a, b)), "a -> b would close a loop with b -> a");
        assertEq(registry.referrerOf(a), address(0));
    }

    function test_passportDigestHasNoChainOrContractSoItWorksOnEveryChain() public {
        bytes32 digest = registry.passportDigest(a, b);
        vm.chainId(block.chainid + 7);
        assertEq(registry.passportDigest(a, b), digest);
        assertTrue(registry.bindWithPassport(a, b, _passport(aKey, a, b)));
    }

    function test_contractWalletPassportThroughErc1271() public {
        PassportWallet wallet = new PassportWallet();
        wallet.approve(registry.passportDigest(address(wallet), b));
        assertTrue(registry.bindWithPassport(address(wallet), b, hex"01"));
        assertEq(registry.referrerOf(address(wallet)), b);
    }

    function test_manyPassportsBindTheValidOnesAndSkipTheBound() public {
        (address a2, uint256 a2Key) = makeAddrAndKey("a2");
        (address bound, uint256 boundKey) = makeAddrAndKey("already bound");
        address[] memory traders = new address[](3);
        address[] memory referrers = new address[](3);
        bytes[] memory signatures = new bytes[](3);
        (traders[0], referrers[0], signatures[0]) = (a, b, _passport(aKey, a, b));
        (traders[1], referrers[1], signatures[1]) = (a2, b, _passport(a2Key, a2, b));
        // The third trader is bound already, so it is skipped and keeps its referrer.
        (traders[2], referrers[2], signatures[2]) = (bound, a, _passport(boundKey, bound, a));
        vm.prank(bound);
        registry.bind(c);
        assertEq(registry.bindManyWithPassports(traders, referrers, signatures), 2);
        assertEq(registry.referrerOf(a), b);
        assertEq(registry.referrerOf(a2), b);
        assertEq(registry.referrerOf(bound), c);
    }

    function test_manyPassportsNeedMatchingLengthsAndValidSignatures() public {
        address[] memory traders = new address[](2);
        address[] memory referrers = new address[](1);
        bytes[] memory signatures = new bytes[](2);
        vm.expectRevert(ReferralRegistry.InvalidReferrer.selector);
        registry.bindManyWithPassports(traders, referrers, signatures);
        referrers = new address[](2);
        (traders[0], traders[1]) = (a, b);
        (referrers[0], referrers[1]) = (b, a);
        signatures[0] = _passport(aKey, a, b);
        signatures[1] = hex"00";
        vm.expectRevert(ReferralRegistry.InvalidPassport.selector);
        registry.bindManyWithPassports(traders, referrers, signatures);
        assertEq(registry.referrerOf(a), address(0), "a bad passport undoes the whole batch");
    }

    // ---------------------------------------------------------------- resolveLevels

    function test_resolveLevelsWalksThreeLevelsAndStops() public {
        address e = makeAddr("e");
        vm.prank(a);
        registry.bind(b);
        vm.prank(b);
        registry.bind(c);
        vm.prank(c);
        registry.bind(e);
        (address l1, address l2, address l3) = registry.resolveLevels(a, address(0));
        assertEq(l1, b);
        assertEq(l2, c);
        assertEq(l3, e, "level 3 is the third link");
        // From b: two levels only.
        (l1, l2, l3) = registry.resolveLevels(b, address(0));
        assertEq(l1, c);
        assertEq(l2, e);
        assertEq(l3, address(0));
        // An account with no referrer and no fallback.
        (l1, l2, l3) = registry.resolveLevels(e, address(0));
        assertEq(l1, address(0));
        assertEq(l2, address(0));
        assertEq(l3, address(0));
    }

    function test_resolveLevelsUsesTheFallbackOnlyWhenNothingIsBound() public {
        (address l1,,) = registry.resolveLevels(a, b);
        assertEq(l1, b, "no binding: the fallback is level 1");
        vm.prank(a);
        registry.bind(c);
        (l1,,) = registry.resolveLevels(a, b);
        assertEq(l1, c, "a binding wins over the fallback");
        // An unknown trader (zero) uses the fallback directly.
        (l1,,) = registry.resolveLevels(address(0), b);
        assertEq(l1, b);
        // A fallback that is the trader gives nothing.
        address l2;
        address l3;
        (l1, l2, l3) = registry.resolveLevels(address(0xdead), address(0xdead));
        assertEq(l1, address(0));
        assertEq(l2, address(0));
        assertEq(l3, address(0));
    }

    function test_resolveLevelsNeverRepeatsAnAddress() public {
        // b and c point at each other through the 17-chain trick: build b -> c and c -> b is refused by bind, so use a longer ring.
        address[] memory ring = new address[](18);
        for (uint256 i; i < ring.length; ++i) {
            ring[i] = address(uint160(0x3000 + i));
        }
        for (uint256 i; i + 1 < ring.length; ++i) {
            vm.prank(ring[i]);
            registry.bind(ring[i + 1]);
        }
        vm.prank(ring[17]);
        registry.bind(ring[0]);
        (address l1, address l2, address l3) = registry.resolveLevels(ring[16], address(0));
        assertEq(l1, ring[17]);
        assertEq(l2, ring[0]);
        assertEq(l3, ring[1]);
        // Starting next to the wrap: no level equals the trader or another level.
        (l1, l2, l3) = registry.resolveLevels(ring[0], address(0));
        assertTrue(l1 != ring[0] && l2 != ring[0] && l3 != ring[0]);
        assertTrue(l1 != l2 && l2 != l3 && l1 != l3);
    }

    function _passport(uint256 key, address trader, address referrer) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, registry.passportDigest(trader, referrer));
        return abi.encodePacked(r, s, v);
    }
}
