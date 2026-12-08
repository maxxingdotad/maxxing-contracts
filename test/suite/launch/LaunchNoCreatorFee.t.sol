// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {MarketModule} from "../../../src/modules/MarketModule.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev A launch with no creator fee pays the platform the lower `noCreatorFeeProtocolFeeBps` (0.1% by default) instead of the
///      type's 1%. The fee is fixed per market at launch, so a later change of the setting never touches a live market.
contract LaunchNoCreatorFeeTest is LaunchBase {
    bytes32 internal constant BUY_TOPIC = keccak256("Buy(address,address,address,bytes32,uint256,uint256,uint256,uint256,uint160)");

    function _unauthorized(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
    }

    function _protocolBps(address token) internal view returns (uint16) {
        return d.marketCore.market(token).protocolFeeBps;
    }

    function _launchWithFee(string memory symbol, uint16 fee) internal returns (address token) {
        token = _launch(creator, symbol, fee == 0 ? _cfg(0, "") : _cfg(fee, _lanes(5_000, 5_000)));
    }

    /// @dev The Launch event's platform fee, read from the recorded logs of a launch.
    function _launchEventProtocolBps(string memory symbol, uint16 fee) internal returns (address token, uint16 bps) {
        vm.recordLogs();
        token = _launchWithFee(symbol, fee);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.factory) && logs[i].topics[0] == LaunchFactory.Launch.selector) {
                (,,,,,,, bps,,,,) = abi.decode(
                    logs[i].data, (string, string, string, address, address, address, bytes32, uint16, uint16, uint256, uint256, uint160)
                );
                return (token, bps);
            }
        }
        revert("no Launch event");
    }

    /// @dev Buys `amountIn` on a market and returns the platform fee the hook reports, and what the treasury is owed afterwards.
    function _platformFeeOfBuy(address token, uint256 amountIn) internal returns (uint256 platformFee, uint256 treasuryGain) {
        _pastLaunchLimits();
        uint256 owedBefore = d.ledger.nativeOwed(treasury);
        vm.recordLogs();
        _buy(token, alice, amountIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.hook) && logs[i].topics[0] == BUY_TOPIC) {
                (,,, platformFee,,) = abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
                found = true;
            }
        }
        assertTrue(found, "one Buy event");
        treasuryGain = d.ledger.nativeOwed(treasury) - owedBefore;
    }

    // ---------------------------------------------------------------- the default

    function test_theDefaultIsTenBasisPoints() public view {
        assertEq(d.factory.noCreatorFeeProtocolFeeBps(), 10);
    }

    // ---------------------------------------------------------------- what a launch records

    function test_aZeroCreatorFeeLaunchRecordsTenBasisPointsInTheMarketAndTheEvent() public {
        (address token, uint16 eventBps) = _launchEventProtocolBps("NC0", 0);
        assertEq(_protocolBps(token), 10, "the market record");
        assertEq(eventBps, 10, "the Launch event");
    }

    function test_aCreatorFeeLaunchKeepsTheTypesOnePercent() public {
        uint16[3] memory fees = [uint16(100), 200, 300];
        for (uint256 i; i < fees.length; ++i) {
            string memory symbol = string.concat("NCF", vm.toString(i));
            (address token, uint16 eventBps) = _launchEventProtocolBps(symbol, fees[i]);
            assertEq(_protocolBps(token), 100, "the market record keeps 1%");
            assertEq(eventBps, 100, "the Launch event keeps 1%");
        }
    }

    // ---------------------------------------------------------------- the owner setter

    function test_onlyTheOwnerSetsTheNoCreatorFee() public {
        vm.prank(alice);
        vm.expectRevert(_unauthorized(alice));
        d.factory.setNoCreatorFeeProtocolFeeBps(25);
        vm.prank(creator);
        vm.expectRevert(_unauthorized(creator));
        d.factory.setNoCreatorFeeProtocolFeeBps(25);
        assertEq(d.factory.noCreatorFeeProtocolFeeBps(), 10);
    }

    function test_theOwnerSetsItAndItEmits() public {
        vm.expectEmit(false, false, false, true, address(d.factory));
        emit LaunchFactory.NoCreatorFeeProtocolFeeSet(25);
        vm.prank(owner);
        d.factory.setNoCreatorFeeProtocolFeeBps(25);
        assertEq(d.factory.noCreatorFeeProtocolFeeBps(), 25);
    }

    function test_aChangeAppliesToLaterLaunchesOnly() public {
        address earlier = _launchWithFee("NCA", 0);
        assertEq(_protocolBps(earlier), 10);

        vm.prank(owner);
        d.factory.setNoCreatorFeeProtocolFeeBps(25);

        address later = _launchWithFee("NCB", 0);
        assertEq(_protocolBps(earlier), 10, "the earlier market keeps its fee");
        assertEq(_protocolBps(later), 25, "the new market gets the new fee");
    }

    function test_aValueAtOrAboveTheTypeFeeGivesNoDiscount() public {
        vm.prank(owner);
        d.factory.setNoCreatorFeeProtocolFeeBps(100);
        assertEq(_protocolBps(_launchWithFee("NCE", 0)), 100, "equal to the type fee");

        vm.prank(owner);
        d.factory.setNoCreatorFeeProtocolFeeBps(500);
        assertEq(_protocolBps(_launchWithFee("NCG", 0)), 100, "above the type fee never raises it");
    }

    function test_aZeroSettingMakesAZeroCreatorFeeLaunchPayNoPlatformFee() public {
        vm.prank(owner);
        d.factory.setNoCreatorFeeProtocolFeeBps(0);
        address token = _launchWithFee("NCZ", 0);
        assertEq(_protocolBps(token), 0);
        (uint256 platformFee,) = _platformFeeOfBuy(token, 1 ether);
        assertEq(platformFee, 0, "no platform fee on a trade");
    }

    // ---------------------------------------------------------------- trades

    function test_aBuyOnAZeroCreatorFeeMarketPaysExactlyAThousandthToThePlatform() public {
        address token = _launchWithFee("NCT0", 0);
        (uint256 platformFee, uint256 treasuryGain) = _platformFeeOfBuy(token, 1 ether);
        assertEq(platformFee, 0.001 ether, "0.1% of the buy");
        assertEq(treasuryGain, 0.001 ether, "the treasury is owed exactly that");
    }

    function test_aBuyOnACreatorFeeMarketPaysOnePercentToThePlatform() public {
        address token = _launchWithFee("NCT1", 200);
        (uint256 platformFee, uint256 treasuryGain) = _platformFeeOfBuy(token, 1 ether);
        assertEq(platformFee, 0.01 ether, "1% of the buy");
        assertEq(treasuryGain, 0.01 ether, "the treasury is owed exactly that");
    }

    // ---------------------------------------------------------------- the existing launch rules still hold

    function test_aZeroCreatorFeeLaunchStillCannotCarryASocialHandle() public {
        address[] memory recipients = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (recipients[0], shares[0]) = (creatorWallet, 10_000);
        bytes memory withHandle = abi.encode(MarketModule.Config(5_000, 5_000, keccak256("@someone"), recipients, shares));
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("NCS"), _cfg(0, withHandle));
        // Any module config at all is refused on a 0% launch, so holder rewards are impossible too.
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidLaunch.selector);
        d.factory.launch(_token("NCR"), _cfg(0, _lanes(5_000, 5_000)));
    }
}
