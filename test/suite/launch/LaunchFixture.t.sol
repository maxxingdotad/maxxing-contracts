// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MaxxingBase} from "../MaxxingBase.sol";

/// @dev Checks that the fixture deploys and a plain market launches.
contract LaunchFixtureTest is MaxxingBase {
    function test_plainLaunchRegistersTheMarket() public {
        address token = _launchPlain("FIX");
        assertEq(d.marketCore.market(token).quote, address(0));
    }
}
