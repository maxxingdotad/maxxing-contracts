// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LaunchFactory} from "../src/core/LaunchFactory.sol";
import {MarketCore} from "../src/core/MarketCore.sol";
import {TypeIds} from "../src/libraries/TypeIds.sol";
import {MaxxingRouter} from "../src/market/MaxxingRouter.sol";
import {MarketModule} from "../src/modules/MarketModule.sol";

/// @notice Real transactions against a deployment: launches a market whose creator fee goes half to a creator wallet and half to holders, and trades it in all four
///         swap shapes, so the fee jobs that ride inside trades run too.
///         Two runs: without TOKEN it launches (with the creator's first buy) and prints TOKEN; with TOKEN it trades. The launch second
///         takes only the creator's own first buy (MaxxingHook Block0Closed), and a wallet estimates gas against the latest block, so
///         the trades go in a later run, once a block has passed (fork-rehearsal.sh mines one between the two).
contract Rehearse is Script {
    function run() external {
        MaxxingRouter router = MaxxingRouter(payable(vm.envAddress("MAXXING_ROUTER")));
        MarketCore core = MarketCore(vm.envAddress("MARKET_CORE"));
        uint256 key = vm.envUint("PRIVATE_KEY");
        address me = vm.addr(key);
        address launched = vm.envOr("TOKEN", address(0));
        if (launched != address(0)) return _trade(router, core, key, me, launched);

        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (me, 10_000);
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
            _startCap(),
            bytes32(0)
        );

        vm.startBroadcast(key);
        (address token,, uint256 firstBuy) = router.launchAndBuy{value: 0.1 ether}(
            LaunchFactory.TokenConfig("Rehearsal", "RHS", ""), config, 0.1 ether, 1, block.timestamp + 600, address(0)
        );
        vm.stopBroadcast();
        console2.log("TOKEN", token);
        console2.log("first buy tokens", firstBuy);
        require(ERC20(token).balanceOf(me) == firstBuy, "the first buy did not reach the creator");
    }

    /// @dev Buys and sells in all four shapes, enough volume for the market's fee jobs to run inside some of the trades.
    function _trade(MaxxingRouter router, MarketCore core, uint256 key, address me, address token) private {
        uint256 deadline = block.timestamp + 600;
        vm.startBroadcast(key);
        for (uint256 i; i < 6; ++i) {
            router.buyExactInput{value: 0.05 ether}(token, 0.05 ether, 1, me, deadline, address(0));
        }
        uint256 held = ERC20(token).balanceOf(me);
        router.buyExactOutput{value: 0.5 ether}(token, held / 20, 0.5 ether, me, deadline, address(0));
        ERC20(token).approve(address(router), type(uint256).max);
        router.sellExactInput(token, held / 4, 1, me, deadline);
        router.sellExactOutput(token, 0.01 ether, held / 2, me, deadline);
        vm.stopBroadcast();

        address module = core.market(token).module;
        console2.log("balance", ERC20(token).balanceOf(me));
        console2.log("module quote balance", module.balance);
        console2.log("supply", ERC20(token).totalSupply());
        require(ERC20(token).balanceOf(me) != 0, "the trades left the trader with nothing");
    }

    /// @dev The start cap, in wei of the native coin: `START_CAP` when set, else 1.689 of the coin. A launch states its start cap,
    ///      as the app does; the rehearsal never takes a price from the fork's pools.
    function _startCap() private view returns (bytes memory) {
        return abi.encode(vm.envOr("START_CAP", uint256(1.689 ether)));
    }
}
