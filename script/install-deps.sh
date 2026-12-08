#!/usr/bin/env bash
# Installs the pinned dependencies into lib/. They are not committed. Change a pin only after reading what changed.
set -euo pipefail
cd "$(dirname "$0")/.."

fetch() {
    local url="$1" ref="$2" dir="lib/$3"
    if [ -d "$dir" ]; then return; fi
    git init -q "$dir"
    git -C "$dir" remote add origin "$url"
    git -C "$dir" fetch -q --depth 1 origin "$ref"
    git -C "$dir" checkout -q FETCH_HEAD
    rm -rf "$dir/.git"
}

fetch https://github.com/foundry-rs/forge-std.git v1.9.7 forge-std
fetch https://github.com/OpenZeppelin/openzeppelin-contracts.git v5.7.0 openzeppelin-contracts
fetch https://github.com/OpenZeppelin/openzeppelin-contracts-upgradeable.git v5.7.0 openzeppelin-contracts-upgradeable
fetch https://github.com/Uniswap/v4-core.git bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6 v4-core
fetch https://github.com/Uniswap/v4-periphery.git c6e4754dab11bd38c6f08ac51c3c868569e93d64 v4-periphery
fetch https://github.com/OpenZeppelin/uniswap-hooks.git v1.2.1 uniswap-hooks
fetch https://github.com/transmissions11/solmate.git 89365b880c4f3c786bdd453d4b8e8fe410344a69 solmate

# LayerZero publishes its contracts as npm packages.
fetch_lz() {
    local name="$1" version="$2" dir="lib/layerzero/$1"
    if [ -d "$dir" ]; then return; fi
    mkdir -p "$dir"
    (cd lib/layerzero && npm pack "@layerzerolabs/$name@$version" --silent >/dev/null 2>&1 && tar xzf "layerzerolabs-$name-$version.tgz" -C "$name" --strip-components=1 && rm -f "layerzerolabs-$name-$version.tgz")
}

mkdir -p lib/layerzero
fetch_lz oft-evm 4.0.1
fetch_lz oapp-evm 0.4.1
fetch_lz oft-evm-upgradeable 4.0.2
fetch_lz oapp-evm-upgradeable 0.1.3
fetch_lz lz-evm-protocol-v2 3.0.168
fetch_lz lz-evm-messagelib-v2 3.0.168
