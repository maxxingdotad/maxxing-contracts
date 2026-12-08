// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {UniswapV4Adapter} from "../../../src/market/UniswapV4Adapter.sol";
import {FuzzBase} from "./FuzzBase.sol";
import {Handler} from "./Handler.sol";

/// @dev Invariants of the whole protocol under random buys, sells, exact-output trades, transfers, pokes, claims, time jumps,
///      recipient changes, the switch to holders, proposals and votes, over five markets of different kinds:
///      0 native 2% with payout and rewards split evenly, 1 native 3% Creator Wallets only, 2 18-decimal quote 1% with 30% payout
///      and 70% rewards, 3 6-decimal quote with no creator fee, 4 native 2% rewards only.
contract InvariantsTest is FuzzBase {
    Handler internal handler;
    address internal dave = makeAddr("dave");
    address internal eve = makeAddr("eve");
    address[] internal wallets;
    address[] internal tokens;
    uint256[] internal startLiquidity;
    /// @dev What the adapter holds of each market's token right after launch: the rounding left over when the launch position was
    ///      sized.
    uint256[] internal adapterDust;

    function setUp() public override {
        super.setUp();
        address[] memory actors = new address[](5);
        (actors[0], actors[1], actors[2], actors[3], actors[4]) = (alice, bob, carol, dave, eve);
        wallets.push(makeAddr("wallet one"));
        wallets.push(makeAddr("wallet two"));
        wallets.push(creatorWallet);
        handler = new Handler(d, quote18, quote6, creator, actors, wallets);

        (address[] memory one, uint16[] memory share) = _oneRecipient(creatorWallet);
        (address[] memory none, uint16[] memory noShare) = (new address[](0), new uint16[](0));
        tokens.push(_launch(creator, "M0", _cfgFor(address(0), START_CAP, 200, _laneConfig(5_000, 5_000, one, share))));
        tokens.push(_launch(creator, "M1", _cfgFor(address(0), START_CAP, 300, _laneConfig(10_000, 0, one, share))));
        tokens.push(_launch(creator, "M2", _cfgFor(address(quote18), 5_000 ether, 100, _laneConfig(3_000, 7_000, one, share))));
        tokens.push(_launch(creator, "M3", _cfgFor(address(quote6), 5_000e6, 0, "")));
        tokens.push(_launch(creator, "M4", _cfgFor(address(0), START_CAP, 200, _laneConfig(0, 10_000, none, noShare))));
        _pastLaunchLimits();

        uint8[5] memory kinds = [NATIVE, NATIVE, Q18, Q6, NATIVE];
        uint256[5] memory caps = [START_CAP, START_CAP, 5_000 ether, 5_000e6, START_CAP];
        for (uint256 i; i < 5; ++i) {
            handler.addMarket(tokens[i], kinds[i], caps[i]);
            startLiquidity.push(d.adapter.marketLiquidity(tokens[i]).launch.liquidity);
            adapterDust.push(ERC20(tokens[i]).balanceOf(address(d.adapter)));
            // An electorate on every market with a manager: alice holds a large part, bob and carol smaller ones.
            if (i <= 2) {
                uint256[3] memory spend = [caps[i] * 3 / 4, caps[i] / 10, caps[i] / 10];
                for (uint256 k; k < 3; ++k) {
                    address who = k == 0 ? alice : (k == 1 ? bob : carol);
                    _fund(kinds[i], who, spend[k]);
                    (bool ok,,,) = _tryBuyIn(tokens[i], who, spend[k], 1);
                    assertTrue(ok, "electorate buy");
                    _next();
                }
            }
        }
        _skip(3 days + 1);
        // Tally the events of the setup above, so the handler's totals start from the real state.
        handler.sync();

        bytes4[] memory selectors = new bytes4[](16);
        selectors[14] = Handler.claimQuote.selector;
        selectors[15] = Handler.claimQuotes.selector;
        selectors[0] = Handler.buyExactInput.selector;
        selectors[1] = Handler.sellExactInput.selector;
        selectors[2] = Handler.buyExactOutput.selector;
        selectors[3] = Handler.sellExactOutput.selector;
        selectors[4] = Handler.transferTokens.selector;
        selectors[5] = Handler.poke.selector;
        selectors[6] = Handler.claimAll.selector;
        selectors[7] = Handler.setRecipients.selector;
        selectors[8] = Handler.giveCreatorShareToHolders.selector;
        selectors[9] = Handler.warp.selector;
        selectors[10] = Handler.propose.selector;
        selectors[11] = Handler.vote.selector;
        selectors[12] = Handler.executeTakeover.selector;
        selectors[13] = Handler.withdrawVotes.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        // Accepting a takeover is left to the candidate; add it as its own entry so proposals can pass.
        bytes4[] memory extra = new bytes4[](1);
        extra[0] = Handler.acceptTakeover.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: extra}));
    }

    function _quoteOfMarket(uint256 i) internal view returns (address) {
        return d.marketCore.market(tokens[i]).quote;
    }

    function _distinctQuotes() internal view returns (address[3] memory) {
        return [address(0), address(quote18), address(quote6)];
    }

    // ---------------------------------------------------------------- token supply

    /// @dev Total supply never changes, and the whole supply is where the design puts it: in the pool manager (the launch position)
    ///      or in the wallets of the actors, plus the fixed rounding leftover in the adapter, with nothing held by the module, hook,
    ///      ledger, router, takeover contract or the token itself.
    function invariant_wholeSupplyIsTheLaunchPositionOrHeldByWallets() public view {
        assertFalse(handler.supplyRose(), "a total supply rose");
        for (uint256 i; i < tokens.length; ++i) {
            ERC20 token = ERC20(tokens[i]);
            assertEq(token.totalSupply(), TOTAL_SUPPLY, "supply is not the launch supply");
            address module = d.marketCore.market(tokens[i]).module;
            assertEq(token.balanceOf(module), 0, "the module holds market tokens");
            assertEq(token.balanceOf(address(d.hook)), 0, "the hook holds market tokens");
            assertEq(token.balanceOf(address(d.ledger)), 0, "the ledger holds market tokens");
            assertEq(token.balanceOf(address(d.router)), 0, "the router holds market tokens");
            assertEq(token.balanceOf(address(d.takeover)), 0, "the takeover contract holds market tokens");
            assertEq(token.balanceOf(address(token)), 0, "the token holds itself");
            // The launch position is the most liquidity the whole supply buys; the tiny amount that liquidity rounding leaves
            // out stays in the adapter, and never change.
            assertEq(token.balanceOf(address(d.adapter)), adapterDust[i], "the adapter's leftover from the launch changed");
            assertLt(adapterDust[i], 1e12, "the launch left more than a millionth of a token outside the position");
            uint256 held = token.balanceOf(address(manager)) + adapterDust[i];
            for (uint256 a; a < handler.actorCount(); ++a) {
                held += token.balanceOf(handler.actorAt(a));
            }
            held += token.balanceOf(creator) + token.balanceOf(treasury);
            for (uint256 w; w < wallets.length; ++w) {
                held += token.balanceOf(wallets[w]);
            }
            assertEq(
                held, TOTAL_SUPPLY, string.concat("the supply is not all in the launch position and the wallets, market ", vm.toString(i))
            );
        }
    }

    // ---------------------------------------------------------------- fee conservation

    /// @dev Every unit of creator fee a trade charged is in exactly one place: still pending in the fee ledger, held by the module
    ///      (waiting, owed to Creator Wallets, shared with holders, or a failed payout owed to a holder), or already paid out by the
    ///      module to a Creator Wallet or a holder. Exact, to the unit, on every market.
    function invariant_everyUnitOfCreatorFeeIsInExactlyOnePlace() public view {
        for (uint256 i; i < tokens.length; ++i) {
            address module = d.marketCore.market(tokens[i]).module;
            uint256 held = module == address(0) ? 0 : _quoteBalance(_quoteOfMarket(i), module);
            assertEq(
                handler.projectFees(tokens[i]),
                d.ledger.projectOwed(tokens[i]) + held + handler.paidOut(tokens[i]),
                "creator fees charged differ from pending + held + paid out"
            );
        }
    }

    /// @dev Every quote unit of every fee a trade charged (platform and creator) is in exactly one place, per quote token: owed in
    ///      the fee ledger to the treasury, a referrer or anyone else (the accounts of the test), pending creator fees in the ledger,
    ///      held by a market module, paid out by a module, or paid out by a ledger claim. Exact, to the unit.
    function invariant_everyQuoteUnitOfFeesIsAccountedForExactly() public view {
        address[3] memory quotes = _distinctQuotes();
        for (uint256 q; q < 3; ++q) {
            uint256 charged = handler.platformFees(quotes[q]);
            uint256 accounted = handler.ledgerClaimed(quotes[q]);
            for (uint256 i; i < tokens.length; ++i) {
                if (_quoteOfMarket(i) != quotes[q]) continue;
                address module = d.marketCore.market(tokens[i]).module;
                charged += handler.projectFees(tokens[i]);
                accounted += d.ledger.projectOwed(tokens[i]) + handler.paidOut(tokens[i]);
                if (module != address(0)) accounted += _quoteBalance(quotes[q], module);
            }
            accounted += d.ledger.quoteOwed(quotes[q], treasury) + d.ledger.quoteOwed(quotes[q], creator);
            for (uint256 w; w < wallets.length; ++w) {
                accounted += d.ledger.quoteOwed(quotes[q], wallets[w]);
            }
            for (uint256 a; a < handler.actorCount(); ++a) {
                accounted += d.ledger.quoteOwed(quotes[q], handler.actorAt(a));
            }
            assertEq(charged, accounted, "fees charged differ from owed + pending + module reserves + paid out");
        }
    }

    /// @dev A ledger claim (`claimQuote`, `claimQuotes`) pays exactly what was owed and leaves nothing owed; a module `claimAll` never
    ///      pays more than the module holds plus the fees it flushes in.
    function invariant_claimsNeverPayMoreThanOwed() public view {
        assertFalse(handler.claimMismatch(), "a claim paid more or less than was owed");
    }

    /// @dev The one-wallet-per-job rule: no job ever paid two Creator Wallets, so the wallet cursor never pays one twice in a job.
    function invariant_oneCreatorWalletIsPaidPerJob() public view {
        assertFalse(handler.walletPaidTwiceInOneJob(), "a job paid more than one Creator Wallet");
    }

    /// @dev No automatic job failed (reverted or ran out of gas) under ordinary trading and pokes with test-account recipients.
    function invariant_noAutomaticJobFails() public view {
        assertEq(handler.jobFailures(), 0, "an automatic job failed");
    }

    /// @dev The hook's claims in each quote cover every project fee not yet sent to a module and everything the ledger owes the
    ///      treasury, the creator, the Creator Wallets and the traders who referred or were referred.
    function invariant_hookClaimsCoverTheLedger() public view {
        address[3] memory quotes = _distinctQuotes();
        for (uint256 q; q < 3; ++q) {
            uint256 owed;
            for (uint256 i; i < tokens.length; ++i) {
                if (_quoteOfMarket(i) == quotes[q]) owed += d.ledger.projectOwed(tokens[i]);
            }
            owed += d.ledger.quoteOwed(quotes[q], treasury) + d.ledger.quoteOwed(quotes[q], creator);
            for (uint256 w; w < wallets.length; ++w) {
                owed += d.ledger.quoteOwed(quotes[q], wallets[w]);
            }
            for (uint256 a; a < handler.actorCount(); ++a) {
                owed += d.ledger.quoteOwed(quotes[q], handler.actorAt(a));
            }
            assertGe(manager.balanceOf(address(d.hook), uint256(uint160(quotes[q]))), owed, "the hook's claims do not cover the ledger");
        }
    }

    /// @dev Each module holds at least the sum of its reserves in the quote, and the adapter holds no quote at all (it has no idle
    ///      balances any more).
    function invariant_modulesHoldWhatTheyOwe() public view {
        for (uint256 i; i < tokens.length; ++i) {
            address market = d.marketCore.market(tokens[i]).module;
            address quote = _quoteOfMarket(i);
            assertEq(
                quote == address(0) ? address(d.adapter).balance : ERC20(quote).balanceOf(address(d.adapter)), 0, "adapter holds quote"
            );
            if (market == address(0)) continue;
            MarketModule.Reserves memory r = _reserves(MarketModule(payable(market)));
            uint256 owed = r.holder + r.payout + r.rewardWaiting + r.escrowWaiting + r.creatorOwed;
            assertGe(_quoteBalance(quote, market), owed, "module balance below its reserves");
        }
    }

    /// @dev The payout reserve is exactly what the handler's wallets are owed (they are the only accounts ever made Creator Wallets, so
    ///      this holds across payments that leave one unit owed, replaced wallets, claims and the switch to holders), and a module that
    ///      reports no ready work holds exactly the sum of its reserves, not a unit more or less.
    function invariant_payoutReserveEqualsWalletBalancesAndIdleModulesHoldExactlyTheirReserves() public view {
        for (uint256 i; i < tokens.length; ++i) {
            address market = d.marketCore.market(tokens[i]).module;
            if (market == address(0)) continue;
            MarketModule module = MarketModule(payable(market));
            MarketModule.Reserves memory r = _reserves(module);
            uint256 owedWallets;
            for (uint256 w; w < wallets.length; ++w) {
                owedWallets += module.payoutOwed(wallets[w]);
            }
            assertEq(owedWallets, r.payout, "the payout reserve differs from what the wallets are owed");
            if (!module.hasReadyWork()) {
                uint256 reserved = r.holder + r.payout + r.rewardWaiting + r.escrowWaiting + r.creatorOwed;
                assertEq(_quoteBalance(_quoteOfMarket(i), market), reserved, "an idle module holds more or less than its reserves");
            }
        }
    }

    /// @dev The adapter's launch position keeps all of its liquidity, in its own record and in the pool.
    function invariant_launchPositionIsNeverReduced() public view {
        for (uint256 i; i < tokens.length; ++i) {
            UniswapV4Adapter.MarketLiquidity memory record = d.adapter.marketLiquidity(tokens[i]);
            PoolId id = PoolId.wrap(record.marketId);
            uint128 launchNow = StateLibrary.getPositionLiquidity(
                manager,
                id,
                Position.calculatePositionKey(
                    address(d.adapter), record.launch.lower, record.launch.upper, d.adapter.positionSalt(tokens[i])
                )
            );
            assertEq(record.launch.liquidity, startLiquidity[i], "the adapter's record of the launch position changed");
            assertEq(launchNow, startLiquidity[i], "the launch position in the pool changed");
        }
    }

    // ---------------------------------------------------------------- rewards

    /// @dev Across every wallet that holds tokens, the reward earned on the first stream is at most what the module shared out, and
    ///      together with what was paid to holders so far it does not exceed it either.
    function invariant_holderRewardsNeverExceedWhatWasSharedIn() public view {
        for (uint256 i; i < tokens.length; ++i) {
            RewardBase token = RewardBase(tokens[i]);
            if (!token.rewardsOn()) continue;
            uint256 earned;
            for (uint256 a; a < handler.actorCount(); ++a) {
                earned += token.accumulated(0, handler.actorAt(a));
            }
            earned += token.accumulated(0, creator) + token.accumulated(0, treasury);
            assertLe(earned, handler.distributed(tokens[i]), "holders earned more than was shared");
            assertLe(
                handler.claimedByHolders(tokens[i]) + handler.holderPaid(tokens[i]),
                handler.distributed(tokens[i]),
                "holders were paid more than was shared"
            );
        }
    }

    // ---------------------------------------------------------------- votes

    /// @dev A holder's locked tokens never exceed the balance, and the tokens held back are exactly the votes still counted on the
    ///      proposals of the market that nobody withdrew.
    function invariant_lockedVotesNeverExceedBalancesAndMatchTheVotes() public view {
        for (uint256 i; i < tokens.length; ++i) {
            RewardBase token = RewardBase(tokens[i]);
            if (token.takeover() == address(0)) continue;
            uint256 locked;
            uint256 voted;
            uint256 count = d.takeover.tokenProposalCount(tokens[i]);
            for (uint256 a; a < handler.actorCount(); ++a) {
                address who = handler.actorAt(a);
                assertLe(token.lockedOf(who), token.balanceOf(who), "locked more than the balance");
                locked += token.lockedOf(who);
                for (uint256 p; p < count; ++p) {
                    uint256 id = d.takeover.tokenProposalAt(tokens[i], p);
                    voted += d.takeover.yesLocked(id, who) + d.takeover.noLocked(id, who);
                }
            }
            assertEq(locked, voted, "tokens held back differ from the votes still locked");
        }
    }

    // ---------------------------------------------------------------- ordinary trading

    /// @dev No sequence of calls made an ordinary buy, sell or transfer revert for a reason other than slippage, a limit or the pool's
    ///      liquidity (see `Handler._checkRefusal`).
    function invariant_ordinaryTradesOnlyRevertForAllowedReasons() public view {
        assertEq(
            handler.unexpectedReverts(),
            0,
            string.concat(
                "an ordinary trade reverted for another reason: selector ",
                vm.toString(bytes32(handler.lastUnexpected())),
                " in action ",
                vm.toString(handler.lastUnexpectedAction())
            )
        );
    }

    /// @dev After each random run, a plain buy and sell on every market still work.
    function afterInvariant() public {
        for (uint256 i; i < tokens.length; ++i) {
            uint8 kind = handler.kindAt(i);
            uint256 amount = d.marketCore.market(tokens[i]).startCap / 50;
            _next();
            _fund(kind, alice, amount);
            (bool ok, bytes4 sel,, uint256 got) = _tryBuyIn(tokens[i], alice, amount, 1);
            assertTrue(ok, string.concat("an ordinary buy was refused ", vm.toString(uint256(uint32(sel)))));
            _next();
            (ok, sel,,) = _trySellIn(tokens[i], alice, got / 2, 1);
            assertTrue(ok, string.concat("an ordinary sell was refused ", vm.toString(uint256(uint32(sel)))));
        }
    }
}
