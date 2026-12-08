// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {PendingBase} from "./PendingBase.sol";

/// @dev The module's events as the market core emits them, with every field checked: `MarketConfigured` for each payout form,
///      `HoldersPaid` of a holder round (asset and amounts), `FeesHeld`, and the events of the manager's changes.
contract ModuleEventsTest is PendingBase {
    bytes32 internal constant HANDLE = keccak256("@maxxing");
    bytes32 internal constant HOLDERS_PAID = keccak256("HoldersPaid(address,address,address[],uint256[])");
    bytes32 internal constant MANAGER_CHANGED = keccak256("ManagerChanged(address,address,address)");
    bytes32 internal constant CREATOR_TARGET_CHANGED = keccak256("CreatorTargetChanged(address,uint8,address[],uint16[])");
    bytes32 internal constant MARKET_CONFIGURED =
        keccak256("MarketConfigured(address,address,address,uint16,uint16,uint8,address[],uint16[],bytes32,uint64)");
    bytes32 internal constant FEES_HELD = keccak256("FeesHeld(address,uint256,uint64)");

    /// @dev The decoded `MarketConfigured` of a launch.
    struct Configured {
        uint256 count;
        address module;
        address manager;
        uint16 payoutBps;
        uint16 rewardBps;
        uint8 creatorTarget;
        address[] recipients;
        uint16[] shares;
        bytes32 identityHash;
        uint64 claimDeadline;
    }

    function _configured(Vm.Log[] memory logs, address token) internal view returns (Configured memory c) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore) || logs[i].topics[0] != MARKET_CONFIGURED) continue;
            if (address(uint160(uint256(logs[i].topics[1]))) != token) continue;
            ++c.count;
            c.module = address(uint160(uint256(logs[i].topics[2])));
            (c.manager, c.payoutBps, c.rewardBps, c.creatorTarget, c.recipients, c.shares, c.identityHash, c.claimDeadline) =
                abi.decode(logs[i].data, (address, uint16, uint16, uint8, address[], uint16[], bytes32, uint64));
        }
    }

    // ---------------------------------------------------------------- MarketConfigured

    function test_marketConfiguredForCreatorWalletsHasEveryFieldExact() public {
        (address[] memory r, uint16[] memory s) = _two(wallet1, 6_000, wallet2);
        vm.recordLogs();
        (address token, MarketModule m) = _launchModule("EVW", NATIVE, 200, _wallets(5_000, 5_000, r, s));
        Configured memory c = _configured(vm.getRecordedLogs(), token);
        assertEq(c.count, 1, "exactly one per launch");
        assertEq(c.module, address(m));
        assertEq(c.manager, creator, "the creator manages a Creator Wallets lane");
        assertEq(c.payoutBps, 5_000);
        assertEq(c.rewardBps, 5_000);
        assertEq(c.creatorTarget, 0, "the payout goes to the wallets");
        assertEq(c.recipients.length, 2);
        assertEq(c.recipients[0], wallet1);
        assertEq(c.recipients[1], wallet2);
        assertEq(c.shares.length, 2);
        assertEq(c.shares[0], 6_000);
        assertEq(c.shares[1], 4_000);
        assertEq(c.identityHash, bytes32(0));
        assertEq(c.claimDeadline, 0);
    }

    function test_marketConfiguredForASocialHandleHasEveryFieldExact() public {
        (address[] memory none, uint16[] memory noShares) = _none();
        vm.recordLogs();
        (address token, MarketModule m) = _launchModule("EVS", NATIVE, 200, _cfgOf(4_000, 6_000, HANDLE, none, noShares));
        Configured memory c = _configured(vm.getRecordedLogs(), token);
        assertEq(c.count, 1);
        assertEq(c.module, address(m));
        assertEq(c.manager, address(0), "a Social Handle lane has no manager");
        assertEq(c.payoutBps, 4_000);
        assertEq(c.rewardBps, 6_000);
        assertEq(c.creatorTarget, 0);
        assertEq(c.recipients.length, 0);
        assertEq(c.shares.length, 0);
        assertEq(c.identityHash, HANDLE);
        assertEq(c.claimDeadline, uint64(m.launchedAt()) + 3 days, "the claim window opens at launch");
        assertEq(c.claimDeadline, _socialOf(m).claimDeadline);
    }

    function test_marketConfiguredWithNoPayoutLaneHasEveryFieldExact() public {
        (address[] memory none, uint16[] memory noShares) = _none();
        vm.recordLogs();
        (address token, MarketModule m) = _launchModule("EVN", NATIVE, 200, _wallets(0, 10_000, none, noShares));
        Configured memory c = _configured(vm.getRecordedLogs(), token);
        assertEq(c.count, 1);
        assertEq(c.module, address(m));
        assertEq(c.manager, address(0));
        assertEq(c.payoutBps, 0);
        assertEq(c.rewardBps, 10_000);
        assertEq(c.creatorTarget, 0);
        assertEq(c.recipients.length, 0);
        assertEq(c.shares.length, 0);
        assertEq(c.identityHash, bytes32(0));
        assertEq(c.claimDeadline, 0);
    }

    function test_noModuleMeansNoMarketConfiguredEvent() public {
        vm.recordLogs();
        address token = _launch(creator, "EVNONE", _cfg(0, ""));
        assertEq(_configured(vm.getRecordedLogs(), token).count, 0);
    }

    // ---------------------------------------------------------------- HoldersPaid

    /// @dev A reward-only market with alice and bob as holders and the whole income credited exactly; runs jobs until the round that pays
    ///      them, and checks the round's event against what each was owed just before.
    function _holdersPaid(uint8 kind, string memory symbol) internal {
        (address token, MarketModule m) = _launchLaneMix(symbol, kind, 0, 10_000);
        uint256 cap = _capOf(kind);
        _buy(token, alice, cap / 10);
        _next();
        _buy(token, bob, cap / 5);
        _next();
        d.ledger.flushProjectFees(token);
        _credit(token, 100 * m.minPayout());
        RewardBase t = RewardBase(token);
        assertEq(t.holderAt(0), alice);
        assertEq(t.holderAt(1), bob);
        uint256 owedAlice = t.withdrawable(0, alice);
        uint256 owedBob = t.withdrawable(0, bob);
        assertGe(owedAlice, m.minPayout());
        assertGe(owedBob, m.minPayout());
        address q = _quoteOf(kind);
        uint256 aliceBefore = _quoteBalance(q, alice);
        uint256 bobBefore = _quoteBalance(q, bob);

        vm.recordLogs();
        for (uint256 i; i < 6 && _quoteBalance(q, alice) == aliceBefore; ++i) {
            _skip(1);
            d.hook.poke(token);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore) || logs[i].topics[0] != HOLDERS_PAID) continue;
            ++seen;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
            assertEq(
                address(uint160(uint256(logs[i].topics[2]))), q, "the asset is address zero for the native coin, the quote token otherwise"
            );
            (address[] memory accounts, uint256[] memory amounts) = abi.decode(logs[i].data, (address[], uint256[]));
            assertEq(accounts.length, 2);
            assertEq(amounts.length, 2);
            assertEq(accounts[0], alice);
            assertEq(accounts[1], bob);
            assertEq(amounts[0], owedAlice, "each is paid what it was owed");
            assertEq(amounts[1], owedBob);
        }
        assertEq(seen, 1, "one holder round, one event");
        assertEq(_quoteBalance(q, alice) - aliceBefore, owedAlice);
        assertEq(_quoteBalance(q, bob) - bobBefore, owedBob);
        assertEq(t.withdrawable(0, alice), 0);
        assertEq(t.withdrawable(0, bob), 0);
    }

    function test_holdersPaidHasTheExactAccountsAmountsAndAssetNative() public {
        _holdersPaid(NATIVE, "EVHN");
    }

    function test_holdersPaidHasTheExactAccountsAmountsAndAsset18() public {
        _holdersPaid(ERC18, "EVH18");
    }

    function test_holdersPaidHasTheExactAccountsAmountsAndAsset6() public {
        _holdersPaid(ERC6, "EVH6");
    }

    // ---------------------------------------------------------------- FeesHeld

    function test_feesHeldForAnUnclaimedHandleCarriesTheAmountAndTheDeadline() public {
        (address[] memory none, uint16[] memory noShares) = _none();
        (address token, MarketModule m) = _launchModule("EVHELD", NATIVE, 200, _cfgOf(10_000, 0, HANDLE, none, noShares));
        _buy(token, alice, 1 ether);
        d.ledger.flushProjectFees(token);
        vm.recordLogs();
        _credit(token, 1 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore) || logs[i].topics[0] != FEES_HELD) continue;
            ++seen;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
            (uint256 amount, uint64 deadline) = abi.decode(logs[i].data, (uint256, uint64));
            assertEq(amount, 1 ether, "the whole payout share of this income is held");
            assertEq(deadline, _socialOf(m).claimDeadline);
        }
        assertEq(seen, 1);
    }

    // ---------------------------------------------------------------- the manager's changes

    function _market() internal returns (address token, MarketModule m) {
        (token, m) = _launchLaneMix("EVMGR", NATIVE, 10_000, 0);
        vm.warp(m.launchedAt() + 24 hours);
    }

    function test_setRecipientsEmitsTheNewWalletsAndSharesWithTargetZero() public {
        (address token, MarketModule m) = _market();
        (address[] memory r, uint16[] memory s) = _two(wallet1, 7_000, wallet2);
        vm.recordLogs();
        vm.prank(creator);
        m.setRecipients(r, s);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, CREATOR_TARGET_CHANGED, address(d.marketCore)), 1);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore) || logs[i].topics[0] != CREATOR_TARGET_CHANGED) continue;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
            (uint8 target, address[] memory recipients, uint16[] memory shares) = abi.decode(logs[i].data, (uint8, address[], uint16[]));
            assertEq(target, 0);
            assertEq(recipients.length, 2);
            assertEq(recipients[0], wallet1);
            assertEq(recipients[1], wallet2);
            assertEq(shares.length, 2);
            assertEq(shares[0], 7_000);
            assertEq(shares[1], 3_000);
        }
    }

    function test_giveCreatorShareToHoldersEmitsTheNewConfigAndClearsTheManager() public {
        (address token, MarketModule m) = _market();
        vm.recordLogs();
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, MARKET_CONFIGURED, address(d.marketCore)), 0, "the launch event is not repeated");
        uint256 targets;
        uint256 managers;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.marketCore)) continue;
            if (logs[i].topics[0] == CREATOR_TARGET_CHANGED) {
                ++targets;
                assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
                (uint8 target, address[] memory recipients, uint16[] memory shares) = abi.decode(logs[i].data, (uint8, address[], uint16[]));
                assertEq(target, 3, "the creator share now goes to holders");
                assertEq(recipients.length, 0, "no wallets are left");
                assertEq(shares.length, 0);
            } else if (logs[i].topics[0] == MANAGER_CHANGED) {
                ++managers;
                assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), creator, "the previous manager");
                assertEq(address(uint160(uint256(logs[i].topics[3]))), address(0), "no manager afterwards");
            }
        }
        assertEq(targets, 1);
        assertEq(managers, 1);
        MarketModule.LaneConfig memory l = _lanesOf(m);
        assertEq(l.creatorTarget, 3);
        assertTrue(l.hasRewardToken);
        assertEq(l.payoutBps, 10_000, "the launch shares are unchanged");
        assertEq(l.rewardBps, 0);
        assertEq(m.manager(), address(0));
        assertEq(m.recipientCount(), 0);
    }
}
