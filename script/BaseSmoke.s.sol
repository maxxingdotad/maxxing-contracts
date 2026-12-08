// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LaunchFactory} from "../src/core/LaunchFactory.sol";
import {MarketCore} from "../src/core/MarketCore.sol";
import {TypeIds} from "../src/libraries/TypeIds.sol";
import {CreatorLock, CreatorLockBox} from "../src/market/CreatorLock.sol";
import {MaxxingRouter} from "../src/market/MaxxingRouter.sol";
import {MarketModule} from "../src/modules/MarketModule.sol";

/// @notice Minimal live smoke script for Base / testnet verification: a dollar-quoted holder-rewards market with a locked,
///         vesting creator buy.
contract BaseSmoke is Script {
    bytes32 private constant ADAPTER = keccak256("MAXXING_V4_ADAPTER");

    function run() external {
        uint256 key = vm.envUint("PRIVATE_KEY");
        address me = vm.addr(key);
        MarketCore core = MarketCore(vm.envAddress("MARKET_CORE"));
        MaxxingRouter router = MaxxingRouter(payable(vm.envAddress("MAXXING_ROUTER")));
        CreatorLock creatorLock = CreatorLock(vm.envAddress("CREATOR_LOCK"));
        address dollar = vm.envAddress("USD_ASSET");
        // The start cap in the dollar's base units: `START_CAP` when set, else 10,000 of a 6-decimal dollar.
        uint256 startCap = vm.envOr("START_CAP", uint256(10_000e6));

        bytes memory holdersCfg = abi.encode(MarketModule.Config(0, 10_000, bytes32(0), new address[](0), new uint16[](0)));
        LaunchFactory.LaunchConfig memory cfg = LaunchFactory.LaunchConfig(
            dollar, 200, TypeIds.UNIFIED, ADAPTER, 3_000 ether, address(0), "", holdersCfg, 180, 120, abi.encode(startCap), bytes32(0)
        );

        vm.startBroadcast(key);
        ERC20(dollar).approve(address(router), type(uint256).max);
        (address token, uint256 spent, uint256 got) = router.launchAndBuy(
            LaunchFactory.TokenConfig("Smoke Test", "SMOKE", "ipfs://smoke"), cfg, 100e6, 1, block.timestamp + 1 hours, address(0)
        );
        vm.stopBroadcast();

        CreatorLockBox box = CreatorLockBox(payable(creatorLock.boxFor(token)));
        console2.log("TOKEN", token);
        console2.log("LOCK_BOX", address(box));
        console2.log("spent, got", spent, got);
        console2.log("module", core.market(token).module);
        console2.log("creator", me);
        require(ERC20(token).balanceOf(address(box)) == got, "the locked buy did not reach the lock box");
    }
}
