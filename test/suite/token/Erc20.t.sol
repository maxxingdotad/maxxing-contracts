// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ERC20PermitUpgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {MarketToken} from "../../../src/tokens/MarketToken.sol";
import {MarketTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {TokenBase} from "./TokenBase.sol";

/// @dev ERC-20 behaviour of a market token, its metadata read from the clone's code, permit and burn.
contract TokenErc20Test is TokenBase {
    bytes32 private constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    // ---------------------------------------------------------------- metadata

    function test_nameSymbolAndUriComeFromTheCloneArguments() public {
        MarketToken token = _deployNamed("Moon Cat", "MCAT", "ipfs://bafy123", 0, alice, bytes32(0));
        assertEq(token.name(), "Moon Cat");
        assertEq(token.symbol(), "MCAT");
        assertEq(token.contractURI(), "ipfs://bafy123");
        assertEq(token.decimals(), 18);
    }

    function test_emptyMetadataReadsBackEmpty() public {
        MarketToken token = _deployNamed("", "", "", 0, alice, bytes32(0));
        assertEq(token.name(), "");
        assertEq(token.symbol(), "");
        assertEq(token.contractURI(), "");
    }

    function test_longMetadataReadsBackWhole() public {
        string memory name = _repeat("N", 1_000);
        string memory symbol = _repeat("S", 300);
        string memory uri = _repeat("u", tokens.MAX_CONTRACT_URI_BYTES());
        MarketToken token = _deployNamed(name, symbol, uri, REWARDS | VOTES, alice, bytes32(0));
        assertEq(token.name(), name);
        assertEq(token.symbol(), symbol);
        assertEq(token.contractURI(), uri);
        assertEq(token.features(), REWARDS | VOTES, "long strings do not disturb the feature byte");
    }

    function test_unicodeMetadataReadsBackByteForByte() public {
        MarketToken token =
            _deployNamed(unicode"Täkö 日本 🚀", unicode"猫🐱", unicode"https://例え.jp/メタ", 0, alice, bytes32(0));
        assertEq(token.name(), unicode"Täkö 日本 🚀");
        assertEq(token.symbol(), unicode"猫🐱");
        assertEq(token.contractURI(), unicode"https://例え.jp/メタ");
    }

    function test_cloneHoldsItsOwnSettings() public {
        MarketToken one = _deployNamed("One", "ONE", "u1", 0, alice, bytes32(0));
        MarketToken two = _deployNamed("Two", "TWO", "u2", REWARDS, bob, bytes32(0));
        assertTrue(address(one) != address(two));
        assertEq(one.name(), "One");
        assertEq(two.name(), "Two");
        assertEq(one.features(), 0);
        assertEq(two.features(), REWARDS);
    }

    // ---------------------------------------------------------------- supply

    function test_mintsTheWholeFixedSupplyToTheRecipientOnly() public {
        MarketToken token = _deploy(0, alice);
        assertEq(token.totalSupply(), 1_000_000_000 ether);
        assertEq(token.balanceOf(alice), 1_000_000_000 ether);
        assertEq(token.balanceOf(address(this)), 0);
        assertEq(token.balanceOf(address(tokens)), 0);
    }

    function test_noMintFunctionExists() public {
        MarketToken token = _deploy(REWARDS | VOTES, alice);
        bytes[4] memory calls = [
            abi.encodeWithSignature("mint(address,uint256)", alice, 1),
            abi.encodeWithSignature("mint(uint256)", 1),
            abi.encodeWithSignature("_mint(address,uint256)", alice, 1),
            abi.encodeWithSignature("mintTo(address,uint256)", alice, 1)
        ];
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = address(token).call(calls[i]);
            assertFalse(ok);
        }
        assertEq(token.totalSupply(), TOTAL_SUPPLY);
    }

    function test_supplyOnlyFallsAndOnlyByBurn() public {
        MarketToken token = _deploy(REWARDS, alice);
        vm.prank(alice);
        token.transfer(bob, 100 ether);
        assertEq(token.totalSupply(), TOTAL_SUPPLY, "transfers keep the supply");
        vm.prank(bob);
        token.burn(40 ether);
        assertEq(token.totalSupply(), TOTAL_SUPPLY - 40 ether);
        assertEq(token.balanceOf(bob), 60 ether);
    }

    // ---------------------------------------------------------------- transfers and allowances

    function test_transferMovesBalances() public {
        MarketToken token = _deploy(0, alice);
        vm.expectEmit(true, true, false, true, address(token));
        emit Transfer(alice, bob, 5 ether);
        vm.prank(alice);
        assertTrue(token.transfer(bob, 5 ether));
        assertEq(token.balanceOf(bob), 5 ether);
        assertEq(token.balanceOf(alice), TOTAL_SUPPLY - 5 ether);
    }

    function test_transferOverTheBalanceReverts() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1));
        token.transfer(carol, 1);
    }

    function test_transferToTheZeroAddressReverts() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0)));
        token.transfer(address(0), 1);
    }

    function test_approveAndTransferFromSpendTheAllowance() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(alice);
        token.approve(bob, 10 ether);
        vm.prank(bob);
        token.transferFrom(alice, carol, 4 ether);
        assertEq(token.allowance(alice, bob), 6 ether);
        assertEq(token.balanceOf(carol), 4 ether);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 6 ether, 7 ether));
        token.transferFrom(alice, carol, 7 ether);
    }

    function test_maxAllowanceIsNotSpent() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(alice);
        token.approve(bob, type(uint256).max);
        vm.prank(bob);
        token.transferFrom(alice, carol, 1 ether);
        assertEq(token.allowance(alice, bob), type(uint256).max);
    }

    // ---------------------------------------------------------------- burn

    function test_burnLowersBalanceAndSupply() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(alice);
        token.burn(7 ether);
        assertEq(token.balanceOf(alice), TOTAL_SUPPLY - 7 ether);
        assertEq(token.totalSupply(), TOTAL_SUPPLY - 7 ether);
    }

    function test_burnFromUsesTheAllowance() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(alice);
        token.approve(bob, 3 ether);
        vm.prank(bob);
        token.burnFrom(alice, 2 ether);
        assertEq(token.allowance(alice, bob), 1 ether);
        assertEq(token.totalSupply(), TOTAL_SUPPLY - 2 ether);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 1 ether, 2 ether));
        token.burnFrom(alice, 2 ether);
    }

    function test_burnOverTheBalanceReverts() public {
        MarketToken token = _deploy(0, alice);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1));
        token.burn(1);
    }

    // ---------------------------------------------------------------- permit

    function test_permitSetsTheAllowance() public {
        MarketToken token = _deployNamed("Permit Coin", "PRM", "", 0, alice, bytes32(0));
        (address holder, uint256 key) = makeAddrAndKey("permit holder");
        uint256 deadline = vm.getBlockTimestamp() + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _permitDigest(token, holder, bob, 9 ether, 0, deadline));
        token.permit(holder, bob, 9 ether, deadline, v, r, s);
        assertEq(token.allowance(holder, bob), 9 ether);
        assertEq(token.nonces(holder), 1);
    }

    function test_permitReplayIsRefused() public {
        MarketToken token = _deploy(0, alice);
        (address holder, uint256 key) = makeAddrAndKey("permit holder");
        uint256 deadline = vm.getBlockTimestamp() + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _permitDigest(token, holder, bob, 1 ether, 0, deadline));
        token.permit(holder, bob, 1 ether, deadline, v, r, s);
        // The nonce moved, so the same signature now recovers a different signer.
        address recovered = ecrecover(_permitDigest(token, holder, bob, 1 ether, 1, deadline), v, r, s);
        vm.expectRevert(abi.encodeWithSelector(ERC20PermitUpgradeable.ERC2612InvalidSigner.selector, recovered, holder));
        token.permit(holder, bob, 1 ether, deadline, v, r, s);
    }

    function test_permitFromAnotherSignerIsRefused() public {
        MarketToken token = _deploy(0, alice);
        (address holder,) = makeAddrAndKey("permit holder");
        (, uint256 otherKey) = makeAddrAndKey("someone else");
        uint256 deadline = vm.getBlockTimestamp() + 1 days;
        bytes32 digest = _permitDigest(token, holder, bob, 1 ether, 0, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(otherKey, digest);
        address recovered = ecrecover(digest, v, r, s);
        vm.expectRevert(abi.encodeWithSelector(ERC20PermitUpgradeable.ERC2612InvalidSigner.selector, recovered, holder));
        token.permit(holder, bob, 1 ether, deadline, v, r, s);
    }

    function test_permitAfterTheDeadlineIsRefused() public {
        MarketToken token = _deploy(0, alice);
        (address holder, uint256 key) = makeAddrAndKey("permit holder");
        uint256 deadline = vm.getBlockTimestamp() + 100;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _permitDigest(token, holder, bob, 1 ether, 0, deadline));
        _skip(101);
        vm.expectRevert(abi.encodeWithSelector(ERC20PermitUpgradeable.ERC2612ExpiredSignature.selector, deadline));
        token.permit(holder, bob, 1 ether, deadline, v, r, s);
    }

    function test_permitSignedForAnotherTokenIsRefused() public {
        MarketToken one = _deployNamed("Same Name", "A", "", 0, alice, bytes32(0));
        MarketToken two = _deployNamed("Same Name", "A", "", 0, alice, bytes32(uint256(1)));
        (address holder, uint256 key) = makeAddrAndKey("permit holder");
        uint256 deadline = vm.getBlockTimestamp() + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _permitDigest(one, holder, bob, 1 ether, 0, deadline));
        address recovered = ecrecover(_permitDigest(two, holder, bob, 1 ether, 0, deadline), v, r, s);
        vm.expectRevert(abi.encodeWithSelector(ERC20PermitUpgradeable.ERC2612InvalidSigner.selector, recovered, holder));
        two.permit(holder, bob, 1 ether, deadline, v, r, s);
    }

    function test_domainSeparatorFollowsNameVersionChainAndAddress() public {
        MarketToken token = _deployNamed("Domain Coin", "DOM", "", 0, alice, bytes32(0));
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Domain Coin"),
                keccak256("1"),
                block.chainid,
                address(token)
            )
        );
        assertEq(token.DOMAIN_SEPARATOR(), expected);
        MarketToken other = _deployNamed("Other Coin", "DOM", "", 0, alice, bytes32(0));
        assertTrue(other.DOMAIN_SEPARATOR() != expected);
    }

    // ---------------------------------------------------------------- initialisation

    function test_aCloneCannotBeInitialisedAgain() public {
        MarketToken token = _deploy(0, alice);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        token.initialize(bob, 1 ether);
    }

    function test_theImplementationCannotBeInitialised() public {
        MarketToken implementation = MarketToken(tokens.implementation());
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(alice, 1 ether);
        assertEq(implementation.totalSupply(), 0);
    }

    function test_theImplementationHoldsNoTokens() public {
        MarketToken implementation = MarketToken(tokens.implementation());
        assertEq(implementation.balanceOf(alice), 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 0, 1));
        implementation.transfer(bob, 1);
    }

    function test_cloneImmutablesAreTheDeployersArguments() public {
        MarketToken token = _deploy(VOTES, alice);
        assertEq(token.factory(), address(this));
        assertEq(token.adapter(), tAdapter);
        assertEq(token.poolManager(), tPoolManager);
        assertEq(token.hook(), tHook);
        assertEq(token.feeLedger(), tLedger);
        assertEq(token.router(), tRouter);
        assertEq(token.takeover(), tTakeover);
    }

    // ---------------------------------------------------------------- helpers

    event Transfer(address indexed from, address indexed to, uint256 value);

    function _permitDigest(MarketToken token, address holder, address spender, uint256 value, uint256 nonce, uint256 deadline)
        private
        view
        returns (bytes32)
    {
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, holder, spender, value, nonce, deadline));
        return keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
    }

    function _repeat(string memory piece, uint256 times) private pure returns (string memory) {
        bytes memory out = new bytes(times * bytes(piece).length);
        bytes memory unit = bytes(piece);
        for (uint256 i; i < times; ++i) {
            for (uint256 j; j < unit.length; ++j) {
                out[i * unit.length + j] = unit[j];
            }
        }
        return string(out);
    }
}
