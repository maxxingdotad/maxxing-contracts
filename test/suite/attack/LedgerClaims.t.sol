// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FeeLedger} from "../../../src/fees/FeeLedger.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {AttackBase, HostileQuote, Reenterer} from "./AttackBase.sol";

/// @dev Attacks on the claim-only fee ledger. The treasury and every referrer are owed per quote and paid only by their own
///      `claimQuote` / `claimQuotes`; nothing is paid inside a trade.
contract LedgerClaimsTest is AttackBase {
    uint256 internal constant HOSTILE_CAP = 5_000 ether;

    address internal refA = makeAddr("referrer A");
    address internal landing = makeAddr("landing");
    address internal token;

    function setUp() public override {
        super.setUp();
        token = _launchLanes("LC", 5_000, 5_000);
    }

    /// @dev Alice's first buy binds `referrer`; later trades carry its share of the platform fee into the ledger.
    function _bindAndTrade(address nativeToken, address referrer) internal {
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(nativeToken, 1 ether, 1, alice, type(uint256).max, referrer);
        _next();
        _trade(nativeToken, 2, 0.5 ether);
    }

    // ---------------------------------------------------------------- whose balance can be claimed

    function test_claimingSomeoneElsesBalanceFindsNothing() public {
        _bindAndTrade(token, refA);
        uint256 owedRef = d.ledger.nativeOwed(refA);
        uint256 owedTreasury = d.ledger.nativeOwed(treasury);
        assertGt(owedRef, 0, "the referrer is owed a share");
        assertGt(owedTreasury, 0, "the treasury is owed the rest of the platform fee");
        address[] memory quotes = new address[](1);
        vm.startPrank(attacker);
        // The ledger pays the caller's own balance only; naming the owner as the receiver, or the owner's quote, changes nothing.
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), attacker);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), refA);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), treasury);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuotes(quotes, attacker);
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.claimQuote(address(0), address(0));
        vm.expectRevert(FeeLedger.InvalidValue.selector);
        d.ledger.claimQuotes(new address[](0), attacker);
        vm.stopPrank();
        assertEq(d.ledger.nativeOwed(refA), owedRef, "the referrer's balance is untouched");
        assertEq(d.ledger.nativeOwed(treasury), owedTreasury, "so is the treasury's");
        assertEq(attacker.balance, 1_000_000 ether);
        // The owner of a balance may send it anywhere.
        vm.prank(refA);
        assertEq(d.ledger.claimQuote(address(0), landing), owedRef);
        assertEq(landing.balance, owedRef);
        // Not even the protocol owner can take the treasury's balance.
        vm.prank(owner);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), owner);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), owedTreasury);
    }

    function test_aBalanceInOneQuoteCannotBeClaimedAsAnother() public {
        _bindAndTrade(token, refA);
        assertGt(d.ledger.nativeOwed(refA), 0);
        // The referrer owes nothing in a token quote, so claiming one pays nothing even though the native balance is large.
        vm.prank(refA);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(quote18), refA);
        assertGt(d.ledger.nativeOwed(refA), 0, "the native balance is still there");
    }

    // ---------------------------------------------------------------- claiming twice

    function test_doubleClaimPaysOnceAndRepeatedQuotesInABatchPayOnce() public {
        _bindAndTrade(token, refA);
        uint256 owed = d.ledger.nativeOwed(refA);
        vm.startPrank(refA);
        assertEq(d.ledger.claimQuote(address(0), refA), owed);
        assertEq(refA.balance, owed);
        vm.expectRevert(FeeLedger.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), refA);
        vm.stopPrank();
        assertEq(d.ledger.nativeOwed(refA), 0);

        // New fees arrive; a batch that lists the same quote three times pays the balance once.
        _trade(token, 2, 0.5 ether);
        uint256 owed2 = d.ledger.nativeOwed(refA);
        assertGt(owed2, 0);
        address[] memory quotes = new address[](3);
        uint256 before = landing.balance;
        vm.prank(refA);
        uint256[] memory amounts = d.ledger.claimQuotes(quotes, landing);
        assertEq(amounts[0], owed2, "the first entry carries the balance");
        assertEq(amounts[1], 0, "the repeats find nothing");
        assertEq(amounts[2], 0);
        assertEq(landing.balance - before, owed2, "paid once");
        assertEq(d.ledger.nativeOwed(refA), 0);
    }

    function test_theHooksClaimsAlwaysCoverWhatTheLedgerOwes() public {
        _bindAndTrade(token, refA);
        // The pool manager holds the hook's fee claims; they cover every balance the ledger shows, plus the creator fee.
        uint256 held = manager.balanceOf(address(d.hook), 0);
        uint256 owes = d.ledger.nativeOwed(treasury) + d.ledger.nativeOwed(refA) + d.ledger.projectOwed(token);
        assertGe(held, owes, "the hook holds at least what the ledger owes");
        vm.prank(refA);
        d.ledger.claimQuote(address(0), refA);
        vm.prank(treasury);
        d.ledger.claimQuote(address(0), treasury);
        assertGe(manager.balanceOf(address(d.hook), 0), d.ledger.projectOwed(token), "and the creator fee is still covered");
    }

    // ---------------------------------------------------------------- re-entry from the receiver

    function _reentrantReferrer() internal returns (Reenterer wallet) {
        wallet = new Reenterer();
        _bindAndTrade(token, address(wallet));
    }

    function test_reentrantClaimIntoClaimIsRefusedAndPaysOnce() public {
        Reenterer wallet = _reentrantReferrer();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        assertGt(owed, 0);
        wallet.arm(address(d.ledger), abi.encodeCall(FeeLedger.claimQuote, (address(0), address(wallet))));
        (bool ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(FeeLedger.claimQuote, (address(0), address(wallet))));
        assertTrue(ok, "the claim pays");
        assertEq(wallet.received(), owed, "paid once, in full");
        assertEq(address(wallet).balance, owed);
        assertFalse(wallet.lastCallOk(), "the nested claim was refused");
        assertEq(bytes4(wallet.lastReturn()), FeeLedger.NothingToClaim.selector, "the balance was already cleared");
        assertEq(d.ledger.nativeOwed(address(wallet)), 0);
    }

    function test_reentrantClaimIntoBatchClaimPaysOnce() public {
        Reenterer wallet = _reentrantReferrer();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        address[] memory quotes = new address[](1);
        wallet.arm(address(d.ledger), abi.encodeCall(FeeLedger.claimQuotes, (quotes, address(wallet))));
        (bool ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(FeeLedger.claimQuote, (address(0), address(wallet))));
        assertTrue(ok);
        assertFalse(wallet.lastCallOk());
        assertEq(bytes4(wallet.lastReturn()), FeeLedger.NothingToClaim.selector);
        assertEq(address(wallet).balance, owed);
    }

    function test_aTradeOrPokeFromInsideTheClaimCallbackIsRefused() public {
        Reenterer wallet = _reentrantReferrer();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        bytes memory claim = abi.encodeCall(FeeLedger.claimQuote, (address(0), address(wallet)));
        // The claim runs inside a pool manager unlock, so anything that needs its own unlock cannot run from the callback.
        vm.deal(address(wallet), 2 ether);
        wallet.setCallValue(1 ether);
        wallet.arm(
            address(d.router), abi.encodeCall(MaxxingRouter.buyExactInput, (token, 1 ether, 1, address(wallet), type(uint256).max, address(0)))
        );
        uint256 before = address(wallet).balance;
        (bool ok,) = wallet.callOut(address(d.ledger), 0, claim);
        assertTrue(ok);
        assertFalse(wallet.lastCallOk(), "a trade cannot open a second unlock");
        assertEq(address(wallet).balance - before, owed, "the claim paid once and the failed buy kept its coin");

        _trade(token, 2, 0.5 ether);
        owed = d.ledger.nativeOwed(address(wallet));
        assertGt(owed, 0);
        wallet.setCallValue(0);
        wallet.arm(address(d.hook), abi.encodeCall(MaxxingHook.poke, (token)));
        (ok,) = wallet.callOut(address(d.ledger), 0, claim);
        assertTrue(ok);
        assertFalse(wallet.lastCallOk(), "a poke cannot open a second unlock either");
    }

    function test_aRefusingReceiverKeepsItsBalanceAndClaimsToAnotherAddress() public {
        Reenterer wallet = _reentrantReferrer();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        wallet.setRefuse(true);
        (bool ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(FeeLedger.claimQuote, (address(0), address(wallet))));
        assertFalse(ok, "paying a receiver that refuses undoes the claim");
        assertEq(d.ledger.nativeOwed(address(wallet)), owed, "nothing was lost");
        (ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(FeeLedger.claimQuote, (address(0), landing)));
        assertTrue(ok);
        assertEq(landing.balance, owed);
    }

    // ---------------------------------------------------------------- a hostile quote token on claim

    HostileQuote internal hq;
    address internal hostileToken;

    function _hostileMarket() internal {
        hq = new HostileQuote(18);
        hq.mint(attacker, 1e30);
        hostileToken = _launch(attacker, "HQC", _cfgFor(address(hq), HOSTILE_CAP, 200, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
        vm.prank(attacker);
        hq.approve(address(d.router), type(uint256).max);
        // The first buy binds the referrer; later fees credit it and the treasury in the hostile quote.
        vm.prank(attacker);
        d.router.buyExactInput(hostileToken, 500 ether, 1, attacker, type(uint256).max, refA);
        for (uint256 i; i < 3; ++i) {
            _next();
            vm.prank(attacker);
            d.router.buyExactInput(hostileToken, 500 ether, 1, attacker, type(uint256).max, address(0));
        }
        assertGt(d.ledger.quoteOwed(address(hq), refA), 0, "the referrer is owed in the hostile quote");
        assertGt(d.ledger.quoteOwed(address(hq), treasury), 0, "and so is the treasury");
    }

    function test_aQuoteThatRefusesTransfersCannotLoseTheBalanceOrBlockOtherQuotes() public {
        _hostileMarket();
        _bindAndTrade(token, refA);
        uint256 owedHostile = d.ledger.quoteOwed(address(hq), refA);
        uint256 owedNative = d.ledger.nativeOwed(refA);
        assertGt(owedNative, 0);
        hq.setMode(HostileQuote.Mode.RevertsTransfers);
        vm.startPrank(refA);
        vm.expectRevert();
        d.ledger.claimQuote(address(hq), refA);
        assertEq(d.ledger.quoteOwed(address(hq), refA), owedHostile, "the failed claim was undone with its payment");
        // A batch with the hostile quote in it fails as a whole: the native balance is then claimed on its own.
        address[] memory both = new address[](2);
        both[0] = address(hq);
        both[1] = address(0);
        vm.expectRevert();
        d.ledger.claimQuotes(both, refA);
        assertEq(d.ledger.nativeOwed(refA), owedNative, "the batch left the native balance in place");
        assertEq(d.ledger.claimQuote(address(0), refA), owedNative, "one claim per quote always works");
        vm.stopPrank();
        // The token behaves again: the balance was never lost.
        hq.setMode(HostileQuote.Mode.Honest);
        vm.prank(refA);
        assertEq(d.ledger.claimQuote(address(hq), refA), owedHostile);
        assertEq(hq.balanceOf(refA), owedHostile);
    }

    function test_aBlocklistingQuoteStopsOneReceiverOnlyAndTheOwnerClaimsToAnother() public {
        _hostileMarket();
        uint256 owed = d.ledger.quoteOwed(address(hq), refA);
        hq.setMode(HostileQuote.Mode.Blocklist);
        hq.setBlocked(refA, true);
        vm.startPrank(refA);
        vm.expectRevert();
        d.ledger.claimQuote(address(hq), refA);
        // Claiming to an address the token does not block pays in full.
        assertEq(d.ledger.claimQuote(address(hq), landing), owed);
        vm.stopPrank();
        assertEq(hq.balanceOf(landing), owed);
        // The treasury is not affected by what was blocked for the referrer.
        uint256 treasuryOwed = d.ledger.quoteOwed(address(hq), treasury);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(hq), treasury), treasuryOwed);
    }

    function test_aQuoteThatCallsBackDuringTheClaimCannotClaimAgainOrStealOthers() public {
        _hostileMarket();
        uint256 owed = d.ledger.quoteOwed(address(hq), refA);
        uint256 treasuryOwed = d.ledger.quoteOwed(address(hq), treasury);
        hq.setMode(HostileQuote.Mode.Callback);
        // The token itself calls the ledger while the pool manager pays it out: it is the caller, and it is owed nothing.
        hq.setCallback(address(d.ledger), abi.encodeCall(FeeLedger.claimQuote, (address(hq), address(hq))), true);
        vm.prank(refA);
        assertEq(d.ledger.claimQuote(address(hq), refA), owed);
        assertFalse(hq.callbackSucceeded(), "the callback found nothing to claim");
        assertEq(d.ledger.quoteOwed(address(hq), treasury), treasuryOwed, "the treasury balance is untouched");
        // The callback aimed at the referrer's own claim in the middle of its payout is refused as well.
        hq.setCallback(address(d.ledger), abi.encodeCall(FeeLedger.claimQuote, (address(hq), refA)), true);
        vm.prank(treasury);
        d.ledger.claimQuote(address(hq), treasury);
        assertFalse(hq.callbackSucceeded());
    }

    function test_aQuoteWithAFeeOnTransferChargesOnlyTheReceiverAndHarmsNoOneElse() public {
        _hostileMarket();
        uint256 owed = d.ledger.quoteOwed(address(hq), refA);
        uint256 treasuryOwed = d.ledger.quoteOwed(address(hq), treasury);
        // The token starts taking a fee after the market exists (the router refuses one at the first trade).
        hq.setMode(HostileQuote.Mode.FeeOnTransfer);
        vm.prank(refA);
        assertEq(d.ledger.claimQuote(address(hq), refA), owed, "the ledger pays out what it owed");
        assertEq(hq.balanceOf(refA), owed - owed * hq.feeBps() / 10_000, "the token's own fee came off what arrived");
        assertEq(d.ledger.quoteOwed(address(hq), refA), 0);
        assertEq(d.ledger.quoteOwed(address(hq), treasury), treasuryOwed, "no other balance moved");
    }

    function test_aQuoteWithABrokenBalanceReadOrOddReplyIsObservedNotTrusted() public {
        _hostileMarket();
        uint256 owed = d.ledger.quoteOwed(address(hq), refA);
        // The pool manager pays out with `transfer` and never reads the token's balance, so a broken `balanceOf` does not stop it.
        hq.setMode(HostileQuote.Mode.BalanceReverts);
        vm.prank(refA);
        assertEq(d.ledger.claimQuote(address(hq), refA), owed);
        // A token that returns false from `transfer` makes the payment fail, and the claim with it.
        owed = d.ledger.quoteOwed(address(hq), treasury);
        hq.setMode(HostileQuote.Mode.FalseReturn);
        vm.prank(treasury);
        vm.expectRevert();
        d.ledger.claimQuote(address(hq), treasury);
        assertEq(d.ledger.quoteOwed(address(hq), treasury), owed, "the balance survives the failed claim");
        hq.setMode(HostileQuote.Mode.Honest);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(hq), treasury), owed);
    }
}
