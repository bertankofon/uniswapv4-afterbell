# Afterbell

**Session-aware, curator-managed liquidity for tokenized-equity pools on Uniswap v4.**

Tokenized stocks trade around the clock, but the price behind them does not behave the same way all week. It is a
live exchange price during regular hours, a thin quote overnight, a perps-derived estimate at the weekend, frozen
during a trading halt, and it can jump at every reopen. A passive LP quotes the same range and fee through all of it,
so every gap is a free trade for the first arbitrageur. That is why these pools stay shallow.

Afterbell is a hook that turns the pool into a managed vault. LPs deposit into the hook; the hook owns every position
and manages it by market session, inside limits set by the venue:

| Session | Range around the oracle price | Fee |
|---|---|---|
| Regular | tight (±6% by default) | 0.30% |
| Extended (pre/post) | wider | 0.50% |
| Overnight | wider | 0.80% |
| Closed (weekend, perps-derived price) | widest, or switched off | 1.50% |
| **Halted** | none: swaps revert, liquidity pulled | none |
| **Reopen** (30 min after closed, halted, or an hour without observations) | wide | 3% surge, decaying to the session fee |

The fee is also never lower than half the quoted bid/ask spread: the pool does not quote tighter than the market it
follows.

## How it works

On every swap (and on a permissionless `poke()` for keepers), `beforeSwap`:

1. **Reads the oracle** and works out the session. Anything that cannot be trusted (stale or expired report, unknown
   status, no usable price) counts as **halted**. A venue-appointed halt relay can also halt the pool: no oracle
   publishes trading halts, and regulated venues must halt a tokenized stock together with its underlying.
2. **Refuses to trade** if halted or if the session is switched off.
3. **Re-centres liquidity** when the session changed or the oracle moved more than a set drift from the range centre:
   - removes all of the hook's liquidity, leaving the pool empty;
   - **moves the pool price to the oracle price for free**: a 1-wei swap with a price limit walks through an empty
     pool without exchanging anything;
   - adds a main range centred on the oracle price, sized for the session;
   - places any leftover token in a one-sided range next to the price, where trades rebalance it.
4. **Prices the swap** for the session.

Step 3 runs before the trade that triggered it. Someone who arrives after a gap trades against liquidity that is
already at the new price, not against stale quotes.

Only the oracle and the clock move the ranges. Pushing the pool price around does not make the hook do anything.
There is deliberately no once-per-block limit on these triggers: a limit would let someone use up the block's
rebalance with `poke()` right before an oracle update and trade against the stale range for the rest of the block.

A reverted swap cannot record anything, so a halt or an oracle outage that only swaps ran into would leave no
trace. The hook therefore also treats the first observation after more than `reopenAfterSilence` (default one hour)
without any as a reopen: whatever happened in between, it did not see it.

### Roles

| Role | Can |
|---|---|
| **Venue** (regulated operator) | set per-session bounds (allowed, min/max fee, min/max width), timings, the LP allowlist; appoint curator and halt relay; halt |
| **Curator** (strategy manager) | choose per-session fee, width and drift threshold, only inside the venue's bounds |
| **Halt relay** | halt and resume, mirroring the underlying stock (a halt the venue imposed can only be lifted by the venue) |

The venue's bounds are applied when parameters are read, so tightening them takes effect immediately without the
curator doing anything.

### Vault

- **In-kind, pro-rata.** A deposit buys `shares / totalSupply` of everything the vault holds (both ranges and idle
  tokens) and pays for it in both tokens. No price is used to value a deposit, which rules out the spot-price deposit
  attack that drained Gamma (2024).
- **Rounding always favours the vault.** Deposits round liquidity and amounts up, withdrawals round down. A deposit
  followed by a withdrawal can never return more of either token than was paid. Repeated small rounding gains are how
  Bunni v2 lost $8.4M (2025); this is fuzzed and checked as an invariant here.
- **LPs can always leave.** Withdrawals do not read the oracle or the session and work during halts, with a dead
  oracle, and at any pool price.
- **Shares stay inside the allowlist.** Only allowlisted LPs can receive shares, by deposit or by transfer. An LP the
  venue removes from the allowlist can still withdraw.
- Deposits are refused while halted, or, while liquidity is deployed, if the pool price is further from the oracle
  than `maxDeviationTicks` plus the session's drift threshold.
