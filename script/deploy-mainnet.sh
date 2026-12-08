#!/usr/bin/env bash
# Deploys packages/evm to one mainnet chain from script/chains/<chain>.env and the owner's .env.release.
#
#   bash script/deploy-mainnet.sh base                 checks and a full dry run; nothing is sent
#   bash script/deploy-mainnet.sh base --broadcast     the same, then the real deploy once you type the chain's name
#   bash script/deploy-mainnet.sh base --verify        after the deploy: reads every setting back from the chain; sends nothing
#   bash script/deploy-mainnet.sh base --resume        finishes a broadcast that stopped partway
#
# A rehearsal on a local mainnet fork runs all of it with throwaway keys: bash script/fork-rehearsal.sh base.
#
# Checks before anything is signed: the RPC is the right chain, every Uniswap and dollar address has code, the owner is not the deploy
# wallet, the chain has no deployment yet, the deploy wallet is at nonce 0, and it can pay what the dry run says the deploy costs,
# with room.
# Keys stay in .env.release; this script never prints one. --verify exits 1 when any check fails.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "deploy-mainnet: $*" >&2; exit 1; }
# a >= b for whole numbers of any size, without bc.
ge() { [ ${#1} -gt ${#2} ] || { [ ${#1} -eq ${#2} ] && { [[ "$1" > "$2" ]] || [ "$1" = "$2" ]; }; }; }
chain="${1:-}"; mode="${2:-}"
[ -n "$chain" ] || die "usage: bash script/deploy-mainnet.sh <chain> [--broadcast]   chains: $(ls script/chains | sed 's/\.env$//' | tr '\n' ' ')"
[ -z "$mode" ] || [ "$mode" = "--broadcast" ] || [ "$mode" = "--resume" ] || [ "$mode" = "--verify" ] || die "unknown option $mode"
[[ "$chain" =~ ^[a-z0-9-]+$ ]] || die "chain names are lower-case letters, digits and dashes"
facts="script/chains/$chain.env"
[ -f "$facts" ] || die "no $facts"
# Where the address files are. Only a fork rehearsal changes it, to a folder under deployments/rehearsal/ (forge may write there). Read
# once from the caller's environment, before .env.release is sourced, and pinned again after it, so no file can redirect it.
dir="${DEPLOYMENTS_DIR:-deployments}"
[ "$dir" = deployments ] || [[ "$dir" =~ ^deployments/rehearsal/[a-z0-9-]+$ ]] || die "DEPLOYMENTS_DIR must be deployments or deployments/rehearsal/<chain>"
addr_of() { grep -E "^$1=" "$dir/$CHAIN_ID.env" | cut -d= -f2 | tr -d '\r'; }
# Every contract but the hook lands at one address on every chain: one fresh deploy wallet at nonce 0, the same steps everywhere.
# Prints each contract in $1 (NAME=0x lines) whose address differs from another mainnet chain already deployed, as NAME@chain;
# prints nothing when they all agree or no other chain is deployed yet. The hook (mined per chain's PoolManager) and the chain's own
# inputs are not ours to match; a part one chain lacks (the zero address: no PvE on Elysium) is skipped.
mismatched_addresses() {
  local zero=0x0000000000000000000000000000000000000000 facts_file other_id other name mine theirs out=""
  for facts_file in script/chains/*.env; do
    other_id="$(grep -E '^CHAIN_ID=' "$facts_file" | cut -d= -f2 | tr -d '\r')"
    other="$dir/$other_id.env"
    { [ "$other_id" != "$CHAIN_ID" ] && [ -f "$other" ]; } || continue
    for name in $(grep -Eo '^ *[A-Z0-9_]+=0x[0-9a-fA-F]{40}' "$1" | tr -d ' ' | cut -d= -f1 | sort -u); do
      case "$name" in MAXXING_HOOK|POOL_MANAGER|STATE_VIEW|USD_ASSET) continue ;; esac
      mine="$(grep -Eo "^ *$name=0x[0-9a-fA-F]{40}" "$1" | head -1 | cut -d= -f2 | tr '[:upper:]' '[:lower:]')"
      theirs="$(grep -E "^$name=" "$other" | head -1 | cut -d= -f2 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
      { [ -n "$theirs" ] && [ "$mine" != "$zero" ] && [ "$theirs" != "$zero" ]; } || continue
      [ "$mine" = "$theirs" ] || out="$out $name@$(basename "$facts_file" .env)"
    done
  done
  echo "$out"
}
release="${RELEASE_ENV:-.env.release}"
[ -f "$release" ] || die "no $release; copy release.env.example to packages/evm/.env.release and fill it (it is git-ignored)"
FORGE="${FORGE:-forge}"; CAST="${CAST:-cast}"
# Gas limits are the dry run's exact use with this margin. 3x put one Ink transaction over its 30M block limit; 1.5x leaves room for state
# that moves between the dry run and the broadcast.
MULTIPLIER="${DEPLOY_GAS_MULTIPLIER:-150}"
command -v "$FORGE" >/dev/null || die "forge not found (set FORGE=...)"
command -v "$CAST" >/dev/null || die "cast not found (set CAST=...)"

set -a
# shellcheck disable=SC1090
. "$facts"
# shellcheck disable=SC1090
. "$release"
set +a
# A paid RPC for this chain can be set in .env.release as <CHAIN>_DEPLOY_RPC; public RPCs can refuse a deploy's burst of calls.
override_name="$(echo "$chain" | tr '[:lower:]' '[:upper:]')_DEPLOY_RPC"
RPC="${!override_name:-$RPC}"
# LEGACY=true in a chain file sends type-0 transactions priced by eth_gasPrice, for an RPC that refuses forge's fee-history query
# (HyperEVM answers "invalid block range").
FEE_FLAGS=(); [ "${LEGACY:-}" = true ] && FEE_FLAGS=(--legacy)
export DEPLOYMENTS_DIR="$dir"
# A rehearsal folder is for a local fork only: anything that sends to a real chain writes and reads the real files.
if [ "$dir" != deployments ] && [ "$mode" != "--verify" ] && [ -n "$mode" ]; then
  [[ "$RPC" =~ ^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?/?$ ]] || die "DEPLOYMENTS_DIR=$dir is for a local fork; $mode against a remote RPC uses deployments/"
fi
[ "${PVE:-on}" = "off" ] && unset PVE_SIGNER
[ "${DEPLOY:-on}" = "on" ] || die "$chain is held back: its file says DEPLOY=off"

KEEP_OWNERSHIP="${KEEP_OWNERSHIP:-false}"; [ "$KEEP_OWNERSHIP" = true ] || [ "$KEEP_OWNERSHIP" = false ] || die "KEEP_OWNERSHIP must be true or false"
[ "$KEEP_OWNERSHIP" = true ] || [ -n "${OWNER:-}" ] || die "OWNER is not set"
for name in PRIVATE_KEY TREASURY SOCIAL_VERIFIER POOL_MANAGER STATE_VIEW USD_ASSET WRAPPED_NATIVE \
  FALLBACK_NATIVE_PER_USD_WEI PAYOUT_MINIMUM_USD; do
  [ -n "${!name:-}" ] || die "$name is not set"
done
[ "${PVE:-on}" = "off" ] || [ -n "${PVE_SIGNER:-}" ] || die "PVE_SIGNER is not set; $chain has LayerZero, and without a signer PvE stays off here"
for name in PVE_TEST_ENDPOINT SOCIAL_CLAIM_WINDOW TAKEOVER_VOTING_PERIOD TAKEOVER_EXECUTION_WINDOW TAKEOVER_PROPOSER_COOLDOWN; do
  [ -z "${!name:-}" ] || die "$name is a testnet setting; unset it for mainnet"
done

echo "== $chain (chain $CHAIN_ID)"
if [ "$mode" = "--verify" ]; then
  # Reads the new deployment back from the chain and checks each thing the apps rely on. Sends nothing; safe to run any time.
  [ -f "$dir/$CHAIN_ID.env" ] || die "$chain is not deployed yet ($dir/$CHAIN_ID.env is missing)"
  got="$("$CAST" chain-id --rpc-url "$RPC")" || die "the RPC did not answer"
  [ "$got" = "$CHAIN_ID" ] || die "the RPC is chain $got, not $CHAIN_ID"
  zero=0x0000000000000000000000000000000000000000
  failed=0; warned=0
  ok() { echo "   OK    $1"; }
  bad() { echo "   FAIL  $1"; failed=$((failed + 1)); }
  different="$(mismatched_addresses "$dir/$CHAIN_ID.env")"
  [ -z "$different" ] && ok "same addresses as every other deployed chain (the hook aside)" || bad "addresses differ from other deployed chains:$different"
  if [ "$KEEP_OWNERSHIP" = true ]; then expected="$("$CAST" wallet address --private-key "$PRIVATE_KEY")"; else expected="$OWNER"; fi
  gas="$("$CAST" balance "$expected" --rpc-url "$RPC")"
  [ "$gas" != "0" ] && ok "owner wallet holds $("$CAST" from-wei "$gas") gas coin" || bad "owner wallet $expected holds no gas coin: fund it before any owner action"
  # Every setting the deploy configures, each against what Deploy.s.sol sets from this chain file and .env.release, and every
  # address against where the deploy puts it (script/readback.sh, script/VerifyDeploy.s.sol).
  # shellcheck disable=SC1091
  . script/readback.sh
  readback "$dir/$CHAIN_ID.env"
  failed=$((failed + READBACK_FAILED)); warned=$((warned + READBACK_WARNED))
  echo "== $failed failed, $warned to finish"
  [ "$failed" = 0 ] || exit 1
  exit 0
fi
if [ "$mode" = "--resume" ]; then
  # Finishes a broadcast that stopped partway: sends only what broadcast/ records as unsent, at the nonces it planned, so every
  # address stays the one the first run computed. Never start over instead: a fresh run at a later nonce moves every address.
  got="$("$CAST" chain-id --rpc-url "$RPC")" || die "the RPC did not answer"
  [ "$got" = "$CHAIN_ID" ] || die "the RPC is chain $got, not $CHAIN_ID"
  [ -f "broadcast/Deploy.s.sol/$CHAIN_ID/run-latest.json" ] || die "nothing to resume on $chain"
  printf 'Type "%s" to resume the deploy on mainnet: ' "$chain"; read -r typed
  [ "$typed" = "$chain" ] || die "not confirmed"
  "$FORGE" script script/Deploy.s.sol --rpc-url "$RPC" --private-key "$PRIVATE_KEY" --broadcast --resume --slow --gas-estimate-multiplier "$MULTIPLIER" "${FEE_FLAGS[@]}"
  echo "== resumed. Check every contract before going on."
  exit 0
fi
got="$("$CAST" chain-id --rpc-url "$RPC")" || die "the RPC did not answer"
[ "$got" = "$CHAIN_ID" ] || die "the RPC is chain $got, not $CHAIN_ID"
for name in POOL_MANAGER STATE_VIEW USD_ASSET WRAPPED_NATIVE V3_FACTORY; do
  address="${!name:-}"; [ -n "$address" ] || continue
  [ "$("$CAST" code "$address" --rpc-url "$RPC")" != "0x" ] || die "$name $address has no code on $chain"
done
[ "$("$CAST" code 0x4e59b44847b379578588920cA78FbF26c0B4956C --rpc-url "$RPC")" != "0x" ] || die "the CREATE2 factory the hook needs is missing"
# A chain with an address file is done: a deploy never goes over a deployed chain.
[ ! -f "$dir/$CHAIN_ID.env" ] || die "$dir/$CHAIN_ID.env exists: $chain is already deployed"

deployer="$("$CAST" wallet address --private-key "$PRIVATE_KEY")"
if [ "$KEEP_OWNERSHIP" = true ]; then echo "   ownership: KEPT by the deploy wallet $deployer (KEEP_OWNERSHIP=true); hand it over later"
else
  [ "$(echo "$OWNER" | tr '[:upper:]' '[:lower:]')" != "$(echo "$deployer" | tr '[:upper:]' '[:lower:]')" ] || die "OWNER is the deploy wallet; ownership must move to a different wallet"
  echo "   ownership: handed to OWNER $OWNER at the end of the deploy"
fi
# A fresh wallet at nonce 0 on every chain gives every contract but the hook the same address everywhere.
nonce="$("$CAST" nonce "$deployer" --rpc-url "$RPC")"
[ "$nonce" = "0" ] || [ "${ALLOW_NONZERO_NONCE:-}" = "1" ] || die "the deploy wallet has nonce $nonce on $chain; use a fresh wallet so addresses match every chain"
balance="$("$CAST" balance "$deployer" --rpc-url "$RPC")"
echo "   deploy wallet $deployer holds $("$CAST" from-wei "$balance") $chain gas coin"
echo "   PvE: ${PVE:-on}"

echo "== dry run (simulated against $chain as it is now; nothing is sent)"
log="$(mktemp)"
"$FORGE" script script/Deploy.s.sol --rpc-url "$RPC" --slow --gas-estimate-multiplier "$MULTIPLIER" "${FEE_FLAGS[@]}" 2>&1 | tee "$log" \
  | grep -E "^(  )?[A-Z0-9_]+=0x|Estimated|SIMULATION|Error|error" || true
grep -q "SIMULATION COMPLETE" "$log" || die "the dry run failed; see the output above"
cost="$(grep -Eo 'Estimated amount required: [0-9.]+' "$log" | grep -Eo '[0-9.]+' | tail -1)"
[ -n "$cost" ] || die "could not read the estimated cost from the dry run"
# The estimate already carries the gas margin (DEPLOY_GAS_MULTIPLIER, 1.5x); the wallet must hold it in full.
need="$("$CAST" to-wei "$cost")"
ge "$balance" "$need" || die "the deploy wallet holds $("$CAST" from-wei "$balance"), the dry run needs $cost"
echo "   the dry run passed; it needs about $cost (gas margin included)"
# The dry run's addresses must be the ones the chains already deployed have, before anything is sent.
different="$(mismatched_addresses "$log")"
[ -z "$different" ] || die "this deploy would put contracts at other addresses than the chains already deployed:$different. Nothing was sent. Check the deploy wallet (the same one, at nonce 0) and that Deploy.s.sol is unchanged since those chains."
echo "   every contract (the hook aside) lands at the address the chains already deployed have"

[ "$mode" = "--broadcast" ] || { echo "== dry run only. Add --broadcast to deploy."; exit 0; }
printf 'Type "%s" to deploy to mainnet: ' "$chain"; read -r typed
typed="$(printf '%s' "$typed" | tr -d '[:space:]')"
[ "$typed" = "$chain" ] || die "not confirmed"
# The script writes the address file while it simulates, before it sends. If the broadcast fails with nothing sent, that file is
# false and would block the next run as "already deployed": remove it. If anything was sent, keep it and finish with --resume.
if ! "$FORGE" script script/Deploy.s.sol --rpc-url "$RPC" --private-key "$PRIVATE_KEY" --broadcast --slow --gas-estimate-multiplier "$MULTIPLIER" "${FEE_FLAGS[@]}"; then
  if [ "$("$CAST" nonce "$deployer" --rpc-url "$RPC")" = "0" ]; then
    rm -f "$dir/$CHAIN_ID.env"
    die "the broadcast failed before sending anything (nonce still 0); fix the error above and run --broadcast again"
  fi
  die "the broadcast stopped partway; run $chain --resume (never --broadcast again)"
fi
[ -f "$dir/$CHAIN_ID.env" ] \
  || die "the broadcast finished without writing a new $dir/$CHAIN_ID.env; check broadcast/ before retrying (--resume finishes a partial one)"
[ "$KEEP_OWNERSHIP" = true ] && echo "== deployed. The deploy wallet still owns every contract (KEEP_OWNERSHIP=true)." || echo "== deployed. The owner already owns every contract."
echo "== Next: bash script/deploy-mainnet.sh $chain --verify, then commit $dir/$CHAIN_ID.env."
