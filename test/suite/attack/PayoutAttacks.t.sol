// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {AttackBase, Reenterer} from "./AttackBase.sol";

/// @dev Takes quote from the pool manager for itself, which opens a debt in the pool manager that nobody settles.
contract ManagerTaker {
    function grab(IPoolManager manager, address currency, uint256 amount) external {
        manager.take(Currency.wrap(currency), address(this), amount);
    }
}

/// @dev A quote token whose `transfer` calls a chosen target first, but only when the chosen payer sends. Used with the market's
///      module as the payer, so the call happens inside the module's automatic payout while the pool manager is unlocked.
contract PayoutCallbackQuote is ERC20 {
    address public payer;
    address public target;
    bytes public data;
    bool public armed;

    constructor() ERC20("Callback Quote", "CBQ") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(address payer_, address target_, bytes calldata data_) external {
        (payer, target, data, armed) = (payer_, target_, data_, true);
    }

    function disarm() external {
        armed = false;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (armed && msg.sender == payer) {
            armed = false;
            // The outcome is ignored: a token that misbehaves does not report it.
            (bool ok,) = target.call(data);
            ok;
            armed = true;
        }
        return super.transfer(to, value);
    }
}

/// @dev Attacks on the module's automatic payouts: a quote that takes from the pool manager during a payout, and Creator Wallets
///      that revert, burn gas or re-enter when paid.
contract PayoutAttacksTest is AttackBase {
    uint256 internal constant CAP = 5_000 ether;
    /// @dev Gas a single buy carrying the market's fee job may use, whatever the recipients look like.
    uint256 internal constant TRADE_GAS_CEILING = 800_000;

    address internal holderA = makeAddr("holder A");
    address internal holderB = makeAddr("holder B");
    address internal honestA = makeAddr("honest wallet A");
    address internal honestB = makeAddr("honest wallet B");

    // ---------------------------------------------------------------- a quote that takes from the pool manager

    function _claimExact(MarketModule module, address token, PayoutCallbackQuote quote, address who) internal {
        uint256 expected = RewardBase(token).withdrawable(0, who) + module.assetOwed(who, address(quote));
        if (expected == 0) return;
        uint256 before = quote.balanceOf(who);
        vm.prank(who);
        uint256 paid = module.claimAll(who);
        assertEq(paid, expected, "the claim pays exactly what the holder is owed");
        assertEq(quote.balanceOf(who) - before, expected, "and exactly that arrived");
    }

    function test_quoteThatTakesFromThePoolManagerDuringAPayoutFailsOnlyThePayoutAndLosesNothing() public {
        PayoutCallbackQuote quote = new PayoutCallbackQuote();
        quote.mint(alice, 1e30);
        address token = _launch(creator, "CBK", _cfgFor(address(quote), CAP, 200, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
        MarketModule module = _module(token);
        ManagerTaker taker = new ManagerTaker();
        // From now on every payment the module sends takes one unit out of the pool manager for the taker, first.
        quote.arm(address(module), address(taker), abi.encodeCall(ManagerTaker.grab, (manager, address(quote), 1)));
        uint256 base = _creatorFeeRecorded(token);

        vm.prank(alice);
        quote.approve(address(d.router), type(uint256).max);
        // The payout minimum is about 0.7% of the start cap, so it takes buys of a tenth of the start cap to earn a payout.
        for (uint256 i; i < 16; ++i) {
            uint256 before = quote.balanceOf(alice);
            vm.prank(alice);
            (uint256 spent, uint256 got) =
                d.router.buyExactInput(token, 500 ether, 1, i % 2 == 0 ? holderA : holderB, type(uint256).max, address(0));
            assertEq(spent, 500 ether, "the trade took exactly its input");
            assertEq(before - quote.balanceOf(alice), 500 ether, "and the buyer paid nothing more");
            assertGt(got, 0, "the trade succeeded");
            _next();
            if (i % 3 == 2) d.hook.poke(token);
        }
        for (uint256 i; i < 6; ++i) {
            d.hook.poke(token);
            _next();
        }

        // A payout was due and the module tried it: every try was undone and counted as failed, so nothing was paid.
        assertGt(module.payoutOwed(creatorWallet), module.minPayout(), "a payout above the minimum was due");
        assertGt(module.payoutRetryAfter(creatorWallet), 0, "the failed payment started the wallet's cooldown");
        assertEq(quote.balanceOf(creatorWallet), 0, "the wallet was not paid");
        assertEq(quote.balanceOf(address(taker)), 0, "the unit taken from the pool manager was undone with the payment");

        // Nothing is lost: every unit of creator fee the ledger recorded is in the module, and the module owes all of it.
        d.ledger.flushProjectFees(token);
        module.onProjectFeeReceived(address(0), 0);
        uint256 recorded = _creatorFeeRecorded(token) - base;
        assertGt(recorded, 0);
        assertEq(quote.balanceOf(address(module)), recorded, "all creator fee is still in the module");
        assertEq(_moduleOwes(module), recorded, "and all of it is accounted as owed");

        // With the callback switched off, the same module pays the wallet automatically: the failures were the callback's doing.
        quote.disarm();
        _skip(1 hours + 1);
        uint256 owed = module.payoutOwed(creatorWallet);
        for (uint256 i; i < 8 && quote.balanceOf(creatorWallet) == 0; ++i) {
            d.hook.poke(token);
            _next();
        }
        assertEq(quote.balanceOf(creatorWallet), owed - 1, "the wallet was paid what it was owed, less the unit the module keeps");
        assertEq(module.payoutOwed(creatorWallet), 1);

        // Everyone takes what is theirs by hand, to the wei, and the whole creator fee is accounted for.
        vm.prank(creatorWallet);
        module.claimAll(creatorWallet);
        _claimExact(module, token, quote, holderA);
        _claimExact(module, token, quote, holderB);
        assertEq(
            quote.balanceOf(creatorWallet) + quote.balanceOf(holderA) + quote.balanceOf(holderB) + quote.balanceOf(address(module)),
            recorded,
            "wallet, holders and module together hold exactly the creator fee"
        );
        assertEq(quote.balanceOf(address(module)), _moduleOwes(module), "the module's balance is exactly what it still owes");
    }

    // ---------------------------------------------------------------- Creator Wallets that refuse, burn gas or re-enter

    function _wallets() internal returns (Reenterer[3] memory hostile, address[] memory recipients, uint16[] memory shares) {
        recipients = new address[](5);
        shares = new uint16[](5);
        for (uint256 i; i < 3; ++i) {
            hostile[i] = new Reenterer();
            recipients[i] = address(hostile[i]);
        }
        hostile[0].setRefuse(true);
        hostile[1].setBurnGas(true);
        // The third one would buy through the router from inside its receive function.
        hostile[2].arm(
            address(d.router),
            abi.encodeCall(d.router.buyExactInput, (address(0), 1, 1, address(hostile[2]), type(uint256).max, address(0)))
        );
        recipients[3] = honestA;
        recipients[4] = honestB;
        for (uint256 i; i < 5; ++i) {
            shares[i] = 2_000;
        }
    }

    function _pokeAndExpectCooldown(MarketModule module, address token, address wallet) internal {
        d.hook.poke(token);
        assertEq(uint256(module.payoutRetryAfter(wallet)), vm.getBlockTimestamp() + 1 hours, "a failed payment starts a one hour cooldown");
    }

    function test_hostileWalletsAreSkippedOneJobAtATimeAndTheHonestWalletsAreStillPaidToTheWei() public {
        (Reenterer[3] memory hostile, address[] memory recipients, uint16[] memory shares) = _wallets();
        address token = _launch(creator, "ROT", _cfg(200, _lanesTo(10_000, 0, recipients, shares)));
        _pastLaunchLimits();
        MarketModule module = _module(token);
        // One ether of creator fee arrives: each of the five wallets is credited 0.2 ether.
        vm.prank(victim);
        (bool ok,) = address(module).call{value: 1 ether}("");
        assertTrue(ok);
        module.onProjectFeeReceived(address(0), 0);
        for (uint256 i; i < 5; ++i) {
            assertEq(module.payoutOwed(recipients[i]), 0.2 ether, "equal shares, to the wei");
        }
        d.hook.wakeModule(token);
        assertTrue(d.hook.moduleBusy(token));

        // Each job pays one wallet. The first three fail (no code of theirs gets the gas to run), and the cursor moves on.
        _pokeAndExpectCooldown(module, token, recipients[0]);
        assertEq(honestA.balance, 0, "one wallet per job: the honest wallet is not paid yet");
        _pokeAndExpectCooldown(module, token, recipients[1]);
        _pokeAndExpectCooldown(module, token, recipients[2]);
        assertEq(honestA.balance, 0);
        d.hook.poke(token);
        assertEq(honestA.balance, 0.2 ether - 1, "the fourth job pays the first honest wallet, less the unit the module keeps");
        assertEq(honestB.balance, 0);
        d.hook.poke(token);
        assertEq(honestB.balance, 0.2 ether - 1, "the fifth job pays the second honest wallet");
        assertEq(module.payoutOwed(honestA), 1);
        assertEq(module.payoutOwed(honestB), 1);
        for (uint256 i; i < 3; ++i) {
            assertEq(address(hostile[i]).balance, 0, "the hostile wallet received nothing");
            assertEq(hostile[i].calls(), 0, "and none of its code ran");
            assertEq(module.payoutOwed(address(hostile[i])), 0.2 ether, "its share is still owed in full");
        }

        // With every wallet either paid or cooling down, the next job finds nothing to do and the module goes idle.
        d.hook.poke(token);
        assertFalse(d.hook.moduleBusy(token));
        assertEq(honestA.balance + honestB.balance, 0.4 ether - 2);

        // An hour later the hostile wallets are tried again, one per job, fail again, and cost the others nothing.
        _skip(1 hours + 1);
        for (uint256 i; i < 3; ++i) {
            _pokeAndExpectCooldown(module, token, recipients[i]);
            assertEq(module.payoutOwed(recipients[i]), 0.2 ether);
        }
        assertEq(honestA.balance + honestB.balance, 0.4 ether - 2, "the honest wallets were not touched again");

        // The hostile wallets claim to other addresses, which works whatever their own receive function does.
        for (uint256 i; i < 3; ++i) {
            address landing = makeAddr(string.concat("landing ", vm.toString(i)));
            vm.prank(recipients[i]);
            module.claimAll(landing);
            assertEq(landing.balance, 0.2 ether, "claimed in full to another address");
        }
        vm.prank(honestA);
        module.claimAll(honestA);
        vm.prank(honestB);
        module.claimAll(honestB);
        assertEq(honestA.balance, 0.2 ether);
        assertEq(honestB.balance, 0.2 ether);
        assertEq(address(module).balance, 0, "every wei was paid out");
        assertEq(_moduleOwes(module), 0);
    }

    function test_hostileWalletsDoNotStopTradesAndEveryWeiOfCreatorFeeIsAccountedFor() public {
        (, address[] memory recipients, uint16[] memory shares) = _wallets();
        address token = _launch(creator, "ROT2", _cfg(200, _lanesTo(10_000, 0, recipients, shares)));
        _pastLaunchLimits();
        MarketModule module = _module(token);
        uint256 base = _creatorFeeRecorded(token);

        uint256 worst;
        for (uint256 i; i < 12; ++i) {
            vm.prank(alice);
            uint256 start = gasleft();
            d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, type(uint256).max, address(0));
            uint256 used = start - gasleft();
            if (used > worst) worst = used;
            _next();
        }
        for (uint256 i; i < 8; ++i) {
            d.hook.poke(token);
            _next();
        }
        assertLt(worst, TRADE_GAS_CEILING, "no trade became unaffordable");
        assertGt(honestA.balance, 0, "the first honest wallet was paid in a later job");
        assertGt(honestB.balance, 0, "the second honest wallet was paid in a later job");

        // Every unit of creator fee is either already paid to a wallet or still owed to one.
        d.ledger.flushProjectFees(token);
        module.onProjectFeeReceived(address(0), 0);
        uint256 recorded = _creatorFeeRecorded(token) - base;
        assertGt(recorded, 0);
        uint256 total;
        uint256 stillOwed;
        for (uint256 i; i < 5; ++i) {
            total += recipients[i].balance + module.payoutOwed(recipients[i]);
            stillOwed += module.payoutOwed(recipients[i]);
        }
        assertEq(total, recorded, "paid plus owed is exactly the creator fee recorded");
        (, uint256 payout,,,,) = module.reserves();
        assertEq(payout, stillOwed, "the payout reserve is exactly what the wallets are still owed");
        assertEq(address(module).balance, _moduleOwes(module), "and the module holds exactly that");
    }
}
