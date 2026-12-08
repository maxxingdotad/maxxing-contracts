// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MaxxingBase} from "../MaxxingBase.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {MarketTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {TokenFeatures} from "../../../src/tokens/RewardBase.sol";

/// @dev Fixture of the token tests that need no launch. It deploys a token deployer whose factory is the test contract itself, with
///      named stand-ins for every protocol address, so a test can act as the factory, the module and the takeover contract.
///      It does not run the protocol deploy: tests that need a launched market use `MaxxingBase.setUp` directly.
abstract contract TokenBase is MaxxingBase {
    uint8 internal constant REWARDS = TokenFeatures.REWARDS;
    uint8 internal constant VOTES = TokenFeatures.VOTES;
    uint8 internal constant ESCROW = TokenFeatures.ESCROW_STREAM;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 internal constant MIN_INDEX = 10_000e18;
    /// @dev 2^74 wei, about 18,889 tokens: above the holder-list minimum, and a power of two so reward shares divide exactly.
    uint256 internal constant UNIT = 2 ** 74;

    MarketTokenDeployer internal tokens;
    address internal tAdapter = makeAddr("t adapter");
    address internal tPoolManager = makeAddr("t pool manager");
    address internal tHook = makeAddr("t hook");
    address internal tLedger = makeAddr("t ledger");
    address internal tRouter = makeAddr("t router");
    address internal tTakeover = makeAddr("t takeover");
    address internal tModule = makeAddr("t module");
    address internal dave = makeAddr("dave");

    /// @dev The test contract is the token's factory. The protocol deploy is skipped.
    function setUp() public virtual override {
        tokens = new MarketTokenDeployer(address(this), tAdapter, tPoolManager, tHook, tLedger, tRouter, tTakeover);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.roll(vm.getBlockNumber() + 10);
    }

    function _deploy(uint8 features, address recipient) internal returns (MarketToken) {
        return _deployNamed("Test Token", "TEST", "ipfs://meta", features, recipient, bytes32(0));
    }

    function _deployNamed(string memory name, string memory symbol, string memory uri, uint8 features, address recipient, bytes32 salt)
        internal
        returns (MarketToken)
    {
        return MarketToken(tokens.deployToken(name, symbol, recipient, TOTAL_SUPPLY, abi.encode(features, uri, salt)));
    }

    /// @dev A token whose whole supply sits with the adapter stand-in (as at a real launch) and whose module is `tModule`.
    function _market(uint8 features) internal returns (MarketToken token) {
        token = _deploy(features, tAdapter);
        token.setModule(tModule);
    }

    /// @dev Moves `amount` out of the adapter stand-in to `to`, like a buy does.
    function _give(MarketToken token, address to, uint256 amount) internal {
        vm.prank(tAdapter);
        token.transfer(to, amount);
    }

    function _distribute(MarketToken token, uint8 stream, uint256 amount) internal returns (bool) {
        vm.prank(tModule);
        return token.distribute(stream, amount);
    }

    /// @dev Next second, so tokens received earlier are no longer "fresh".
    function _later() internal {
        _skip(1);
    }
}
