// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LaunchFactory} from "../../../src/core/LaunchFactory.sol";
import {LaunchRegistry} from "../../../src/core/LaunchRegistry.sol";
import {QuoteToken, MaxxingBase} from "../MaxxingBase.sol";

/// @dev A stand-in for the ERC-1820 registry: it stores whatever implementer an account registers for an interface hash. Unlike the
///      real registry it lets anyone register for any account, which is all the tests need.
contract MockErc1820 {
    mapping(address account => mapping(bytes32 interfaceHash => address implementer)) private _implementer;

    function setInterfaceImplementer(address account, bytes32 interfaceHash, address implementer) external {
        _implementer[account][interfaceHash] = implementer;
    }

    function getInterfaceImplementer(address account, bytes32 interfaceHash) external view returns (address) {
        return _implementer[account][interfaceHash];
    }
}

/// @dev A registry that always reverts.
contract RevertingErc1820 {
    fallback() external {
        revert("no registry today");
    }
}

/// @dev A registry whose reply is two words instead of one, and names the asked account as the implementer in the first.
contract LongReplyErc1820 {
    fallback() external {
        assembly ("memory-safe") {
            mstore(0, calldataload(4))
            mstore(32, 1)
            return(0, 64)
        }
    }
}

/// @dev An open quote that names itself as an ERC-777 token in the ERC-1820 registry is refused: such a token calls its receivers on
///      every transfer, and the fee payments to holders and wallets run inside trades. A listed quote is still allowed, a token not
///      registered is allowed, and a chain without the registry skips the check.
contract LaunchQuoteErc777Test is MaxxingBase {
    address internal constant REGISTRY = 0x1820a4B7618BdE71Dce8cdc73aAB6C95905faD24;
    bytes32 internal constant ERC777_HASH = keccak256("ERC777Token");

    QuoteToken internal token777;
    QuoteToken internal plain;

    function setUp() public override {
        super.setUp();
        token777 = new QuoteToken("T777", 18);
        plain = new QuoteToken("PLAIN", 18);
    }

    function _etchRegistry() internal returns (MockErc1820) {
        vm.etch(REGISTRY, address(new MockErc1820()).code);
        return MockErc1820(REGISTRY);
    }

    function _register(MockErc1820 registry, address account, bytes32 interfaceHash, address implementer) internal {
        registry.setInterfaceImplementer(account, interfaceHash, implementer);
    }

    function _tryLaunch(address quote) internal returns (bool ok, bytes memory ret) {
        LaunchFactory.LaunchConfig memory config = _cfgFor(quote, 5_000 ether, 0, "");
        vm.prank(creator);
        (ok, ret) = address(d.factory).call(abi.encodeCall(LaunchFactory.launch, (_token("T777"), config)));
    }

    function test_theConstantsNameTheCanonicalRegistryAndTheInterfaceHash() public view {
        assertEq(d.registry.ERC1820_REGISTRY(), REGISTRY);
        assertEq(d.registry.ERC777_TOKEN_HASH(), ERC777_HASH);
        assertEq(ERC777_HASH, 0xac7fbab5f54a3ca8194167523c6753bfeb96a445279294b6125b68cce2177054);
    }

    function test_anErc777TokenIsRefusedAsAnOpenQuoteAndNoMarketCanBeLaunchedOnIt() public {
        MockErc1820 registry = _etchRegistry();
        assertTrue(d.registry.openQuotes());
        assertTrue(d.registry.quoteAllowed(address(token777)), "before it registers, the token is an ordinary open quote");
        _register(registry, address(token777), ERC777_HASH, address(token777));
        assertFalse(d.registry.quoteAllowed(address(token777)), "registered as ERC-777: refused");

        (bool ok, bytes memory ret) = _tryLaunch(address(token777));
        assertFalse(ok);
        assertEq(bytes4(ret), LaunchFactory.QuoteNotAllowed.selector);
    }

    function test_aListedErc777TokenIsStillAllowedAndLaunches() public {
        MockErc1820 registry = _etchRegistry();
        _register(registry, address(token777), ERC777_HASH, address(token777));
        assertFalse(d.registry.quoteAllowed(address(token777)));
        vm.prank(owner);
        d.registry.setListedQuote(address(token777), true);
        assertTrue(d.registry.quoteAllowed(address(token777)), "the owner can list it after review");
        (bool ok,) = _tryLaunch(address(token777));
        assertTrue(ok, "a market on the listed quote launches");

        vm.prank(owner);
        d.registry.setListedQuote(address(token777), false);
        assertFalse(d.registry.quoteAllowed(address(token777)), "unlisted again, it is refused again");
    }

    function test_aDeniedQuoteStaysDeniedWhetherOrNotItIsErc777() public {
        MockErc1820 registry = _etchRegistry();
        _register(registry, address(token777), ERC777_HASH, address(token777));
        vm.startPrank(owner);
        d.registry.setListedQuote(address(token777), true);
        d.registry.setDeniedQuote(address(token777), true);
        vm.stopPrank();
        assertFalse(d.registry.quoteAllowed(address(token777)), "denied beats listed");
    }

    function test_aTokenNotRegisteredInTheRegistryIsAllowed() public {
        _etchRegistry();
        assertTrue(d.registry.quoteAllowed(address(plain)));
        (bool ok,) = _tryLaunch(address(plain));
        assertTrue(ok);
    }

    function test_aTokenRegisteredUnderAnotherInterfaceOrForAnotherImplementerIsAllowed() public {
        MockErc1820 registry = _etchRegistry();
        // Only the ERC-777 name, with the token itself as the implementer, marks an ERC-777 token.
        _register(registry, address(plain), keccak256("ERC777TokensRecipient"), address(plain));
        assertTrue(d.registry.quoteAllowed(address(plain)), "another interface name");
        _register(registry, address(plain), ERC777_HASH, address(0xBEEF));
        assertTrue(d.registry.quoteAllowed(address(plain)), "the name points at another contract");
        _register(registry, address(plain), ERC777_HASH, address(plain));
        assertFalse(d.registry.quoteAllowed(address(plain)), "the token names itself");
        _register(registry, address(plain), ERC777_HASH, address(0));
        assertTrue(d.registry.quoteAllowed(address(plain)), "a cleared registration allows it again");
    }

    function test_withNoCodeAtTheRegistryAddressTheCheckIsSkipped() public {
        MockErc1820 registry = _etchRegistry();
        _register(registry, address(token777), ERC777_HASH, address(token777));
        assertFalse(d.registry.quoteAllowed(address(token777)));
        // The chain has no registry (on a fork, the code that was there is removed too).
        vm.etch(REGISTRY, "");
        assertEq(REGISTRY.code.length, 0);
        assertTrue(d.registry.quoteAllowed(address(token777)), "no registry, no check");
        (bool ok,) = _tryLaunch(address(token777));
        assertTrue(ok);
    }

    function test_aRegistryThatRevertsDoesNotRefuseAnythingAndDoesNotRevertTheCheck() public {
        vm.etch(REGISTRY, address(new RevertingErc1820()).code);
        assertTrue(d.registry.quoteAllowed(address(plain)));
        assertTrue(d.registry.quoteAllowed(address(token777)));
    }

    function test_aRegistryReplyOfTheWrongLengthIsNotTakenAsErc777() public {
        vm.etch(REGISTRY, address(new LongReplyErc1820()).code);
        // The first word of the reply is the asked account, which would mean "registered" if the reply were read as one word.
        assertTrue(d.registry.quoteAllowed(address(plain)), "two words: ignored");
    }

    function test_theNativeCoinIsNotAffectedByTheCheck() public {
        _etchRegistry();
        assertTrue(d.registry.quoteAllowed(address(0)));
    }

    function test_theCheckOnlyAppliesWhileOpenQuotesAreOn() public {
        MockErc1820 registry = _etchRegistry();
        vm.prank(owner);
        d.registry.setOpenQuotes(false);
        assertFalse(d.registry.quoteAllowed(address(plain)), "not listed, open quotes off");
        _register(registry, address(plain), ERC777_HASH, address(plain));
        vm.prank(owner);
        d.registry.setListedQuote(address(plain), true);
        assertTrue(d.registry.quoteAllowed(address(plain)), "listed: allowed without open quotes, registered or not");
        LaunchRegistry r = d.registry;
        assertFalse(r.openQuotes());
    }
}
