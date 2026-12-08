// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {FuzzBase, Lanes} from "./FuzzBase.sol";

/// @dev Fee lane shares and holder rewards, for random valid splits and random transfers.
contract LaneAndRewardsFuzzTest is FuzzBase {
    /// @dev Every trade here is below a quarter of the smallest job threshold (0.178% of the start cap), so no fee job runs and the
    ///      fee waits in the ledger until the test flushes it.
    uint256 private constant SMALL_TRADE_DIVISOR = 1_000;
    uint256 private constant MIN_CAP = 1_000_000;

    /// @dev Drives one lane test: a market with the given lanes, a few small trades, then the exact fee income the ledger holds.
    function _incomeOf(uint256 seed, Lanes memory lanes, address[] memory recipients, uint16[] memory shares)
        internal
        returns (address token, MarketModule module, uint256 income)
    {
        uint8 kind = uint8(seed % 3);
        uint256 cap = MIN_CAP + _startCapFor(seed >> 8, kind);
        uint16 fee = uint16(100 * (1 + (seed >> 100) % 3));
        token = _launch(creator, "LN", _cfgFor(_quoteOf(kind), cap, fee, _laneConfig(lanes.payout, lanes.reward, recipients, shares)));
        _pastLaunchLimits();
        module = _module(token);
        uint256 trades = 1 + (seed >> 110) % 3;
        for (uint256 i; i < trades; ++i) {
            address who = i % 2 == 0 ? alice : bob;
            uint256 amount =
                cap / SMALL_TRADE_DIVISOR / 2 + cap / SMALL_TRADE_DIVISOR * (uint256(keccak256(abi.encode(seed, "t", i))) % 50) / 100;
            _fund(kind, who, amount);
            (bool ok,,,) = _tryBuyIn(token, who, amount, 1);
            assertTrue(ok, "small buy");
            _next();
        }
        income = d.ledger.projectOwed(token);
    }

    /// @dev The module's split of a fee income: the reward lane rounds down; the payout lane takes the remainder, so rounding dust
    ///      stays with the Creator Wallets. With no payout lane the whole income goes to rewards.
    function testFuzz_laneSharesPayEachLaneItsShareToTheWei(uint256 seed) public {
        Lanes memory lanes = _randomLanes(seed);
        (address[] memory recipients, uint16[] memory shares) = _randomRecipients(seed >> 64);
        if (lanes.payout == 0) (recipients, shares) = (new address[](0), new uint16[](0));
        (address token, MarketModule module, uint256 income) = _incomeOf(seed, lanes, recipients, shares);
        if (income == 0) return;

        uint256 reward = income * lanes.reward / BPS;
        uint256 payout = income - reward;
        if (lanes.payout == 0) (reward, payout) = (income, 0);

        address quote = d.marketCore.market(token).quote;
        uint256 moduleBefore = _quoteBalance(quote, address(module));
        d.ledger.flushProjectFees(token);

        MarketModule.Reserves memory r = _reserves(module);
        assertEq(r.payout, payout, "payout lane");
        assertEq(r.holder + r.rewardWaiting, reward, "reward lane");
        assertEq(r.escrowTotal + r.escrowWaiting + r.creatorOwed, 0, "no Social Handle money");
        assertEq(d.ledger.projectOwed(token), 0, "ledger emptied");
        uint256 held = _quoteBalance(quote, address(module)) - moduleBefore;
        assertEq(held, income, "module received the income");
        assertEq(r.payout + r.holder + r.rewardWaiting, held, "nothing lost or created");

        // Inside the payout lane each wallet gets its share rounded down; the last wallet takes the remainder.
        uint256 assigned;
        for (uint256 i; i < recipients.length; ++i) {
            uint256 want = i + 1 == recipients.length ? payout - assigned : payout * shares[i] / BPS;
            assertEq(module.payoutOwed(recipients[i]), want, "wallet share");
            assigned += want;
        }
        assertEq(assigned, payout, "wallets together get the payout lane");
    }

    // ---------------------------------------------------------------- holder rewards

    function _holders(uint256 count) internal pure returns (address[] memory holders) {
        holders = new address[](count);
        for (uint256 i; i < count; ++i) {
            holders[i] = address(uint160(0xB0000 + i));
        }
    }

    function _sumAccumulated(RewardBase token, address[] memory holders) internal view returns (uint256 sum) {
        for (uint256 i; i < holders.length; ++i) {
            sum += token.accumulated(0, holders[i]);
        }
    }

    /// @dev Random transfers between holders never change what is owed in total (each wallet's figure is rounded down, so the
    ///      total moves by at most one unit per wallet touched), and across all holders no more can be claimed than was paid in.
    function testFuzz_randomTransfersKeepRewardsOwedAndClaimsStayWithinPaidIn(uint256 seed) public {
        uint8 kind = uint8(seed % 3);
        uint256 cap = MIN_CAP + _startCapFor(seed >> 8, kind);
        (address[] memory none, uint16[] memory noShares) = (new address[](0), new uint16[](0));
        address token = _launch(creator, "RW", _cfgFor(_quoteOf(kind), cap, 200, _laneConfig(0, 10_000, none, noShares)));
        _pastLaunchLimits();
        MarketModule module = _module(token);
        RewardBase rewards = RewardBase(token);
        address[] memory holders = _holders(5);
        address quote = _quoteOf(kind);

        uint256 distributed;
        for (uint256 round; round < 3; ++round) {
            // Two or three small buys by different holders, then the fee is flushed and shared out.
            for (uint256 i; i < 2 + round % 2; ++i) {
                address who = holders[(round + i) % holders.length];
                uint256 amount =
                    cap / SMALL_TRADE_DIVISOR / 2 + cap / SMALL_TRADE_DIVISOR * (uint256(keccak256(abi.encode(seed, round, i))) % 50) / 100;
                _fund(kind, who, amount);
                (bool ok,,,) = _tryBuyIn(token, who, amount, 1);
                assertTrue(ok, "small buy");
                _next();
            }
            distributed += d.ledger.projectOwed(token);
            d.ledger.flushProjectFees(token);
            _next();

            for (uint256 t; t < 5; ++t) {
                uint256 r = uint256(keccak256(abi.encode(seed, round, t, "xfer")));
                address from = holders[r % holders.length];
                address to = r % 7 == 0 ? address(uint160(0xC0000 + t)) : holders[(r >> 8) % holders.length];
                uint256 bal = ERC20(token).balanceOf(from);
                if (from == to || bal == 0) continue;
                uint256 amount = _scaled(r >> 16, bal);
                uint256 fromBefore = rewards.accumulated(0, from);
                uint256 toBefore = rewards.accumulated(0, to);
                vm.prank(from);
                ERC20(token).transfer(to, amount);
                uint256 beforeSum = fromBefore + toBefore;
                uint256 afterSum = rewards.accumulated(0, from) + rewards.accumulated(0, to);
                assertLe(afterSum > beforeSum ? afterSum - beforeSum : beforeSum - afterSum, 2, "a transfer moved what the pair has earned");
                _next();
            }
        }

        // The wallets that ever held tokens: the five holders plus the fresh recipients of transfers.
        address[] memory everyone = new address[](5 + 5);
        for (uint256 i; i < 5; ++i) {
            everyone[i] = holders[i];
            everyone[5 + i] = address(uint160(0xC0000 + i));
        }
        uint256 earned = _sumAccumulated(rewards, everyone);
        assertLe(earned, distributed, "holders earned more than was paid in");
        assertGe(earned + everyone.length, distributed, "more than a rounding unit per wallet went missing");

        uint256 totalClaimed;
        for (uint256 i; i < everyone.length; ++i) {
            address who = everyone[i];
            uint256 owed = rewards.withdrawable(0, who);
            uint256 before = _quoteBalance(quote, who);
            if (owed == 0) {
                vm.prank(who);
                vm.expectRevert(MarketModule.NothingToClaim.selector);
                module.claimAll(who);
                continue;
            }
            vm.prank(who);
            uint256 paid = module.claimAll(who);
            assertEq(paid, owed, "claim pays exactly what is owed");
            assertEq(_quoteBalance(quote, who) - before, paid, "claim arrives");
            totalClaimed += paid;
            vm.prank(who);
            vm.expectRevert(MarketModule.NothingToClaim.selector);
            module.claimAll(who);
        }
        assertLe(totalClaimed, distributed, "claimed more than was paid in");
        MarketModule.Reserves memory res = _reserves(module);
        assertGe(_quoteBalance(quote, address(module)), res.holder + res.payout + res.rewardWaiting, "module covers what it still owes");
    }
}
