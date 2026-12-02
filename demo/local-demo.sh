#!/usr/bin/env bash
# A scripted market week on a local chain: deploys everything with script/DemoDeploy.s.sol, then walks through
# regular hours, after-hours, overnight, a trading halt with a news jump, the reopen, and the weekend, printing the
# pool's state after each step. Time is moved with anvil's evm_increaseTime.
#
#   ./demo/local-demo.sh            # starts anvil on :8545 if nothing is running there
#   PAUSE=1 ./demo/local-demo.sh    # waits for Enter between steps (for recording)
set -euo pipefail
cd "$(dirname "$0")/.."

RPC=${RPC_URL:-http://127.0.0.1:8545}
# anvil's first default account (public test key)
KEY=${PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}
export FOUNDRY_PROFILE=deploy

if ! cast chain-id --rpc-url "$RPC" >/dev/null 2>&1; then
  echo "starting anvil..."
  anvil --silent &
  ANVIL_PID=$!
  trap 'kill $ANVIL_PID 2>/dev/null || true' EXIT
  for _ in $(seq 1 50); do cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 0.2; done
fi

step() {
  echo
  echo "=== $* ==="
  if [ "${PAUSE:-0}" = "1" ]; then read -r -p "(enter) " _; fi
}

ab() { # run a command of script/Afterbell.s.sol and print only its log lines
  forge script script/Afterbell.s.sol --sig "$@" --rpc-url "$RPC" --private-key "$KEY" --broadcast --gas-estimate-multiplier 300 2>&1 \
    | sed -n '/^== Logs ==/,/^$/p' | sed '1d;/^$/d' | sed 's/^  //'
}

later() { cast rpc evm_increaseTime "$1" --rpc-url "$RPC" >/dev/null; cast rpc evm_mine --rpc-url "$RPC" >/dev/null; }

step "Deploy: tokens, mock v11 oracle, hook, pool, curator (10% performance fee), router, seeded vault"
forge script script/DemoDeploy.s.sol --rpc-url "$RPC" --private-key "$KEY" --broadcast --gas-estimate-multiplier 300 2>&1 \
  | sed -n '/^== Logs ==/,/^$/p' | sed '1d;/^$/d' | sed 's/^  //'

step "Right after the first deposit the pool is in its opening reopen window: wide range, surge fee"
ab "status()"

step "31 minutes later: regular hours at \$200. The next swap moves to the regular-hours range first"
later 1860
ab "market(uint32,uint256)" 2 20000

step "Traders buy and sell"
ab "buy(uint256)" 20000
ab "sell(uint256)" 100

step "Post-market at \$201.50. A keeper pokes at the session change: wider range, 0.50% fee"
later 2700
ab "market(uint32,uint256)" 3 20150
ab "poke()"

step "Overnight at \$199.80: wider still, 0.80% fee"
later 2700
ab "market(uint32,uint256)" 4 19980
ab "poke()"

step "Morning, regular hours at \$200.40: back to the tight range and 0.30%"
later 2700
ab "market(uint32,uint256)" 2 20040
ab "poke()"

step "News: the venue's halt relay halts the stock. Swaps revert; LPs can still withdraw"
ab "halt()"
echo "trying to buy during the halt:"
ab "buy(uint256)" 10000 || echo "  -> reverted: TradingHalted"

step "The halt ends after an hour. The stock reopens 6% higher elsewhere: \$212.42"
later 3600
ab "market(uint32,uint256)" 2 21242
ab "resume()"
echo "(the range is still around \$200: a passive pool would now sell stock 6% too cheap)"

step "First trade after the halt: liquidity is already at \$212.42 and the surge fee applies"
ab "buy(uint256)" 20000

step "Friday close, weekend on a perps-derived price: closed-session range and 1.50% fee"
later 2700
ab "market(uint32,uint256)" 5 21100
ab "poke()"

step "Monday open with a gap to \$215.00: the first trade re-centres the range before it executes"
later 7200
ab "market(uint32,uint256)" 2 21500
ab "sell(uint256)" 50

step "The curator collects its 10% of swap fees through the timelocked curator contract"
ab "claimFees()"
ab "status()"
