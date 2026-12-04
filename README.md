# Afterbell

![Afterbell](demo/thumbnail.png)

[![test](https://github.com/bertankofon/uniswapv4-afterbell/actions/workflows/test.yml/badge.svg)](https://github.com/bertankofon/uniswapv4-afterbell/actions/workflows/test.yml)

**Live site:** [afterbell-uhi.vercel.app](https://afterbell-uhi.vercel.app) (landing, a tradeable app on four Unichain Sepolia markets with real prices, docs)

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

0. **Takes the trader's signed price report, if any.** The oracle can be pull-based: the swap's `hookData` can carry
   the latest signed report (Chainlink Data Streams v11 format), which `DataStreamsOracle` verifies through a
   VerifierProxy-style contract and keeps if it is newer. The trade then runs against a price that is fresh at that
   block.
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
| **Venue** (regulated operator) | set per-session bounds (allowed, min/max fee, min/max width), timings, the LP allowlist and the performance-fee cap (at most 20%); appoint curator and halt relay; halt |
| **Curator** (strategy manager) | choose per-session fee, width and drift threshold, and its performance fee, only inside the venue's bounds |
| **Halt relay** | halt and resume, mirroring the underlying stock (a halt the venue imposed can only be lifted by the venue) |

The venue's bounds are applied when parameters are read, so tightening them takes effect immediately without the
curator doing anything.

The venue can appoint **`AfterbellCurator`** as the curator: a timelock in front of the strategy, following the
curator/sentinel split of Morpho Vault V2. Changes that only make the pool safer for LPs apply at once (a higher fee, a
wider range, a tighter drift threshold, a session switched off, a lower performance fee). Anything else waits for the
timelock, during which LPs can leave and the guardian can revoke it. The guardian can also switch a session off at any
time, and the strategist cannot remove the guardian.

**Performance fee.** The curator takes its cut (venue cap, hard cap 20%) only from swap fees, at the moment the hook
collects them, and never from principal. The cut is held apart from the vault until the curator claims it; share
maths and rebalances never touch it, and an invariant checks it is always fully backed. Before the rate or the cap
changes, and before the venue replaces the curator, the hook collects every fee earned so far at the old terms, so no
change reaches back.

### Vault

- **In-kind, pro-rata.** A deposit buys `shares / totalSupply` of everything the vault holds (both ranges and idle
  tokens) and pays for it in both tokens. No price is used to value a deposit, which rules out the spot-price deposit
  attack that drained Gamma (2024).
- **Rounding always favours the vault.** Deposits round liquidity and amounts up, withdrawals round down. A deposit
  followed by a withdrawal can never return more of either token than was paid. Repeated small rounding gains are how
  Bunni v2 lost $8.4M (2025); this is fuzzed and checked as an invariant here.
- **LPs can always leave.** Withdrawals do not read the oracle or the session and work during halts, with a dead
  oracle, and at any pool price.
- **Shares stay inside the allowlist.** The share token (ABLP) can only be minted or transferred to allowlisted LPs.
  An LP the venue removes from the allowlist can still withdraw.
- Deposits are refused while halted, or, while liquidity is deployed, if the pool price is further from the oracle
  than `maxDeviationTicks` plus the session's drift threshold.
- 1,000 shares are burned on the first deposit.

### Works with Uniswap's periphery

`test/Routing.t.sol` runs Uniswap's own **V4Quoter** and **V4Router** (the router behind the Universal Router) against
the pool. Quotes equal what the swap pays out, also when the swap first re-centres the range: the quoter simulates the
hook's rebalance and reverts it. Quotes reflect the session fee, and while halted the quote reverts, so a router simply
finds no route through the pool. The pool uses a dynamic fee, so routers have to quote it rather than assume a fee
tier.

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

| Per week | Passive LP | Afterbell |
|---|---|---|
| Lost to arbitrage, average | $4,804 | **$300** (−94%) |
| Weeks with less lost to arbitrage | | **30 of 30** |
| Earned from ordinary flow, average | $14,368 | $13,122 |
| Afterbell minus passive, average (95% interval) | | **+$3,072** (+$1,199 to +$4,945) |
| Afterbell minus passive, median | | +$547 |
| Weeks Afterbell finished ahead | | 19 of 30 |

The arbitrage result is robust: Afterbell loses less in every one of the 30 weeks. The bottom line is noisier,
because whoever held more stock before a jump wins that week, but the average edge is clearly positive.

**With a 10% curator fee** (`test_weekReplay_monteCarlo_curatorFee`), the LP's average edge net of the fee is
+$1,777 a week (95% interval −$96 to +$3,650; ahead in 11 of 30 weeks). In this model the arbitrage saved, about
$4,500 a week, is the budget for both the LPs' edge and the curator's fee, and 10% of fees already uses a good part of
it. That is why the venue caps the fee and the timelock makes raising it slow.

With identical flow in both pools (`test_weekReplay_monteCarlo_sameFlow`), Afterbell finishes ahead in 30 of 30 weeks,
by $14,787 on average.

![Monte Carlo](demo/montecarlo.png)

One of those weeks, step by step. At Wednesday's halt the true price jumps 6% on other venues; the passive pool is
picked off at the stale price, Afterbell refuses to trade until the halt ends and then reopens at the new price:

![One week](demo/week-replay.png)

```bash
forge test --match-contract WeekReplay -vv --threads 1   # writes demo/*.csv (about 7 GB of memory)
python3 demo/plot.py                                      # writes demo/*.png
```

The simulation assumes the oracle update lands before the arbitrageur's trade. With signed reports in `hookData`, any
trader or keeper can make that happen: a trade carrying a newer report moves the range before it executes
(`test_swapWithReportRecentresBeforeTheTrade`). An arbitrageur will not bring a report that hurts them, though, so
with a pull oracle the pool is only as fresh as the last report someone brought; such deployments should set a short
`maxStaleness`.

## Try it

### A scripted week on a local chain

```bash
./demo/local-demo.sh
```

Starts anvil, deploys everything with `script/DemoDeploy.s.sol` (its own PoolManager, test tokens, mock oracle, the
hook, a timelocked curator with a 10% fee, a router, a seeded vault) and walks through regular hours, post-market,
overnight, a halt with a 6% jump, the reopen, the weekend, the Monday gap, and the curator claiming its fees,
printing the pool after each step. `PAUSE=1` waits for Enter between steps.

The same script also runs against an anvil fork of **Unichain Sepolia**, using Uniswap's deployed PoolManager:

```bash
anvil --fork-url https://sepolia.unichain.org --port 8546
RPC_URL=http://127.0.0.1:8546 ./demo/local-demo.sh
```

### Dashboard

```bash
anvil                                    # in one terminal
FOUNDRY_PROFILE=deploy forge script script/DemoDeploy.s.sol --rpc-url http://127.0.0.1:8545 \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
  --broadcast --gas-estimate-multiplier 300
python3 -m http.server 8090              # then open http://localhost:8090/app/ (vault: app/vault.html)
```

![Afterbell dashboard](demo/dashboard.png)

The site has three pages, no build step: a landing page (`app/index.html`) with two small simulations (the session
clock, and a price jump in an ordinary pool next to Afterbell), the app (`app/vault.html`) and the docs
(`app/docs.html`). Logo: `app/logo.svg`.

`app/vault.html` is laid out like a curated-vault page. It shows:

- **Headline numbers.** Oracle price, pool price and its gap to the oracle, the session's swap fee, and the vault's value.
- **Market session.** The session the hook is in, where the oracle's report sits in the US trading day, report age,
  halt relay and reopen window.
- **Oracle vs pool.** Both prices over time with a strip coloured by session (hover for each step), and a liquidity
  view of the main and limit ranges.
- **Sessions.** Every session's fee and range width, with the live one marked.
- **Liquidity and fees.** Vault composition, the ranges, the performance fee and cap, and the curator's unclaimed fees.
- **Roles.** Venue, timelocked curator, guardian, halt relay and oracle.
- **Activity.** Swaps and every hook action, in plain words.
- **Swap.** A buy/sell card on the right with a live quote as you type; if the trade would make the hook re-centre
  first, the quote already includes that.

`app/docs.html` explains how the system works in plain language, in the same design; the **Docs** link in the
dashboard opens it.

After each transaction a notification lists what the hook did inside it, for example the free price move and the
re-centring that a normal pool would not show.

On the live site anyone can trade: connect a wallet, take test ETH from a Unichain Sepolia faucet, mint test USDC and
stock with one click, and buy or sell on any of the four markets. The **market clock** under the headline shows the
live New York session and lets you pick any of the five (pre-market, regular, post-market, overnight, weekend) to
preview its fee, range and the cost of a trade; the venue's wallet (and a local
chain) can also apply the previewed session to the pool.

On a local chain the **market controls** publish v11 oracle reports, halts and resumes, poke, claim fees and move the
clock. The key above is anvil's public test key. Pass `?rpc=` for another network, `?m=TSLA` (or NVDA, AAPL, AMZN) to
open a market, and `?theme=light` or `?theme=dark` to pick a theme.

### Testnet: live on Unichain Sepolia

Four tokenized-stock markets run on **Unichain Sepolia** (chain 1301) against Uniswap's own v4 PoolManager: TSLA, NVDA,
AAPL and AMZN, each paired with a test USDC. Each market has its own oracle, Afterbell hook, timelocked curator and a
vault seeded with $200,000 a side. The tokens are test tokens anyone can mint from the app; they are not issued by or
affiliated with the companies.

**Real prices, real sessions.** `script/relay.py` runs every 10 minutes as a GitHub Action
(`.github/workflows/relay.yml`). It reads each stock's latest price, pre- and post-market included, from Yahoo
Finance's public chart data, works out the US equity session from the New York clock (pre, regular, post, overnight,
weekend), pushes both to the market's oracle in the Data Streams v11 shape, and pokes the hook. So the pools move with
the real stock and change fee and range width as the real trading day moves on. This stands in for a Chainlink Data
Streams feed, which needs a commercial API key; `DataStreamsOracle` is the drop-in for production.

| Market | Hook | Oracle (v11 format) | Test stock | Curator (1 h timelock) |
|---|---|---|---|---|
| **TSLA** | [`0x0ed2179D703124BA9D4D4f1522c4023266Bdaa80`](https://sepolia.uniscan.xyz/address/0x0ed2179D703124BA9D4D4f1522c4023266Bdaa80) | [`0x0eB3aB74850624a6CB8F1a3780801421A9Ff4fE3`](https://sepolia.uniscan.xyz/address/0x0eB3aB74850624a6CB8F1a3780801421A9Ff4fE3) | [`0xa5E454CE5BCBC278E0D46F544EFeC4Ec6b45DDC2`](https://sepolia.uniscan.xyz/address/0xa5E454CE5BCBC278E0D46F544EFeC4Ec6b45DDC2) | [`0x8F1f7c90d05a44cD1d56a57bB1afF7FdC0a0BFE4`](https://sepolia.uniscan.xyz/address/0x8F1f7c90d05a44cD1d56a57bB1afF7FdC0a0BFE4) |
| **NVDA** | [`0xbb4872698945f0A59727177196d5351a5eD12A80`](https://sepolia.uniscan.xyz/address/0xbb4872698945f0A59727177196d5351a5eD12A80) | [`0x95Ae47FeEA48461DC05baB144E296362A948ebf0`](https://sepolia.uniscan.xyz/address/0x95Ae47FeEA48461DC05baB144E296362A948ebf0) | [`0xde6bdb25516Ce7738382D80Ac43D39C46a7B5365`](https://sepolia.uniscan.xyz/address/0xde6bdb25516Ce7738382D80Ac43D39C46a7B5365) | [`0xaf63A5a844d1Bd5feEb57a10Ff9F4767E98df61B`](https://sepolia.uniscan.xyz/address/0xaf63A5a844d1Bd5feEb57a10Ff9F4767E98df61B) |
| **AAPL** | [`0xFb8AEc10f1c3aFEf269fe469ad8423109579aa80`](https://sepolia.uniscan.xyz/address/0xFb8AEc10f1c3aFEf269fe469ad8423109579aa80) | [`0xe352197E76c98FFC89DB2206684FF0B893912DEd`](https://sepolia.uniscan.xyz/address/0xe352197E76c98FFC89DB2206684FF0B893912DEd) | [`0x7a82EC45389c8F75021A97b456A651EBE29D20e9`](https://sepolia.uniscan.xyz/address/0x7a82EC45389c8F75021A97b456A651EBE29D20e9) | [`0xc96C013ce649E4bFDc0B5913d17185F66db00E77`](https://sepolia.uniscan.xyz/address/0xc96C013ce649E4bFDc0B5913d17185F66db00E77) |
| **AMZN** | [`0xBFb63e9b5c91e440e6d29736B4c256c487d32A80`](https://sepolia.uniscan.xyz/address/0xBFb63e9b5c91e440e6d29736B4c256c487d32A80) | [`0x45C758Ae3f16216f44c0e985196566B85983f158`](https://sepolia.uniscan.xyz/address/0x45C758Ae3f16216f44c0e985196566B85983f158) | [`0x677432001266EC2AACa0D4565f8e21367754917C`](https://sepolia.uniscan.xyz/address/0x677432001266EC2AACa0D4565f8e21367754917C) | [`0xaD951E0dC51E784b05101294416d3544E062EE05`](https://sepolia.uniscan.xyz/address/0xaD951E0dC51E784b05101294416d3544E062EE05) |

| Shared | Address |
|---|---|
| Test USDC | [`0xd0B78E49dc99547dF087Cc173e0819cEB3d6314C`](https://sepolia.uniscan.xyz/address/0xd0B78E49dc99547dF087Cc173e0819cEB3d6314C) |
| Swap router (`PoolSwapTest`) | [`0xE9629E0cc72f3eCCFe1cc629B000A650c871ac4b`](https://sepolia.uniscan.xyz/address/0xE9629E0cc72f3eCCFe1cc629B000A650c871ac4b) |
| Uniswap v4 PoolManager | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://sepolia.uniscan.xyz/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |

Every address is also in `deployments/1301.json` and every transaction in `broadcast/MarketsDeploy.s.sol/1301/`.
On testnet the hooks accept reports up to a day old (`setTiming`), so a stalled scheduler does not halt the pools;
locally the 10-minute rule applies.

To deploy your own (116 transactions, about 51M gas in all):

```bash
FOUNDRY_PROFILE=deploy forge script script/MarketsDeploy.s.sol --rpc-url https://sepolia.unichain.org \
  --account <your keystore> --sender <your address> --broadcast --gas-estimate-multiplier 200 --slow
RELAYER_PRIVATE_KEY=... python3 script/relay.py     # or add it as a repository secret for the scheduled relay
```

Keep the multiplier at 200: the hook's deployment uses 6.7M gas, and at 300 its gas limit goes over Unichain's
per-transaction cap. `script/DemoDeploy.s.sol` deploys a single market (with its own PoolManager on a local chain).

`MarketsDeploy` and `DemoDeploy` know Uniswap's PoolManager on Unichain Sepolia, Base Sepolia, Sepolia and Arbitrum Sepolia.

`script/Afterbell.s.sol` drives a deployment: `status`, `market(status, cents)`, `buy`, `sell`, `halt`, `resume`,
`poke`, `claimFees`. For a production pool, `script/DeployAfterbell.s.sol` deploys only the hook (with an existing
oracle and tokens). The gas estimate multiplier is needed because forge simulates every call of a script in one
warm-storage context and underestimates the first deposit and rebalances.

## Tests

252 tests, all passing on both the default and the via-IR deploy profile. Every hook test file also runs with the
stock as `currency1` (the pool price is then the inverse of the oracle price).

| File | Covers |
|---|---|
| `AfterbellHook.t.sol` | pool binding, hook-owned liquidity (fuzzed), first deposit moves price and centres the range, fees per session, spread floor, drift, same-block oracle updates, pool-price pushes ignored |
| `Sessions.t.sol` | halts, reopen surge decay, gap not arbitraged at reopen, closed/disabled sessions, stale/expired/unknown/mid=0 oracle cases, venue vs curator permissions, bounds clamping |
| `Vault.t.sol` | pro-rata amounts, fuzzed round trips, many small withdrawals vs one, full exit leaves dust, exits during halts and with a dead oracle, fees, slippage, price checks, allowlisted share holders |
| `DataStreams.t.sol` | signed v11 reports: verification, wrong feed or signer, older and expired reports ignored, a swap carrying a report re-centres before it trades, a stale oracle trades only with a fresh report |
| `PerformanceFee.t.sol` | caps, exact accrual on collection, nothing on principal, LP totals exclude the curator's part, claiming, fees stay payable after every LP has left |
| `CuratorTimelock.t.sol` | safer changes immediate, riskier ones queued, mixed changes queued, revocation, guardian brake, fee and timelock changes, venue bounds still apply |
| `Routing.t.sol` | V4Quoter quotes equal swaps, including rebalancing swaps; V4Router exact-in and exact-out; quotes revert while halted |
| `Libraries.t.sol` | session table, staleness, tick flooring (fuzzed), price conversion round trips (fuzzed, both token orders, 6/18 decimals) |
| `invariant/` | random sequences of trades, deposits, withdrawals, oracle moves, halts, time and fee claims with a 10% curator fee: everyone can always exit with their pro-rata share; all pool liquidity is hook-owned; ranges stay aligned; no swap while halted; round trips never profit; curator fees always backed |
| `WeekReplay.t.sol` | the comparison above |
| `Deploy.t.sol` | the deployment scripts against a local PoolManager |
| `Gas.t.sol` | the gas table below |

```bash
forge test --no-match-contract WeekReplay
FOUNDRY_PROFILE=deploy forge test --no-match-contract WeekReplay   # same suite on the bytecode that gets deployed
```

## Gas

Measured by `test/Gas.t.sol` on the deploy profile, including the test router:

| Operation | Gas |
|---|---|
| Swap, no rebalance | ~264k |
| Swap that triggers a rebalance | ~727k |
| `poke()` rebalance by a keeper | ~577k |
| Deposit / withdraw | ~307k / ~231k |

Rebalances happen only when the session changes or the oracle drifts past the threshold. A keeper calling `poke()` at
session boundaries takes that cost off traders.

## Layout

```
src/
  AfterbellHook.sol         hook + vault: sessions, fees, rebalancing, deposits/withdrawals, performance fee
  AfterbellConfig.sol       venue / curator / halt-relay roles, per-session bounds and params, fee cap
  AfterbellCurator.sol      timelocked curator with a guardian (appointed by the venue as curator)
  AfterbellShares.sol       the vault's share token, allowlisted holders only (deployed by the hook)
  AfterbellMath.sol         stateless price and liquidity maths (deployed by the hook, for code size)
  AfterbellLens.sol         read-only vault totals
  oracles/DataStreamsOracle.sol  pull-based oracle: verifies signed Chainlink Data Streams v11 reports
  libraries/SessionLib.sol       v11 report -> session + usable price (fail-safe to HALTED)
  libraries/OraclePriceLib.sol   oracle price -> sqrtPriceX96, tick alignment
  interfaces/IAfterbellOracle.sol  report with the v11 fields, plus update(signedReport)
  mocks/MockMarketOracle.sol     push-based test oracle that can reproduce v11 edge cases
  mocks/MockVerifierProxy.sol    verifier stand-in: same payload layout, one signing key
script/
  DeployAfterbell.s.sol     hook at a mined address, default config, pool at the oracle price
  DemoDeploy.s.sol          a complete single-market demo deployment (tokens, oracle, hook, curator, router, vault)
  MarketsDeploy.s.sol       the four-market testnet deployment (TSLA, NVDA, AAPL, AMZN against test USDC)
  relay.py                  feeds the testnet oracles real prices and the New York session (runs every 10 min)
  Afterbell.s.sol           command line for a demo deployment
app/index.html              landing page
app/vault.html              dashboard (the app)
app/logos.js                stock logos for the test markets
app/docs.html               how it works, in plain language
demo/                       simulation results, charts, scripted local week
```

The hook is 24,216 bytes on the deploy profile (24,576 allowed). To get there, the share token and the TickMath and
liquidity maths live in two small contracts the hook deploys in its constructor; this costs about 6k gas per swap and
16k per rebalance.

## Limitations and next steps

- **Signed reports are tested with a mock verifier.** `DataStreamsOracle` follows the documented Data Streams
  VerifierProxy interface and v11 schema, but it has only been run against `MockVerifierProxy` (the same payload
  layout and digest, one signing key instead of a DON quorum), not a live feed. It passes an empty fee payload, as
  under subscription billing; a verifier that charges fees onchain would need the oracle to hold and approve them.
- **Any non-empty `hookData` is read as a signed report.** A router that passes `hookData` for another purpose to
  this pool would see its swap revert.
- **Swapper allowlist.** Afterbell allowlists LPs. Swapper permissioning is meant to come from Uniswap Permissioned
  Pools.
- **Router settlement order.** When a swap triggers a rebalance, the hook settles its own balances inside
  `beforeSwap`, which calls `sync`. A router that calls `sync` *before* the swap and `settle` after it would see its
  sync overwritten and its transaction revert (nothing is lost). V4Router, and so the Universal Router, settles after
  the swap and is unaffected. Keeping the hook's idle balance as ERC-6909 claims would remove the need to sync.
- **Single LP class.** No per-LP lockups or withdrawal queues.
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

A second pass over the code added in the last days (signed reports, performance fee, timelocked curator, the share
and maths split) found three more, also fixed with regression tests:

| Finding | Fix |
|---|---|
| Anyone could trigger the hook's fee payout, so fees landed in `AfterbellCurator` outside its own claim and stayed there | only the curator can claim; `AfterbellCurator.claimFees` forwards everything it holds |
| While the venue clamped a session's bounds, parameters equal to the clamped ones passed as "no riskier" and skipped the timelock, then took effect when the bounds were relaxed | a change must be no riskier than both the clamped and the stored parameters |
| A performance-fee raise also took its cut of fees earned before it but not yet collected | fees are collected at the old rate before the rate, the cap or the curator changes |

## Partner integrations

**Unichain.** Afterbell is deployed and live on Unichain Sepolia (chain 1301) against Uniswap's own v4 PoolManager
there: four tokenized-stock markets (TSLA, NVDA, AAPL, AMZN test tokens against a test USDC), each with its own
oracle, hook, timelocked curator and seeded vault, fed real prices and the New York session every 10 minutes, and
tradeable from the live site. Addresses are in [Testnet: live on Unichain Sepolia](#testnet-live-on-unichain-sepolia).

No other partner integrations. The oracle interface follows the Chainlink Data Streams v11 report format, but the demo
is not connected to a live Chainlink feed.

## Credits

- [OpenZeppelin Uniswap Hooks](https://github.com/OpenZeppelin/uniswap-hooks): `BaseHook`, `CurrencySettler`
- [Uniswap v4 core and periphery](https://github.com/Uniswap/v4-core): libraries, test utilities (`Deployers`,
  `PoolSwapTest`), `LiquidityAmounts`, `HookMiner`, `V4Quoter`, `V4Router` (tests)
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts): `ERC20`, `SafeERC20`, `Math`,
  `ECDSA`
- [Chainlink Data Streams docs](https://docs.chain.link/data-streams): v11 report schema and VerifierProxy interface
- Design references: Arrakis and Charm (rebalance triggers, deviation checks), Morpho Vault V2 (curator/sentinel
  split, timelocks, bounds), post-mortems of Bunni v2 and Gamma (vault rounding and deposit pricing).
