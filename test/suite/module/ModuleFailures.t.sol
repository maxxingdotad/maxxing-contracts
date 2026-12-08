// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {ModuleBase} from "./ModuleBase.sol";

/// @dev A wallet that refuses native coin.
contract RevertingWallet {
    receive() external payable {
        revert("no");
    }

    function claim(MarketModule m, address to) external returns (uint256) {
        return m.claimAll(to);
    }

    function claimAsset(MarketModule m, address asset, address to) external returns (uint256) {
        return m.claimAsset(asset, to);
    }
}

/// @dev A wallet whose receive function writes storage, which the 2,300 gas of an automatic payment cannot pay for.
contract GasHungryWallet {
    uint256 public counter;

    receive() external payable {
        for (uint256 i; i < 50; ++i) {
            ++counter;
        }
    }

    function claim(MarketModule m, address to) external returns (uint256) {
        return m.claimAll(to);
    }
}

/// @dev A contract with no receive or fallback function.
contract NoReceiveWallet {
    function claim(MarketModule m, address to) external returns (uint256) {
        return m.claimAll(to);
    }
}

/// @dev A wallet that can be switched between refusing and accepting native coin.
contract SwitchWallet {
    bool public accepting;

    function setAccepting(bool value) external {
        accepting = value;
    }

    receive() external payable {
        require(accepting, "closed");
    }
}

/// @dev A quote token that refuses transfers to blocked accounts, like a stable coin with a block list.
contract BlocklistQuote is ERC20 {
    mapping(address => bool) public blocked;

    constructor() ERC20("BLK", "BLK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address account, bool value) external {
        blocked[account] = value;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blocked[to] && !blocked[from], "blocked");
        super._update(from, to, value);
    }
}

