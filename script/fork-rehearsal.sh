#!/usr/bin/env bash
# Rehearses one chain's whole release on a local fork of its mainnet, with throwaway keys. Nothing reaches the real chain.
#
#   bash script/fork-rehearsal.sh robinhood
#
# It runs exactly what the owner runs, against the fork: deploy-mainnet.sh's checks and dry run (with the PvE route checked against the
# chain), the broadcast, --verify, and then a first launch with buys through the new router (script/Rehearse.s.sol).
#
# The fork's address files go to deployments/rehearsal/<chain>/ (git-ignored, removed at the end; KEEP_REHEARSAL=1 keeps them) and its
# broadcast records to a temporary folder, so the real deployments/ and broadcast/ are never touched.
# Options (environment): ANVIL_PORT (default 8599), FORK_RPC (else <CHAIN>_DEPLOY_RPC, else the chain file's RPC),
# KEEP_OWNERSHIP (default true, as in release.env.example), FORGE / CAST / ANVIL.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "fork-rehearsal: $*" >&2; exit 1; }
chain="${1:-}"
[ -n "$chain" ] || die "usage: bash script/fork-rehearsal.sh <chain>   chains: $(ls script/chains | sed 's/\.env$//' | tr '\n' ' ')"
# A plain name only: it becomes the folder deployments/rehearsal/<chain>, which is the only thing this script ever deletes.
[[ "$chain" =~ ^[a-z0-9-]+$ ]] || die "chain names are lower-case letters, digits and dashes"
facts="script/chains/$chain.env"
[ -f "$facts" ] || die "no $facts"
FORGE="${FORGE:-forge}"; CAST="${CAST:-cast}"; ANVIL="${ANVIL:-anvil}"
for tool in "$FORGE" "$CAST" "$ANVIL"; do command -v "$tool" >/dev/null || die "$tool not found (install Foundry, or set FORGE/CAST/ANVIL)"; done

upper="$(echo "$chain" | tr '[:lower:]' '[:upper:]')"
override="${upper}_DEPLOY_RPC"
chain_id="$(grep -E '^CHAIN_ID=' "$facts" | cut -d= -f2 | tr -d '\r')"
fork_rpc="${FORK_RPC:-${!override:-$(grep -E '^RPC=' "$facts" | cut -d= -f2- | tr -d '\r')}}"
port="${ANVIL_PORT:-8599}"
local_rpc="http://127.0.0.1:$port"
rehearsal="deployments/rehearsal/$chain"
[ ! -L deployments/rehearsal ] && [ ! -L "$rehearsal" ] || die "$rehearsal must be a plain folder, not a link"
work="$(mktemp -d)"
anvil_pid=""; locked=false
cleanup() {
  [ -z "$anvil_pid" ] || kill "$anvil_pid" 2>/dev/null || true
  [ "$locked" = false ] || rmdir deployments/rehearsal.lock 2>/dev/null || true
  # Only this run's temporary folder and its own rehearsal folder, and only at the paths built above.
  case "$work" in */tmp.*) rm -rf -- "$work" ;; esac
  # A run that never took the lock (refused because another is running) leaves that run's folder alone.
  if [ "$locked" = true ] && [ "${KEEP_REHEARSAL:-}" != "1" ] && [[ "$rehearsal" =~ ^deployments/rehearsal/[a-z0-9-]+$ ]] && [ ! -L "$rehearsal" ]; then rm -rf -- "$rehearsal"; fi
}
trap cleanup EXIT

