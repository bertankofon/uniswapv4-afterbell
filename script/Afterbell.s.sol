// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {AfterbellHook} from "../src/AfterbellHook.sol";
import {AfterbellLens} from "../src/AfterbellLens.sol";
import {AfterbellCurator} from "../src/AfterbellCurator.sol";
import {MockMarketOracle} from "../src/mocks/MockMarketOracle.sol";
import {Session} from "../src/libraries/SessionLib.sol";

/// @notice Command line for a demo deployment written by `DemoDeploy` to `deployments/<chainId>.json`.
///
///   forge script script/Afterbell.s.sol --sig "status()" --rpc-url $RPC_URL
///   forge script script/Afterbell.s.sol --sig "market(uint32,uint256)" 2 21200 --rpc-url $RPC_URL --broadcast ...
///   forge script script/Afterbell.s.sol --sig "buy(uint256)" 20000 ...        (USD to spend)
///   forge script script/Afterbell.s.sol --sig "sell(uint256)" 50 ...          (shares of stock to sell)
///   forge script script/Afterbell.s.sol --sig "halt()" | "resume()" | "poke()" | "claimFees()" ...
///
/// `market` takes the v11 marketStatus (1 pre, 2 regular, 3 post, 4 overnight, 5 closed) and a price in cents.
contract Afterbell is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    string[6] internal SESSIONS = ["REGULAR", "EXTENDED", "OVERNIGHT", "CLOSED", "HALTED", "REOPEN"];

    AfterbellHook hook;
    AfterbellLens lens;
    MockMarketOracle oracle;
    PoolSwapTest router;
    AfterbellCurator curator;
    MockERC20 stock;
    MockERC20 usd;

    function _load() internal {
        string memory json = vm.readFile(string.concat("deployments/", vm.toString(block.chainid), ".json"));
        hook = AfterbellHook(vm.parseJsonAddress(json, ".hook"));
        lens = AfterbellLens(vm.parseJsonAddress(json, ".lens"));
        oracle = MockMarketOracle(vm.parseJsonAddress(json, ".oracle"));
        router = PoolSwapTest(vm.parseJsonAddress(json, ".router"));
        curator = AfterbellCurator(vm.parseJsonAddress(json, ".curator"));
        stock = MockERC20(vm.parseJsonAddress(json, ".stock"));
        usd = MockERC20(vm.parseJsonAddress(json, ".usd"));
    }

    // ---------------------------------------------------------------------
    // Actions
    // ---------------------------------------------------------------------

    /// Publishes a fresh oracle report: v11 status and price in cents (spread 10 bp).
    function market(uint32 marketStatus, uint256 priceCents) external {
        _load();
        vm.broadcast();
        oracle.push(marketStatus, priceCents * 1e16, 10);
        string[6] memory names = ["UNKNOWN", "PRE-MARKET", "REGULAR", "POST-MARKET", "OVERNIGHT", "CLOSED"];
        console.log(
            string.concat(
                "oracle report: ",
                marketStatus < 6 ? names[marketStatus] : "?",
                " at $",
                _fmt(priceCents * 1e16, 18, 2),
                " (the hook acts on it at the next swap or poke)"
            )
        );
    }

    /// Spends `usdWhole` dollars on stock.
    function buy(uint256 usdWhole) external {
        _load();
        bool zeroForOne = address(usd) < address(stock);
        PoolKey memory key = _key();
        vm.broadcast();
        BalanceDelta d = router.swap(key, _params(zeroForOne, usdWhole * 1e6), _settings(), "");
        uint256 out = uint256(int256(zeroForOne ? d.amount1() : d.amount0()));
        console.log(string.concat("bought ", _fmt(out, 18, 4), " stock for $", vm.toString(usdWhole)));
        console.log(string.concat("  average price $", _fmt(usdWhole * 1e36 / out, 18, 2)));
        _status();
    }

    /// Sells `stockWhole` shares of stock.
    function sell(uint256 stockWhole) external {
        _load();
        bool zeroForOne = address(stock) < address(usd);
        PoolKey memory key = _key();
        vm.broadcast();
        BalanceDelta d = router.swap(key, _params(zeroForOne, stockWhole * 1e18), _settings(), "");
        uint256 out = uint256(int256(zeroForOne ? d.amount1() : d.amount0()));
        console.log(string.concat("sold ", vm.toString(stockWhole), " stock for $", _fmt(out, 6, 2)));
        _status();
    }

    function halt() external {
        _load();
        vm.broadcast();
        hook.halt();
        console.log("halted");
        _status();
    }

    function resume() external {
        _load();
        vm.broadcast();
        hook.resume();
        console.log("resumed");
        _status();
    }

    function poke() external {
        _load();
        vm.broadcast();
        hook.poke();
        console.log("poked");
        _status();
    }

    function claimFees() external {
        _load();
        vm.broadcast();
        (uint256 a0, uint256 a1) = curator.claimFees();
        (uint256 s, uint256 u) = address(stock) < address(usd) ? (a0, a1) : (a1, a0);
        console.log(string.concat("curator fees paid out: ", _fmt(s, 18, 4), " stock + $", _fmt(u, 6, 2)));
    }

    function status() external {
        _load();
        _status();
    }

    // ---------------------------------------------------------------------
    // Status
    // ---------------------------------------------------------------------

    function _status() internal view {
        AfterbellHook.Snapshot memory s = hook.currentSnapshot();
        PoolKey memory key = _key();
        (uint160 sqrtP,,,) = hook.poolManager().getSlot0(key.toId());
        bool stockIs0 = address(stock) < address(usd);

        console.log("------------------------------------------------------------");
        console.log(string.concat("session      ", SESSIONS[uint8(s.session)], hook.halted() ? " (halt relay)" : ""));
        console.log(string.concat("swap fee     ", _fmt(uint256(hook.currentFee()) * 1e14, 18, 2), "%"));
        console.log(string.concat("oracle price $", s.price == 0 ? "-" : _fmt(s.price, 18, 2)));
        console.log(string.concat("pool price   $", _fmt(_poolPrice(sqrtP, stockIs0), 18, 2)));
        (int24 lo, int24 hi) = hook.baseRange();
        console.log(string.concat("main range   ", _range(lo, hi, stockIs0)));
        (lo, hi) = hook.limitRange();
        console.log(string.concat("limit range  ", _range(lo, hi, stockIs0)));

        (uint256 t0, uint256 t1) = lens.totalAmounts(hook);
        (uint256 st, uint256 us) = stockIs0 ? (t0, t1) : (t1, t0);
        uint256 price = s.price != 0 ? s.price : _poolPrice(sqrtP, stockIs0);
        uint256 value = us + st * price / 1e30;
        console.log(string.concat("vault        ", _fmt(st, 18, 2), " stock + $", _fmt(us, 6, 2)));
        console.log(string.concat("vault value  $", _fmt(value, 6, 2)));
        (uint256 f0, uint256 f1) = (hook.curatorFees0(), hook.curatorFees1());
        (uint256 fs, uint256 fu) = stockIs0 ? (f0, f1) : (f1, f0);
        console.log(string.concat("curator fees ", _fmt(fs, 18, 4), " stock + $", _fmt(fu, 6, 2)));
        console.log("------------------------------------------------------------");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _key() internal view returns (PoolKey memory key) {
        (Currency c0, Currency c1, uint24 fee, int24 spacing, IHooks hooks) = hook.poolKey();
        key = PoolKey(c0, c1, fee, spacing, hooks);
    }

    function _params(bool zeroForOne, uint256 amountIn) internal pure returns (SwapParams memory) {
        return SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
    }

    function _settings() internal pure returns (PoolSwapTest.TestSettings memory) {
        return PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
    }

    /// USD per stock (18 decimals) at a pool sqrtPriceX96. Stock has 18 decimals, USD 6.
    function _poolPrice(uint160 sqrtP, bool stockIs0) internal pure returns (uint256) {
        uint256 priceX96 = FullMath.mulDiv(sqrtP, sqrtP, 1 << 96); // raw token1 per raw token0, Q96
        if (stockIs0) return FullMath.mulDiv(priceX96, 1e18 * 1e12, 1 << 96); // raw usd/raw stock * 1e12
        return FullMath.mulDiv(1 << 96, 1e18 * 1e12, priceX96); // raw usd per raw stock = 1 / price
    }

    function _range(int24 lo, int24 hi, bool stockIs0) internal pure returns (string memory) {
        if (lo == hi) return "none";
        uint256 a = _poolPrice(TickMath.getSqrtPriceAtTick(lo), stockIs0);
        uint256 b = _poolPrice(TickMath.getSqrtPriceAtTick(hi), stockIs0);
        if (a > b) (a, b) = (b, a);
        return string.concat("$", _fmt(a, 18, 2), " - $", _fmt(b, 18, 2));
    }

    /// `value` with `decimals` decimals, printed with `shown` decimals.
    function _fmt(uint256 value, uint8 decimals, uint8 shown) internal pure returns (string memory) {
        uint256 whole = value / 10 ** decimals;
        uint256 frac = (value % 10 ** decimals) / 10 ** (decimals - shown);
        string memory f = vm.toString(frac);
        while (bytes(f).length < shown) f = string.concat("0", f);
        return string.concat(vm.toString(whole), ".", f);
    }
}
