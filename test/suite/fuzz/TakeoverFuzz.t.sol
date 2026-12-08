// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {FuzzBase} from "./FuzzBase.sol";

/// @dev Random vote sequences on two live proposals of one market never count more votes than tokens are locked, and locks never
///      exceed balances.
contract TakeoverFuzzTest is FuzzBase {
    address internal dave = makeAddr("dave");

    address internal token;
    uint256 internal firstId;
    uint256 internal secondId;
    uint256 internal firstElectorate;
    uint256 internal secondElectorate;

    function _actors() internal view returns (address[4] memory) {
        return [alice, bob, carol, dave];
    }

    /// @dev A Creator Wallets market whose holders own more than 350M tokens, three days old, with two live proposals: alice's
    ///      (candidate bob) and bob's (candidate carol).
    function _setUpVote() internal {
        token = _newMarket(NATIVE, START_CAP, 200, 10_000, 0);
        vm.deal(dave, 100 ether);
        uint256[3] memory spend = [uint256(1.2 ether), 0.4 ether, 0.4 ether];
        for (uint256 i; i < 3; ++i) {
            _buy(token, _actors()[i], spend[i]);
            _next();
        }
        assertGe(RewardBase(token).eligibleSupply(), d.takeover.MIN_ELIGIBLE_SUPPLY(), "electorate large enough");
        _skip(3 days + 1);
        vm.prank(alice);
        firstId = d.takeover.propose(token, bob);
        (,,,, firstElectorate,,,,,,,) = d.takeover.proposals(firstId);
        _next();
        vm.prank(bob);
        secondId = d.takeover.propose(token, carol);
        (,,,, secondElectorate,,,,,,,) = d.takeover.proposals(secondId);
    }

    function _votes(uint256 id) internal view returns (uint256 yes, uint256 no) {
        (,,,,, yes, no,,,,,) = d.takeover.proposals(id);
    }

    function _power(address who) internal view returns (uint256) {
        return ERC20(token).balanceOf(who) - RewardBase(token).lockedOf(who);
    }

    function testFuzz_votesNeverExceedTokensLocked(uint256 seed) public {
        _setUpVote();
        RewardBase rewards = RewardBase(token);
        for (uint256 step; step < 14; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            address who = _actors()[r % 4];
            uint256 op = (r >> 8) % 5;
            uint256 id = (r >> 16) % 2 == 0 ? firstId : secondId;
            uint256 power = _power(who);
            if (op <= 1) {
                // A vote of any size up to twice the voter's power: it works exactly when it is non-zero and within the power.
                uint256 amount = _scaled(r >> 24, power * 2 + 1);
                vm.prank(who);
                try d.takeover.vote(id, op == 0, amount) {
                    assertTrue(amount != 0 && amount <= power, "a vote above the voting power was counted");
                } catch (bytes memory err) {
                    assertEq(_selector(err), CommunityTakeover.NotEnoughVotes.selector, "wrong refusal");
                    assertTrue(amount == 0 || amount > power, "a vote within the voting power was refused");
                }
            } else if (op == 2) {
                // A transfer works exactly when it leaves the locked tokens behind.
                address to = _actors()[(r >> 40) % 4];
                uint256 balance = ERC20(token).balanceOf(who);
                uint256 amount = _scaled(r >> 48, balance + 1);
                if (to == who || amount > balance) continue;
                vm.prank(who);
                try ERC20(token).transfer(to, amount) {
                    assertLe(amount, power, "locked tokens moved");
                } catch (bytes memory err) {
                    assertEq(_selector(err), RewardBase.TokensLocked.selector, "wrong refusal");
                    assertGt(amount, power, "unlocked tokens refused");
                }
            } else if (op == 3) {
                // Buying after the proposal adds voting power.
                if (who.balance >= 0.05 ether) _buy(token, who, 0.01 ether + (r >> 56) % 0.04 ether);
            } else {
                _skip(1 hours);
            }
            _next();
        }

        // The totals counted on each proposal are what the voters locked on it, and the locks are what the token holds back.
        uint256 lockedTotal;
        uint256 yesTotal;
        uint256 noTotal;
        for (uint256 i; i < 4; ++i) {
            address who = _actors()[i];
            uint256 locked = rewards.lockedOf(who);
            assertLe(locked, ERC20(token).balanceOf(who), "locked more than the balance");
            lockedTotal += locked;
            for (uint256 p; p < 2; ++p) {
                uint256 id = p == 0 ? firstId : secondId;
                yesTotal += d.takeover.yesLocked(id, who);
                noTotal += d.takeover.noLocked(id, who);
            }
        }
        (uint256 yes1, uint256 no1) = _votes(firstId);
        (uint256 yes2, uint256 no2) = _votes(secondId);
        assertEq(yes1 + yes2, yesTotal, "yes votes counted differ from yes votes locked");
        assertEq(no1 + no2, noTotal, "no votes counted differ from no votes locked");
        assertEq(lockedTotal, yesTotal + noTotal, "tokens held back differ from votes counted");

        // The quorum base of each proposal is the supply saved when it was proposed, whatever was bought or voted since.
        (,,,, uint256 saved1,,,,,,,) = d.takeover.proposals(firstId);
        (,,,, uint256 saved2,,,,,,,) = d.takeover.proposals(secondId);
        assertEq(saved1, firstElectorate, "first proposal's holders' supply moved");
        assertEq(saved2, secondElectorate, "second proposal's holders' supply moved");

        // After both votes ended and the execution window passed, everyone gets every token back.
        _skip(3 days + 2 days + 1);
        for (uint256 i; i < 4; ++i) {
            address who = _actors()[i];
            for (uint256 p; p < 2; ++p) {
                uint256 id = p == 0 ? firstId : secondId;
                if (d.takeover.yesLocked(id, who) + d.takeover.noLocked(id, who) == 0) continue;
                vm.prank(who);
                d.takeover.withdraw(id);
            }
            assertEq(rewards.lockedOf(who), 0, "tokens still locked after the vote");
            uint256 balance = ERC20(token).balanceOf(who);
            if (balance != 0) {
                vm.prank(who);
                ERC20(token).transfer(address(0xE0001), balance);
            }
        }
    }
}
