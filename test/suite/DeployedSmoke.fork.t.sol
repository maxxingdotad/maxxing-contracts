// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LaunchFactory} from "../../src/core/LaunchFactory.sol";
import {MarketCore} from "../../src/core/MarketCore.sol";
import {FeeLedger} from "../../src/fees/FeeLedger.sol";
import {ReferralRegistry} from "../../src/fees/ReferralRegistry.sol";
import {CommunityTakeover} from "../../src/governance/CommunityTakeover.sol";
import {TypeIds} from "../../src/libraries/TypeIds.sol";
import {MaxxingRouter} from "../../src/market/MaxxingRouter.sol";
import {MarketModule} from "../../src/modules/MarketModule.sol";

/// @notice The smoke test of a deployment that already exists: it deploys nothing and uses only the addresses a deploy wrote to
///         `deployments/<chain id>.env`, so it proves the deployed code and its wiring, not a fresh fixture. One market goes through
///         its whole life: launch with the creator's first buy, buys and a sell, a referral bound by a trade and paid on three
///         levels on buys and sells, the treasury's share, claims by the Creator Wallet and a holder, and a community takeover that
///         replaces the manager, who then changes the Creator Wallets.
/// @dev Skipped unless `SMOKE_DEPLOYED=true`. Run against a fork of the deployed chain, never with a broadcast:
///      `SMOKE_DEPLOYED=true MAXXING_ROUTER=… MARKET_CORE=… FEE_LEDGER=… REFERRALS=… TAKEOVER=… forge test --fork-url <rpc>
///      --match-path test/suite/DeployedSmoke.fork.t.sol`. `script/fork-rehearsal.sh` runs it as its last step. The market is
///      quoted in the chain's gas coin with a stated start cap (`START_CAP`, default 1.689 of the coin, as `Rehearse.s.sol`).
contract DeployedSmokeForkTest is Test {
    MaxxingRouter private router;
    MarketCore private core;
    FeeLedger private ledger;
    ReferralRegistry private referrals;
    CommunityTakeover private takeover;

    address private creator = makeAddr("smoke-creator");
    address private trader = makeAddr("smoke-trader");
    address private level1 = makeAddr("smoke-referrer-1");
    address private level2 = makeAddr("smoke-referrer-2");
    address private level3 = makeAddr("smoke-referrer-3");
    address private newWallet = makeAddr("smoke-new-creator-wallet");

    uint256 private startCap;
    uint256 private clock;

    function test_deployedMarketLifeFromLaunchToTakeover() public {
        if (!vm.envOr("SMOKE_DEPLOYED", false)) {
            vm.skip(true);
            return;
        }
        router = MaxxingRouter(payable(vm.envAddress("MAXXING_ROUTER")));
        core = MarketCore(vm.envAddress("MARKET_CORE"));
        ledger = FeeLedger(vm.envAddress("FEE_LEDGER"));
        referrals = ReferralRegistry(vm.envAddress("REFERRALS"));
        takeover = CommunityTakeover(vm.envAddress("TAKEOVER"));
        startCap = vm.envOr("START_CAP", uint256(1.689 ether));
        clock = vm.getBlockTimestamp();
        vm.deal(creator, startCap * 10);
        vm.deal(trader, startCap * 100);

        // ---- Launch, with the creator's first buy. Creator fee 2%: half to one Creator Wallet, half to holders.
        address token = _launch();
        Types_Market memory m = _market(token);
        assertEq(m.creator, creator, "creator recorded");
        assertTrue(m.module != address(0), "the market has a fee module");
        MarketModule module = MarketModule(payable(m.module));
        assertEq(module.manager(), creator, "the creator manages the Creator Wallets");
        assertGt(IERC20(token).balanceOf(creator), 0, "first buy reached the creator");

        // The launch second takes only the creator's buy.
        _pass(12);

        // ---- Referral chain: level 1 was referred by level 2, level 2 by level 3. The trader's first buy names level 1.
        vm.prank(level1);
        referrals.bind(level2);
        vm.prank(level2);
        referrals.bind(level3);

        uint256 treasuryBefore = ledger.quoteOwed(address(0), ledger.treasury());
        vm.prank(trader);
        (uint256 spent, uint256 bought) = router.buyExactInput{value: startCap / 10}(token, startCap / 10, 1, trader, clock + 600, level1);
        assertEq(spent, startCap / 10, "exact-input buy spends its input");
        assertEq(IERC20(token).balanceOf(trader), bought, "bought tokens reached the trader");
        assertEq(referrals.referrerOf(trader), level1, "the buy bound the referrer");

        // The platform fee of that buy: the treasury's part plus three referral levels, in the split the ledger is set to.
        uint256 o1 = ledger.quoteOwed(address(0), level1);
        uint256 o2 = ledger.quoteOwed(address(0), level2);
        uint256 o3 = ledger.quoteOwed(address(0), level3);
        uint256 toTreasury = ledger.quoteOwed(address(0), ledger.treasury()) - treasuryBefore;
        uint256 platformFee = toTreasury + o1 + o2 + o3;
        assertGt(platformFee, 0, "a platform fee was recorded");
        assertApproxEqAbs(platformFee, spent * m.protocolFeeBps / 10_000, 2, "the platform fee is the market's rate on the quote");
        uint256 pool = platformFee * ledger.referralShareBps() / 10_000;
        assertApproxEqAbs(o1, pool * ledger.level1Bps() / 10_000, 2, "level 1 share");
        assertApproxEqAbs(o2, pool * ledger.level2Bps() / 10_000, 2, "level 2 share");
        assertApproxEqAbs(o1 + o2 + o3, pool, 2, "three levels take the whole referral pool");

        // ---- More buys in both shapes, then sells: the fee jobs ride inside these trades.
        _pass(12);
        vm.startPrank(trader);
        for (uint256 i; i < 4; ++i) {
            router.buyExactInput{value: startCap / 20}(token, startCap / 20, 1, trader, clock + 600, address(0));
        }
        // Enough for a takeover later: holders must own 350M tokens between them.
        router.buyExactOutput{value: startCap * 5}(token, 400_000_000 ether, startCap * 5, trader, clock + 600, address(0));
        IERC20(token).approve(address(router), type(uint256).max);
        uint256 beforeSell = ledger.quoteOwed(address(0), level1);
        uint256 nativeBefore = trader.balance;
        (uint256 sold, uint256 quoteOut) = router.sellExactInput(token, 20_000_000 ether, 1, trader, clock + 600);
        vm.stopPrank();
        assertEq(sold, 20_000_000 ether, "exact-input sell spends its input");
        assertEq(trader.balance - nativeBefore, quoteOut, "the sell paid the trader");
        assertGt(ledger.quoteOwed(address(0), level1), beforeSell, "sells pay referrers as buys do");
        vm.prank(trader);
        router.sellExactOutput(token, startCap / 100, 50_000_000 ether, trader, clock + 600);

        // ---- Referral payout: each level claims what the ledger owes it, to the wei.
        _claimReferral(level1);
        _claimReferral(level2);
        _claimReferral(level3);

        // ---- Claims from the module: the Creator Wallet (who also holds the first buy) and a holder.
        _pass(12);
        _claimModule(module, creator);
        _claimModule(module, trader);

        // ---- Community takeover: three days after launch the trader proposes itself, votes, and replaces the manager.
        _pass(uint256(takeover.MIN_MARKET_AGE()) + 1);
        vm.startPrank(trader);
        uint256 id = takeover.propose(token, trader);
        uint256 free = IERC20(token).balanceOf(trader) - _locked(token, trader);
        takeover.vote(id, true, free);
        vm.stopPrank();
        _pass(uint256(takeover.votingPeriod()) + 1);
        takeover.execute(id);
        assertEq(module.manager(), trader, "the takeover replaced the manager");
        vm.prank(trader);
        assertEq(takeover.withdraw(id), IERC20(token).balanceOf(trader), "votes unlock after the takeover");

        // The new manager moves the Creator Wallets; the old manager no longer can.
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (newWallet, 10_000);
        vm.prank(creator);
        vm.expectRevert(MarketModule.NotManager.selector);
        module.setRecipients(wallets, shares);
        vm.prank(trader);
        module.setRecipients(wallets, shares);
        assertEq(module.recipientAt(0), newWallet, "the new manager set the Creator Wallets");

        // A trade after the takeover credits the new wallet.
        _pass(12);
        vm.prank(trader);
        router.buyExactInput{value: startCap / 10}(token, startCap / 10, 1, trader, clock + 600, address(0));
        _claimModule(module, newWallet);
    }

    // ---- helpers ----

    function _launch() private returns (address token) {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creator, 10_000);
        bytes memory moduleCfg = abi.encode(
            MarketModule.Config({payoutBps: 5_000, rewardBps: 5_000, identityHash: bytes32(0), recipients: wallets, shares: shares})
        );
        LaunchFactory.LaunchConfig memory config = LaunchFactory.LaunchConfig(
            address(0),
            200,
            TypeIds.UNIFIED,
            keccak256("MAXXING_V4_ADAPTER"),
            3_000 ether,
            address(0),
            "",
            moduleCfg,
            0,
            0,
            abi.encode(startCap),
            bytes32(0)
        );
        vm.prank(creator);
        (token,,) = router.launchAndBuy{value: startCap / 20}(
            LaunchFactory.TokenConfig("Deployed Smoke", "SMOKE", ""), config, startCap / 20, 1, clock + 600, address(0)
        );
    }

    /// @dev Moves the fork's clock and block forward. The time is tracked here: with the IR pipeline `block.timestamp` read in a
    ///      test can be the value from before a warp.
    function _pass(uint256 secs) private {
        clock += secs;
        vm.warp(clock);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _claimReferral(address who) private {
        uint256 owed = ledger.quoteOwed(address(0), who);
        assertGt(owed, 0, "a referral share is owed");
        uint256 before = who.balance;
        vm.prank(who);
        ledger.claimQuote(address(0), who);
        assertEq(who.balance - before, owed, "the referral share was paid in full");
        assertEq(ledger.quoteOwed(address(0), who), 0, "nothing stays owed after the claim");
    }

    function _claimModule(MarketModule module, address who) private {
        uint256 before = who.balance;
        vm.prank(who);
        uint256 paid = module.claimAll(who);
        assertGt(paid, 0, "the module owed something");
        assertEq(who.balance - before, paid, "the module paid the claim");
    }

    function _locked(address token, address who) private view returns (uint256 locked) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("lockedOf(address)", who));
        require(ok && data.length == 32, "lockedOf");
        locked = abi.decode(data, (uint256));
    }

    /// @dev The fields of the market record this test reads.
    struct Types_Market {
        address creator;
        address module;
        uint16 protocolFeeBps;
    }

    function _market(address token) private view returns (Types_Market memory m) {
        (m.creator, m.module, m.protocolFeeBps) = (core.market(token).creator, core.market(token).module, core.market(token).protocolFeeBps);
    }
}
