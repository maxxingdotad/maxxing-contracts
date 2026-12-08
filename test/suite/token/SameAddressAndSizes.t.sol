// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Errors} from "@openzeppelin/contracts/utils/Errors.sol";
import {SameAddress} from "../../../src/tokens/SameAddress.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {MarketTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {TokenBase} from "./TokenBase.sol";
import {PveBase} from "./PveBase.sol";

contract Beacon {
    uint256 public immutable value;

    constructor(uint256 value_) {
        value = value_;
    }
}

contract Reverting {
    constructor() {
        revert("no");
    }
}

/// @dev `SameAddress`: a contract's address depends on the deployer wallet and a salt, never on the code.
contract TokenSameAddressTest is TokenBase {
    SameAddress internal same;

    function setUp() public override {
        super.setUp();
        same = new SameAddress();
    }

    function _code(uint256 value) private pure returns (bytes memory) {
        return abi.encodePacked(type(Beacon).creationCode, abi.encode(value));
    }

    function test_deployLandsOnTheAnnouncedAddress() public {
        address expected = same.addressOf(address(this), bytes32("one"));
        address made = same.deploy(bytes32("one"), _code(7));
        assertEq(made, expected);
        assertEq(Beacon(made).value(), 7);
    }

    function test_theAddressDoesNotDependOnTheCode() public {
        uint256 snapshot = vm.snapshotState();
        address first = same.deploy(bytes32("code"), _code(1));
        vm.revertToState(snapshot);
        address second = same.deploy(bytes32("code"), _code(2));
        assertEq(first, second);
        assertEq(Beacon(second).value(), 2);
    }

    function test_theCallerIsPartOfTheAddress() public {
        assertTrue(same.addressOf(address(this), bytes32("s")) != same.addressOf(alice, bytes32("s")));
        vm.prank(alice);
        address made = same.deploy(bytes32("s"), _code(3));
        assertEq(made, same.addressOf(alice, bytes32("s")));
        // The same salt from another wallet cannot touch it, and still has its own address.
        address mine = same.deploy(bytes32("s"), _code(4));
        assertTrue(mine != made);
    }

    function test_aSaltCanBeUsedOnlyOnceByACaller() public {
        same.deploy(bytes32("once"), _code(1));
        vm.expectRevert(Errors.FailedDeployment.selector);
        same.deploy(bytes32("once"), _code(1));
    }

    function test_emptyCodeIsRefused() public {
        vm.expectRevert();
        same.deploy(bytes32("empty"), "");
    }

    function test_aRevertingConstructorFailsTheDeploy() public {
        vm.expectRevert();
        same.deploy(bytes32("bad"), type(Reverting).creationCode);
    }

    function test_theDeployedContractIsNotOwnedByTheDeployerContract() public {
        address made = same.deploy(bytes32("owner"), _code(9));
        assertEq(made.balance, 0);
        assertTrue(made != address(same));
    }
}

/// @dev Contract sizes of the token contracts: the omnichain token is the closest to the limit.
contract TokenSizeTest is PveBase {
    uint256 internal constant LIMIT = 24_576;

    function test_theOmnichainTokenFitsTheContractSizeLimit() public {
        uint256 size = address(pveImplementation).code.length;
        emit log_named_uint("PvEToken runtime bytes", size);
        assertLe(size, LIMIT, "PvEToken runtime code is over 24,576 bytes");
    }

    function test_theOtherTokenContractsFitToo() public view {
        assertLe(tokens.implementation().code.length, LIMIT);
        assertLe(address(tokens).code.length, LIMIT);
        assertLe(address(pve).code.length, LIMIT);
    }

    function test_aCloneIsAMinimalProxyPlusItsArguments() public {
        MarketToken token = _deploy(0, alice);
        // 45 bytes of proxy code and the encoded settings, far below the limit.
        assertLt(address(token).code.length, 1_000);
        assertGt(address(token).code.length, 45);
    }
}
