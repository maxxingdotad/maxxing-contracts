// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {PendingBase} from "./PendingBase.sol";

/// @dev A longer scripted history on one market per quote kind, checking after every step that the module's balance covers what
///      it still owes.
contract ModuleSequenceTest is PendingBase {
    function _history(uint8 kind, string memory symbol) internal {
        address[] memory r = new address[](2);
        uint16[] memory s = new uint16[](2);
        (r[0], r[1]) = (wallet1, wallet2);
        (s[0], s[1]) = (6_000, 4_000);
        (address token, MarketModule m) = _launchModule(symbol, kind, 300, _cfgOf(4_000, 6_000, bytes32(0), r, s));
        address[] memory accounts = new address[](4);
        (accounts[0], accounts[1], accounts[2], accounts[3]) = (wallet1, wallet2, creatorWallet, alice);
        uint256 cap = _capOf(kind);
        address q = _quoteOf(kind);

        uint256 aliceTokens = _buy(token, alice, cap / 20);
        _assertCovered(token, accounts);
        _next();
        _buy(token, bob, cap / 10);
        _assertCovered(token, accounts);
        _next();
        _sell(token, alice, aliceTokens / 3);
        _assertCovered(token, accounts);
        d.ledger.flushProjectFees(token);
        _assertCovered(token, accounts);
        _credit(token, cap / 25);
        _assertCovered(token, accounts);
        _jobsUntilIdle(token, 60);
        _assertCovered(token, accounts);

        // The manager moves the wallets after the delay; what was earned stays with the old wallets.
        vm.warp(m.launchedAt() + 24 hours);
        (address[] memory r2, uint16[] memory s2) = _one(wallet3);
        vm.prank(creator);
        m.setRecipients(r2, s2);
        accounts[2] = wallet3;
        _assertCovered(token, accounts);
        _credit(token, cap / 25);
        _jobsUntilIdle(token, 60);
        _assertCovered(token, accounts);

        // Claims by wallets and a holder.
        vm.prank(wallet1);
        try m.claimAll(wallet1) {} catch {}
        _assertCovered(token, accounts);
        vm.prank(creatorWallet);
        try m.claimAll(creatorWallet) {} catch {}
        _assertCovered(token, accounts);
        vm.prank(alice);
        try m.claimAll(alice) {} catch {}
        _assertCovered(token, accounts);

        // The switch, then more income, trades and jobs.
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        _assertCovered(token, accounts);
        RewardIndex(token).indexHolders(_accounts(alice, bob));
        _credit(token, cap / 25);
        _next();
        _buy(token, carol, cap / 20);
        d.ledger.flushProjectFees(token);
        _jobsUntilIdle(token, 60);
        _assertCovered(token, accounts);
        assertEq(m.manager(), address(0));
        assertEq(_lanesOf(m).creatorTarget, 3);
        assertLe(ERC20(token).totalSupply(), TOTAL_SUPPLY);
        assertGe(_quoteBalance(q, address(m)), 0);
    }

    function test_scriptedHistoryKeepsTheModuleSolventNative() public {
        _history(NATIVE, "SEQN");
    }

    function test_scriptedHistoryKeepsTheModuleSolvent18() public {
        _history(ERC18, "SEQ18");
    }

    function test_scriptedHistoryKeepsTheModuleSolvent6() public {
        _history(ERC6, "SEQ6");
    }
}

interface RewardIndex {
    function indexHolders(address[] calldata accounts) external;
}
