// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {PveChains} from "../../../script/pve/PveChains.sol";
import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {PveConfirmations} from "../../../src/tokens/PveConfirmations.sol";
import {PvEToken} from "../../../src/tokens/PvEToken.sol";
import {PveTokenDeployer} from "../../../src/tokens/PveTokenDeployer.sol";
import {SameAddress} from "../../../src/tokens/SameAddress.sol";
import {ILzEndpointExtra, ILzLibrary, OmniBridge} from "./OmniBridge.sol";

/// @dev The deploy and the launch of one coin on Ethereum, Base and Robinhood Chain, each on a fork with the chain's real LayerZero
///      endpoint and message libraries.
contract OmniLaunchTest is OmniBridge {
    // ---------------------------------------------------------------- one deployer address everywhere

    function test_theRealDeployGivesTheOmnichainDeployerOneAddressOnAllThreeChains() public {
        address first = address(deps[ETH].pveTokens);
        assertTrue(first != address(0), "the omnichain deployer exists");
        // The deployer sits at the CREATE3 place of the shared same-address contract, which has one address because it is made with
        // CREATE2 from this deployer account and a fixed salt.
        address sameAddress =
            vm.computeCreate2Address(keccak256("MAXXING_SAME_ADDRESS"), keccak256(type(SameAddress).creationCode), address(this));
        bytes32 salt = keccak256(abi.encode("MAXXING_PVE_TOKEN_DEPLOYER", "2"));
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            assertEq(address(deps[i].pveTokens), first, "same deployer address on every chain");
            assertGt(address(deps[i].pveTokens).code.length, 0);
            assertGt(sameAddress.code.length, 0, "the same-address contract exists");
            assertEq(SameAddress(sameAddress).addressOf(address(this), salt), first, "it is where the same-address contract puts it");
            assertEq(block.chainid, nets[i].chainId);
            assertEq(ILayerZeroEndpointV2(nets[i].endpoint).eid(), nets[i].eid, "the endpoint belongs to this chain");
        }
    }

    function test_eachChainsDeployerHoldsTheRouteThePveTableNames() public {
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            PveTokenDeployer pve = deps[i].pveTokens;
            uint32 eid = nets[i].eid;
            assertEq(pve.endpoint(), PveChains.endpointOf(nets[i].chainId));
            assertEq(pve.sendLibrary(), PveChains.sendLibrary(eid));
            assertEq(pve.receiveLibrary(), PveChains.receiveLibrary(eid));
            assertEq(pve.executor(), PveChains.executor(eid));
            assertEq(pve.confirmations(), PveConfirmations.forChain(eid));
            assertEq(pve.verifierThreshold(), 2);
            assertEq(pve.factory(), address(deps[i].factory));
            assertEq(pve.bridgeFeeTo(), treasury);
            assertEq(PvEToken(pve.implementation()).bridgeFeeTo(), treasury);
            // The endpoint knows both libraries of the route.
            assertTrue(ILayerZeroEndpointV2(nets[i].endpoint).isRegisteredLibrary(pve.sendLibrary()), "send library registered");
            assertTrue(ILayerZeroEndpointV2(nets[i].endpoint).isRegisteredLibrary(pve.receiveLibrary()), "receive library registered");
            assertGt(pve.executor().code.length, 0, "executor has code");
        }
    }

    // ---------------------------------------------------------------- the launch of one coin

    function test_oneCoinHasTheSameAddressOnAllThreeChains() public {
        address predicted = _predict(ETH, COIN_SYMBOL, COIN_FEE);
        assertEq(coin, predicted, "the launched address is the predicted one");
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            assertEq(_predict(i, COIN_SYMBOL, COIN_FEE), coin, "every chain predicts the same address");
            assertGt(coin.code.length, 0, "the coin exists on this chain");
            assertEq(deps[i].marketCore.market(coin).token, coin, "the market is registered on this chain");
            assertEq(deps[i].marketCore.market(coin).creator, creator);
            assertEq(deps[i].marketCore.market(coin).typeId, TypeIds.OMNICHAIN);
            assertEq(deps[i].marketCore.market(coin).projectFeeBps, COIN_FEE);
            assertEq(deps[i].marketCore.market(coin).marketId, marketIds[i]);
            PvEToken t = PvEToken(coin);
            assertEq(t.name(), "Test Token");
            assertEq(t.symbol(), COIN_SYMBOL);
            assertEq(t.decimals(), 18);
            assertEq(t.features(), 3, "rewards and votes");
        }
    }

    function test_theCoinsAddressDependsOnTheCreatorAndTheFeeButNotOnTheChain() public {
        assertTrue(_predict(ETH, COIN_SYMBOL, 100) != coin, "another fee is another coin");
        assertEq(_predict(RH, COIN_SYMBOL, 100), _predict(BASE, COIN_SYMBOL, 100));
        assertTrue(_predict(ETH, "OTHER", COIN_FEE) != coin, "another symbol is another coin");
    }

    function test_eachChainsPoolHoldsExactlyOneBillionAndTheCoinReportsThreeBillion() public {
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            PvEToken t = PvEToken(coin);
            // The position's liquidity is rounded down, so a few wei of the supply stay with the adapter, not in the pool.
            uint256 inPool = t.balanceOf(nets[i].poolManager);
            uint256 inAdapter = t.balanceOf(address(deps[i].adapter));
            assertEq(inPool + inAdapter, TOTAL_SUPPLY, "the whole local supply is in the pool or the adapter's rounding dust");
            assertLe(inAdapter, 1e6, "rounding dust only");
            assertGe(inPool, TOTAL_SUPPLY - 1e6, "the pool holds the local supply but for rounding dust");
            assertEq(t.localSupply(), TOTAL_SUPPLY, "tokens that exist on this chain");
            assertEq(t.totalSupply(), 3 * TOTAL_SUPPLY, "coin-wide supply");
            assertEq(t.localCap(), 3 * TOTAL_SUPPLY);
            assertEq(t.chainCount(), 3);
            assertEq(t.burned(), 0);
            // The position starts exactly at the launch price, so no liquidity is in range until the first buy.
            assertGt(_poolSqrtPrice(i), 0, "the pool is initialised");
        }
        _assertSupply(0);
    }

    function test_peersAreEachOtherAndTheBridgeCanNoLongerBeChanged() public {
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            PvEToken t = PvEToken(coin);
            for (uint256 j; j < CHAINS; ++j) {
                if (j == i) {
                    assertEq(t.peers(nets[j].eid), bytes32(0), "no peer for its own chain");
                } else {
                    assertEq(t.peers(nets[j].eid), _addr(coin), "the peer on another chain is the coin itself");
                }
            }
            assertEq(t.owner(), address(0), "no owner");
            assertEq(ILzEndpointExtra(nets[i].endpoint).delegates(coin), address(0), "no LayerZero delegate");
            // Enforced delivery gas for a plain send to each peer: type-3 option, executor lzReceive gas of 500,000.
            bytes memory gasOption = abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), uint128(500_000));
            for (uint256 j; j < CHAINS; ++j) {
                if (j == i) continue;
                assertEq(t.enforcedOptions(nets[j].eid, 1), gasOption, "enforced delivery gas");
            }
        }
    }

    function test_theCoinsLayerZeroConfigOnEachPathwayIsWhatThePveTablePins() public {
        for (uint256 i; i < CHAINS; ++i) {
            for (uint256 j; j < CHAINS; ++j) {
                if (j != i) _assertPathway(i, j);
            }
        }
    }

    /// @dev The pathway from chain `i` to chain `j` on both ends: libraries, executor, verifiers and confirmations.
    function _assertPathway(uint256 i, uint256 j) private {
        _use(i);
        uint32 local = nets[i].eid;
        uint32 remote = nets[j].eid;
        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(nets[i].endpoint);
        address[] memory verifiers = PveChains.verifiers(local, remote);
        assertEq(verifiers.length, 4);

        // Sending from i to j.
        address sendLib = endpoint.getSendLibrary(coin, remote);
        assertEq(sendLib, PveChains.sendLibrary(local), "send library");
        assertFalse(endpoint.isDefaultSendLibrary(coin, remote), "the send library is pinned, not LayerZero's default");
        PveTokenDeployer.ExecutorConfig memory exec =
            abi.decode(ILzLibrary(sendLib).getConfig(remote, coin, 1), (PveTokenDeployer.ExecutorConfig));
        assertEq(exec.executor, PveChains.executor(local), "executor");
        assertEq(exec.maxMessageSize, PveChains.messageCap(remote), "message cap");
        PveTokenDeployer.UlnConfig memory sendUln = abi.decode(ILzLibrary(sendLib).getConfig(remote, coin, 2), (PveTokenDeployer.UlnConfig));
        _assertUln(sendUln, PveConfirmations.forChain(local), verifiers, "send");

        // Receiving on i from j.
        (address receiveLib, bool isDefault) = endpoint.getReceiveLibrary(coin, remote);
        assertEq(receiveLib, PveChains.receiveLibrary(local), "receive library");
        assertFalse(isDefault, "the receive library is pinned, not LayerZero's default");
        PveTokenDeployer.UlnConfig memory receiveUln =
            abi.decode(ILzLibrary(receiveLib).getConfig(remote, coin, 2), (PveTokenDeployer.UlnConfig));
        _assertUln(receiveUln, PveConfirmations.forChain(remote), verifiers, "receive");
    }

    function _assertUln(PveTokenDeployer.UlnConfig memory uln, uint64 confirmations, address[] memory verifiers, string memory side)
        private
        pure
    {
        assertEq(uln.confirmations, confirmations, string.concat(side, " confirmations"));
        assertEq(uln.requiredDVNs.length, 0, string.concat(side, ": no single verifier is required"));
        assertEq(uln.optionalDVNCount, 4, string.concat(side, ": four verifiers"));
        assertEq(uln.optionalDVNThreshold, PveChains.verifierThreshold(), string.concat(side, ": threshold"));
        assertEq(uln.optionalDVNs.length, verifiers.length);
        for (uint256 k; k < verifiers.length; ++k) {
            assertEq(uln.optionalDVNs[k], verifiers[k], string.concat(side, ": verifier"));
        }
    }

    function test_everyVerifierOfEveryPathwayIsAContractOnItsChain() public {
        for (uint256 i; i < CHAINS; ++i) {
            _use(i);
            address[] memory verifiers = PveChains.verifiers(nets[i].eid, 0);
            for (uint256 k; k < verifiers.length; ++k) {
                assertGt(verifiers[k].code.length, 0, "a verifier has no code");
            }
        }
    }

    // ---------------------------------------------------------------- the factory signer's approval is per chain

    function test_anApprovalForOneChainDoesNotLaunchOnAnotherChain() public {
        Req memory onEth = _request(ETH, "OMN2", COIN_FEE, _lanes(5_000, 5_000));
        bytes memory ethApproval = _approval(ETH, onEth);
        Req memory onBase = _request(BASE, "OMN2", COIN_FEE, _lanes(5_000, 5_000));
        _use(BASE);
        vm.prank(creator);
        vm.expectRevert(LaunchFactory.InvalidPeerSignature.selector);
        deps[BASE].factory.launchPve(onBase.tc, onBase.cfg, onBase.peerEids, onBase.peers, onBase.deadline, ethApproval);
        // With its own approval Base launches, and the address is the one Ethereum predicts.
        (address token,) = _submit(BASE, onBase, _approval(BASE, onBase));
        assertEq(token, _predict(ETH, "OMN2", COIN_FEE));
    }

    function test_aLaunchNamingWrongPeersIsRefusedByTheRealDeployer() public {
        // Base's launch names a peer on Ethereum that is not the coin's own address: the deployer refuses it (the bridge is frozen
        // at launch, so a wrong peer could never be fixed).
        Req memory r = _request(BASE, "OMN3", COIN_FEE, _lanes(5_000, 5_000));
        r.peers[0] = _addr(makeAddr("not the coin"));
        bytes memory approval = _approval(BASE, r);
        _use(BASE);
        vm.prank(creator);
        vm.expectRevert(PveTokenDeployer.InvalidConfig.selector);
        deps[BASE].factory.launchPve(r.tc, r.cfg, r.peerEids, r.peers, r.deadline, approval);
    }
}