"$CAST" chain-id --rpc-url "$local_rpc" >/dev/null 2>&1 && die "port $port is already in use; set ANVIL_PORT to a free one"
# One rehearsal at a time: two compiling into out/ at once can leave a script's artifact half written ("ABI decoding failed").
mkdir deployments/rehearsal.lock 2>/dev/null || die "another rehearsal is running (or one stopped hard: remove deployments/rehearsal.lock)"
locked=true
echo "== building"
"$FORGE" build --skip test > /dev/null || die "forge build failed"
echo "== forking $chain (chain $chain_id) on $local_rpc"
# A chain whose deploy needs bigger blocks than it makes by default (HyperEVM: the deploy wallet switches on its 30M "big blocks")
# names that limit in its file as FORK_BLOCK_GAS_LIMIT; the fork then mines blocks that size, as the real deploy will.
block_gas="$(grep -E '^FORK_BLOCK_GAS_LIMIT=' "$facts" | cut -d= -f2 | tr -d '\r' || true)"
"$ANVIL" --fork-url "$fork_rpc" --port "$port" --silent --no-rate-limit ${block_gas:+--gas-limit "$block_gas"} > "$work/anvil.log" 2>&1 &
anvil_pid=$!
for _ in $(seq 1 90); do "$CAST" chain-id --rpc-url "$local_rpc" >/dev/null 2>&1 && break; sleep 1; done
[ "$("$CAST" chain-id --rpc-url "$local_rpc" 2>/dev/null)" = "$chain_id" ] || { cat "$work/anvil.log" >&2; die "the fork did not start on chain $chain_id"; }
echo "   forked at block $("$CAST" block-number --rpc-url "$local_rpc")"

# Throwaway wallets, made here and never printed: the deploy wallet at nonce 0, and stand-ins for the owner's addresses.
new_key() { "$CAST" wallet new | grep -i 'private key' | grep -Eo '0x[0-9a-fA-F]{64}'; }
address_of() { "$CAST" wallet address --private-key "$1"; }
deploy_key="$(new_key)"; trader_key="$(new_key)"
deployer="$(address_of "$deploy_key")"; trader="$(address_of "$trader_key")"
owner="$(address_of "$(new_key)")"; treasury="$(address_of "$(new_key)")"; verifier="$(address_of "$(new_key)")"; pve="$(address_of "$(new_key)")"
# A billion gas coins each: the launch and trades spend the gas coin, which on a cheap gas coin (MON, AVAX, Arc's USDC) can be far more
# than a thousand of them.
for account in "$deployer" "$trader"; do "$CAST" rpc anvil_setBalance "$account" 0x33B2E3C9FD0803CE8000000 --rpc-url "$local_rpc" >/dev/null; done
cat > "$work/release.env" <<EOF
PRIVATE_KEY=$deploy_key
KEEP_OWNERSHIP=${KEEP_OWNERSHIP:-true}
OWNER=$owner
TREASURY=$treasury
SOCIAL_VERIFIER=$verifier
PVE_SIGNER=$pve
${override}=$local_rpc
EOF

mkdir -p "$rehearsal"
# Forge keeps each script run under broadcast/ and cache/<script>/<chain id>/: both go to the temporary folder, so a rehearsal never
# replaces the record of a real deploy (which --resume reads). The compile cache is copied along, so nothing recompiles needlessly.
mkdir -p "$work/cache"
[ ! -f cache/solidity-files-cache.json ] || cp cache/solidity-files-cache.json "$work/cache/"
export RELEASE_ENV="$work/release.env" DEPLOYMENTS_DIR="$rehearsal" FOUNDRY_BROADCAST="$work/broadcast" FOUNDRY_CACHE_PATH="$work/cache"
export FORGE CAST

run() { echo; echo "## $*"; "$@"; }
run bash script/deploy-mainnet.sh "$chain"
echo "$chain" | run bash script/deploy-mainnet.sh "$chain" --broadcast
verify_log="$work/verify.log"
set +e; bash script/deploy-mainnet.sh "$chain" --verify | tee "$verify_log"; verified=${PIPESTATUS[0]}; set -e
[ "$verified" = 0 ] || die "the deployment did not verify"