/// @dev Payment failures: a wallet that cannot receive does not stop the others, its share stays claimable, and nothing is lost.
contract ModuleFailuresTest is ModuleBase {
    bytes32 internal constant AUTO_PAY_FAILED = keccak256("AutoPayFailed(address,address,address,uint256)");

    function _walletsOf(address bad, address good) internal returns (address token, MarketModule m) {
        (address[] memory r, uint16[] memory s) = _two(bad, 5_000, good);
        (token, m) = _launchModule("BAD", NATIVE, 200, _wallets(10_000, 0, r, s));
    }

    /// @dev The first job tries the bad wallet and fails (it counts as the job's step), the second pays the other wallet.
    function _badWalletRun(address bad) internal {
        (address token, MarketModule m) = _walletsOf(bad, wallet1);
        uint256 income = 1 ether;
        _credit(token, income);
        vm.recordLogs();
        assertTrue(_job(token), "the failed payment is the job's step");
        assertEq(_count(vm.getRecordedLogs(), AUTO_PAY_FAILED, address(d.marketCore)), 1, "the failure is reported");
        assertEq(bad.balance, 0);
        assertEq(wallet1.balance, 0, "the other wallet waits for the next job");
        assertEq(m.payoutOwed(bad), income / 2, "the failed amount is still owed");
        assertEq(m.payoutRetryAfter(bad), vm.getBlockTimestamp() + 1 hours, "the automatic retry waits an hour");
        assertTrue(_job(token), "the next job moves on to the other wallet");
        assertEq(wallet1.balance, income / 2 - 1, "the other wallet was paid, less its one unit");
        assertEq(m.payoutOwed(bad), income / 2);
        assertEq(m.payoutOwed(wallet1), 1);
        assertEq(_reserves(m).payout, income / 2 + 1, "the failed amount and the paid wallet's unit");
        assertEq(address(m).balance, income / 2 + 1, "nothing left the module for the failed wallet");
        _assertCovered(token, _accounts(bad, wallet1));
    }

    function test_aWalletThatRevertsDoesNotBlockTheOthers() public {
        _badWalletRun(address(new RevertingWallet()));
    }

    function test_aWalletThatNeedsMoreThanTheStipendDoesNotBlockTheOthers() public {
        _badWalletRun(address(new GasHungryWallet()));
    }

    function test_aContractWithoutReceiveDoesNotBlockTheOthers() public {
        _badWalletRun(address(new NoReceiveWallet()));
    }

    function test_theStuckAmountCanBeClaimedLaterToAnyAddress() public {
        RevertingWallet bad = new RevertingWallet();
        (address token, MarketModule m) = _walletsOf(address(bad), wallet1);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 5);
        uint256 q = bad.claim(m, wallet3);
        assertEq(q, 0.5 ether);
        assertEq(wallet3.balance, 0.5 ether);
        assertEq(m.payoutOwed(address(bad)), 0);
        assertEq(address(m).balance, 1, "only the paid wallet's unit is left");
        assertEq(_reserves(m).payout, 1);
        _assertCovered(token, _accounts(address(bad), wallet1));
    }

    function test_aClaimToAnAccountThatRefusesRevertsAndChangesNothing() public {
        RevertingWallet bad = new RevertingWallet();
        (address token, MarketModule m) = _walletsOf(address(bad), wallet1);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 5);
        vm.expectRevert(MarketModule.TransferFailed.selector);
        bad.claim(m, address(bad));
        assertEq(m.payoutOwed(address(bad)), 0.5 ether, "the claim was undone with the failed transfer");
        assertEq(_reserves(m).payout, 0.5 ether + 1, "the failed wallet's balance and the paid wallet's unit");
    }

    function test_claimRevertsWithNothingOwedOrAZeroReceiver() public {
        (address token, MarketModule m) = _launchLaneMix("CLNONE", NATIVE, 10_000, 0);
        _credit(token, 1 ether);
        vm.prank(alice);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        m.claimAll(alice);
        vm.prank(creatorWallet);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.claimAll(address(0));
        vm.prank(alice);
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        m.claimAsset(address(0), alice);
        vm.prank(alice);
        vm.expectRevert(MarketModule.InvalidModuleConfig.selector);
        m.claimAsset(address(0), address(0));
    }

    function test_aWalletCanClaimBeforeAnyAutomaticPayment() public {
        (address token, MarketModule m) = _launchLaneMix("CLAIM", NATIVE, 10_000, 0);
        _credit(token, 1 ether);
        vm.prank(creatorWallet);
        uint256 q = m.claimAll(creatorWallet);
        assertEq(q, 1 ether);
        assertEq(creatorWallet.balance, 1 ether);
    }

    function test_aClaimBelowTheMinimumPayoutIsPaid() public {
        (address token, MarketModule m) = _launchLaneMix("CLMIN", NATIVE, 10_000, 0);
        _credit(token, 5);
        vm.prank(creatorWallet);
        uint256 q = m.claimAll(creatorWallet);
        assertEq(q, 5, "claims have no minimum");
    }

    function test_aClaimPullsTheFeesWaitingInTheLedgerFirst() public {
        (address token, MarketModule m) = _launchLaneMix("CLLEDG", NATIVE, 10_000, 0);
        _buy(token, alice, 0.001 ether);
        uint256 waiting = d.ledger.projectOwed(token);
        assertGt(waiting, 0);
        assertEq(address(m).balance, 0, "the small trade left the fee in the ledger");
        vm.prank(creatorWallet);
        uint256 q = m.claimAll(creatorWallet);
        assertEq(q, waiting, "the claim flushed the ledger and paid the whole creator part");
        assertEq(d.ledger.projectOwed(token), 0);
    }

    function test_theAutomaticRetryHappensOnlyAfterTheCooldown() public {
        SwitchWallet sw = new SwitchWallet();
        (address token, MarketModule m) = _walletsOf(address(sw), wallet1);
        _credit(token, 1 ether);
        _jobsUntilIdle(token, 5);
        assertEq(m.payoutOwed(address(sw)), 0.5 ether);
        sw.setAccepting(true);
        _credit(token, 1 ether);
        _skip(30 minutes);
        _jobsUntilIdle(token, 5);
        assertEq(address(sw).balance, 0, "still inside the hour: not retried");
        _skip(31 minutes);
        _jobsUntilIdle(token, 5);
        assertEq(address(sw).balance, 1 ether - 1, "after the hour the whole owed amount is paid, less the one unit that stays owed");
        assertEq(m.payoutOwed(address(sw)), 1);
        _assertCovered(token, _accounts(address(sw), wallet1));
    }

    function test_manyBadWalletsKeepTheJobCheap() public {
        address[] memory r = new address[](5);
        uint16[] memory s = new uint16[](5);
        r[0] = address(new RevertingWallet());
        r[1] = address(new GasHungryWallet());
        r[2] = address(new NoReceiveWallet());
        r[3] = address(new RevertingWallet());
        r[4] = wallet1;
        for (uint256 i; i < 5; ++i) {
            s[i] = 2_000;
        }
        (address token, MarketModule m) = _launchModule("MANYBAD", NATIVE, 200, _wallets(10_000, 0, r, s));
        _credit(token, 1 ether);
        // One wallet per job: each of the four bad wallets takes one job and costs a bounded amount of gas, the good one is paid last.
        for (uint256 i; i < 4; ++i) {
            _skip(1);
            uint256 gas0 = gasleft();
            assertTrue(d.hook.poke(token));
            uint256 used = gas0 - gasleft();
            assertLt(used, 700_000, "a failing wallet costs a bounded amount of gas");
            assertEq(wallet1.balance, 0, "the good wallet is not reached before its turn");
            assertEq(m.payoutRetryAfter(r[i]), vm.getBlockTimestamp() + 1 hours, "the failed wallet was put on cooldown");
        }
        assertTrue(_job(token));
        assertEq(wallet1.balance, 0.2 ether - 1, "the good wallet was paid, less its one unit");
        assertEq(_reserves(m).payout, 0.8 ether + 1);
        assertEq(address(m).balance, 0.8 ether + 1);
    }

    function test_aBlocklistedWalletOnAnErc20QuoteDoesNotBlockTheOthers() public {
        BlocklistQuote blq = new BlocklistQuote();
        address[] memory r = new address[](2);
        uint16[] memory s = new uint16[](2);
        (r[0], r[1]) = (wallet2, wallet1);
        (s[0], s[1]) = (5_000, 5_000);
        vm.prank(creator);
        (address token,) = d.factory.launch(_token("BLK"), _cfgFor(address(blq), 5_000 ether, 200, abi.encode(_wallets(10_000, 0, r, s))));
        _pastLaunchLimits();
        MarketModule m = _module(token);
        blq.setBlocked(wallet2, true);
        blq.mint(address(m), 100 ether);
        m.onProjectFeeReceived(address(blq), 100 ether);
        _jobsUntilIdle(token, 5);
        assertEq(blq.balanceOf(wallet1), 50 ether - 1, "paid less its one unit");
        assertEq(blq.balanceOf(wallet2), 0);
        assertEq(m.payoutOwed(wallet2), 50 ether);
        blq.setBlocked(wallet2, false);
        vm.prank(wallet2);
        uint256 q = m.claimAll(wallet2);
        assertEq(q, 50 ether);
        assertEq(blq.balanceOf(wallet2), 50 ether);
        assertEq(blq.balanceOf(address(m)), 1, "only the paid wallet's unit is left");
    }

    // ---------------------------------------------------------------- holders that cannot receive

    function test_aHolderThatCannotReceiveIsRecordedAndClaimsLater() public {
        (address token, MarketModule m) = _launchLaneMix("BADHOLD", NATIVE, 0, 10_000);
        RevertingWallet holder = new RevertingWallet();
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, address(holder), vm.getBlockTimestamp(), address(0));
        d.ledger.flushProjectFees(token);
        uint256 income = m.minPayout() * 3;
        _credit(token, income);
        vm.recordLogs();
        _jobsUntilIdle(token, 20);
        uint256 failed = m.assetOwed(address(holder), address(0));
        assertGt(failed, 0, "the failed payment is kept for the holder");
        assertGe(_count(vm.getRecordedLogs(), AUTO_PAY_FAILED, address(d.marketCore)), 1);
        assertEq(holder.claimAsset(m, address(0), wallet3), failed);
        assertEq(wallet3.balance, failed);
        assertEq(m.assetOwed(address(holder), address(0)), 0);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(address(m).balance, r.holder + r.rewardWaiting, "the rest is still held for holders, nothing is lost");
        // A second claim of the same asset has nothing to pay.
        vm.expectRevert(MarketModule.NothingToClaim.selector);
        holder.claimAsset(m, address(0), wallet3);
    }

    function test_claimAllPaysAHolderItsRewardsAndFailedPayoutsTogether() public {
        (address token, MarketModule m) = _launchLaneMix("HOLDALL", NATIVE, 0, 10_000);
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        _jobsUntilIdle(token, 10);
        _credit(token, m.minPayout() / 2);
        // The new share is below the payout minimum, so no automatic payment runs; the holder claims it.
        assertFalse(m.hasReadyWork());
        _jobsUntilIdle(token, 10);
        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 q = m.claimAll(alice);
        assertEq(alice.balance - before, q);
        assertGt(q, 0);
        _assertCovered(token, _noAccounts());
    }
}
