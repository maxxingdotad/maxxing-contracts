// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev Entry points of earlier designs (fee-free module buys, price reference, support liquidity, permanent liquidity) are gone
///      from the hook and the adapter, and the adapter takes no native coin. Each is called by every caller that was once allowed
///      to use it, and by an outsider.
contract RemovedEntryPointsTest is AttackBase {
    address internal token;
    MarketModule internal module;

    function setUp() public override {
        super.setUp();
        token = _launchLanes("GONE", 5_000, 5_000);
        module = _module(token);
    }

    /// @dev The call fails and returns no data at all: the contract has no function with that selector and no fallback.
    function _assertGone(address target, address caller, bytes memory payload, string memory what) internal {
        vm.prank(caller);
        (bool ok, bytes memory ret) = target.call(payload);
        assertFalse(ok, string.concat(what, " still answers"));
        assertEq(ret.length, 0, string.concat(what, " reverts with a reason, so it exists"));
    }

    function test_hookNoLongerHasFeeFreeBuysOrThePriceReference() public {
        bytes memory buy = abi.encodeWithSignature("buyWithoutFee(address,uint256,uint256)", token, 1, 1);
        bytes memory priceReference = abi.encodeWithSignature("buybackReference(address)", token);
        // The module was the only account once allowed to buy without fee; the hook itself and an outsider are tried as well.
        address[3] memory callers = [address(module), address(d.hook), attacker];
        for (uint256 i; i < callers.length; ++i) {
            _assertGone(address(d.hook), callers[i], buy, "buyWithoutFee");
            _assertGone(address(d.hook), callers[i], priceReference, "buybackReference");
        }
        // The same selectors sent with value fail too: there is no payable fallback either.
        vm.prank(attacker);
        (bool ok,) = address(d.hook).call{value: 1 wei}(buy);
        assertFalse(ok);
        assertEq(address(d.hook).balance, 0);
    }

    function test_adapterNoLongerHasSupportOrPermanentLiquidityEntryPoints() public {
        bytes memory permanent = abi.encodeWithSignature("contributePermanentLiquidity(address,uint256,uint256)", token, 1, 1);
        bytes memory add = abi.encodeWithSignature("addSupportLiquidity(address)", token);
        bytes memory retry = abi.encodeWithSignature("retrySupportLiquidity(address)", token);
        // The module was the liquidity contributor, and `addSupportLiquidity` once accepted only the adapter itself.
        address[4] memory callers = [address(module), address(d.adapter), address(d.hook), attacker];
        for (uint256 i; i < callers.length; ++i) {
            _assertGone(address(d.adapter), callers[i], permanent, "contributePermanentLiquidity");
            _assertGone(address(d.adapter), callers[i], add, "addSupportLiquidity");
            _assertGone(address(d.adapter), callers[i], retry, "retrySupportLiquidity");
        }
        // The views that went with them are gone too.
        _assertGone(address(d.adapter), attacker, abi.encodeWithSignature("liquidityContributor(address)", token), "liquidityContributor");
        _assertGone(address(d.adapter), attacker, abi.encodeWithSignature("positionSalts(address)", token), "positionSalts");
        // The one position left is the launch position, whose salt is a pure function of the token.
        assertEq(d.adapter.positionSalt(token), keccak256(abi.encode("LAUNCH", token)));
    }

    function test_ledgerNoLongerHasAPayoutQueue() public {
        bytes[7] memory calls = [
            abi.encodeWithSignature("payNext(address)", address(0)),
            abi.encodeWithSignature("payStep(address,address,uint256)", address(0), attacker, 1),
            abi.encodeWithSignature("requeue(address,address)", address(0), attacker),
            abi.encodeWithSignature("PAY_GAS()"),
            abi.encodeWithSignature("PAY_COOLDOWN()"),
            abi.encodeWithSignature("queued(address,address)", address(0), attacker),
            abi.encodeWithSignature("credits(address,address)", address(0), attacker)
        ];
        string[7] memory names = ["payNext", "payStep", "requeue", "PAY_GAS", "PAY_COOLDOWN", "queued", "credits"];
        // The hook was the only account once allowed to run the queue; the module, the owner and an outsider are tried too.
        address[4] memory callers = [address(d.hook), address(module), owner, attacker];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                _assertGone(address(d.ledger), callers[j], calls[i], names[i]);
            }
        }
    }

    function test_ledgerTakesNoPlainNativeTransferAndNobodyIsPaidInsideATrade() public {
        // The old ledger had a receive function for pool manager payments; this one has none.
        address[3] memory senders = [attacker, address(manager), address(d.hook)];
        vm.deal(address(d.hook), 1 ether);
        for (uint256 i; i < senders.length; ++i) {
            vm.prank(senders[i]);
            (bool ok, bytes memory ret) = address(d.ledger).call{value: 1 wei}("");
            assertFalse(ok, "a plain transfer is refused");
            assertEq(ret.length, 0, "with no reason: there is no receive function");
        }
        assertEq(address(d.ledger).balance, 0);
        // A trade with a referrer and a treasury share pays nobody: everything waits in the ledger to be claimed.
        address referrer = makeAddr("referrer");
        uint256 treasuryBefore = treasury.balance;
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, referrer);
        assertEq(treasury.balance, treasuryBefore, "the treasury was not paid in the trade");
        assertEq(referrer.balance, 0, "nor the referrer");
        assertGt(d.ledger.nativeOwed(treasury), 0);
        assertGt(d.ledger.nativeOwed(referrer), 0);
    }

    function test_hookNoLongerHasAPayoutMinimum() public {
        bytes[3] memory calls = [
            abi.encodeWithSignature("payoutMinimumUsd()"),
            abi.encodeWithSignature("setPayoutMinimumUsd(uint256)", 1 ether),
            abi.encodeWithSignature("payoutMinimum(address)", token)
        ];
        address[3] memory callers = [owner, address(module), attacker];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                _assertGone(address(d.hook), callers[j], calls[i], "hook payout minimum");
            }
        }
        // The old ten-argument `configurePool` (with a payout minimum) is gone as well; the nine-argument one is registrar-only.
        bytes memory oldConfigure = abi.encodeWithSignature(
            "configurePool(address,bytes32,address,address,uint16,uint16,uint40,uint256,uint256,bool)",
            token,
            d.hook.marketIdByToken(token),
            address(0),
            address(0),
            uint16(0),
            uint16(0),
            uint40(1),
            uint256(1),
            uint256(1),
            false
        );
        _assertGone(address(d.hook), owner, oldConfigure, "ten-argument configurePool");
        // The payout minimum lives only in the factory, and only the owner sets it, for later launches.
        assertEq(d.factory.holderPayoutMinimumUsd(), 5 ether);
    }

    function test_adapterRejectsAPlainNativeTransferFromAnyoneIncludingThePoolManager() public {
        vm.deal(address(manager), address(manager).balance + 1 ether);
        address[3] memory senders = [attacker, address(manager), address(module)];
        vm.deal(address(module), address(module).balance + 1 ether);
        for (uint256 i; i < senders.length; ++i) {
            uint256 balanceBefore = senders[i].balance;
            vm.prank(senders[i]);
            (bool ok, bytes memory ret) = address(d.adapter).call{value: 1 wei}("");
            assertFalse(ok, "a plain transfer is refused");
            assertEq(ret.length, 0, "with no reason: there is no receive function");
            assertEq(senders[i].balance, balanceBefore, "the sender kept its coin");
        }
        assertEq(address(d.adapter).balance, 0);
        // A native-coin launch and trades need no balance on the adapter.
        assertGt(_buy(token, alice, 1 ether), 0);
        assertEq(address(d.adapter).balance, 0);
    }
}