# The first trade: a launch with the creator's first buy, then buys and sells in all four swap shapes. Each transaction is
# sized with eth_estimateGas on the fork, as a wallet does: the hook refuses a trade sent with too little gas while a market job waits
# (GasLimitTooLow), which forge's simulated-gas-times-margin can hit.
addr() { grep -E "^$1=" "$rehearsal/$chain_id.env" | cut -d= -f2 | tr -d '\r'; }
echo; echo "## first launch and trades (script/Rehearse.s.sol) from a separate wallet"
# One block a second from here, like a live chain: the fork otherwise mines each transaction at once, often in the launch's own second,
# where the hook takes only the creator's first buy (Block0Closed).
"$CAST" rpc evm_setIntervalMining 1 --rpc-url "$local_rpc" >/dev/null
# Two runs: the launch with the creator's first buy, then (once a later block exists, which wallets estimate gas against) the trades.
rehearse() {
  PRIVATE_KEY="$trader_key" MAXXING_ROUTER="$(addr MAXXING_ROUTER)" MARKET_CORE="$(addr MARKET_CORE)" "$@" \
    "$FORGE" script script/Rehearse.s.sol --rpc-url "$local_rpc" --broadcast --slow --skip-simulation >> "$work/trade.log" 2>&1
}
set +e
rehearse env; traded=$?
token="$(grep -Eo 'TOKEN 0x[0-9a-fA-F]{40}' "$work/trade.log" | tail -1 | cut -d' ' -f2)"
if [ "$traded" = 0 ] && [ -n "$token" ]; then
  sleep 3
  rehearse env TOKEN="$token"; traded=$?
fi
set -e
grep -E "TOKEN|first buy|balance|supply|Error|revert|ONCHAIN EXECUTION" "$work/trade.log" || true
if ! { [ "$traded" = 0 ] && [ "$(grep -c "ONCHAIN EXECUTION COMPLETE & SUCCESSFUL" "$work/trade.log")" = 2 ]; }; then
  for hash in $(grep -Eo 'Transaction Failure: 0x[0-9a-f]{64}' "$work/trade.log" | grep -Eo '0x[0-9a-f]{64}'); do
    echo "-- failed transaction $hash: gas limit $("$CAST" tx "$hash" gas --rpc-url "$local_rpc"), used $("$CAST" receipt "$hash" gasUsed --rpc-url "$local_rpc")" >&2
    "$CAST" run "$hash" --rpc-url "$local_rpc" 2>&1 | grep -E "Revert|revert|Error|OutOfGas|EvmError" | tail -8 >&2 || true
  done
  die "the first launch and trades failed"
fi

# The smoke test of the deployed contracts: one market from launch to takeover (buys, a sell, a three-level referral paid on buys
# and sells, claims by a Creator Wallet and a holder, a takeover vote and the new manager's first change), run by forge against the
# fork's deployment. It deploys nothing: every call goes to the addresses the deploy wrote. SKIP_SMOKE=1 leaves it out.
if [ "${SKIP_SMOKE:-}" != "1" ]; then
  echo; echo "## smoke test of the deployed contracts (test/suite/DeployedSmoke.fork.t.sol)"
  set +e
  SMOKE_DEPLOYED=true MAXXING_ROUTER="$(addr MAXXING_ROUTER)" MARKET_CORE="$(addr MARKET_CORE)" FEE_LEDGER="$(addr FEE_LEDGER)" \
    REFERRALS="$(addr REFERRALS)" TAKEOVER="$(addr TAKEOVER)" \
    "$FORGE" test --match-path test/suite/DeployedSmoke.fork.t.sol --fork-url "$local_rpc" > "$work/smoke.log" 2>&1
  smoked=$?
  set -e
  grep -E "^\[(PASS|FAIL|SKIP)|Suite result" "$work/smoke.log" || true
  if ! { [ "$smoked" = 0 ] && grep -q "^\[PASS" "$work/smoke.log"; }; then tail -60 "$work/smoke.log" >&2; die "the smoke test of the deployed contracts failed"; fi
  echo; echo "## what would be published for source verification (script/verify-source.sh, listing only)"
  DEPLOYMENTS_DIR="$rehearsal" env "${override}=$local_rpc" bash script/verify-source.sh "$chain"
fi
echo
echo "== $chain rehearsed on a fork: deploy, verify, a first launch with trades and the smoke test all passed. Nothing was sent to $chain."
