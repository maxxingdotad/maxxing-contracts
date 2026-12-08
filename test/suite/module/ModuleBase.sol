// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MaxxingBase, QuoteToken} from "../MaxxingBase.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";

/// @dev Helpers shared by the module tests: launches with chosen lane configs on any quote kind, exact fee injection, running the
///      hook's jobs, and the accounting check (the module's balance covers everything it still owes).
abstract contract ModuleBase is MaxxingBase {
    uint256 internal constant START_CAP_18 = 5_000 ether;
    uint256 internal constant START_CAP_6 = 5_000e6;
    /// @dev Quote kinds used by `_quoteOf`: 0 native coin, 1 an 18-decimal token, 2 a 6-decimal token.
    uint8 internal constant NATIVE = 0;
    uint8 internal constant ERC18 = 1;
    uint8 internal constant ERC6 = 2;

    address internal wallet1 = makeAddr("wallet 1");
    address internal wallet2 = makeAddr("wallet 2");
    address internal wallet3 = makeAddr("wallet 3");
    address internal newManager = makeAddr("new manager");

    /// @dev The Social Handle claim window the deploy script defaults to: 3 days.
    uint64 internal constant CLAIM_WINDOW = 3 days;

    /// @dev The module tests run with the production default window of 3 days, the same as the shared base.
    function _protocolConfig() internal virtual override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        config.socialClaimWindow = CLAIM_WINDOW;
    }

    // ---------------------------------------------------------------- configs

    function _cfgOf(uint16 payout, uint16 reward, bytes32 identity, address[] memory rec, uint16[] memory sh)
        internal
        pure
        returns (MarketModule.Config memory)
    {
        return MarketModule.Config(payout, reward, identity, rec, sh);
    }

    function _one(address a) internal pure returns (address[] memory r, uint16[] memory s) {
        r = new address[](1);
        s = new uint16[](1);
        (r[0], s[0]) = (a, 10_000);
    }

    function _two(address a, uint16 shareA, address b) internal pure returns (address[] memory r, uint16[] memory s) {
        r = new address[](2);
        s = new uint16[](2);
        (r[0], s[0]) = (a, shareA);
        (r[1], s[1]) = (b, 10_000 - shareA);
    }

    function _none() internal pure returns (address[] memory r, uint16[] memory s) {}

    /// @dev Creator Wallets payout of `payout` bps to the given wallets, `reward` bps to holders.
    function _wallets(uint16 payout, uint16 reward, address[] memory rec, uint16[] memory sh)
        internal
        pure
        returns (MarketModule.Config memory)
    {
        return _cfgOf(payout, reward, bytes32(0), rec, sh);
    }

    function _quoteOf(uint8 kind) internal view returns (address) {
        return kind == NATIVE ? address(0) : kind == ERC18 ? address(quote18) : address(quote6);
    }

    function _capOf(uint8 kind) internal pure returns (uint256) {
        return kind == NATIVE ? START_CAP : kind == ERC18 ? START_CAP_18 : START_CAP_6;
    }

    // ---------------------------------------------------------------- launches

    /// @dev Launches a market with a creator fee of `fee` bps on the given quote kind and module config, past the launch second.
    function _launchModule(string memory symbol, uint8 kind, uint16 fee, MarketModule.Config memory cfg)
        internal
        returns (address token, MarketModule module)
    {
        token = _launch(creator, symbol, _cfgFor(_quoteOf(kind), _capOf(kind), fee, abi.encode(cfg)));
        _pastLaunchLimits();
        module = _module(token);
    }

    /// @dev A 2% market whose module pays `payout`/`reward` bps (they must add up to 10,000), the payout to `creatorWallet`.
    function _launchLaneMix(string memory symbol, uint8 kind, uint16 payout, uint16 reward)
        internal
        returns (address token, MarketModule module)
    {
        (address[] memory r, uint16[] memory s) = payout == 0 ? _none() : _one(creatorWallet);
        return _launchModule(symbol, kind, 200, _wallets(payout, reward, r, s));
    }

    // ---------------------------------------------------------------- fee income

    /// @dev Puts exactly `amount` of the market's quote into the module and has the module account it as fee income.
    function _credit(address token, uint256 amount) internal {
        MarketModule m = _module(token);
        address q = d.marketCore.market(token).quote;
        if (q == address(0)) vm.deal(address(m), address(m).balance + amount);
        else QuoteToken(q).mint(address(m), amount);
        m.onProjectFeeReceived(q, amount);
    }

    function _reserves(MarketModule m) internal view returns (MarketModule.Reserves memory r) {
        (r.holder, r.payout, r.rewardWaiting, r.escrowTotal, r.escrowWaiting, r.creatorOwed) = m.reserves();
    }

    function _lanesOf(MarketModule m) internal view returns (MarketModule.LaneConfig memory l) {
        (l.payoutBps, l.rewardBps, l.hasRewardToken, l.creatorTarget) = m.laneConfig();
    }

    function _socialOf(MarketModule m) internal view returns (MarketModule.SocialState memory s) {
        (s.identityHash, s.claimDeadline, s.retryAfter, s.payoutAccount, s.verificationNonce) = m.social();
    }

    // ---------------------------------------------------------------- jobs

    /// @dev One hook job for the market, a second after the last. Returns whether it made progress.
    function _job(address token) internal returns (bool) {
        _skip(1);
        return d.hook.poke(token);
    }

    /// @dev Runs hook jobs until one makes no progress or `max` jobs ran. Returns the number that made progress.
    function _jobsUntilIdle(address token, uint256 max) internal returns (uint256 ran) {
        while (ran < max && _job(token)) ++ran;
    }

    // ---------------------------------------------------------------- accounting

    /// @dev The module's quote balance covers the reserves, and the payout reserve equals what the listed accounts are owed.
    function _assertCovered(address token, address[] memory accounts) internal view {
        MarketModule m = _module(token);
        MarketModule.Reserves memory r = _reserves(m);
        address q = m.quote();
        uint256 bal = _quoteBalance(q, address(m));
        uint256 reserved = r.holder + r.payout + r.rewardWaiting + r.escrowWaiting + r.creatorOwed;
        assertGe(bal, reserved, "module quote balance covers its reserves");
        uint256 owedWallets;
        uint256 owedQuoteFailed;
        for (uint256 i; i < accounts.length; ++i) {
            owedWallets += m.payoutOwed(accounts[i]);
            owedQuoteFailed += m.assetOwed(accounts[i], q);
        }
        assertEq(owedWallets, r.payout, "payout reserve equals what the wallets are owed");
        assertGe(r.holder, owedQuoteFailed, "holder reserve covers failed quote payouts");
    }

    function _noAccounts() internal pure returns (address[] memory a) {}

    function _accounts(address a, address b) internal pure returns (address[] memory r) {
        r = new address[](2);
        (r[0], r[1]) = (a, b);
    }

    /// @dev Number of recorded events with topic `topic0` emitted by `emitter`.
    function _count(Vm.Log[] memory logs, bytes32 topic0, address emitter) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic0) ++n;
        }
    }
}
