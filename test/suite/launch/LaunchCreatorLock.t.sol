// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Errors} from "@openzeppelin/contracts/utils/Errors.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {CreatorLock, CreatorLockBox} from "../../../src/market/CreatorLock.sol";
import {MaxxingRouter} from "../../../src/market/MaxxingRouter.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The creator's launch buy locked in a per-market box: lock, linear vest, early withdrawal, and who may set it up.
contract LaunchCreatorLockTest is LaunchBase {
    uint32 internal constant LOCK = 10 days;
    uint32 internal constant VEST = 30 days;

    function _lockConfig(address quote, uint32 lock, uint32 vest) internal pure returns (LaunchFactory.LaunchConfig memory config) {
        config = _cfgFor(quote, quote == address(0) ? START_CAP : 5_000 ether, 0, "");
        config.lockDuration = lock;
        config.vestDuration = vest;
    }

    function _launchLocked(string memory symbol, uint32 lock, uint32 vest, uint256 amountIn)
        internal
        returns (address token, CreatorLockBox box, uint256 bought)
    {
        vm.prank(creator);
        (token,, bought) = d.router.launchAndBuy{value: amountIn}(
            _token(symbol), _lockConfig(address(0), lock, vest), amountIn, 1, vm.getBlockTimestamp(), address(0)
        );
        box = CreatorLockBox(payable(d.creatorLock.boxFor(token)));
    }

    function _at(uint256 timestamp) internal {
        vm.warp(timestamp);
        vm.roll(vm.getBlockNumber() + 1);
    }

    // ---------------------------------------------------------------- the lock itself

    function test_theLaunchBuyGoesToTheBoxAndTheBoxRecordsTheTerms() public {
        uint256 launchedAt = vm.getBlockTimestamp();
        (address token, CreatorLockBox box, uint256 bought) = _launchLocked("LK1", LOCK, VEST, 1 ether);
        assertGt(bought, 0);
        assertEq(ERC20(token).balanceOf(address(box)), bought, "the box holds the whole buy");
        assertEq(ERC20(token).balanceOf(creator), 0, "the creator holds none of it");
        assertEq(box.token(), token);
        assertEq(box.creator(), creator);
        assertEq(box.quote(), address(0));
        assertEq(box.amount(), bought);
        assertEq(box.claimed(), 0);
        assertEq(box.unlockAt(), launchedAt + LOCK);
        assertEq(box.vestEnd(), launchedAt + LOCK + VEST);
        assertEq(box.maker(), address(d.creatorLock));
    }

    function test_theLockedEventsCarryTheTerms() public {
        LaunchFactory.LaunchConfig memory config = _lockConfig(address(0), LOCK, VEST);
        config.salt = bytes32(uint256(7));
        address token = d.factory.predictToken(creator, _token("LK2"), config);
        address box = d.creatorLock.boxFor(token);
        uint256 launchedAt = vm.getBlockTimestamp();
        vm.expectEmit(true, true, false, false, address(d.creatorLock));
        emit CreatorLock.Locked(token, creator, box, 0, 0, 0);
        vm.expectEmit(true, true, false, false, address(d.router));
        emit MaxxingRouter.LaunchAndBuy(token, creator, 1 ether, 0);
        vm.prank(creator);
        (address launched,, uint256 bought) =
            d.router.launchAndBuy{value: 1 ether}(_token("LK2"), config, 1 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(launched, token);
        assertEq(CreatorLockBox(payable(box)).amount(), bought);
        assertEq(CreatorLockBox(payable(box)).unlockAt(), launchedAt + LOCK);
    }

    function test_nothingIsClaimableBeforeTheLockEndsAndEarlyClaimsMoveNothing() public {
        (address token, CreatorLockBox box, uint256 bought) = _launchLocked("LK3", LOCK, VEST, 1 ether);
        uint256 unlockAt = box.unlockAt();
        uint256[3] memory times = [vm.getBlockTimestamp() + 1, unlockAt - 1 days, unlockAt - 1];
        for (uint256 i; i < times.length; ++i) {
            _at(times[i]);
            assertEq(box.claimable(), 0, "claimable before unlock");
            vm.prank(creator);
            assertEq(box.claim(), 0);
            vm.prank(alice);
            assertEq(box.claimPrincipal(), 0);
            assertEq(ERC20(token).balanceOf(creator), 0);
            assertEq(ERC20(token).balanceOf(address(box)), bought);
        }
    }

    function test_theCreatorCannotPullThePrincipalOutWithTheAssetClaims() public {
        (address token, CreatorLockBox box, uint256 bought) = _launchLocked("LK4", LOCK, VEST, 1 ether);
        vm.prank(creator);
        assertEq(box.claimAsset(token), 0, "the locked principal is not a sweepable asset");
        vm.prank(creator);
        assertEq(box.claimAssetTo(token, creator), 0);
        // Tokens sent to the box by mistake are swept; the principal stays.
        _skip(1);
        _buy(token, alice, 0.1 ether);
        vm.prank(alice);
        ERC20(token).transfer(address(box), 123);
        assertEq(ERC20(token).balanceOf(address(box)), bought + 123);
        vm.prank(creator);
        assertEq(box.claimAssetTo(token, bob), 123);
        assertEq(ERC20(token).balanceOf(bob), 123);
        assertEq(ERC20(token).balanceOf(address(box)), bought);
    }

    function test_claimAssetToIsForTheCreatorOnlyAndNeedsAReceiver() public {
        (, CreatorLockBox box,) = _launchLocked("LK5", LOCK, VEST, 1 ether);
        vm.prank(alice);
        vm.expectRevert(CreatorLockBox.Unauthorized.selector);
        box.claimAssetTo(address(0), alice);
        vm.prank(creator);
        vm.expectRevert(CreatorLockBox.Unauthorized.selector);
        box.claimAssetTo(address(0), address(0));
    }

    // ---------------------------------------------------------------- vesting

    function test_vestingReleasesTheExactLinearAmountAtEachMoment() public {
        (address token, CreatorLockBox box, uint256 bought) = _launchLocked("VS1", LOCK, VEST, 1 ether);
        uint256 unlockAt = box.unlockAt();
        uint256 vestEnd = box.vestEnd();
        assertEq(vestEnd - unlockAt, VEST);

        _at(unlockAt);
        assertEq(box.claimable(), 0, "at the unlock moment nothing has vested yet");

        uint256[5] memory elapsed = [uint256(1), VEST / 4, VEST / 3, VEST / 2, VEST - 1];
        for (uint256 i; i < elapsed.length; ++i) {
            _at(unlockAt + elapsed[i]);
            uint256 vested = bought * elapsed[i] / VEST;
            assertEq(box.claimable() + box.claimed(), vested, "vested so far, rounded down");
            uint256 before = ERC20(token).balanceOf(creator);
            vm.prank(bob);
            uint256 released = box.claim();
            assertEq(ERC20(token).balanceOf(creator) - before, released, "funds go to the creator whoever claims");
            assertEq(box.claimed(), vested);
        }
        assertEq(bought * (VEST / 2) / VEST, bought / 2, "half way is half, rounded down");

        _at(vestEnd);
        vm.prank(creator);
        box.claim();
        assertEq(box.claimed(), bought, "everything is released at the end of the vest");
        assertEq(ERC20(token).balanceOf(creator), bought);
        assertEq(ERC20(token).balanceOf(address(box)), 0);
        _at(vestEnd + 365 days);
        assertEq(box.claimable(), 0);
        vm.prank(creator);
        assertEq(box.claim(), 0);
    }

    function test_aSecondClaimInTheSameSecondReleasesNothingMore() public {
        (address token, CreatorLockBox box, uint256 bought) = _launchLocked("VS2", LOCK, VEST, 1 ether);
        _at(box.unlockAt() + VEST / 2);
        vm.prank(creator);
        uint256 first = box.claim();
        assertEq(first, bought / 2);
        vm.prank(creator);
        assertEq(box.claim(), 0);
        assertEq(ERC20(token).balanceOf(creator), first);
    }

    function test_withNoVestEverythingIsReleasedAtTheUnlockMoment() public {
        (address token, CreatorLockBox box, uint256 bought) = _launchLocked("VS3", LOCK, 0, 1 ether);
        assertEq(box.vestEnd(), box.unlockAt());
        _at(box.unlockAt() - 1);
        assertEq(box.claimable(), 0);
        _at(box.unlockAt());
        assertEq(box.claimable(), bought);
        vm.prank(alice);
        assertEq(box.claimPrincipal(), bought);
        assertEq(ERC20(token).balanceOf(creator), bought);
    }

    function test_claimEventsComeFromTheLockContract() public {
        (address token, CreatorLockBox box, uint256 bought) = _launchLocked("VS4", LOCK, 0, 1 ether);
        _at(box.unlockAt());
        vm.expectEmit(true, true, false, true, address(d.creatorLock));
        emit CreatorLock.LockClaimed(token, creator, bought);
        box.claim();
    }

    // ---------------------------------------------------------------- who may set it up and with what terms

    function test_durationsAreAcceptedOnlyOnTheRouterLaunchPaths() public {
        LaunchFactory.LaunchConfig memory config = _lockConfig(address(0), LOCK, 0);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("DR1"), config);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launchFor(creator, _token("DR1"), config, true);
        vm.prank(owner);
        (address token,) = d.factory.launchFor(creator, _token("DR2"), config, false);
        assertTrue(token != address(0), "the owner may use launchFor with durations");
    }

    function test_aLockWithoutAFirstBuyOrAVestWithoutALockIsRefused() public {
        vm.prank(creator);
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.launchAndBuy(_token("RF1"), _lockConfig(address(0), LOCK, VEST), 0, 0, vm.getBlockTimestamp(), address(0));
        vm.prank(creator);
        vm.expectRevert(MaxxingRouter.InvalidAmount.selector);
        d.router.launchAndBuy{value: 1 ether}(
            _token("RF2"), _lockConfig(address(0), 0, VEST), 1 ether, 1, vm.getBlockTimestamp(), address(0)
        );
    }

    function test_lockAndVestDurationsAreCappedAtFourYears() public {
        uint32 maxDuration = uint32(d.creatorLock.MAX_DURATION());
        assertEq(maxDuration, 4 * 365 days);
        vm.prank(creator);
        vm.expectRevert(CreatorLock.InvalidLock.selector);
        d.router.launchAndBuy{value: 1 ether}(
            _token("CP1"), _lockConfig(address(0), maxDuration + 1, 0), 1 ether, 1, vm.getBlockTimestamp(), address(0)
        );
        vm.prank(creator);
        vm.expectRevert(CreatorLock.InvalidLock.selector);
        d.router.launchAndBuy{value: 1 ether}(
            _token("CP2"), _lockConfig(address(0), LOCK, maxDuration + 1), 1 ether, 1, vm.getBlockTimestamp(), address(0)
        );
        (, CreatorLockBox box,) = _launchLocked("CP3", maxDuration, maxDuration, 1 ether);
        assertEq(box.vestEnd() - box.unlockAt(), maxDuration);
    }

    function test_onlyTheRouterMayCreateALockAndABoxCanBeMadeOnce() public {
        (address token,,) = _launchLocked("LC1", LOCK, VEST, 1 ether);
        address[3] memory callers = [creator, owner, alice];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(CreatorLock.Unauthorized.selector);
            d.creatorLock.lock(token, creator, 1, LOCK, 0);
        }
        vm.prank(address(d.router));
        vm.expectRevert(Errors.FailedDeployment.selector);
        d.creatorLock.lock(token, creator, 1, LOCK, 0);
    }

    function test_lockRefusesBadTermsAndABoxThatDoesNotHoldTheAmount() public {
        address token = _launchPlain("LC2");
        vm.startPrank(address(d.router));
        vm.expectRevert(CreatorLock.InvalidLock.selector);
        d.creatorLock.lock(token, creator, 0, LOCK, 0);
        vm.expectRevert(CreatorLock.InvalidLock.selector);
        d.creatorLock.lock(token, creator, uint256(type(uint128).max) + 1, LOCK, 0);
        vm.expectRevert(CreatorLock.InvalidLock.selector);
        d.creatorLock.lock(token, creator, 1, 0, 0);
        vm.expectRevert(CreatorLock.InvalidLock.selector);
        d.creatorLock.lock(token, creator, 1, LOCK, 0);
        vm.stopPrank();
    }

    function test_aBoxCanBeInitializedOnlyByTheLockContractAndOnlyOnce() public {
        (address token, CreatorLockBox box,) = _launchLocked("LC3", LOCK, VEST, 1 ether);
        vm.prank(creator);
        vm.expectRevert(CreatorLockBox.Unauthorized.selector);
        box.initialize(token, alice, address(0), 1, 1, 1);
        vm.prank(address(d.creatorLock));
        vm.expectRevert(CreatorLockBox.Unauthorized.selector);
        box.initialize(token, alice, address(0), 1, 1, 1);
    }

    function test_claimEventHooksAcceptOnlyTheTokensBox() public {
        (address token,,) = _launchLocked("LC4", LOCK, VEST, 1 ether);
        vm.prank(alice);
        vm.expectRevert(CreatorLock.Unauthorized.selector);
        d.creatorLock.emitClaimed(token, creator, 1);
        vm.prank(address(d.creatorLock));
        vm.expectRevert(CreatorLock.Unauthorized.selector);
        d.creatorLock.emitRewardClaimed(token, creator, address(0), 1);
    }

    function test_boxAddressIsDerivedFromTheTokenAlone() public {
        (address token, CreatorLockBox box,) = _launchLocked("LC5", LOCK, VEST, 1 ether);
        assertEq(address(box), d.creatorLock.boxFor(token));
        address other = makeAddr("some other token");
        assertTrue(d.creatorLock.boxFor(other) != address(box));
        assertEq(d.creatorLock.boxFor(other), d.creatorLock.boxFor(other));
    }

    // ---------------------------------------------------------------- other quote kinds and limits

    function test_lockWorksWithAnErc20Quote() public {
        LaunchFactory.LaunchConfig memory config = _lockConfig(address(quote18), LOCK, VEST);
        vm.prank(creator);
        quote18.approve(address(d.router), type(uint256).max);
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy(_token("QL1"), config, 100 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 100 ether);
        CreatorLockBox box = CreatorLockBox(payable(d.creatorLock.boxFor(token)));
        assertEq(box.quote(), address(quote18));
        assertEq(box.amount(), bought);
        _at(box.unlockAt() + VEST);
        vm.prank(alice);
        box.claim();
        assertEq(ERC20(token).balanceOf(creator), bought);
    }

    function test_aLargeLockedLaunchBuyHasNoSizeLimitAndTheBoxHoldsItAll() public {
        LaunchFactory.LaunchConfig memory config = _lockConfig(address(0), LOCK, VEST);
        vm.prank(creator);
        (address token,, uint256 bought) =
            d.router.launchAndBuy{value: 100 ether}(_token("MW1"), config, 100 ether, 1, vm.getBlockTimestamp(), address(0));
        assertGt(bought, TOTAL_SUPPLY * 200 / 10_000, "far more than a few percent of the supply");
        assertEq(ERC20(token).balanceOf(d.creatorLock.boxFor(token)), bought);
    }

    function test_aLockedLaunchBuyPassesTheShieldOnceAndTheCreatorHasNothingToSell() public {
        LaunchFactory.LaunchConfig memory config = _lockConfig(address(0), LOCK, VEST);
        vm.prank(creator);
        (address token,, uint256 bought) =
            d.router.launchAndBuy{value: 0.5 ether}(_token("NF1"), config, 0.5 ether, 1, vm.getBlockTimestamp(), address(0));
        assertGt(bought, 0);
        // The creator holds no tokens, so a sell has nothing to spend.
        _skip(1);
        (bool ok,) = _trySell(token, creator, bought);
        assertFalse(ok);
    }

    function test_theRewardsTheLockedTokensEarnReachTheCreatorWithClaim() public {
        LaunchFactory.LaunchConfig memory config = _cfg(200, _lanes(0, 10_000));
        config.lockDuration = LOCK;
        config.vestDuration = VEST;
        vm.prank(creator);
        (address token,, uint256 bought) =
            d.router.launchAndBuy{value: 1 ether}(_token("RW1"), config, 1 ether, 1, vm.getBlockTimestamp(), address(0));
        CreatorLockBox box = CreatorLockBox(payable(d.creatorLock.boxFor(token)));
        assertEq(box.amount(), bought);
        _skip(2);
        for (uint256 i; i < 6; ++i) {
            _buy(token, alice, 5 ether);
            _next();
        }
        uint256 before = creator.balance;
        vm.prank(bob);
        box.claim();
        assertGt(creator.balance, before, "holder rewards on the locked tokens reach the creator before the unlock");
        assertEq(ERC20(token).balanceOf(creator), 0, "the principal stays locked");
    }
}
