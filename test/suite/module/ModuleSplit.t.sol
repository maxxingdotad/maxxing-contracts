// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {ModuleBase} from "./ModuleBase.sol";

/// @dev How the module splits fee income over the two lanes (payout and holder rewards), to the wei, before any lane runs.
contract ModuleSplitTest is ModuleBase {
    function test_equalSplitOfOneEtherNative() public {
        (address token, MarketModule m) = _launchLaneMix("EQ", NATIVE, 5_000, 5_000);
        _credit(token, 1 ether);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.payout, 0.5 ether);
        assertEq(m.payoutOwed(creatorWallet), 0.5 ether);
        // No holder has bought yet, so the token cannot share the reward and the module keeps it waiting.
        assertEq(r.rewardWaiting, 0.5 ether);
        assertEq(r.holder, 0);
        assertEq(address(m).balance, 1 ether);
        _assertCovered(token, _accounts(creatorWallet, alice));
    }

    function test_splitOnEighteenAndSixDecimalQuotes() public {
        (address t18, MarketModule m18) = _launchLaneMix("EQ18", ERC18, 4_000, 6_000);
        _credit(t18, 1_000 ether);
        MarketModule.Reserves memory a = _reserves(m18);
        assertEq(a.payout, 400 ether);
        assertEq(a.rewardWaiting, 600 ether);
        assertEq(quote18.balanceOf(address(m18)), 1_000 ether);

        (address t6, MarketModule m6) = _launchLaneMix("EQ6", ERC6, 4_000, 6_000);
        _credit(t6, 1_000e6);
        MarketModule.Reserves memory b = _reserves(m6);
        assertEq(b.payout, 400e6);
        assertEq(b.rewardWaiting, 600e6);
        assertEq(quote6.balanceOf(address(m6)), 1_000e6);
    }

    function test_roundingDustStaysInThePayoutLane() public {
        // 1 bp payout; the reward lane takes 9,999 bp and rounds down.
        (address token, MarketModule m) = _launchLaneMix("DUST", NATIVE, 1, 9_999);
        uint256 income = 10_007;
        _credit(token, income);
        MarketModule.Reserves memory r = _reserves(m);
        uint256 reward = income * 9_999 / 10_000;
        assertEq(reward, 10_005);
        assertEq(r.rewardWaiting, reward);
        assertEq(r.payout, income - reward, "the remainder is the payout lane's");
        assertEq(r.payout, 2, "one more than its 1 bp share, which is 1");
        assertEq(m.payoutOwed(creatorWallet), r.payout);
        assertEq(r.rewardWaiting + r.payout, income, "nothing is lost");
    }

    function test_noPayoutLaneSendsTheWholeIncomeToRewards() public {
        (address token, MarketModule m) = _launchLaneMix("DUSTR", NATIVE, 0, 10_000);
        uint256 income = 10_001;
        _credit(token, income);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.rewardWaiting, income, "no payout lane: every unit goes to holders");
        assertEq(r.payout, 0);
    }

    function test_singleLaneTakesTheWholeFee() public {
        (address c, MarketModule mc) = _launchLaneMix("ONLYR", NATIVE, 0, 10_000);
        _credit(c, 12_345);
        assertEq(_reserves(mc).rewardWaiting, 12_345);
        assertEq(_reserves(mc).payout, 0);
        (address e, MarketModule me) = _launchLaneMix("ONLYP", NATIVE, 10_000, 0);
        _credit(e, 12_345);
        assertEq(me.payoutOwed(creatorWallet), 12_345);
        assertEq(_reserves(me).payout, 12_345);
        assertEq(_reserves(me).rewardWaiting, 0);
    }

    function test_creatorWalletsGetTheirSharesAndTheLastTakesTheRemainder() public {
        address[] memory r = new address[](3);
        uint16[] memory s = new uint16[](3);
        (r[0], r[1], r[2]) = (wallet1, wallet2, wallet3);
        (s[0], s[1], s[2]) = (3_333, 3_333, 3_334);
        (address token, MarketModule m) = _launchModule("SHARES", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 income = 1 ether + 7;
        _credit(token, income);
        uint256 w1 = income * 3_333 / 10_000;
        uint256 w2 = income * 3_333 / 10_000;
        assertEq(m.payoutOwed(wallet1), w1);
        assertEq(m.payoutOwed(wallet2), w2);
        assertEq(m.payoutOwed(wallet3), income - w1 - w2, "the last wallet takes the remainder");
        assertEq(m.payoutOwed(wallet1) + m.payoutOwed(wallet2) + m.payoutOwed(wallet3), income);
        assertEq(_reserves(m).payout, income);
    }

    function test_fiveWalletsWithUnevenSharesAddUpToTheIncome() public {
        address[] memory r = new address[](5);
        uint16[] memory s = new uint16[](5);
        uint16[5] memory shares = [uint16(1), 99, 900, 4_000, 5_000];
        uint256 sum;
        for (uint256 i; i < 5; ++i) {
            r[i] = makeAddr(string.concat("uneven", vm.toString(i)));
            s[i] = shares[i];
            sum += shares[i];
        }
        assertEq(sum, 10_000);
        (address token, MarketModule m) = _launchModule("UNEVEN", NATIVE, 200, _wallets(10_000, 0, r, s));
        uint256 income = 999_999_999_999_999_999;
        _credit(token, income);
        uint256 owed;
        for (uint256 i; i < 5; ++i) {
            uint256 expected = i == 4 ? income - owed : income * shares[i] / 10_000;
            assertEq(m.payoutOwed(r[i]), expected);
            owed += m.payoutOwed(r[i]);
        }
        assertEq(owed, income);
    }

    function test_incomeIsCountedOnceAndAccumulates() public {
        (address token, MarketModule m) = _launchLaneMix("ACC", NATIVE, 5_000, 5_000);
        _credit(token, 1_000);
        // Calling again with nothing new changes nothing.
        m.onProjectFeeReceived(address(0), 0);
        m.onProjectFeeReceived(address(0), 999_999);
        assertEq(_reserves(m).rewardWaiting, 500);
        assertEq(_reserves(m).payout, 500);
        _credit(token, 1_000);
        assertEq(_reserves(m).rewardWaiting, 1_000);
        assertEq(m.payoutOwed(creatorWallet), 1_000);
    }

    function test_aDirectTransferIsTreatedAsFeeIncome() public {
        (address token, MarketModule m) = _launchLaneMix("DIRECT", NATIVE, 10_000, 0);
        (bool ok,) = address(m).call{value: 3 ether}("");
        assertTrue(ok);
        assertEq(_reserves(m).payout, 0, "not accounted until something accounts it");
        m.onProjectFeeReceived(address(0), 0);
        assertEq(m.payoutOwed(creatorWallet), 3 ether);
        _assertCovered(token, _accounts(creatorWallet, alice));
    }

    function test_aDirectTokenTransferIsFeeIncomeOnAnErc20Market() public {
        (address token, MarketModule m) = _launchLaneMix("DIRECT6", ERC6, 10_000, 0);
        quote6.mint(address(m), 77e6);
        m.onProjectFeeReceived(address(quote6), 77e6);
        assertEq(m.payoutOwed(creatorWallet), 77e6);
        _assertCovered(token, _accounts(creatorWallet, alice));
    }

    function test_zeroIncomeDoesNothing() public {
        (, MarketModule m) = _launchLaneMix("ZERO", NATIVE, 5_000, 5_000);
        m.onProjectFeeReceived(address(0), 0);
        MarketModule.Reserves memory r = _reserves(m);
        assertEq(r.payout + r.rewardWaiting + r.holder, 0);
    }

    function test_theFeeCallbackDoesNothingWhileAnotherModuleCallRuns() public {
        // A recipient that calls back into the fee callback in the middle of a claim must not get the unsent part counted twice.
        (address token, MarketModule m) = _launchLaneMix("REENT", NATIVE, 10_000, 0);
        _credit(token, 1 ether);
        ReentrantFeeCaller attacker = new ReentrantFeeCaller(m);
        // The manager points the lane at the attacker; the old wallet keeps what it was already owed.
        _skip(1 days);
        (address[] memory r, uint16[] memory s) = _one(address(attacker));
        vm.prank(creator);
        m.setRecipients(r, s);
        _credit(token, 1 ether);
        assertEq(m.payoutOwed(address(attacker)), 1 ether);
        vm.prank(address(attacker));
        attacker.claim();
        assertEq(address(attacker).balance, 1 ether);
        assertEq(address(m).balance, 1 ether, "the old wallet's earlier income is still held, nothing was counted twice");
        assertEq(m.payoutOwed(creatorWallet), 1 ether);
        assertEq(_reserves(m).payout, 1 ether);
    }

    function test_feeIncomeOnAMarketTradeMatchesTheHookFormulas() public {
        // Two percent creator fee, whole fee to one wallet: after one buy and the jobs, the wallet holds exactly the creator part.
        (address token, MarketModule m) = _launchLaneMix("E2E", NATIVE, 10_000, 0);
        uint256 amountIn = 1 ether;
        uint256 protocol = d.marketCore.market(token).protocolFeeBps;
        uint256 bps = protocol + 200;
        uint256 total = (amountIn * bps + 9_999) / 10_000;
        uint256 projectPart = total - total * protocol / bps;
        uint256 walletBefore = creatorWallet.balance;
        _buy(token, alice, amountIn);
        d.ledger.flushProjectFees(token);
        assertEq(address(m).balance, projectPart + 0, "the module received exactly the creator part");
        _jobsUntilIdle(token, 10);
        assertEq(
            creatorWallet.balance - walletBefore,
            projectPart - 1,
            "the wallet was paid the creator part to the wei, less the one unit that stays owed"
        );
        assertEq(m.payoutOwed(creatorWallet), 1);
        _assertCovered(token, _accounts(creatorWallet, alice));
    }
}

/// @dev A Creator Wallet that calls the fee callback of the module from inside its own payment.
contract ReentrantFeeCaller {
    MarketModule internal immutable module;
    uint256 public reentered;

    constructor(MarketModule module_) {
        module = module_;
    }

    function claim() external {
        module.claimAll(address(this));
    }

    receive() external payable {
        ++reentered;
        module.onProjectFeeReceived(address(0), 0);
    }
}
