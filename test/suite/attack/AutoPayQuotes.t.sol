// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev A quote token that misbehaves only when one chosen account (the market's module) sends it, so the market can be created
///      and traded honestly first. Used as a hostile market quote: open quotes are on, so anyone can open a market on it.
contract SwitchQuote is ERC20 {
    enum Mode {
        Honest,
        Reverts,
        BurnsGas,
        Reenters,
        TakesExtraFromSender
    }

    Mode public mode;
    address public payer;
    address public target;
    bytes public data;
    uint256 public extra;
    address public sink = address(0xBAD);
    /// @dev Transfers made by `payer` while a mode other than `Honest` was set, and what the reentrant call answered last.
    uint256 public hostileTransfers;
    uint256 public extraTaken;
    bool public lastCallOk;
    bytes public lastReturn;

    constructor() ERC20("Switch", "SWQ") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setPayer(address payer_) external {
        payer = payer_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function setCall(address target_, bytes calldata data_) external {
        (target, data) = (target_, data_);
    }

    function setExtra(uint256 extra_) external {
        extra = extra_;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (msg.sender == payer && mode != Mode.Honest) {
            ++hostileTransfers;
            if (mode == Mode.Reverts) revert("no payouts");
            if (mode == Mode.BurnsGas) {
                while (true) {}
            }
            if (mode == Mode.Reenters) {
                (lastCallOk, lastReturn) = target.call(data);
            }
            if (mode == Mode.TakesExtraFromSender) {
                // Takes more from the sender than the payment, on top of it.
                _transfer(msg.sender, sink, extra);
                extraTaken += extra;
            }
        }
        return super.transfer(to, value);
    }
}

/// @dev Hostile quote tokens on the module's automatic payouts. The payout is the simple version: one gas-capped `transfer`
///      plus a check that the pool manager's open-debt count is unchanged. A payment that reverts, burns its gas or leaves a debt
///      fails on its own and stays claimable; a token that charges the module more than the payment is not detected (see
///      `test_documented_...`). Damage stays inside the market whose quote the attacker chose.
contract AutoPayQuotesTest is AttackBase {
    uint256 internal constant CAP = 5_000 ether;
    uint256 internal constant TRADE_GAS_CEILING = 800_000;

    SwitchQuote internal sq;
    address internal token;
    MarketModule internal module;
    address internal control;
    address internal holderA = makeAddr("holder A");
    address internal holderB = makeAddr("holder B");

    function setUp() public override {
        super.setUp();
        control = _launchLanes("CTL", 5_000, 5_000);
        sq = new SwitchQuote();
        sq.mint(alice, 1e30);
        sq.mint(attacker, 1e30);
        token = _launch(attacker, "SWQ", _cfgFor(address(sq), CAP, 200, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
        module = _module(token);
        sq.setPayer(address(module));
        vm.prank(alice);
        sq.approve(address(d.router), type(uint256).max);
    }

    /// @dev Buys of a tenth of the start cap, so fees pass the $5 payout minimum, then pokes until the jobs have run. Returns the
    ///      most gas a single buy used.
    function _earn() internal returns (uint256 worst) {
        for (uint256 i; i < 16; ++i) {
            vm.prank(alice);
            uint256 start = gasleft();
            (uint256 spent, uint256 got) =
                d.router.buyExactInput(token, 500 ether, 1, i % 2 == 0 ? holderA : holderB, type(uint256).max, address(0));
            uint256 used = start - gasleft();
            if (used > worst) worst = used;
            assertEq(spent, 500 ether, "the trade took exactly its input");
            assertGt(got, 0, "the trade succeeded");
            _next();
            if (i % 3 == 2) d.hook.poke(token);
        }
        for (uint256 i; i < 8; ++i) {
            d.hook.poke(token);
            _next();
        }
    }

    /// @dev The control market, on its own honest quote, trades and works as before.
    function _assertControlWorks() internal {
        uint256 out = _buy(control, carol, 0.5 ether);
        _next();
        assertGt(_sell(control, carol, out / 2), 0, "control sells");
        _trade(control, 4, 0.5 ether);
        d.hook.poke(control);
        _assertModuleCovers(control);
    }

    /// @dev Everything the module owes is paid by hand, to the wei, once the token behaves.
    function _claimEverything() internal {
        sq.setMode(SwitchQuote.Mode.Honest);
        uint256 owed = module.payoutOwed(creatorWallet);
        vm.prank(creatorWallet);
        if (owed != 0) assertEq(module.claimAll(creatorWallet), owed, "the wallet is paid what it was owed");
        assertEq(sq.balanceOf(creatorWallet), owed);
    }

    // ---------------------------------------------------------------- a payment that reverts

    function test_aQuoteThatRevertsWhenTheModulePaysFailsThePayoutOnlyAndStaysClaimable() public {
        sq.setMode(SwitchQuote.Mode.Reverts);
        uint256 worst = _earn();
        assertLt(worst, TRADE_GAS_CEILING, "no trade became unaffordable");
        // The failed transfer undoes its own counter; the wallet's cooldown shows the module tried.
        assertGt(module.payoutOwed(creatorWallet), module.minPayout(), "a payout above the minimum was due");
        assertEq(sq.balanceOf(creatorWallet), 0, "nothing was paid");
        assertGt(module.payoutRetryAfter(creatorWallet), 0, "the failure paused automatic payments to that wallet");
        assertEq(sq.balanceOf(holderA) + sq.balanceOf(holderB), 0, "holders were not paid automatically either");
        _assertModuleCovers(token);
        _claimEverything();
        _assertModuleCovers(token);
        _assertControlWorks();
    }

    // ---------------------------------------------------------------- a payment that burns its gas

    function test_aQuoteThatBurnsGasWhenTheModulePaysCannotMakeATradeUnaffordable() public {
        sq.setMode(SwitchQuote.Mode.BurnsGas);
        uint256 worst = _earn();
        assertLt(worst, TRADE_GAS_CEILING, "the gas cap held: no trade became unaffordable");
        assertEq(sq.balanceOf(creatorWallet), 0, "nothing was paid");
        assertGt(module.payoutOwed(creatorWallet), module.minPayout());
        assertGt(module.payoutRetryAfter(creatorWallet), 0, "the module tried and the failed payment paused the wallet");
        _assertModuleCovers(token);
        _claimEverything();
        _assertControlWorks();
    }

    // ---------------------------------------------------------------- a payment that calls back

    function _callbackIsRefused(address target_, bytes memory payload, string memory what) internal {
        sq.setCall(target_, payload);
        sq.setMode(SwitchQuote.Mode.Reenters);
        uint256 before = sq.hostileTransfers();
        _earn();
        assertGt(sq.hostileTransfers(), before, string.concat(what, ": the module paid, so the callback ran"));
        assertFalse(sq.lastCallOk(), string.concat(what, ": the callback was refused"));
        sq.setMode(SwitchQuote.Mode.Honest);
        _assertModuleCovers(token);
    }

    function test_aQuoteThatCallsBackDuringAPaymentReachesNothingAndStillPays() public {
        // Into the module's claim: the module is mid-payment, so its guard is held.
        _callbackIsRefused(address(module), abi.encodeCall(MarketModule.claimAll, (address(sq))), "claimAll");
        assertEq(bytes4(sq.lastReturn()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        // Into the module's own work: only the hook may call it.
        _callbackIsRefused(address(module), abi.encodeCall(MarketModule.work, ()), "work");
        assertEq(bytes4(sq.lastReturn()), MarketModule.NotHook.selector);
        // Into the module's payment function: only the module itself may call it.
        _callbackIsRefused(address(module), abi.encodeCall(MarketModule.autoPay, (address(sq), address(sq), 1)), "autoPay");
        assertEq(bytes4(sq.lastReturn()), MarketModule.Unauthorized.selector);
        // Into a poke or a trade: the pool manager is unlocked during a job, so no second unlock can open.
        _callbackIsRefused(address(d.hook), abi.encodeCall(MaxxingHook.poke, (token)), "poke");
        _callbackIsRefused(
            address(d.router),
            abi.encodeCall(MaxxingRouter.buyExactInput, (token, 1, 1, address(sq), type(uint256).max, address(0))),
            "buy"
        );
        // The payments themselves went through: the callback changed nothing about them.
        assertGt(sq.balanceOf(creatorWallet) + sq.balanceOf(holderA) + sq.balanceOf(holderB), 0, "automatic payouts still arrive");
        _assertControlWorks();
    }

    // ---------------------------------------------------------------- a payment that takes more than it should (documented)

    /// @dev The module's payout is intentionally the simple version: it checks the pool manager's open debts, not the module's
    ///      own balance. A quote token that takes more from the module than the amount paid therefore drains the module of its own
    ///      market. Only the attacker's market is affected, which is why open quotes are acceptable: an honest quote (the native
    ///      coin, a listed stable) cannot do this, and a user who trades a market with a quote they do not trust has chosen it.
    function test_documented_aQuoteThatTakesExtraFromTheModuleUnderfundsItsOwnMarketOnly() public {
        sq.setExtra(1 ether);
        sq.setMode(SwitchQuote.Mode.TakesExtraFromSender);
        _earn();
        assertGt(sq.extraTaken(), 0, "the token took extra on the module's payments");
        assertLt(_moduleBalance(module), _moduleOwes(module), "this market's module now owes more than it holds");
        assertEq(sq.balanceOf(sq.sink()), sq.extraTaken(), "what was taken went to the token's chosen account");
        // Nothing outside the market is touched: the control market and the ledger are intact.
        _assertControlWorks();
        assertGe(manager.balanceOf(address(d.hook), 0), d.ledger.nativeOwed(treasury), "the native-coin claims of the hook are intact");
        // Honest payments of the module itself still work for what it holds.
        sq.setMode(SwitchQuote.Mode.Honest);
        uint256 owed = module.payoutOwed(creatorWallet);
        assertGt(owed, 0);
    }

    function test_theHolderStreamIsEquallyUnableToTakeMoreThanItsReserve() public {
        sq.setMode(SwitchQuote.Mode.Reverts);
        _earn();
        // With every automatic holder payment failing, holders claim by hand and receive exactly what the token's rewards recorded.
        sq.setMode(SwitchQuote.Mode.Honest);
        uint256 owedA = RewardBase(token).withdrawable(0, holderA);
        assertGt(owedA, 0, "holder A earned rewards that no automatic payment delivered");
        vm.prank(holderA);
        uint256 paid = module.claimAll(holderA);
        // The claim first settles fees still waiting, so it pays at least what the view showed, and exactly what it reports.
        assertGe(paid, owedA);
        assertEq(sq.balanceOf(holderA), paid);
        _assertModuleCovers(token);
    }
}
