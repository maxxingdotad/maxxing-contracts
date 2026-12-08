// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PveRoutes} from "./PveRoutes.sol";

/// @title PveChains
/// @notice The chains a PvE coin may pick from. A coin spans 2 or more of them; the app sets the most.
/// @dev Solana is a LayerZero peer only. Its program lives in the other repo. Every EVM chain has a route in `PveRoutes`,
///      so `pinMessaging` works on all of them. HyperEVM, X Layer and Elysium are not PvE chains: HyperEVM's 3M-gas small blocks
///      cannot hold a launch that wires more than one peer, X Layer has no deployment, and Elysium has no LayerZero endpoint.
library PveChains {
    uint32 internal constant ETHEREUM = 30_101;
    uint32 internal constant BSC = 30_102;
    uint32 internal constant AVALANCHE = 30_106;
    uint32 internal constant POLYGON = 30_109;
    uint32 internal constant SOLANA = 30_168;
    uint32 internal constant BASE = 30_184;
    uint32 internal constant WORLDCHAIN = 30_319;
    uint32 internal constant INK = 30_339;
    uint32 internal constant MONAD = 30_390;
    uint32 internal constant ROBINHOOD = 30_416;
    uint32 internal constant ARC = 30_417;

    /// @dev LayerZero V2 endpoints, from LayerZero's deployment registry and checked on each chain: code is present and `eid()`
    ///      returns that chain's endpoint id. Ethereum, BNB, Avalanche, Polygon and Base share `ENDPOINT_V2`.
    ///      World Chain, Monad, Robinhood and Arc share `ENDPOINT_V2_B`. Ink has its own.
    address internal constant ENDPOINT_V2 = 0x1a44076050125825900e736c501f859c50fE728c;
    address internal constant ENDPOINT_V2_B = 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B;
    /// @dev Robinhood's endpoint is the shared `ENDPOINT_V2_B`. Kept under its old name for callers that already use it.
    address internal constant ROBINHOOD_ENDPOINT_V2 = ENDPOINT_V2_B;
    address internal constant INK_ENDPOINT_V2 = 0xca29f3A6f966Cb2fc0dE625F8f325c0C46dbE958;

    /// @notice LayerZero endpoint id for an EVM `chainId`, or zero when that chain is not a PvE chain.
    function eidOf(uint256 chainId) internal pure returns (uint32) {
        if (chainId == 1) return ETHEREUM;
        if (chainId == 56) return BSC;
        if (chainId == 137) return POLYGON;
        if (chainId == 143) return MONAD;
        if (chainId == 480) return WORLDCHAIN;
        if (chainId == 4663) return ROBINHOOD;
        if (chainId == 5042) return ARC;
        if (chainId == 8453) return BASE;
        if (chainId == 43114) return AVALANCHE;
        if (chainId == 57073) return INK;
        return 0;
    }

    /// @notice True for every endpoint id a creator may name, including Solana.
    function isCatalog(uint32 eid) internal pure returns (bool) {
        return eid == ETHEREUM || eid == BSC || eid == AVALANCHE || eid == POLYGON || eid == SOLANA || eid == BASE
            || eid == WORLDCHAIN || eid == INK || eid == MONAD || eid == ROBINHOOD || eid == ARC;
    }

    /// @notice LayerZero V2 endpoint for an EVM `chainId`, or zero when PvE is not deployed on that chain.
    function endpointOf(uint256 chainId) internal pure returns (address) {
        if (chainId == 57073) return INK_ENDPOINT_V2;
        if (chainId == 480 || chainId == 143 || chainId == 4663 || chainId == 5042) return ENDPOINT_V2_B;
        if (eidOf(chainId) != 0) return ENDPOINT_V2;
        return address(0);
    }

    /// @notice Send library of the chain with endpoint id `local`. From `PveRoutes`, which is generated from LayerZero's registry.
    function sendLibrary(uint32 local) internal pure returns (address) {
        return PveRoutes.route(local).sendLibrary;
    }

    /// @notice Receive library of the chain with endpoint id `local`.
    function receiveLibrary(uint32 local) internal pure returns (address) {
        return PveRoutes.route(local).receiveLibrary;
    }

    /// @notice Executor that delivers a message on the chain with endpoint id `local`.
    function executor(uint32 local) internal pure returns (address) {
        return PveRoutes.route(local).executor;
    }

    /// @notice Largest message the executor will carry. Solana's cap is 256 bytes. Every EVM peer allows 10,000.
    function messageCap(uint32 remote) internal pure returns (uint32) {
        if (remote == SOLANA) return 256;
        return 10_000;
    }

    /// @notice Companies that may confirm a route, as their contracts on `local`, in ascending address order.
    /// @dev Any 2 must agree. Every chain has the same four companies (Horizen, LayerZero Labs, Canary, Nethermind), so every route
    ///      uses all four. The addresses are the contracts on `local`, because that chain does the confirming. `remote` only names
    ///      the far end and may be Solana.
    function verifiers(uint32 local, uint32) internal pure returns (address[] memory out) {
        PveRoutes.Route memory route = PveRoutes.route(local);
        out = new address[](4);
        for (uint256 i; i < 4; ++i) {
            out[i] = route.shared[i];
        }
        // The endpoint refuses a verifier list that is not strictly ascending.
        for (uint256 i = 1; i < out.length; ++i) {
            address current = out[i];
            uint256 j = i;
            while (j > 0 && out[j - 1] > current) {
                out[j] = out[j - 1];
                --j;
            }
            out[j] = current;
        }
    }

    /// @notice How many of the companies from `verifiers` must agree before a message is delivered.
    /// @dev 2 of 4 here. A testnet profile swaps this whole file for a table with fewer companies and a lower threshold.
    function verifierThreshold() internal pure returns (uint8) {
        return 2;
    }
}
