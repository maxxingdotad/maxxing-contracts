// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TakeoverBase} from "./TakeoverBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";

/// @dev What a won takeover changes in the creator fee: the new manager's wallets get the fees earned after the change, the old
///      wallets keep the fees earned before it, and nothing else in the market moves.
contract TakeoverFeesTest is TakeoverBase {
    uint256 internal constant HOLDERS = 350_000_000 ether;
    uint256 internal constant QUORUM = 122_500_000 ether;

    /// @dev The creator part of the fee of an exact-input buy of `amountIn`: the 2% fee and the platform fee are taken together,
    ///      rounded up once, and the platform part (rounded down) is taken out of it.
    function _creatorFee(address token, uint256 amountIn) internal view returns (uint256) {
        uint256 platformBps = d.marketCore.market(token).protocolFeeBps;
        uint256 bps = platformBps + 200;
        uint256 fee = (amountIn * bps + 9_999) / 10_000;
        return fee - fee * platformBps / bps;
    }

    function _win(address token, address newManager) internal {
        _setBalance(token, dave, _threshold(token));
        uint256 id = _passingProposal(token, newManager);
        _afterVoting(id);
        tk.execute(id);
    }

    function _walletsOf(address wallet, uint16 share) internal pure returns (address[] memory recipients, uint16[] memory shares) {
        recipients = new address[](1);
        shares = new uint16[](1);
        recipients[0] = wallet;
        shares[0] = share;
    }

    function test_feesEarnedBeforeTheChangeGoToTheOldWalletsAndLaterOnesToTheNewOnes() public {
        address token = _readyMarket("FEES");
        _setHolders(token, HOLDERS);
        MarketModule module = _module(token);

        // Settle everything earned so far, then measure from a clean point.
        _paidSince(token, creatorWallet, creatorWallet.balance);
        uint256 oldStart = creatorWallet.balance;

        uint256 amount = 1 ether;
        uint256 expected = _creatorFee(token, amount);
        assertGt(expected, 0);
        _buy(token, bob, amount);
        _next();

        _win(token, erin);
        assertEq(module.manager(), erin);

        (address[] memory recipients, uint16[] memory shares) = _walletsOf(newWallet, 10_000);
        uint256 newStart = newWallet.balance;
        vm.prank(erin);
        module.setRecipients(recipients, shares);
        _next();

        // The fee earned before the change was paid to the old wallet when the new manager changed the wallets.
        assertEq(_paidSince(token, creatorWallet, oldStart), expected, "old wallet, fee before");
        assertEq(_paidSince(token, newWallet, newStart), 0, "new wallet, nothing yet");

        _buy(token, carol, amount);
        _next();
        assertEq(_paidSince(token, newWallet, newStart), expected, "new wallet, fee after");
        assertEq(_paidSince(token, creatorWallet, oldStart), expected, "old wallet, nothing more");
    }

    function test_oldWalletsAreNotPaidAnythingAfterTheChangeEvenWithoutAnyWalletUpdate() public {
        // A won takeover that never changes the wallets leaves the old wallets in place: the manager changes, the lane does not.
        address token = _readyMarket("KEEP");
        _setHolders(token, HOLDERS);
        _paidSince(token, creatorWallet, creatorWallet.balance);
        uint256 start = creatorWallet.balance;
        _win(token, erin);
        uint256 expected = _creatorFee(token, 0.5 ether);
        _buy(token, bob, 0.5 ether);
        _next();
        assertEq(_paidSince(token, creatorWallet, start), expected);
    }

    function test_oldManagerCanNoLongerChangeWalletsAndNewManagerCan() public {
        address token = _readyMarket("NEWMGR");
        _setHolders(token, HOLDERS);
        _win(token, erin);
        MarketModule module = _module(token);
        (address[] memory recipients, uint16[] memory shares) = _walletsOf(newWallet, 10_000);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setRecipients(recipients, shares);
        vm.prank(erin);
        module.setRecipients(recipients, shares);
        assertEq(module.recipientCount(), 1);
        assertEq(module.recipientAt(0), newWallet);
        assertEq(module.payoutShare(newWallet), 10_000);
        assertEq(module.payoutShare(creatorWallet), 0);
    }

    /// @dev What a wallet has earned from the module: its native balance gain since `startBalance` plus what the module still owes it.
    function _earned(MarketModule module, address wallet, uint256 startBalance) internal view returns (uint256) {
        return wallet.balance - startBalance + module.payoutOwed(wallet);
    }

    function test_afterATakeoverTheNewManagersWalletsArePaidOnePerJobAndOnlyFutureFees() public {
        address token = _readyMarket("PERJOB");
        _setHolders(token, HOLDERS);
        MarketModule module = _module(token);
        address second = makeAddr("second new wallet");

        // A fee earned before the takeover belongs to the old wallet.
        _buy(token, bob, 1 ether);
        _next();
        _win(token, erin);
        address[] memory recipients = new address[](2);
        uint16[] memory shares = new uint16[](2);
        (recipients[0], shares[0]) = (newWallet, 6_000);
        (recipients[1], shares[1]) = (second, 4_000);
        vm.prank(erin);
        module.setRecipients(recipients, shares);
        _next();
        // The change flushed the fee ledger, so the old fee is credited to the old wallet and nothing is waiting in the ledger.
        uint256 oldOwedBefore = module.payoutOwed(creatorWallet);
        uint256 oldBalanceBefore = creatorWallet.balance;
        assertGt(oldOwedBefore + oldBalanceBefore, 0);
        assertEq(module.payoutOwed(newWallet), 0);
        assertEq(module.payoutOwed(second), 0);

        // One buy after the takeover; its trade may run one job, and later pokes run one job each.
        uint256 amount = 10 ether;
        uint256 fee = _creatorFee(token, amount);
        uint256 newStart = newWallet.balance;
        uint256 secondStart = second.balance;
        _buy(token, carol, amount);
        _next();

        uint256 pays;
        for (uint256 i; i < 6; ++i) {
            uint256 a = newWallet.balance;
            uint256 b = second.balance;
            d.hook.poke(token);
            _next();
            uint256 changed = (newWallet.balance != a ? 1 : 0) + (second.balance != b ? 1 : 0);
            assertLe(changed, 1, "one job pays at most one wallet");
            pays += changed;
        }
        assertEq(newWallet.balance - newStart > 0, true, "the first new wallet was paid");
        assertEq(second.balance - secondStart > 0, true, "the second new wallet was paid");

        // Each new wallet earned exactly its share of the fee of that one buy, the last wallet taking the rounding remainder.
        uint256 firstShare = fee * 6_000 / 10_000;
        assertEq(_earned(module, newWallet, newStart), firstShare, "first wallet, 60% of the new fee");
        assertEq(_earned(module, second, secondStart), fee - firstShare, "second wallet, the rest of the new fee");
        // The old wallet got nothing of it and its old credit is not paid automatically any more.
        assertEq(module.payoutOwed(creatorWallet), oldOwedBefore, "old wallet owed unchanged");
        assertEq(creatorWallet.balance, oldBalanceBefore, "old wallet balance unchanged");
        assertGe(pays, 2);
    }

    function test_theOtherLanesAreUntouchedByATakeover() public {
        address token = _launchLanes("LANES", 4_000, 6_000);
        _community(token);
        _toProposalAge(token);
        _setHolders(token, HOLDERS);
        MarketModule module = _module(token);
        (bool ok, bytes memory lanesBefore) = address(module).staticcall(abi.encodeCall(module.laneConfig, ()));
        assertTrue(ok);
        (, bytes memory reservesBefore) = address(module).staticcall(abi.encodeCall(module.reserves, ()));

        _win(token, erin);

        (, bytes memory lanesAfter) = address(module).staticcall(abi.encodeCall(module.laneConfig, ()));
        assertEq(lanesAfter, lanesBefore, "lane config");
        assertEq(module.recipientCount(), 1);
        assertEq(module.recipientAt(0), creatorWallet);
        assertEq(module.payoutShare(creatorWallet), 10_000);
        // The reserves only change through fees and jobs; the takeover itself moved nothing.
        (, bytes memory reservesAfter) = address(module).staticcall(abi.encodeCall(module.reserves, ()));
        assertEq(reservesAfter, reservesBefore, "reserves");
    }
}
