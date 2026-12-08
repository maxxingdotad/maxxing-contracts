// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Deploy} from "../../../script/Deploy.s.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {MarketQuoter} from "../../../src/lens/MarketQuoter.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {CommunityTakeover} from "../../../src/governance/CommunityTakeover.sol";
import {QuoteToken} from "../MaxxingBase.sol";

/// @dev The random caller of the invariant tests. Every function is one action of a trader, holder, creator or voter on one of the
///      launched markets; reverts the design allows are swallowed, and anything else is counted in `unexpectedReverts`. It also
///      keeps the ghost totals the invariants compare against: creator fees charged, quote the module paid out, rewards shared with
///      holders and holder payments.
contract Handler {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    bytes32 private constant DISTRIBUTED = keccak256("RewardsDistributed(uint8,uint256,uint256)");
    bytes32 private constant HOLDERS_PAID = keccak256("HoldersPaid(address,address,address[],uint256[])");
    bytes32 private constant PAYOUT_PAID = keccak256("PayoutPaid(address,address,address,uint256)");
    bytes32 private constant JOB_FAILED = keccak256("JobFailed(address)");
    bytes32 private constant QUOTE_CLAIMED = keccak256("QuoteClaimed(address,address,address,uint256)");
    bytes32 private constant BUY = keccak256("Buy(address,address,address,bytes32,uint256,uint256,uint256,uint256,uint160)");
    bytes32 private constant SELL = keccak256("Sell(address,address,address,bytes32,uint256,uint256,uint256,uint256,uint160)");

    Deploy.Deployment internal d;
    QuoteToken internal quote18;
    QuoteToken internal quote6;
    address internal creator;

    address[] internal _tokens;
    uint8[] internal _kinds;
    uint256[] internal _caps;
    address[] internal _actors;
    address[] internal _wallets;

    /// @notice Creator fees charged by trades, from the `Buy` and `Sell` events, by market.
    mapping(address => uint256) public projectFees;
    /// @notice Quote the module sent out, by market: holder payouts and Creator Wallet payments made by jobs, and what `claimAll`
    ///         returned to claimants.
    mapping(address => uint256) public paidOut;
    /// @notice Platform fees charged by trades, from the `Buy` and `Sell` events, by quote token (zero for the native coin).
    mapping(address => uint256) public platformFees;
    /// @notice Quote the fee ledger paid out through `claimQuote` and `claimQuotes`, from `QuoteClaimed`, by quote token.
    mapping(address => uint256) public ledgerClaimed;
    /// @notice Set when a ledger or module claim paid more or less than the claimant was owed, or left something owed behind.
    bool public claimMismatch;
    /// @notice Rewards shared with holders, from `RewardsDistributed`, by market.
    mapping(address => uint256) public distributed;
    /// @notice Quote value paid to holders automatically, from `HoldersPaid`, by market.
    mapping(address => uint256) public holderPaid;
    /// @notice Quote paid out by `claimAll` to holders, by market.
    mapping(address => uint256) public claimedByHolders;
    /// @notice Supply seen after the previous action, by market.
    mapping(address => uint256) public lastSupply;

    bool public supplyRose;
    /// @notice Set when one action (one job) paid more than one Creator Wallet on a market.
    bool public walletPaidTwiceInOneJob;
    /// @dev True while `claim` runs, so its Creator Wallet payment is counted once, from the return value.
    bool private _claiming;
    /// @dev True when the action's call reverted. The test cheat code that records logs keeps the logs of a call that was rolled
    ///      back, so such an action's logs are dropped instead of tallied.
    bool private _failed;
    /// @notice Number of hook jobs that failed (a `JobFailed` event in an action that went through).
    uint256 public jobFailures;
    uint256 public unexpectedReverts;
    bytes4 public lastUnexpected;
    uint256 public lastUnexpectedAction;
    uint256 public buys;
    uint256 public sells;
    uint256 public exactOutTrades;
    uint256 public votesCast;
    uint256 public proposalsMade;
    uint256 public switches;
    uint256 public claimsMade;
    uint256 public calls;

    constructor(
        Deploy.Deployment memory deployment,
        QuoteToken q18,
        QuoteToken q6,
        address creator_,
        address[] memory actors_,
        address[] memory wallets_
    ) {
        d = deployment;
        quote18 = q18;
        quote6 = q6;
        creator = creator_;
        _actors = actors_;
        _wallets = wallets_;
        vm.recordLogs();
    }

    function addMarket(address token, uint8 kind, uint256 cap) external {
        _tokens.push(token);
        _kinds.push(kind);
        _caps.push(cap);
        lastSupply[token] = ERC20(token).totalSupply();
    }

    /// @notice Tallies the events emitted since the last action, so setup work is counted.
    function sync() external {
        _after();
    }

    function marketCount() external view returns (uint256) {
        return _tokens.length;
    }

    function tokenAt(uint256 i) external view returns (address) {
        return _tokens[i];
    }

    function kindAt(uint256 i) external view returns (uint8) {
        return _kinds[i];
    }

    function actorAt(uint256 i) external view returns (address) {
        return _actors[i];
    }

    function actorCount() external view returns (uint256) {
        return _actors.length;
    }

    function walletAt(uint256 i) external view returns (address) {
        return _wallets[i];
    }

    function walletCount() external view returns (uint256) {
        return _wallets.length;
    }

    // ---------------------------------------------------------------- trades

    function buyExactInput(uint256 m, uint256 a, uint256 amountSeed, uint256 referrerSeed) external {
        (address token, uint8 kind, uint256 cap) = _market(m);
        address who = _actor(a);
        // Half the buys are of an ordinary size (between a sixteenth and a third of the start cap), so fee jobs get to run; the rest
        // are spread over all magnitudes.
        uint256 amount = amountSeed % 2 == 0 ? cap / 16 + (amountSeed >> 1) % (cap / 3) : _scaled(amountSeed >> 1, cap * 4);
        _fund(kind, who, amount);
        address referrer = referrerSeed % 3 == 0 ? _actor(referrerSeed >> 8) : address(0);
        // Dust: the fee takes the whole input, or the pool would hand out nothing.
        MarketQuoter.Quote memory q = d.quoter.quoteBuy(token, amount);
        bool dust = q.amountOut == 0 || q.amountInUsed == q.platformFee + q.projectFee;
        vm.prank(who);
        try d.router.buyExactInput{value: kind == 0 ? amount : 0}(token, amount, 1, who, vm.getBlockTimestamp(), referrer) {
            ++buys;
        } catch (bytes memory err) {
            _checkRefusal(err, 0, dust);
        }
        _after();
    }

    function sellExactInput(uint256 m, uint256 a, uint256 amountSeed) external {
        (address token,,) = _market(m);
        address who = _actor(a);
        uint256 held = ERC20(token).balanceOf(who) - _locked(token, who);
        if (held != 0) {
            uint256 amount = amountSeed % 2 == 0 ? held / (2 + (amountSeed >> 1) % 6) + 1 : _scaled(amountSeed >> 1, held);
            if (amount > held) amount = held;
            MarketQuoter.Quote memory q = d.quoter.quoteSell(token, amount);
            // Dust: the whole pool output goes to the fee, so the seller would receive nothing.
            bool dust = q.amountOut == 0;
            vm.startPrank(who);
            ERC20(token).approve(address(d.router), amount);
            try d.router.sellExactInput(token, amount, 1, who, vm.getBlockTimestamp()) {
                ++sells;
            } catch (bytes memory err) {
                _checkRefusal(err, 1, dust);
            }
            vm.stopPrank();
        }
        _after();
    }

    function buyExactOutput(uint256 m, uint256 a, uint256 tokensSeed, uint256 slackSeed) external {
        (address token, uint8 kind,) = _market(m);
        address who = _actor(a);
        uint256 want = _scaled(tokensSeed, 0.4e27);
        MarketQuoter.Quote memory q = d.quoter.quoteBuyExactOutput(token, want);
        if (q.complete) {
            uint256 maxIn = q.amountInUsed + slackSeed % (q.amountInUsed + 1);
            _fund(kind, who, maxIn);
            vm.prank(who);
            try d.router.buyExactOutput{value: kind == 0 ? maxIn : 0}(token, want, maxIn, who, vm.getBlockTimestamp(), address(0)) {
                ++buys;
                ++exactOutTrades;
            } catch (bytes memory err) {
                _checkRefusal(err, 2, q.amountInUsed == q.platformFee + q.projectFee);
            }
        }
        _after();
    }

    function sellExactOutput(uint256 m, uint256 a, uint256 quoteSeed, uint256 slackSeed) external {
        (address token,,) = _market(m);
        address who = _actor(a);
        uint256 held = ERC20(token).balanceOf(who) - _locked(token, who);
        if (held != 0) {
            uint256 most = d.quoter.quoteSell(token, held).amountOut;
            if (most != 0) {
                uint256 want = _scaled(quoteSeed, most);
                uint256 need = d.quoter.quoteSellExactOutput(token, want).amountInUsed;
                if (need <= held && need != 0) {
                    uint256 maxIn = need + slackSeed % (held - need + 1);
                    vm.startPrank(who);
                    ERC20(token).approve(address(d.router), maxIn);
                    try d.router.sellExactOutput(token, want, maxIn, who, vm.getBlockTimestamp()) {
                        ++sells;
                        ++exactOutTrades;
                    } catch (bytes memory err) {
                        _checkRefusal(err, 3, false);
                    }
                    vm.stopPrank();
                }
            }
        }
        _after();
    }

    function transferTokens(uint256 m, uint256 from, uint256 to, uint256 amountSeed) external {
        (address token,,) = _market(m);
        address sender = _actor(from);
        address receiver = _actor(to);
        uint256 balance = ERC20(token).balanceOf(sender);
        if (balance != 0 && sender != receiver) {
            uint256 amount = _scaled(amountSeed, balance);
            uint256 free = balance - _locked(token, sender);
            vm.prank(sender);
            try ERC20(token).transfer(receiver, amount) {
                if (amount > free) _flag(bytes4(0xdead0001), 4);
            } catch (bytes memory err) {
                if (amount <= free) _flag(_selector(err), 4);
            }
        }
        _after();
    }

    // ---------------------------------------------------------------- fee work

    function poke(uint256 m) external {
        (address token,,) = _market(m);
        try d.hook.poke(token) {}
        catch {
            _failed = true;
        }
        _after();
    }

    /// @dev The market module's `claimAll`, as a holder or a Creator Wallet.
    function claimAll(uint256 m, uint256 a) external {
        (address token,,) = _market(m);
        address module = _moduleOf(token);
        if (module != address(0)) {
            bool holder = a % 4 != 0;
            address who = holder ? _actor(a >> 4) : _wallets[(a >> 4) % _wallets.length];
            // A claim can pay at most what the module holds plus the creator fees it is about to flush in.
            address q = d.marketCore.market(token).quote;
            uint256 cap = (q == address(0) ? module.balance : ERC20(q).balanceOf(module)) + d.ledger.projectOwed(token);
            _claiming = true;
            vm.prank(who);
            try MarketModule(payable(module)).claimAll(who) returns (uint256 paid) {
                ++claimsMade;
                paidOut[token] += paid;
                if (holder) claimedByHolders[token] += paid;
                if (paid > cap) claimMismatch = true;
            } catch {
                _failed = true;
            }
        }
        _after();
    }

    /// @dev One beneficiary of the fee ledger (the treasury or an actor, who may be a referrer) claims one quote with `claimQuote`.
    ///      It must pay exactly what was owed and leave nothing owed.
    function claimQuote(uint256 q, uint256 who) external {
        address quote = _quoteAt(q);
        address beneficiary = _beneficiary(who);
        uint256 owed = d.ledger.quoteOwed(quote, beneficiary);
        if (owed != 0) {
            vm.prank(beneficiary);
            try d.ledger.claimQuote(quote, beneficiary) returns (uint256 paid) {
                ++claimsMade;
                if (paid != owed || d.ledger.quoteOwed(quote, beneficiary) != 0) claimMismatch = true;
            } catch (bytes memory err) {
                _failed = true;
                _flag(_selector(err), 6);
            }
        }
        _after();
    }

    /// @dev Like `claimQuote`, over all three quotes in one call; each amount must equal what was owed in that quote.
    function claimQuotes(uint256 who) external {
        address beneficiary = _beneficiary(who);
        address[] memory quotes = new address[](3);
        (quotes[0], quotes[1], quotes[2]) = (address(0), address(quote18), address(quote6));
        uint256[] memory before = new uint256[](3);
        uint256 any;
        for (uint256 i; i < 3; ++i) {
            before[i] = d.ledger.quoteOwed(quotes[i], beneficiary);
            any += before[i];
        }
        if (any != 0) {
            vm.prank(beneficiary);
            try d.ledger.claimQuotes(quotes, beneficiary) returns (uint256[] memory amounts) {
                ++claimsMade;
                for (uint256 i; i < 3; ++i) {
                    if (amounts[i] != before[i] || d.ledger.quoteOwed(quotes[i], beneficiary) != 0) claimMismatch = true;
                }
            } catch (bytes memory err) {
                _failed = true;
                _flag(_selector(err), 7);
            }
        }
        _after();
    }

    function setRecipients(uint256 m, uint256 seed) external {
        (address token,,) = _market(m);
        address module = _moduleOf(token);
        if (module != address(0)) {
            uint256 count = 1 + seed % 3;
            address[] memory recipients = new address[](count);
            uint16[] memory shares = new uint16[](count);
            for (uint256 i; i < count; ++i) {
                recipients[i] = _wallets[((seed >> 8) + i) % _wallets.length];
                shares[i] = uint16(10_000 / count);
            }
            shares[count - 1] += uint16(10_000 - (10_000 / count) * count);
            address manager = MarketModule(payable(module)).manager();
            if (manager != address(0)) {
                vm.prank(manager);
                try MarketModule(payable(module)).setRecipients(recipients, shares) {} catch {}
            }
        }
        _after();
    }

    function giveCreatorShareToHolders(uint256 m) external {
        (address token,,) = _market(m);
        address module = _moduleOf(token);
        if (module != address(0)) {
            address manager = MarketModule(payable(module)).manager();
            if (manager != address(0)) {
                vm.prank(manager);
                try MarketModule(payable(module)).giveCreatorShareToHolders() {
                    ++switches;
                } catch {}
            }
        }
        _after();
    }

    function warp(uint256 seed) external {
        uint256 dt = seed % 4 == 0 ? 1 + seed % 6 days : 1 + seed % 3 hours;
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + 1);
        _after();
    }

    // ---------------------------------------------------------------- takeover

    function propose(uint256 m, uint256 proposerSeed, uint256 candidateSeed) external {
        (address token,,) = _market(m);
        address proposer = proposerSeed % 2 == 0 ? _richest(token) : _actor(proposerSeed >> 1);
        vm.prank(proposer);
        try d.takeover.propose(token, _actor(candidateSeed)) {
            ++proposalsMade;
        } catch {}
        _after();
    }

    function vote(uint256 m, uint256 a, uint256 idSeed, bool support, uint256 amountSeed) external {
        (address token,,) = _market(m);
        uint256 count = d.takeover.tokenProposalCount(token);
        if (count != 0) {
            uint256 id = d.takeover.tokenProposalAt(token, idSeed % count);
            address who = a % 2 == 0 ? _richest(token) : _actor(a >> 1);
            uint256 power = ERC20(token).balanceOf(who) - _locked(token, who);
            uint256 amount = _scaled(amountSeed, power * 2 + 1);
            vm.prank(who);
            try d.takeover.vote(id, support, amount) {
                ++votesCast;
                if (amount > power) _flag(bytes4(0xdead0002), 5);
            } catch {}
        }
        _after();
    }

    function acceptTakeover(uint256 m, uint256 idSeed) external {
        (address token,,) = _market(m);
        uint256 count = d.takeover.tokenProposalCount(token);
        if (count != 0) {
            uint256 id = d.takeover.tokenProposalAt(token, idSeed % count);
            (, address candidate,,,,,,,,,,) = d.takeover.proposals(id);
            vm.prank(candidate);
            try d.takeover.accept(id) {} catch {}
        }
        _after();
    }

    function executeTakeover(uint256 m, uint256 idSeed) external {
        (address token,,) = _market(m);
        uint256 count = d.takeover.tokenProposalCount(token);
        if (count != 0) {
            try d.takeover.execute(d.takeover.tokenProposalAt(token, idSeed % count)) {} catch {}
        }
        _after();
    }

    function withdrawVotes(uint256 m, uint256 a, uint256 idSeed) external {
        (address token,,) = _market(m);
        uint256 count = d.takeover.tokenProposalCount(token);
        if (count != 0) {
            vm.prank(_actor(a));
            try d.takeover.withdraw(d.takeover.tokenProposalAt(token, idSeed % count)) {} catch {}
        }
        _after();
    }

    // ---------------------------------------------------------------- helpers

    function _market(uint256 m) internal view returns (address token, uint8 kind, uint256 cap) {
        uint256 i = m % _tokens.length;
        return (_tokens[i], _kinds[i], _caps[i]);
    }

    function _actor(uint256 a) internal view returns (address) {
        return _actors[a % _actors.length];
    }

    function _quoteAt(uint256 q) internal view returns (address) {
        uint256 i = q % 3;
        return i == 0 ? address(0) : (i == 1 ? address(quote18) : address(quote6));
    }

    /// @dev The treasury or one of the actors: the accounts the fee ledger can owe.
    function _beneficiary(uint256 who) internal view returns (address) {
        return who % (_actors.length + 1) == _actors.length ? d.ledger.treasury() : _actor(who);
    }

    /// @dev The actor with the most unlocked tokens of `token`, so proposals and votes often come from a holder able to make them.
    function _richest(address token) internal view returns (address best) {
        uint256 most;
        for (uint256 i; i < _actors.length; ++i) {
            uint256 free = ERC20(token).balanceOf(_actors[i]) - _locked(token, _actors[i]);
            if (free >= most) (best, most) = (_actors[i], free);
        }
    }

    function _moduleOf(address token) internal view returns (address) {
        return d.marketCore.market(token).module;
    }

    function _locked(address token, address who) internal view returns (uint256) {
        if (RewardBase(token).takeover() == address(0)) return 0;
        return RewardBase(token).lockedOf(who);
    }

    function _fund(uint8 kind, address who, uint256 amount) internal {
        if (kind == 0) {
            vm.deal(who, who.balance + amount);
        } else {
            QuoteToken token = kind == 1 ? quote18 : quote6;
            token.mint(who, amount);
            vm.prank(who);
            token.approve(address(d.router), type(uint256).max);
        }
    }

    /// @dev Refusals of an ordinary trade the design allows: the output is below the minimum, or the pool cannot fill the trade in
    ///      full. A dust trade (the quote shows the pool would take or give nothing) is refused as `BadAccounting`. Anything else is
    ///      recorded.
    function _checkRefusal(bytes memory err, uint256 action, bool dust) internal {
        _failed = true;
        bytes4 sel = _selector(err);
        bool allowed = sel == MaxxingRouter.MinimumOutput.selector || sel == MaxxingRouter.PartialFill.selector
            || (dust && sel == MaxxingRouter.BadAccounting.selector);
        if (!allowed) _flag(sel, action);
    }

    function _flag(bytes4 sel, uint256 action) internal {
        ++unexpectedReverts;
        lastUnexpected = sel;
        lastUnexpectedAction = action;
    }

    function _selector(bytes memory err) internal pure returns (bytes4 sel) {
        if (err.length >= 4) {
            assembly ("memory-safe") {
                sel := mload(add(err, 0x20))
            }
        }
    }

    /// @dev Value between 1 and `maxValue` spread over all magnitudes.
    function _scaled(uint256 raw, uint256 maxValue) internal pure returns (uint256 value) {
        if (maxValue <= 1) return 1;
        uint256 bits;
        for (uint256 m = maxValue; m != 0; m >>= 1) {
            ++bits;
        }
        value = (raw >> 16) % (uint256(1) << (1 + (raw % bits)));
        if (value == 0) value = 1;
        if (value > maxValue) value = maxValue;
    }

    /// @dev Called at the end of every action: tallies the events the invariants compare against and checks the supply.
    function _after() internal {
        // Three actions in four land in a later second than the one before; the rest share a second with it, which is when the
        // module's one-buy-per-second limit and the price guard apply.
        if (uint256(keccak256(abi.encode(++calls))) % 4 != 0) {
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.roll(vm.getBlockNumber() + 1);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (_failed) {
            _failed = false;
            _claiming = false;
            logs = new Vm.Log[](0);
        }
        uint256[] memory walletPays = new uint256[](_tokens.length);
        for (uint256 i; i < logs.length; ++i) {
            bytes32 topic = logs[i].topics[0];
            if (logs[i].emitter == address(d.hook) && topic == JOB_FAILED) {
                ++jobFailures;
            } else if (logs[i].emitter == address(d.hook) && (topic == BUY || topic == SELL)) {
                (,,, uint256 platform, uint256 project,) =
                    abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
                address feeToken = address(uint160(uint256(logs[i].topics[1])));
                projectFees[feeToken] += project;
                platformFees[d.marketCore.market(feeToken).quote] += platform;
            } else if (logs[i].emitter == address(d.ledger) && topic == QUOTE_CLAIMED) {
                ledgerClaimed[address(uint160(uint256(logs[i].topics[1])))] += abi.decode(logs[i].data, (uint256));
            } else if (topic == DISTRIBUTED) {
                (uint256 amount,) = abi.decode(logs[i].data, (uint256, uint256));
                distributed[logs[i].emitter] += amount;
            } else if (logs[i].emitter == address(d.marketCore) && topic == HOLDERS_PAID) {
                (, uint256[] memory values) = abi.decode(logs[i].data, (address[], uint256[]));
                address market = address(uint160(uint256(logs[i].topics[1])));
                for (uint256 v; v < values.length; ++v) {
                    holderPaid[market] += values[v];
                    paidOut[market] += values[v];
                }
            } else if (logs[i].emitter == address(d.marketCore) && topic == PAYOUT_PAID && !_claiming) {
                address market = address(uint160(uint256(logs[i].topics[1])));
                paidOut[market] += abi.decode(logs[i].data, (uint256));
                for (uint256 t; t < _tokens.length; ++t) {
                    if (_tokens[t] == market && ++walletPays[t] > 1) walletPaidTwiceInOneJob = true;
                }
            }
        }
        _claiming = false;
        for (uint256 i; i < _tokens.length; ++i) {
            uint256 supply = ERC20(_tokens[i]).totalSupply();
            if (supply > lastSupply[_tokens[i]]) supplyRose = true;
            lastSupply[_tokens[i]] = supply;
        }
    }
}
