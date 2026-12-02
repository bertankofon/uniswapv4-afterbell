// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";
import {OraclePriceLib} from "../src/libraries/OraclePriceLib.sol";

/// @title Week replay
/// @notice Simulated trading weeks for a $200 tokenized stock, run against two pools with the same capital
/// (1,000 shares + $200,000) and the same order flow:
///   - Passive: a plain v4 pool, static 0.30% fee, fixed range of about +-10% around the starting price.
///   - Afterbell: the hook, configured as in the fixture (0.30% regular, wider and dearer outside hours).
///
/// Every 30 minutes: the "true" price moves, the oracle publishes it with the session's status, an arbitrageur
/// trades each pool towards the true price when that pays after fees, and ordinary traders buy and sell.
/// Each week has the same calendar of events, with a random size and direction per week:
///   - Wed 11:00  news + one-hour halt: the true price jumps 3-8% (up or down) on other venues.
///   - Fri 20:00  weekend: CLOSED, the oracle keeps publishing a perps-derived price.
///   - Sun 20:00  reopen: the real market opens 1-5% away from where weekend perps left it.
///   - Mon 09:30  regular open gaps up to 2% from the overnight price.
///
/// Order flow into Afterbell shrinks in proportion to its fee whenever that fee is above the passive pool's 0.30%
/// ("fee-elastic" flow), so higher off-hours fees earn nothing extra and Afterbell's edge comes only from not being
/// picked off. The `sameFlow` variants drop that assumption.
///
/// One week is mostly inventory luck: whoever happened to hold more stock before a jump wins that week. The Monte
/// Carlo runs average many weeks so the systematic parts (arbitrage loss, flow income) show through.
///
/// Other simplifications: the arbitrageur moves each pool to the edge of its fee band in one trade; the true price
/// is a random walk with scripted jumps; there is one LP per pool.
contract WeekReplayTest is AfterbellFixture {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 constant STEP = 30 minutes;
    uint256 constant STEPS = 7 * 48; // Monday 04:00 to Monday 04:00
    int24 constant PASSIVE_HALF_WIDTH = 960; // ~+-10%
    uint24 constant PASSIVE_FEE = 3000;

    PoolKey passiveKey;
    PoolId passiveId;
    int24 passiveLower;
    int24 passiveUpper;
    uint256 passiveIdle0; // capital the passive LP could not put in range, still theirs
    uint256 passiveIdle1;

    uint256 truePrice = START_PRICE;
    uint256 seed;

    struct Result {
        int256 passiveVsHodl; // USD, 6 decimals
        int256 afterbellVsHodl;
        int256 arbPassive;
        int256 arbAfterbell;
        int256 flowPassive;
        int256 flowAfterbell;
        uint256 hodl;
    }

    // Arbitrage profit taken from each pool, valued at the true price (USD, 6 decimals).
    int256 arbFromPassive;
    int256 arbFromAfterbell;
    uint256 afterbellRefusedArbs;
    uint256 afterbellBlockedArbs;
    // What ordinary traders gave each LP (fees plus price impact), valued at the true price (USD, 6 decimals).
    int256 flowToPassive;
    int256 flowToAfterbell;
    uint256 volumePassive;
    uint256 volumeAfterbell;

    /// When true (the headline run), order flow into Afterbell shrinks in proportion to its fee whenever that fee is
    /// above the passive pool's 0.30%, so a higher fee earns no extra fee income. What remains of Afterbell's edge then
    /// comes from risk management alone.
    bool elasticFlow;
    bool assertEdge = true;
    string csvPath;

    function setUp() public override {
        super.setUp();
        _seed();
        _deployPassive();
    }

    /// One week, fee-elastic flow, written to demo/week-replay.csv for charts. The asserted property is the
    /// systematic one: arbitrage takes far less from Afterbell. The final values depend on this week's path.
    function test_weekReplay() public {
        elasticFlow = true;
        csvPath = "demo/week-replay.csv";
        _run();
        _summary();

        assertLt(arbFromAfterbell * 10, arbFromPassive, "arbitrage takes less than a tenth as much from Afterbell");
    }

    function test_weekReplay_monteCarlo() public {
        _monteCarlo(true, _weeks(), "demo/montecarlo.csv");
    }

    /// The headline run again with the curator taking a 10% performance fee: the LP's result is net of it. Over 30
    /// weeks the average edge stays positive but is no longer clearly distinguishable from zero (the 95% interval
    /// touches it), so only the arbitrage result is asserted here.
    function test_weekReplay_monteCarlo_curatorFee() public {
        assertEdge = false;
        hook.setPerformanceFeeCap(200_000);
        vm.prank(curator);
        hook.setPerformanceFee(100_000);
        _monteCarlo(true, _weeks(), "demo/montecarlo-curator-fee.csv");
    }

    function test_weekReplay_monteCarlo_sameFlow() public {
        _monteCarlo(false, _weeks(), "demo/montecarlo-same-flow.csv");
    }

    /// 30 weeks unless MC_WEEKS says otherwise. Fewer weeks are too noisy for the average-edge assertion.
    function _weeks() internal view returns (uint256) {
        return vm.envOr("MC_WEEKS", uint256(30));
    }

    function _monteCarlo(bool elastic, uint256 weeks_, string memory path) internal {
        vm.writeFile(
            path, "week,hodl,passive_vs_hodl,afterbell_vs_hodl,arb_passive,arb_afterbell,flow_passive,flow_afterbell\n"
        );
        Result[] memory results = new Result[](weeks_);
        uint256 t0 = vm.getBlockTimestamp();
        uint256 b0 = vm.getBlockNumber();

        for (uint256 w; w < weeks_; w++) {
            uint256 snap = vm.snapshotState();
            seed = w + 1;
            elasticFlow = elastic;
            _run();
            results[w] = _result();
            vm.revertToStateAndDelete(snap);
            vm.warp(t0);
            vm.roll(b0);

            Result memory r = results[w];
            vm.writeLine(
                path,
                string.concat(
                    vm.toString(w + 1),
                    ",",
                    vm.toString(r.hodl / 1e6),
                    ",",
                    _signed(r.passiveVsHodl),
                    ",",
                    _signed(r.afterbellVsHodl),
                    ",",
                    _signed(r.arbPassive),
                    ",",
                    _signed(r.arbAfterbell),
                    ",",
                    _signed(r.flowPassive),
                    ",",
                    _signed(r.flowAfterbell)
                )
            );
        }

        int256 edge;
        int256 arbP;
        int256 arbA;
        int256 flowP;
        int256 flowA;
        uint256 wins;
        for (uint256 w; w < weeks_; w++) {
            Result memory r = results[w];
            edge += r.afterbellVsHodl - r.passiveVsHodl;
            arbP += r.arbPassive;
            arbA += r.arbAfterbell;
            flowP += r.flowPassive;
            flowA += r.flowAfterbell;
            if (r.afterbellVsHodl > r.passiveVsHodl) wins++;
        }
        int256 n = int256(weeks_);

        console.log(elastic ? "=== Monte Carlo, fee-elastic flow ===" : "=== Monte Carlo, same flow ===");
        console.log("Weeks:                                     ", weeks_);
        console.log("Weeks Afterbell LP beat passive LP:        ", wins);
        console.log("Avg Afterbell minus passive, per week ($): ", _signed(edge / n));
        console.log("Avg arbitrage loss, passive ($):           ", _signed(arbP / n));
        console.log("Avg arbitrage loss, Afterbell ($):         ", _signed(arbA / n));
        console.log("Avg flow income, passive ($):              ", _signed(flowP / n));
        console.log("Avg flow income, Afterbell ($):            ", _signed(flowA / n));

        assertLt(arbA * 10, arbP, "arbitrage takes less than a tenth as much from Afterbell");
        if (assertEdge) assertGt(edge, 0, "Afterbell LP beats the passive LP on average");
    }

    function _result() internal view returns (Result memory r) {
        r.hodl = _hodlValue();
        r.passiveVsHodl = int256(_passiveValue()) - int256(r.hodl);
        r.afterbellVsHodl = int256(_value(truePrice)) - int256(r.hodl);
        r.arbPassive = arbFromPassive;
        r.arbAfterbell = arbFromAfterbell;
        r.flowPassive = flowToPassive;
        r.flowAfterbell = flowToAfterbell;
    }

    function _run() internal {
        bool writeCsv = bytes(csvPath).length != 0;
        if (writeCsv) {
            vm.writeFile(csvPath, "step,day,time,session,true_price,passive_value,afterbell_value,hodl_value\n");
        }

        for (uint256 step; step < STEPS; step++) {
            (uint256 day, uint256 minuteOfDay) = _clock(step);
            uint32 status = _status(day, minuteOfDay);
            bool halted = day == 2 && minuteOfDay >= 11 * 60 && minuteOfDay < 12 * 60;

            _moveTruePrice(step, day, minuteOfDay, status);

            vm.warp(vm.getBlockTimestamp() + STEP);
            vm.roll(vm.getBlockNumber() + 1);

            // Venue mirrors the halt of the underlying.
            if (halted && !hook.halted()) {
                vm.prank(relay);
                hook.halt();
            } else if (!halted && hook.halted()) {
                vm.prank(relay);
                hook.resume();
            }

            oracle.push(status, truePrice, _spreadBps(status));

            // Arbitrage first, then ordinary flow.
            arbFromPassive += _arb(passiveKey, PASSIVE_FEE);
            arbFromAfterbell += _arbAfterbell();
            _noise(step, status);

            if (writeCsv) _log(step, day, minuteOfDay, status);
        }
    }

    // ---------------------------------------------------------------------
    // Market script
    // ---------------------------------------------------------------------

    function _clock(uint256 step) internal pure returns (uint256 day, uint256 minuteOfDay) {
        uint256 minutes_ = 4 * 60 + step * 30; // starts Monday 04:00
        day = minutes_ / (24 * 60); // 0 = Monday
        minuteOfDay = minutes_ % (24 * 60);
    }

    function _status(uint256 day, uint256 m) internal pure returns (uint32) {
        bool weekday = day <= 4;
        // Weekend: Fri 20:00 to Sun 20:00.
        if ((day == 4 && m >= 20 * 60) || day == 5 || (day == 6 && m < 20 * 60)) return MarketStatus.CLOSED;
        if (day == 7) weekday = true; // Monday again
        if (!weekday) return MarketStatus.OVERNIGHT; // Sunday night
        if (m < 4 * 60 || m >= 20 * 60) return MarketStatus.OVERNIGHT;
        if (m < 9 * 60 + 30) return MarketStatus.PRE_MARKET;
        if (m < 16 * 60) return MarketStatus.REGULAR;
        return MarketStatus.POST_MARKET;
    }

    function _moveTruePrice(uint256 step, uint256 day, uint256 m, uint32 status) internal {
        // Calendar events, random size and direction per week.
        if (day == 2 && m == 11 * 60) _jump("halt news", 300, 800); // during the halt
        if (day == 6 && m == 20 * 60) _jump("sunday gap", 100, 500); // real market vs weekend perps
        if (day == 7 && m == 9 * 60 + 30) _jump("monday open", 0, 200);

        // Random walk; step volatility by session (basis points).
        uint256 vol = status == MarketStatus.REGULAR ? 30 : status == MarketStatus.CLOSED ? 20 : 12;
        int256 z = int256(uint256(keccak256(abi.encode("walk", seed, step))) % 2001) - 1000; // [-1000, 1000]
        truePrice = uint256(int256(truePrice) + int256(truePrice) * z * int256(vol) / 10_000_000);
    }

    /// Moves the true price by a random size in [minBps, maxBps], up or down. Week 0 (the single-week chart) uses
    /// fixed moves: +6% halt news, -3% Sunday gap, +1.5% Monday open.
    function _jump(string memory what, uint256 minBps, uint256 maxBps) internal {
        int256 bps;
        if (seed == 0) {
            bps = keccak256(bytes(what)) == keccak256("halt news")
                ? int256(600)
                : keccak256(bytes(what)) == keccak256("sunday gap") ? int256(-300) : int256(150);
        } else {
            uint256 r = uint256(keccak256(abi.encode(what, seed)));
            bps = int256(minBps + r % (maxBps - minBps + 1));
            if ((r >> 128) % 2 == 0) bps = -bps;
        }
        truePrice = uint256(int256(truePrice) * (10_000 + bps) / 10_000);
    }

    function _spreadBps(uint32 status) internal pure returns (uint256) {
        if (status == MarketStatus.REGULAR) return 4;
        if (status == MarketStatus.CLOSED) return 30;
        if (status == MarketStatus.OVERNIGHT) return 20;
        return 10;
    }

    // ---------------------------------------------------------------------
    // Traders
    // ---------------------------------------------------------------------

    /// Moves `k`'s price to the edge of its fee band around the true price, if it is outside. Returns the
    /// arbitrageur's profit at the true price.
    function _arb(PoolKey memory k, uint24 fee) internal returns (int256 profit) {
        (uint160 sqrtP,,,) = manager.getSlot0(k.toId());
        uint160 target = OraclePriceLib.toSqrtPriceX96(truePrice, _stockIs0(), _dec0(), _dec1());
        uint160 band = uint160(uint256(target) * fee / 2_000_000); // sqrt(1 +- fee) ~ 1 +- fee/2
        bool zeroForOne;
        uint160 limit;
        if (sqrtP + band < target) {
            (zeroForOne, limit) = (false, target - band);
        } else if (sqrtP > target + band) {
            (zeroForOne, limit) = (true, target + band);
        } else {
            return 0;
        }
        try swapRouter.swap(
            k, SwapParams({zeroForOne: zeroForOne, amountSpecified: -1e30, sqrtPriceLimitX96: limit}), settings, ""
        ) returns (
            BalanceDelta d
        ) {
            profit = _valueOfDelta(d);
        } catch {
            // On Afterbell the hook moved the pool to the oracle before the trade, past the arbitrageur's limit.
            if (address(k.hooks) != address(0)) afterbellBlockedArbs++;
            return 0;
        }
    }

    function _arbAfterbell() internal returns (int256) {
        if (hook.halted()) return 0;
        uint256 snap = vm.snapshotState();
        int256 profit = _arb(key, hook.currentFee());
        if (profit < 0) {
            // A real arbitrageur simulates first; the hook re-centred on the oracle, so there was nothing to take.
            vm.revertToStateAndDelete(snap);
            afterbellRefusedArbs++;
            hook.poke();
            return 0;
        }
        return profit;
    }

    function _noise(uint256 step, uint32 status) internal {
        uint256 base = status == MarketStatus.REGULAR ? 20_000e6 : 3_000e6;
        uint256 r = uint256(keccak256(abi.encode("noise", seed, step)));
        uint256 usdIn = base / 2 + (r % base);
        uint256 stockIn = (base / 2 + ((r >> 128) % base)) * 1e30 / truePrice; // USD 6dp -> stock 18dp

        _trade(passiveKey, !_stockIs0(), usdIn);
        _trade(passiveKey, _stockIs0(), stockIn);

        if (elasticFlow && !hook.halted()) {
            uint24 fee = hook.currentFee();
            if (fee > PASSIVE_FEE) {
                usdIn = usdIn * PASSIVE_FEE / fee;
                stockIn = stockIn * PASSIVE_FEE / fee;
            }
        }
        _trade(key, !_stockIs0(), usdIn);
        _trade(key, _stockIs0(), stockIn);
    }

    function _trade(PoolKey memory k, bool zeroForOne, uint256 amountIn) internal {
        try swapRouter.swap(
            k,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
            }),
            settings,
            ""
        ) returns (
            BalanceDelta d
        ) {
            int256 traderPnl = _valueOfDelta(d);
            (int256 dStock, int256 dUsd) = _stockIs0() ? (d.amount0(), d.amount1()) : (d.amount1(), d.amount0());
            uint256 notional = uint256(dUsd < 0 ? -dUsd : dUsd);
            dStock; // volume measured on the USD leg
            if (address(k.hooks) == address(0)) {
                flowToPassive -= traderPnl;
                volumePassive += notional;
            } else {
                flowToAfterbell -= traderPnl;
                volumeAfterbell += notional;
            }
        } catch {}
    }

    /// Router delta seen by the trader (positive = received), valued in USD at the true price.
    function _valueOfDelta(BalanceDelta d) internal view returns (int256) {
        (int256 dStock, int256 dUsd) = _stockIs0() ? (d.amount0(), d.amount1()) : (d.amount1(), d.amount0());
        return dUsd + dStock * int256(truePrice) / 1e30;
    }

    // ---------------------------------------------------------------------
    // Passive pool
    // ---------------------------------------------------------------------

    function _deployPassive() internal {
        passiveKey = PoolKey(key.currency0, key.currency1, PASSIVE_FEE, SPACING, IHooks(address(0)));
        passiveId = passiveKey.toId();
        uint160 sqrtP = OraclePriceLib.toSqrtPriceX96(START_PRICE, _stockIs0(), _dec0(), _dec1());
        manager.initialize(passiveKey, sqrtP);

        int24 center = OraclePriceLib.floorTick(TickMath.getTickAtSqrtPrice(sqrtP), SPACING);
        passiveLower = center - PASSIVE_HALF_WIDTH;
        passiveUpper = center + PASSIVE_HALF_WIDTH;

        (uint256 a0, uint256 a1) = _amounts(1000e18, 200_000e6);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(passiveLower), TickMath.getSqrtPriceAtTick(passiveUpper), a0, a1
        );
        stock.approve(address(modifyLiquidityRouter), type(uint256).max);
        usd.approve(address(modifyLiquidityRouter), type(uint256).max);
        BalanceDelta d = modifyLiquidityRouter.modifyLiquidity(
            passiveKey,
            ModifyLiquidityParams({
                tickLower: passiveLower,
                tickUpper: passiveUpper,
                liquidityDelta: int256(uint256(liquidity)),
                salt: bytes32(0)
            }),
            ZERO_BYTES
        );
        passiveIdle0 = a0 - uint256(uint128(-d.amount0()));
        passiveIdle1 = a1 - uint256(uint128(-d.amount1()));
    }

    function _passiveValue() internal view returns (uint256) {
        (uint160 sqrtP,,,) = manager.getSlot0(passiveId);
        (uint256 a0, uint256 a1) = lens.rangeAmounts(
            manager, passiveId, address(modifyLiquidityRouter), sqrtP, passiveLower, passiveUpper, bytes32(0)
        );
        return lens.valueInQuote(passiveKey, address(stock), a0 + passiveIdle0, a1 + passiveIdle1, truePrice);
    }

    function _hodlValue() internal view returns (uint256) {
        return 200_000e6 + 1000e18 * truePrice / 1e30;
    }

    // ---------------------------------------------------------------------
    // Output
    // ---------------------------------------------------------------------

    function _log(uint256 step, uint256 day, uint256 m, uint32 status) internal {
        string memory row = string.concat(
            vm.toString(step),
            ",",
            _dayName(day),
            ",",
            _hhmm(m),
            ",",
            hook.halted() ? "HALTED" : _statusName(status),
            ",",
            vm.toString(truePrice / 1e16), // cents
            ",",
            vm.toString(_passiveValue() / 1e6),
            ",",
            vm.toString(_value(truePrice) / 1e6),
            ",",
            vm.toString(_hodlValue() / 1e6)
        );
        vm.writeLine(csvPath, row);
    }

    function _summary() internal view {
        uint256 hodl = _hodlValue();
        uint256 passive = _passiveValue();
        uint256 afterbell = _value(truePrice);

        console.log(elasticFlow ? "=== Week replay: fee-elastic flow (headline) ===" : "=== Week replay: same flow ===");
        console.log("Final true price (cents):     ", truePrice / 1e16);
        console.log("HODL value ($):               ", hodl / 1e6);
        console.log("Passive LP value ($):         ", passive / 1e6);
        console.log("Afterbell LP value ($):       ", afterbell / 1e6);
        console.log("Passive vs HODL (bps):        ", _bps(passive, hodl));
        console.log("Afterbell vs HODL (bps):      ", _bps(afterbell, hodl));
        console.log("Arb profit from passive ($):  ", _signed(arbFromPassive));
        console.log("Arb profit from Afterbell ($):", _signed(arbFromAfterbell));
        console.log("Arbs on Afterbell stopped by the re-centring:   ", afterbellBlockedArbs + afterbellRefusedArbs);
        console.log("Flow volume passive ($):      ", volumePassive / 1e6);
        console.log("Flow volume Afterbell ($):    ", volumeAfterbell / 1e6);
        console.log("Earned from flow, passive ($):", _signed(flowToPassive));
        console.log("Earned from flow, Afterbell ($):", _signed(flowToAfterbell));
    }

    function _bps(uint256 a, uint256 b) internal pure returns (string memory) {
        return a >= b
            ? string.concat("+", vm.toString((a - b) * 10_000 / b))
            : string.concat("-", vm.toString((b - a) * 10_000 / b));
    }

    function _signed(int256 x) internal pure returns (string memory) {
        return x >= 0 ? vm.toString(uint256(x) / 1e6) : string.concat("-", vm.toString(uint256(-x) / 1e6));
    }

    function _dayName(uint256 d) internal pure returns (string memory) {
        string[8] memory names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun", "Mon"];
        return names[d];
    }

    function _statusName(uint32 s) internal pure returns (string memory) {
        if (s == MarketStatus.REGULAR) return "REGULAR";
        if (s == MarketStatus.PRE_MARKET) return "PRE";
        if (s == MarketStatus.POST_MARKET) return "POST";
        if (s == MarketStatus.OVERNIGHT) return "OVERNIGHT";
        return "CLOSED";
    }

    function _hhmm(uint256 m) internal pure returns (string memory) {
        uint256 h = m / 60;
        uint256 mm = m % 60;
        return string.concat(h < 10 ? "0" : "", vm.toString(h), ":", mm < 10 ? "0" : "", vm.toString(mm));
    }
}
