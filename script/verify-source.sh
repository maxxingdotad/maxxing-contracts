#!/usr/bin/env bash
# Publishes the source of one chain's deployment, so anyone can read the code behind each address on a block explorer.
#
#   bash script/verify-source.sh base                 lists what would be submitted; sends nothing
#   bash script/verify-source.sh base --sourcify      submits every contract to Sourcify (no key needed)
#   bash script/verify-source.sh base --etherscan     submits to the chain's Etherscan-family explorer (needs ETHERSCAN_API_KEY)
#   bash script/verify-source.sh base --routescan     submits to the chain's Routescan explorer (no key needed)
#   bash script/verify-source.sh base --blockscout <explorer api url>   submits to a Blockscout explorer, for example https://explorer.inkonchain.com/api
#
# It reads the addresses from deployments/<chain id>.env and the implementations they point at from the chain, and submits each
# with the build settings in foundry.toml. It signs nothing and needs no private key. Run it from a clean checkout of the commit
# that was deployed: the source submitted must be the source that was compiled.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "verify-source: $*" >&2; exit 1; }
chain="${1:-}"; mode="${2:-}"; explorer="${3:-}"
[ -n "$chain" ] || die "usage: bash script/verify-source.sh <chain> [--sourcify | --etherscan | --blockscout <api url>]"
[[ "$chain" =~ ^[a-z0-9-]+$ ]] || die "chain names are lower-case letters, digits and dashes"
facts="script/chains/$chain.env"
[ -f "$facts" ] || die "no $facts"
case "$mode" in ""|--sourcify|--etherscan|--routescan) ;; --blockscout) [ -n "$explorer" ] || die "--blockscout needs the explorer's API URL" ;; *) die "unknown option $mode" ;; esac
FORGE="${FORGE:-forge}"; CAST="${CAST:-cast}"
# The Etherscan key comes from the caller's environment, else from the owner's .env.release (only that one line is read).
release="${RELEASE_ENV:-.env.release}"
if [ "$mode" = "--etherscan" ] && [ -z "${ETHERSCAN_API_KEY:-}" ] && [ -f "$release" ]; then
  ETHERSCAN_API_KEY="$(grep -E '^ETHERSCAN_API_KEY=' "$release" | tail -1 | cut -d= -f2- | tr -d "\"' \r")"
fi
chain_id="$(grep -E '^CHAIN_ID=' "$facts" | cut -d= -f2 | tr -d '\r')"
upper="$(echo "$chain" | tr '[:lower:]' '[:upper:]')"; override="${upper}_DEPLOY_RPC"
rpc="${!override:-$(grep -E '^RPC=' "$facts" | cut -d= -f2- | tr -d '\r')}"
dir="${DEPLOYMENTS_DIR:-deployments}"
file="$dir/$chain_id.env"
[ -f "$file" ] || die "$chain is not deployed yet ($file is missing)"
[ "$("$CAST" chain-id --rpc-url "$rpc")" = "$chain_id" ] || die "the RPC is not chain $chain_id"
zero=0x0000000000000000000000000000000000000000
addr_of() { grep -E "^$1=" "$file" | cut -d= -f2 | tr -d '\r'; }
read_address() { "$CAST" call "$1" "$2" --rpc-url "$rpc" 2>/dev/null | head -1 | awk '{print $1}'; }

# Each address in the file, and the contract it is.
targets=(
  "LAUNCH_FACTORY src/core/LaunchFactory.sol:LaunchFactory"
  "LAUNCH_REGISTRY src/core/LaunchRegistry.sol:LaunchRegistry"
  "MARKET_CORE src/core/MarketCore.sol:MarketCore"
  "MAXXING_HOOK src/market/MaxxingHook.sol:MaxxingHook"
  "MAXXING_ROUTER src/market/MaxxingRouter.sol:MaxxingRouter"
  "V4_ADAPTER src/market/UniswapV4Adapter.sol:UniswapV4Adapter"
  "FEE_LEDGER src/fees/FeeLedger.sol:FeeLedger"
  "REFERRALS src/fees/ReferralRegistry.sol:ReferralRegistry"
  "MARKET_MODULE src/modules/MarketModule.sol:MarketModule"
  "TAKEOVER src/governance/CommunityTakeover.sol:CommunityTakeover"
  "CURVES src/launch/LaunchCurve.sol:LaunchCurve"
  "VALUATION src/launch/PoolDiscoveryValuation.sol:PoolDiscoveryValuation"
  "MARKET_TOKEN_DEPLOYER src/tokens/TokenDeployers.sol:MarketTokenDeployer"
  "PVE_TOKEN_DEPLOYER src/tokens/PveTokenDeployer.sol:PveTokenDeployer"
  "MARKET_LENS src/lens/MarketLens.sol:MarketLens"
  "PROFILE_LENS src/lens/ProfileLens.sol:ProfileLens"
  "MARKET_QUOTER src/lens/MarketQuoter.sol:MarketQuoter"
  "CREATOR_LOCK src/market/CreatorLock.sol:CreatorLock"
)
list=()
for target in "${targets[@]}"; do
  name="${target%% *}"; contract="${target#* }"; address="$(addr_of "$name")"
  { [ -n "$address" ] && [ "$address" != "$zero" ]; } || continue
  list+=("$name $address $contract")
