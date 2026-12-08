# Security policy

These contracts hold people's funds. We treat every report seriously and are grateful to the people who send them.

## Report a vulnerability

Email **[support@maxxing.ad](mailto:support@maxxing.ad)** with **"Security"** in the subject line. Please include:

- what you found and where (contract, function, and the chain and address if it is deployed);
- steps to reproduce it, ideally a Foundry test against this repository;
- what an attacker could do with it.

Please don't open a public issue or share the details anywhere until a fix is released. The contracts are not upgradeable, so a
fix for deployed code is a new deployment, and early disclosure puts funds at risk.

## Scope

In scope:

- every contract in `src/`;
- the deploy script and chain files in `script/`, where a mistake would deploy something other than what the source says;
- the code at the addresses listed in `deployments/`.

Out of scope:

- the owner settings described in the README, used as described;
- tokens, pools and custom market hooks that others create and that the contracts accept by design;
- issues that need a compromised wallet or device.

## Testing rules

- Test on a local fork (`bash script/fork-rehearsal.sh <chain>`) or on your own markets, with your own funds.
- Don't run tests that take or lock other people's funds, and don't disrupt live markets.
