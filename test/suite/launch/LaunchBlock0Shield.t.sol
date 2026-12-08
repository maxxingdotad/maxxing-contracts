// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MaxxingHook} from "../../../src/market/MaxxingHook.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The Block 0 Shield (no buy in the launch second except the router's armed launch buy) and who may call `launchFor`.
contract LaunchBlock0ShieldTest is LaunchBase {
    function test_buyInTheLaunchSecondIsRefusedThroughTheRouter() public {
        address token = _launch(creator, "SH1", _cfg(0, ""));
        uint256 opensAt = _launchedAt(token) + 1;
        (bool ok, bytes memory ret) = _tryBuy(token, alice, 1 ether);
        assertFalse(ok);
        assertEq(ret, _wrappedBeforeSwap(abi.encodeWithSelector(MaxxingHook.Block0Closed.selector, uint64(opensAt))));
    }

    function test_buyInTheLaunchSecondIsRefusedThroughAGenericSwapContract() public {
        address token = _launch(creator, "SH2", _cfg(0, ""));
        bytes memory expected =
            _wrappedBeforeSwap(abi.encodeWithSelector(MaxxingHook.Block0Closed.selector, uint64(_launchedAt(token) + 1)));
        vm.expectRevert(expected);
        this.swapBuyExternal(token, alice, 1 ether);
    }

    function swapBuyExternal(address token, address who, uint256 amountIn) external {
        _swapBuy(token, who, amountIn);
    }

    function test_theShieldFollowsTheTimestampNotTheBlockNumber() public {
        address token = _launch(creator, "SH3", _cfg(0, ""));
        vm.roll(vm.getBlockNumber() + 5);
        (bool ok, bytes memory ret) = _tryBuy(token, alice, 1 ether);
        assertFalse(ok, "a later block in the same second is still the launch second");
        _assertHookRevert(ok, ret, MaxxingHook.Block0Closed.selector);
    }

    function test_theShieldOpensAtTheSecondAfterLaunch() public {
        address token = _launch(creator, "SH4", _cfg(0, ""));
        (bool ok,) = _tryBuy(token, alice, 1 ether);
        assertFalse(ok);
        vm.warp(_launchedAt(token) + 1);
        vm.roll(vm.getBlockNumber() + 1);
        (ok,) = _tryBuy(token, alice, 1 ether);
        assertTrue(ok, "one second after launch the buy goes through");
        assertGt(ERC20(token).balanceOf(alice), 0);
    }

    function test_theShieldAppliesToEveryFeeSetting() public {
        LaunchFactory.LaunchConfig[3] memory configs = [_cfg(0, ""), _cfg(200, _lanes(10_000, 0)), _cfg(200, _lanes(0, 10_000))];
        for (uint256 i; i < configs.length; ++i) {
            address token = _launch(creator, "SH5", configs[i]);
            (bool ok, bytes memory ret) = _tryBuy(token, alice, 0.01 ether);
            _assertHookRevert(ok, ret, MaxxingHook.Block0Closed.selector);
            _skip(1);
        }
    }

    function test_theRoutersLaunchBuyPassesTheShieldOnceAndTheNextBuyDoesNot() public {
        LaunchFactory.TokenConfig memory tokenConfig = _token("ARM");
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy{value: 1 ether}(tokenConfig, _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 1 ether);
        assertGt(bought, 0);
        assertEq(ERC20(token).balanceOf(creator), bought, "the launch buy goes to the creator");
        // A second buy in the same second, by anyone, is refused.
        (bool ok, bytes memory ret) = _tryBuy(token, bob, 1 ether);
        _assertHookRevert(ok, ret, MaxxingHook.Block0Closed.selector);
        (ok, ret) = _tryBuy(token, creator, 1 ether);
        _assertHookRevert(ok, ret, MaxxingHook.Block0Closed.selector);
        _skip(1);
        (ok,) = _tryBuy(token, bob, 1 ether);
        assertTrue(ok);
    }

    function test_aLaunchWithNoBuyArmsNothing() public {
        vm.prank(creator);
        (address token,,) = d.router.launchAndBuy(_token("NAR"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        (bool ok, bytes memory ret) = _tryBuy(token, creator, 1 ether);
        _assertHookRevert(ok, ret, MaxxingHook.Block0Closed.selector);
    }

    function test_theOwnersLaunchForDoesNotArmTheShield() public {
        vm.prank(owner);
        (address token,) = d.factory.launchFor(creator, _token("OWN"), _cfg(0, ""), true);
        (bool ok, bytes memory ret) = _tryBuy(token, creator, 1 ether);
        _assertHookRevert(ok, ret, MaxxingHook.Block0Closed.selector);
    }

    // ---------------------------------------------------------------- launchFor permissions

    function test_launchForAcceptsOnlyTheRouterAndTheOwner() public {
        address[3] memory callers = [creator, alice, address(d.hook)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
            d.factory.launchFor(creator, _token("LF"), _cfg(0, ""), false);
        }
        vm.prank(owner);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launchFor(address(0), _token("LF"), _cfg(0, ""), false);
        vm.prank(address(d.router));
        (address token,) = d.factory.launchFor(alice, _token("LFR"), _cfg(0, ""), false);
        assertEq(d.marketCore.market(token).creator, alice);
        vm.prank(owner);
        (token,) = d.factory.launchFor(bob, _token("LFO"), _cfg(0, ""), false);
        assertEq(d.marketCore.market(token).creator, bob);
    }

    function test_directLaunchRefusesLockAndVestDurations() public {
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        config.lockDuration = 1 days;
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("LKD"), config);
        config.lockDuration = 0;
        config.vestDuration = 1 days;
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("LKD"), config);
    }

    function test_omnichainEntryPointsRefuseOutsiderCallersAndDurations() public {
        LaunchFactory.LaunchConfig memory config = _cfg(0, "");
        uint32[] memory eids = new uint32[](0);
        bytes32[] memory peers = new bytes32[](0);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launchPveFor(creator, _token("PVE"), config, eids, peers, vm.getBlockTimestamp(), "", false);
        config.lockDuration = 1 days;
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launchPve(_token("PVE"), config, eids, peers, vm.getBlockTimestamp(), "");
    }
}