done
# The implementations every market's token and lock box clone: not in the file, read from the contracts that hold them.
implementation() {
  local holder; holder="$(addr_of "$1")"
  { [ -n "$holder" ] && [ "$holder" != "$zero" ]; } || return 0
  local address; address="$(read_address "$holder" 'implementation()(address)')"
  { [ -n "$address" ] && [ "$address" != "$zero" ]; } || die "could not read $1.implementation()"
  list+=("$2 $address $3")
}
implementation MARKET_TOKEN_DEPLOYER MARKET_TOKEN_IMPLEMENTATION src/tokens/MarketToken.sol:MarketToken
implementation PVE_TOKEN_DEPLOYER PVE_TOKEN_IMPLEMENTATION src/tokens/PvEToken.sol:PvEToken
implementation CREATOR_LOCK CREATOR_LOCK_BOX_IMPLEMENTATION src/market/CreatorLock.sol:CreatorLockBox

echo "== $chain (chain $chain_id): ${#list[@]} contracts"
# Constructor arguments come from the deploy's own record (script/ctor-args.mjs): exact, and they work for contracts other
# contracts created, where an explorer cannot guess them. Guessing is only the fallback.
run="broadcast/Deploy.s.sol/$chain_id/run-latest.json"
failed=0
for entry in "${list[@]}"; do
  read -r name address contract <<<"$entry"
  [ "$("$CAST" code "$address" --rpc-url "$rpc")" != "0x" ] || { echo "   FAIL  $name $address has no code"; failed=$((failed + 1)); continue; }
  artifact="out/$(basename "${contract%%:*}")/${contract##*:}.json"
  args_flag=(--guess-constructor-args)
  if [ -f "$run" ] && [ -f "$artifact" ] && hex="$(node script/ctor-args.mjs "$run" "$address" "$artifact")"; then
    if [ -n "$hex" ]; then args_flag=(--constructor-args "0x$hex"); else args_flag=(); fi
  fi
  case "$mode" in
    "") echo "   $name $address  $contract" ;;
    --sourcify)
      "$FORGE" verify-contract "$address" "$contract" --chain "$chain_id" --rpc-url "$rpc" --verifier sourcify "${args_flag[@]}" --watch \
        && echo "   ok    $name" || { echo "   FAIL  $name"; failed=$((failed + 1)); } ;;
    --etherscan)
      [ -n "${ETHERSCAN_API_KEY:-}" ] || die "ETHERSCAN_API_KEY is not set"
      export ETHERSCAN_API_KEY
      # Etherscan's one endpoint for every chain it serves (forge does not know the newest chains by name). The free key allows
      # 3 calls a second, so a refused call is tried again after a pause.
      done_ok=""
      for attempt in 1 2 3; do
        if "$FORGE" verify-contract "$address" "$contract" --chain "$chain_id" --rpc-url "$rpc" --verifier etherscan \
          --verifier-url "https://api.etherscan.io/v2/api?chainid=$chain_id" --verifier-api-key "$ETHERSCAN_API_KEY" "${args_flag[@]}" --watch; then
          done_ok=1; break
        fi
        sleep $((attempt * 5))
      done
      [ -n "$done_ok" ] && echo "   ok    $name" || { echo "   FAIL  $name"; failed=$((failed + 1)); } ;;
    --routescan)
      # Routescan's Etherscan-style endpoint; it takes any key.
      "$FORGE" verify-contract "$address" "$contract" --chain "$chain_id" --rpc-url "$rpc" --verifier etherscan \
        --verifier-url "https://api.routescan.io/v2/network/mainnet/evm/$chain_id/etherscan" --etherscan-api-key verifyContract "${args_flag[@]}" --watch \
        && echo "   ok    $name" || { echo "   FAIL  $name"; failed=$((failed + 1)); } ;;
    --blockscout)
      "$FORGE" verify-contract "$address" "$contract" --chain "$chain_id" --rpc-url "$rpc" --verifier blockscout --verifier-url "$explorer" "${args_flag[@]}" --watch \
        && echo "   ok    $name" || { echo "   FAIL  $name"; failed=$((failed + 1)); } ;;
  esac
done
[ -n "$mode" ] || { echo "== listed only. Add --sourcify, --etherscan or --blockscout <api url> to submit."; exit 0; }
echo "== $failed failed"
[ "$failed" = 0 ] || exit 1
