# MAXXING contracts

[![Contracts](https://github.com/maxxingdotad/maxxing-contracts/actions/workflows/ci.yml/badge.svg)](https://github.com/maxxingdotad/maxxing-contracts/actions/workflows/ci.yml)

The smart contracts of MAXXING token markets on EVM chains. This repository is public so that anyone can read the code, build it,
run its tests and check that the code at a deployed address is built from this source.

The contracts are not upgradeable. A market keeps the contracts and the rules it launched with.

## What the contracts do

- **Launch.** One transaction creates a token and its market. The whole supply (1,000,000,000 tokens) is placed as a single
  Uniswap v4 liquidity position from the launch price upward, and that position is locked for good: no function removes it. The
  launch states its starting market cap, which sets the launch price.
- **Trade.** Buys and sells go through `MaxxingRouter`, as exact input or exact output, with a minimum received and a deadline. In
  the second a market launches, only the creator's own first buy is accepted.
- **Fees.** Every trade pays MAXXING's platform fee and the creator fee chosen at launch (0% to 3%). The platform fee is 1%, or
  0.1% when the creator fee is 0%. Each market keeps the rates it launched with, and buys and sells pay the same rates. Both fees
  are taken in the market's quote and are never converted. `FeeLedger` records every fee.
- **Referrals.** A trader binds a referrer once (`ReferralRegistry`): directly, through a trade, or with a signed passport that is
  valid on every chain. Part of the platform fee of each of the trader's trades is credited to up to three levels of referrers.
  Referrers and the treasury claim what they are owed (`claimQuote`, `claimQuotes`); nothing is paid to them inside a trade.
- **Creator fee.** Each market has its own `MarketModule`, which splits the creator fee, by shares fixed at launch, between a
  payout lane (up to five Creator Wallets, or a Social Handle that a verified account claims within a fixed window) and rewards
  for holders, paid in the quote. Payouts ride inside trades in small, gas-capped steps; anyone owed can also claim at any time
  (`claimAll`). A payment that fails automatically stays claimable.
- **Creator lock.** A creator's launch buy can be locked and then vest linearly (`CreatorLock`). Anyone may trigger a claim; the
  funds always go to the creator.
- **Community takeover.** Holders can vote to replace the manager of a market's Creator Wallets (`CommunityTakeover`). There is no
  snapshot: a vote counts the tokens the voter holds and locks while the vote runs. The manager can also give the payout lane to
  holders for good, or give up the role.
- **Omnichain coins.** A coin can launch on several chains and move between them through LayerZero (`PvEToken`,
  `PveTokenDeployer`). The bridge settings are set at launch, and the token then gives up its owner, so nobody can change them.

## What the owner can and cannot do

The owner's powers are settings for future activity:

- where the platform fee goes (`FeeLedger.setTreasury`) and how it is shared with referrers, at most half
  (`FeeLedger.setReferralSplit`);
- for new launches only: the platform fee (at most 1%) and the lower platform fee for a 0% creator fee, which never raises a
  launch's fee (`LaunchFactory.setNoCreatorFeeProtocolFeeBps`), the fee module and token deployer they use, the quotes and custom
  market hooks they may pick, the smallest automatic payout, and the launch pause (`LaunchRegistry`, `LaunchFactory`);
- the price settings used to size a launch (`PoolDiscoveryValuation`);
- which routers are trusted to name the trader of a trade (`MaxxingHook.setTrustedRouter`) and which contracts may bind a
  referral on a trader's behalf (`ReferralRegistry.setAuthorizedBinder`);
- the key that verifies Social Handle claims (`MarketModule.setVerifier`), which decides the account that receives a Social
  Handle's share, and the key that approves Omnichain launches (`LaunchFactory.setPveSigner`).

The owner cannot remove a market's liquidity, take a holder's rewards or a Creator Wallet's payouts, change a launched market's fee
rates, or change a referral once it is bound.

## Layout

| Folder | Contracts |
| --- | --- |
| `src/core` | `LaunchFactory`, `LaunchRegistry`, `MarketCore` |
| `src/market` | `MaxxingHook` (the Uniswap v4 hook), `MaxxingRouter`, `UniswapV4Adapter`, `CreatorLock` |
| `src/modules` | `MarketModule` |
| `src/fees` | `FeeLedger`, `ReferralRegistry` |
| `src/launch` | `LaunchCurve`, `LaunchMath`, `PoolDiscoveryValuation` |
| `src/governance` | `CommunityTakeover` |
| `src/tokens` | `MarketToken`, `PvEToken`, the token deployers and their shared base |
| `src/lens` | `MarketLens`, `ProfileLens`, `MarketQuoter`, `SwapSimulator` (read-only helpers) |
| `abi/` | Exported ABIs, events and errors |
| `script/` | `Deploy.s.sol`, one file per chain in `script/chains/`, and the deploy and rehearsal runners |
| `deployments/` | One file per deployed chain, `<chain id>.env`, with every contract address and the deploy block |
| `test/` | The test suite |

## Build and test

Needs [Foundry](https://book.getfoundry.sh/) and Node.js.

```bash
bash script/install-deps.sh   # pinned Uniswap v4, OpenZeppelin, LayerZero, solmate and forge-std into lib/
forge build
node script/check-sizes.mjs   # every contract is within the 24,576-byte limit
forge test
```

`test/suite` holds the launch, swap, module, takeover, token, omnichain, lens, attack and fuzz suites, with invariants.
`bash script/fork-rehearsal.sh <chain>` runs the whole deploy on a local fork of a chain with throwaway keys, then a launch and
trades against it; nothing reaches the real chain.

## Deployments

The contracts are live on 12 chains. Every contract except the hook has the same address on every chain. Each chain's full list,
with the block it was deployed at, is in `deployments/<chain id>.env`; a chain without a file there has no deployment. The source
of every address is verified on Sourcify and on the chain's block explorers.

| Contract | Address |
| --- | --- |
| `LaunchFactory` | `0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3` |
| `LaunchRegistry` | `0xeB3bC70F489ef81da5C8f34f6886a76E2C6807BA` |
| `MarketCore` | `0x723B26DA2e01077f6e6696467E356773951BfbCD` |
| `MaxxingRouter` | `0xF39717b1546d595876aDE707e71dc725F8999cDc` |
| `UniswapV4Adapter` | `0x3d5aE39b08b12bcae43BD38dc7977F87533801bd` |
| `FeeLedger` | `0x3e69C1Aa6D94D49898Bd8e47AF855B3799717751` |
| `ReferralRegistry` | `0xDE719C47EA98ca01daf9a5f8762b69a910b2E7c4` |
| `MarketModule` | `0xee3AC7cf865a3d917132D9f09653b45950764fF8` |
| `CommunityTakeover` | `0x9B60514df6336eCB26D4c869e0510c3b440a516e` |
| `LaunchCurve` | `0x6f93cB24b16a95Da210D1608eAE3c8E1a4f13f18` |
| `PoolDiscoveryValuation` | `0xf8f54Dcc4D05c3d35eCC8d77280bDBDF2A8bF97B` |
| `MarketTokenDeployer` | `0x12b1174aB1Ed71F06f89977a9e2455B2C3934F92` |
| `MarketToken` (the template every market token copies) | `0x3d1B11a106C6235704AA1B27f70683dfEC4fa243` |
| `CreatorLock` | `0xb6f76612F4aAA397d328B0De061732E31FaB2bB9` |
| `CreatorLockBox` (the template every lock copies) | `0x1b097CAB33c4c4b74B5740059bEf308381f08E53` |
| `PveTokenDeployer` (not on HyperEVM and Elysium) | `0x56a256C90b94c0970D5b251b5f7404609D6C3003` |
| `PvEToken` (the template every Omnichain coin copies; not on HyperEVM and Elysium) | `0xB4F8e601255E37B513C897059838053A605aA689` |
| `MarketLens` | `0x184bCfd99C27a6F8897Fc783997119250CAC7dF2` |
| `ProfileLens` | `0x56444D40A69466A5677E6Dd44c9D905bef151034` |
| `MarketQuoter` | `0x34e6dD435b6d6d70D1D5aeBb32529C2271cbB016` |

A Uniswap v4 hook's address carries the hook's permissions in its lowest bits and depends on the chain's `PoolManager`, so
`MaxxingHook` has its own address on each chain:

| Chain | Chain ID | `MaxxingHook` | Explorer | Address file |
| --- | --- | --- | --- | --- |
| Ethereum | 1 | `0x1755e76e8af77A6007Ab03946fDc1759f79e60Cc` | [etherscan.io](https://etherscan.io/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`1.env`](deployments/1.env) |
| Base | 8453 | `0x8793638bA535f299b5d19e876BC652a2e08cE0cC` | [basescan.org](https://basescan.org/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`8453.env`](deployments/8453.env) |
| BNB Chain | 56 | `0x68106A9609C8A8A87c2F7FDc42Ac94027E8Fe0cc` | [bscscan.com](https://bscscan.com/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`56.env`](deployments/56.env) |
| Avalanche | 43114 | `0x02Fd27E0DE2a6F0F26d5C5aB7Fdc2295F44E20cc` | [snowscan.xyz](https://snowscan.xyz/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`43114.env`](deployments/43114.env) |
| Polygon | 137 | `0x7F1f39270383585dFF92BaE69D2Fa6660FB460cc` | [polygonscan.com](https://polygonscan.com/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`137.env`](deployments/137.env) |
| Monad | 143 | `0x2cA1F3342290874bAeCd73E4AAB8674E216Ba0Cc` | [monadscan.com](https://monadscan.com/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`143.env`](deployments/143.env) |
| HyperEVM | 999 | `0xcad51d726A6EfD72f5d48A30A6b2FC84008720cc` | [hyperevmscan.io](https://hyperevmscan.io/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`999.env`](deployments/999.env) |
| World Chain | 480 | `0xE08D61aEE37148467F32Ac7891e1dC9600F7e0cc` | [worldscan.org](https://worldscan.org/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`480.env`](deployments/480.env) |
| Ink | 57073 | `0x9C044F283492c0d4B6cd9c2D611d98b98A91e0cc` | [explorer.inkonchain.com](https://explorer.inkonchain.com/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`57073.env`](deployments/57073.env) |
| Robinhood Chain | 4663 | `0xb30Dcc0a6947e355a771E6648186693EC55fe0Cc` | [robin.etherscan.io](https://robin.etherscan.io/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`4663.env`](deployments/4663.env) |
| Arc | 5042 | `0xb30Dcc0a6947e355a771E6648186693EC55fe0Cc` | [arc.etherscan.io](https://arc.etherscan.io/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`5042.env`](deployments/5042.env) |
| Elysium | 99901 | `0x07c98b570d672A7323DaB7AE3e4F4EC5Db67a0cc` | [elysium.kinetiq.xyz](https://elysium.kinetiq.xyz/explorer/address/0xc190E03dA52B9DD817420b7d6A3a69dc7A7456C3) | [`99901.env`](deployments/99901.env) |

Robinhood Chain and Arc share one `PoolManager` address, so they share one hook address.

The owner of every contract is `0x44568a59113af4d60CA32588eEbD7BeE4a4bDDa6`.

## Check a deployed contract

Every deployment is built with the settings in `foundry.toml` (Solidity 0.8.26, optimizer at 200 runs, the IR pipeline, the Cancun
EVM, no metadata hash) and the dependency versions pinned in `script/install-deps.sh`. With those, the source in this repository
compiles to the code at each address, which a block explorer or Sourcify confirms. To compare by hand:

```bash
forge inspect src/fees/FeeLedger.sol:FeeLedger deployedBytecode
cast code <FEE_LEDGER address> --rpc-url <the chain's RPC>
```

The two differ only where the contract stores values fixed at deployment (its immutables).

## Security

See [SECURITY.md](SECURITY.md) for how to report a vulnerability.

## License

[MIT](LICENSE).
