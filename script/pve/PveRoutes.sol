// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PveChains} from "./PveChains.sol";

/// @title PveRoutes
/// @notice The LayerZero route of every chain a PvE coin can launch on: endpoint, send and receive libraries, executor, and verifiers.
/// @dev Kept by hand from LayerZero's deployment registry; no script generates or compares it. Each row is checked against its own
///      chain when that chain is deployed: `Deploy.s.sol` refuses a row whose endpoint has no code or reports another chain's
///      endpoint id, whose libraries are not registered with the endpoint, or whose executor or verifiers have no code. A fork
///      rehearsal of a chain (`script/fork-rehearsal.sh`) runs the same checks before the real deploy.
///      `shared` are the four verifier companies every chain has (Horizen, LayerZero Labs, Canary, Nethermind). Their order differs
///      between rows and carries no meaning: `PveChains.verifiers` sorts them by address before they are used.
library PveRoutes {
    /// @notice The LayerZero route to one chain: endpoint, libraries and verifiers.
    struct Route {
        address endpoint;
        address sendLibrary;
        address receiveLibrary;
        address executor;
        address[4] shared;
    }

    /// @notice No route is defined for this chain.
    error UnknownRoute();

    /// @notice The route of the chain with LayerZero endpoint id `local`. Reverts for any chain that has none, including Solana.
    function route(uint32 local) internal pure returns (Route memory) {
        if (local == PveChains.ETHEREUM) {
            return Route({
                endpoint: 0x1a44076050125825900e736c501f859c50fE728c,
                sendLibrary: 0xbB2Ea70C9E858123480642Cf96acbcCE1372dCe1,
                receiveLibrary: 0xc02Ab410f0734EFa3F14628780e6e695156024C2,
                executor: 0x173272739Bd7Aa6e4e214714048a9fE699453059,
                shared: [0x380275805876Ff19055EA900CDb2B46a94ecF20D, 0x589dEDbD617e0CBcB916A9223F4d1300c294236b, 0xa4fE5A5B9A846458a70Cd0748228aED3bF65c2cd, 0xa59BA433ac34D2927232918Ef5B2eaAfcF130BA5]
            });
        }
        if (local == PveChains.BSC) {
            return Route({
                endpoint: 0x1a44076050125825900e736c501f859c50fE728c,
                sendLibrary: 0x9F8C645f2D0b2159767Bd6E0839DE4BE49e823DE,
                receiveLibrary: 0xB217266c3A98C8B2709Ee26836C98cf12f6cCEC1,
                executor: 0x3ebD570ed38B1b3b4BC886999fcF507e9D584859,
                shared: [0x247624e2143504730aeC22912ed41F092498bEf2, 0xfD6865c841c2d64565562fCc7e05e619A30615f0, 0xfA9bA83C102283958B997Adc8B44ED3A3CdB5dDa, 0x31F748a368a893Bdb5aBB67ec95F232507601A73]
            });
        }
        if (local == PveChains.AVALANCHE) {
            return Route({
                endpoint: 0x1a44076050125825900e736c501f859c50fE728c,
                sendLibrary: 0x197D1333DEA5Fe0D6600E9b396c7f1B1cFCc558a,
                receiveLibrary: 0xbf3521d309642FA9B1c91A08609505BA09752c61,
                executor: 0x90E595783E43eb89fF07f63d27B8430e6B44bD9c,
                shared: [0x07C05EaB7716AcB6f83ebF6268F8EECDA8892Ba1, 0x962F502A63F5FBeB44DC9ab932122648E8352959, 0xcC49E6fca014c77E1Eb604351cc1E08C84511760, 0xa59BA433ac34D2927232918Ef5B2eaAfcF130BA5]
            });
        }
        if (local == PveChains.POLYGON) {
            return Route({
                endpoint: 0x1a44076050125825900e736c501f859c50fE728c,
                sendLibrary: 0x6c26c61a97006888ea9E4FA36584c7df57Cd9dA3,
                receiveLibrary: 0x1322871e4ab09Bc7f5717189434f97bBD9546e95,
                executor: 0xCd3F213AD101472e1713C72B1697E727C803885b,
                shared: [0x25e0e650a78e6304A3983Fc4b7Ffc6544b1bEea6, 0x23DE2FE932d9043291f870324B74F820e11dc81A, 0x13feb7234Ff60A97af04477d6421415766753Ba3, 0x31F748a368a893Bdb5aBB67ec95F232507601A73]
            });
        }
        if (local == PveChains.BASE) {
            return Route({
                endpoint: 0x1a44076050125825900e736c501f859c50fE728c,
                sendLibrary: 0xB5320B0B3a13cC860893E2Bd79FCd7e13484Dda2,
                receiveLibrary: 0xc70AB6f32772f59fBfc23889Caf4Ba3376C84bAf,
                executor: 0x2CCA08ae69E0C44b18a57Ab2A87644234dAebaE4,
                shared: [0xa7b5189bcA84Cd304D8553977c7C614329750d99, 0x9e059a54699a285714207b43B055483E78FAac25, 0x554833698Ae0FB22ECC90B01222903fD62CA4B47, 0xcd37CA043f8479064e10635020c65FfC005d36f6]
            });
        }
        if (local == PveChains.WORLDCHAIN) {
            return Route({
                endpoint: 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B,
                sendLibrary: 0xC39161c743D0307EB9BCc9FEF03eeb9Dc4802de7,
                receiveLibrary: 0xe1844c5D63a9543023008D332Bd3d2e6f1FE1043,
                executor: 0xcCE466a522984415bC91338c232d98869193D46e,
                shared: [0x95729Ea44326f8adD8A9b1d987279DBdC1DD3dFf, 0x6788f52439ACA6BFF597d3eeC2DC9a44B8FEE842, 0xe9C24dD582e37FAACa7d44c799530688DE92Da73, 0xDd7B5E1dB4AaFd5C8EC3b764eFB8ed265Aa5445B]
            });
        }
        if (local == PveChains.INK) {
            return Route({
                endpoint: 0xca29f3A6f966Cb2fc0dE625F8f325c0C46dbE958,
                sendLibrary: 0x76111DE813F83AAAdBD62773Bf41247634e2319a,
                receiveLibrary: 0x473132bb594caEF281c68718F4541f73FE14Dc89,
                executor: 0xFEbCF17b11376C724AB5a5229803C6e838b6eAe5,
                shared: [0x395B14700812cccC38b8e64F0a06ce2045FE9bA3, 0x174F2bA26f8ADeAfA82663bcf908288d5DbCa649, 0x1E4CE74ccf5498B19900649D9196e64BAb592451, 0xDd7B5E1dB4AaFd5C8EC3b764eFB8ed265Aa5445B]
            });
        }
        if (local == PveChains.MONAD) {
            return Route({
                endpoint: 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B,
                sendLibrary: 0xC39161c743D0307EB9BCc9FEF03eeb9Dc4802de7,
                receiveLibrary: 0xe1844c5D63a9543023008D332Bd3d2e6f1FE1043,
                executor: 0x4208D6E27538189bB48E603D6123A94b8Abe0A0b,
                shared: [0xdCdd4628F858b45260C31D6ad076bD2C3D3c2f73, 0x282b3386571f7f794450d5789911a9804FA346b4, 0x493626C5D852B9B187a9eb709D0b0978a3877238, 0xaCDe1f22EEAb249d3ca6Ba8805C8fEe9f52a16e7]
            });
        }
        if (local == PveChains.ROBINHOOD) {
            return Route({
                endpoint: 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B,
                sendLibrary: 0xC39161c743D0307EB9BCc9FEF03eeb9Dc4802de7,
                receiveLibrary: 0xe1844c5D63a9543023008D332Bd3d2e6f1FE1043,
                executor: 0x4208D6E27538189bB48E603D6123A94b8Abe0A0b,
                shared: [0x1258A278519c7f4bd997a9c3BFd4Aa802a028D89, 0xd01ae6905d48315f7bE10C7330aeCF8360Ef5b12, 0x8D77D35604A9f37f488E41D1d916b2A0088F82Dd, 0x0Ffe02DF012299A370D5dd69298A5826EAcaFdF8]
            });
        }
        if (local == PveChains.ARC) {
            return Route({
                endpoint: 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B,
                sendLibrary: 0xC39161c743D0307EB9BCc9FEF03eeb9Dc4802de7,
                receiveLibrary: 0xe1844c5D63a9543023008D332Bd3d2e6f1FE1043,
                executor: 0x4208D6E27538189bB48E603D6123A94b8Abe0A0b,
                shared: [0xd36246C322Ee102A2203bCA9cafb84c179D306F6, 0xa2447e5B58D357c49Bf74B50B14421e6A100e525, 0xaCDe1f22EEAb249d3ca6Ba8805C8fEe9f52a16e7, 0x9E0E95Ede70F680f74480b510FF9f45C70e3da80]
            });
        }
        revert UnknownRoute();
    }
}
