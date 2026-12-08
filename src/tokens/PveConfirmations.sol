// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title PveConfirmations
/// @notice Block confirmations each PvE chain waits for before a message it sends is verified, keyed by LayerZero endpoint id.
/// @dev Values are LayerZero's default ULN302 send configuration on each chain (`getUlnConfig` for an unconfigured app) as of
///      November 2026, taking the largest count any of that chain's pathways uses. A token's bridge configuration is fixed when it
///      is deployed, so these counts never change for it; they must be high enough that a chain which reorganizes recent blocks
///      cannot have a burn counted before it is final. Every EVM chain and the Solana program use the same table, so both ends of a
///      pathway agree. X Layer's defaults on most pathways are placeholders (225,000 blocks, or a verifier that never signs); 20 is
///      the count of its one working pathway.
library PveConfirmations {
    /// @notice The block confirmations of the chain with endpoint id `eid`.
    /// @param eid The LayerZero endpoint id.
    /// @return Block confirmations, or zero when the chain is not in the table (for example a testnet).
    function forChain(uint32 eid) internal pure returns (uint64) {
        if (eid == 30_101) return 15; // Ethereum
        if (eid == 30_102) return 20; // BNB Chain
        if (eid == 30_106) return 12; // Avalanche
        if (eid == 30_109) return 512; // Polygon
        if (eid == 30_168) return 32; // Solana
        if (eid == 30_184) return 10; // Base
        if (eid == 30_274) return 20; // X Layer
        if (eid == 30_319) return 20; // World Chain
        if (eid == 30_339) return 20; // Ink
        if (eid == 30_367) return 1; // HyperEVM, final in one block
        if (eid == 30_390) return 4; // Monad
        if (eid == 30_416) return 5; // Robinhood
        if (eid == 30_417) return 5; // Arc
        return 0;
    }
}
