// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {AttackBase, Reenterer, ReturnBomb} from "./AttackBase.sol";

/// @dev Recipients and holders that refuse, burn gas or return too much, and holder lists made large on purpose.
contract GriefingTest is AttackBase {
    uint256 internal constant HOLDERS = 250;
    /// @dev Gas a single buy or sell carrying the market's fee job may use, whatever the recipients or the holder list look like.
    uint256 internal constant TRADE_GAS_CEILING = 800_000;
    uint256 internal constant POKE_GAS_CEILING = 1_000_000;

    function _tradeGas(address token, address who, uint256 amount, bool buy) internal returns (uint256 used) {
        vm.prank(who);
        uint256 start = gasleft();
        if (buy) {
            d.router.buyExactInput{value: amount}(token, amount, 1, who, type(uint256).max, address(0));
        } else {
            d.router.sellExactInput(token, amount, 1, who, type(uint256).max);
        }
        used = start - gasleft();
    }

    function _fiveRecipients(address[5] memory who) internal pure returns (address[] memory r, uint16[] memory s) {
        r = new address[](5);
        s = new uint16[](5);
        for (uint256 i; i < 5; ++i) {
            (r[i], s[i]) = (who[i], 2_000);
        }
    }

    function test_hostileCreatorWalletsNeverBlockTheHonestOneOrTrades() public {
        Reenterer reverts = new Reenterer();
        reverts.setRefuse(true);
        Reenterer burns = new Reenterer();
        burns.setBurnGas(true);
        ReturnBomb bomb = new ReturnBomb();
        address noReceive = address(d.router); // a contract whose receive function refuses everything but the pool manager
        address honest = makeAddr("honest wallet");
        (address[] memory r, uint16[] memory s) = _fiveRecipients([address(reverts), address(burns), address(bomb), noReceive, honest]);
        address token = _launch(creator, "GR1", _cfg(200, _lanesTo(10_000, 0, r, s)));
        _pastLaunchLimits();
        MarketModule module = _module(token);

        uint256 worst;
        for (uint256 i; i < 10; ++i) {
            uint256 g = _tradeGas(token, alice, 0.5 ether, true);
            if (g > worst) worst = g;
            _next();
        }
        // A job pays one wallet, so five wallets need at least five jobs once their shares are above the minimum payout.
        for (uint256 i; i < 12; ++i) {
            d.hook.poke(token);
            _next();
        }
        assertLt(worst, TRADE_GAS_CEILING, "no trade became unaffordable");
        // Every wallet's share was credited in full; only the stipend-capable one was paid on the spot.
        uint256 sum = module.payoutOwed(address(reverts)) + module.payoutOwed(address(burns)) + module.payoutOwed(address(bomb))
            + module.payoutOwed(noReceive) + module.payoutOwed(honest) + honest.balance;
        assertGt(honest.balance, 0, "the honest wallet was paid automatically");
        assertEq(
            address(reverts).balance + address(burns).balance + address(bomb).balance + noReceive.balance,
            0,
            "refusing, gas-burning and return-bomb wallets got nothing"
        );
        assertGt(module.payoutOwed(address(bomb)), 0, "the return bomb's share is still owed to it");
        assertGt(sum, 0);
        assertApproxEqAbs(module.payoutOwed(address(reverts)), module.payoutOwed(address(burns)), 2, "equal shares stay equal");
        _assertModuleCovers(token);

        // The stuck wallets claim to a different address, so a wallet that burns gas or refuses its own coin is still paid.
        address landing = makeAddr("landing");
        uint256 owed = module.payoutOwed(address(burns));
        assertGt(owed, 0);
        vm.prank(address(burns));
        module.claimAll(landing);
        assertEq(landing.balance, owed, "claim to another address pays the stuck wallet in full");
        _assertModuleCovers(token);
    }

    function test_hostileReferrerNeverBlocksTradesOrTheTreasury() public {
        Reenterer referrer = new Reenterer();
        referrer.setRefuse(true);
        address token = _launchLanes("GR2", 5_000, 5_000);
        // The referral binds on the first buy; every later platform fee carries a share for the referrer.
        vm.prank(alice);
        d.router.buyExactInput{value: 0.5 ether}(token, 0.5 ether, 1, alice, type(uint256).max, address(referrer));
        uint256 worst;
        for (uint256 i; i < 10; ++i) {
            _next();
            uint256 g = _tradeGas(token, alice, 0.5 ether, true);
            if (g > worst) worst = g;
        }
        d.hook.poke(token);
        assertLt(worst, TRADE_GAS_CEILING);
        uint256 owed = d.ledger.nativeOwed(address(referrer));
        assertGt(owed, 0, "the referrer share is recorded");
        assertEq(address(referrer).balance, 0, "it could not be paid automatically");
        assertGt(d.ledger.nativeOwed(treasury) + treasury.balance, 0, "the treasury is paid regardless");
        // The refused wallet claims to a working address.
        address landing = makeAddr("landing");
        vm.prank(address(referrer));
        d.ledger.claimQuote(address(0), landing);
        assertEq(landing.balance, owed);
    }

    function test_manySmallHoldersKeepTradesPokesAndPayoutsAffordable() public {
        address token = _launchLanes("GR3", 0, 10_000);
        MarketModule module = _module(token);
        // Each holder owns just over the 10,000 token listing minimum.
        for (uint256 i; i < HOLDERS; ++i) {
            address holder = address(uint160(uint256(keccak256(abi.encode("holder", i)))));
            vm.prank(alice);
            d.router.buyExactInput{value: 0.0005 ether}(token, 0.0005 ether, 1, holder, type(uint256).max, address(0));
            _next();
        }
        assertGe(RewardView(token).holderCount(), HOLDERS - 1, "the list is long");
        vm.prank(bob);
        RewardView(token).approve(address(d.router), type(uint256).max);
        uint256 worst;
        for (uint256 i; i < 12; ++i) {
            uint256 g = _tradeGas(token, bob, 0.5 ether, true);
            if (g > worst) worst = g;
            _next();
            g = _tradeGas(token, bob, RewardView(token).balanceOf(bob) / 4, false);
            if (g > worst) worst = g;
            _next();
        }
        assertLt(worst, TRADE_GAS_CEILING, "a trade with a long holder list stays affordable");
        uint256 pokeStart = gasleft();
        d.hook.poke(token);
        assertLt(pokeStart - gasleft(), POKE_GAS_CEILING, "a poke stays affordable");
        _assertModuleCovers(token);
        // Holder payouts proceed in bounded rounds and never exceed what was set aside.
        for (uint256 i; i < 30; ++i) {
            d.hook.poke(token);
            _next();
        }
        _assertModuleCovers(token);
        // 250 holders share small fees, so each is owed less than the minimum payout and waits; each can still claim by hand.
        (uint256 holderReserve,,,,,) = module.reserves();
        assertGt(holderReserve, 0, "rewards accrue for the holders");
        address first = address(uint160(uint256(keccak256(abi.encode("holder", uint256(0))))));
        uint256 earned = RewardView(token).withdrawable(0, first);
        assertGt(earned, 0);
        vm.prank(first);
        uint256 paid = module.claimAll(first);
        // The claim first settles fees still waiting in the ledger, so the holder gets what the view showed plus its share of those.
        assertGe(paid, earned, "a small holder claims at least what it had earned");
        assertEq(first.balance, paid, "and receives exactly what the claim reports");
        _assertModuleCovers(token);
    }
}

interface RewardView {
    function holderCount() external view returns (uint256);
    function balanceOf(address who) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function withdrawable(uint8 stream, address who) external view returns (uint256);
}