- 1,000 shares are burned on the first deposit.

## Results: passive LP vs Afterbell

`test/WeekReplay.t.sol` simulates trading weeks for a $200 stock against two pools with the same capital
(1,000 shares + $200,000) and the same traders:

- **Passive:** a plain v4 pool, 0.30% fee, fixed ±10% range.
- **Afterbell:** the default configuration above.

Every 30 minutes the true price moves, the oracle publishes it with the session's status, an arbitrageur trades each
pool towards the true price when that pays after fees, and ordinary traders buy and sell. Each week has a one-hour
news halt with a 3–8% jump, a weekend on perps prices, a 1–5% gap at the Sunday open, and a gap at the Monday open.

To keep the comparison honest, the headline run uses **fee-elastic flow**: whenever Afterbell charges more than
0.30%, its trading volume shrinks in proportion, so a higher fee earns it nothing extra. Whatever edge remains comes
only from not being picked off.

**30 random weeks, fee-elastic flow** (`test_weekReplay_monteCarlo`):

| Per week, average | Passive LP | Afterbell |
|---|---|---|
| Lost to arbitrage | $4,804 | **$300** (−94%) |
| Earned from ordinary flow | $14,368 | $13,122 |
| Weeks Afterbell finished ahead | | **19 of 30** |
| Afterbell minus passive | | **+$3,071** |

With identical flow in both pools (`test_weekReplay_monteCarlo_sameFlow`), Afterbell finishes ahead in 30 of 30 weeks,
by $14,787 on average.

![Monte Carlo](demo/montecarlo.png)

One of those weeks, step by step. At Wednesday's halt the true price jumps 6% on other venues; the passive pool is
picked off at the stale price, Afterbell refuses to trade until the halt ends and then reopens at the new price:

![One week](demo/week-replay.png)

A single week is mostly inventory luck (whoever held more stock before a jump wins that week), which is why the
averages matter.

```bash
forge test --match-contract WeekReplay -vv   # writes demo/*.csv
python3 demo/plot.py                          # writes demo/*.png
```

The simulation assumes the oracle update lands before the arbitrageur's trade. See Limitations.

## Tests

160 tests, all passing on both the default and the via-IR deploy profile. Every hook test file also runs with the
stock as `currency1` (the pool price is then the inverse of the oracle price).

| File | Covers |
|---|---|
| `AfterbellHook.t.sol` | pool binding, hook-owned liquidity (fuzzed), first deposit moves price and centres the range, fees per session, spread floor, drift, same-block oracle updates, pool-price pushes ignored |
| `Sessions.t.sol` | halts, reopen surge decay, gap not arbitraged at reopen, closed/disabled sessions, stale/expired/unknown/mid=0 oracle cases, venue vs curator permissions, bounds clamping |
| `Vault.t.sol` | pro-rata amounts, fuzzed round trips, many small withdrawals vs one, full exit leaves dust, exits during halts and with a dead oracle, fees, slippage, price checks, allowlisted share holders |
| `Libraries.t.sol` | session table, staleness, tick flooring (fuzzed), price conversion round trips (fuzzed, both token orders, 6/18 decimals) |
| `invariant/` | random sequences of trades, deposits, withdrawals, oracle moves, halts and time: everyone can always exit with their pro-rata share; all pool liquidity is hook-owned; ranges stay aligned; no swap while halted; round trips never profit |
| `WeekReplay.t.sol` | the comparison above |
| `Deploy.t.sol` | the deployment script against a local PoolManager |

```bash
forge test
FOUNDRY_PROFILE=deploy forge test   # same suite on the bytecode that gets deployed
```

## Gas (local, approximate)

| Operation | Gas |
|---|---|
| Swap, no rebalance | ~200k |
| Swap that triggers a rebalance | ~580k |
| `poke()` rebalance by a keeper | ~505k |
| Deposit / withdraw | ~280k / ~220k |

Rebalances happen only when the session changes or the oracle drifts past the threshold. A
keeper calling `poke()` at session boundaries takes that cost off traders.

## Layout

```
src/
  AfterbellHook.sol        hook + vault: sessions, fees, rebalancing, deposits/withdrawals
  AfterbellConfig.sol      venue / curator / halt-relay roles, per-session bounds and params
  AfterbellLens.sol        read-only vault totals (kept out of the hook for contract size)
  libraries/SessionLib.sol     v11 report -> session + usable price (fail-safe to HALTED)
  libraries/OraclePriceLib.sol oracle price -> sqrtPriceX96, tick alignment
  interfaces/IAfterbellOracle.sol  report with the Chainlink Data Streams v11 (RWA) fields
  mocks/MockMarketOracle.sol   test/demo oracle that can reproduce v11 edge cases
script/DeployAfterbell.s.sol   mined hook address, default config, pool at the oracle price
```

## Build and deploy

```bash
git clone --recursive https://github.com/bertankofon/uniswapv4-afterbell
forge test

# The hook fits under the 24 KB limit only when compiled through via-IR:
FOUNDRY_PROFILE=deploy forge build --sizes
POOL_MANAGER=... STOCK_TOKEN=... QUOTE_TOKEN=... \
  FOUNDRY_PROFILE=deploy forge script script/DeployAfterbell.s.sol --rpc-url $RPC_URL --broadcast
```

Without `ORACLE`, the script deploys a `MockMarketOracle` seeded at `START_PRICE` (default $200).

## Limitations and next steps

- **Oracle latency.** The edge depends on the oracle update landing before the arbitrage. With Chainlink Data Streams
  (pull-based), the next step is to accept the signed report in `hookData` and verify it in `beforeSwap`, so every
  swap brings its own fresh price.
- **Curator timelock.** Curator changes are immediate today. Risk-increasing changes (wider bounds use, lower fees)
  should go through a timelock, with risk-reducing ones immediate, as in Morpho Vault V2.
- **Curator fee.** There is no performance fee yet.
- **Swapper allowlist.** Afterbell allowlists LPs. Swapper permissioning is meant to come from Uniswap Permissioned
  Pools.
- **Single LP class.** No per-LP lockups or withdrawal queues.
- **Router compatibility.** When a swap triggers a rebalance, the hook settles its own balances inside `beforeSwap`,
  which calls `sync`. A router that calls `sync` *before* the swap and `settle` after it would see its sync overwritten
  and its transaction revert (nothing is lost). Routers that settle after the swap, like V4Router, are unaffected.
  Keeping the hook's idle balance as ERC-6909 claims would remove the need to sync.
- **Price range.** Oracle prices so extreme that the pool price overflows (below about $5e-8 per share for some
  token orders) make swaps revert. Withdrawals are unaffected.
- **The simulation is a model.** It uses a scripted random walk with jumps and a single arbitrageur.

## Internal security review

The contracts went through a separate adversarial review pass, done without the author's reasoning in hand. This is
not a professional audit. It found no critical issues and confirmed against the v4-core source that withdrawals
cannot be blocked, rounding favours the vault, and the price-move swap and nested settlement are sound. Its findings,
each fixed with a regression test:

| Finding | Fix |
|---|---|
| A `poke()` before a same-block oracle update used up the block's one rebalance, leaving a stale range to trade against | rebalances follow every oracle move; only empty re-deploys are rate-limited |
| Halts and outages seen only by reverting swaps were never recorded, so no reopen followed without a keeper | reopen after `reopenAfterSilence` without observations |
| The curator's drift threshold had no upper bound | drift may not exceed the range half-width |
| Deposits stuck while a session was off, or while the pool trailed the oracle within the drift | price check only with liquidity deployed, drift tolerated |
| An unconfigured REOPEN slot meant a one-tick range and no spread floor | REOPEN falls back to the market session |
| The halt relay could lift a venue-imposed halt | only the venue can |
| `currentFee()` missed a reopen not yet recorded | views compute pending reopens |

## Partner integrations

No partner integrations. The oracle interface mirrors the fields of Chainlink Data Streams v11 reports so a real
feed can be plugged in later, but this project runs against a mock oracle.

## Credits

- [OpenZeppelin Uniswap Hooks](https://github.com/OpenZeppelin/uniswap-hooks): `BaseHook`, `CurrencySettler`
- [Uniswap v4 core and periphery](https://github.com/Uniswap/v4-core): libraries, test utilities (`Deployers`),
  `LiquidityAmounts`, `HookMiner`
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts): `ERC20`, `SafeERC20`, `Math`
- Design references: Arrakis and Charm (rebalance triggers, deviation checks), Morpho Vault V2 (curator/sentinel
  split, bounds), post-mortems of Bunni v2 and Gamma (vault rounding and deposit pricing).
