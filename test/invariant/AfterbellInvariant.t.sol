// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {AfterbellFixture} from "../utils/AfterbellFixture.sol";
import {AfterbellHook} from "../../src/AfterbellHook.sol";
import {MockMarketOracle} from "../../src/mocks/MockMarketOracle.sol";
import {MarketStatus} from "../../src/interfaces/IAfterbellOracle.sol";

/// @notice Drives the system with random sequences of trades, deposits, withdrawals, oracle moves, session changes,
/// halts and time. Records anything that should never happen in ghost flags checked by the invariants.
contract Handler is CommonBase, StdUtils {
    using StateLibrary for IPoolManager;

    AfterbellHook public hook;
    PoolSwapTest public router;
    MockMarketOracle public oracle;
    MockERC20 public stock;
    MockERC20 public usd;
    PoolKey public key;
    address public oracleOwner;
    address[2] public lps;

    uint256 public price = 200e18;
    uint32 public status = MarketStatus.REGULAR;

    // Ghosts
    bool public swapDuringHalt;
    bool public roundTripProfit;
    uint256 public swaps;
    uint256 public halts;
    uint256 public claims;

    uint32[5] internal _statuses = [
        MarketStatus.REGULAR,
        MarketStatus.PRE_MARKET,
        MarketStatus.POST_MARKET,
        MarketStatus.OVERNIGHT,
        MarketStatus.CLOSED
    ];

    constructor(
        AfterbellHook hook_,
        PoolSwapTest router_,
        MockMarketOracle oracle_,
        MockERC20 stock_,
        MockERC20 usd_,
        PoolKey memory key_,
        address oracleOwner_,
        address lp0,
        address lp1
    ) {
        hook = hook_;
        router = router_;
        oracle = oracle_;
        stock = stock_;
        usd = usd_;
        key = key_;
        oracleOwner = oracleOwner_;
        lps = [lp0, lp1];
        stock.mint(address(this), 1e30);
        usd.mint(address(this), 1e30);
        stock.approve(address(router), type(uint256).max);
        usd.approve(address(router), type(uint256).max);
    }

    // ---------------------------------------------------------------------
    // Trading
    // ---------------------------------------------------------------------

    function buy(uint256 usdIn) external {
        usdIn = bound(usdIn, 1e6, 150_000e6);
        _swap(address(stock) > address(usd), usdIn);
    }

    function sell(uint256 stockIn) external {
        stockIn = bound(stockIn, 1e15, 750e18);
        _swap(address(stock) < address(usd), stockIn);
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        bool haltedNow = hook.halted();
        try router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            swaps++;
            if (haltedNow) swapDuringHalt = true;
        } catch {}
    }

    // ---------------------------------------------------------------------
    // Vault
    // ---------------------------------------------------------------------

    function deposit(uint256 lpSeed, uint256 shares) external {
        uint256 supply = hook.shares().totalSupply();
        shares = bound(shares, 1, supply);
        address lp = lps[lpSeed % 2];
        vm.prank(lp);
        try hook.deposit(shares, type(uint256).max, type(uint256).max, lp) {} catch {}
    }

    function withdraw(uint256 lpSeed, uint256 fraction) external {
        address lp = lps[lpSeed % 2];
        uint256 balance = hook.shares().balanceOf(lp);
        if (balance == 0) return;
        uint256 shares = balance * bound(fraction, 1, 100) / 100;
        if (shares == 0) return;
        vm.prank(lp);
        try hook.withdraw(shares, 0, 0, lp) {} catch {}
    }

    /// Deposit and immediately withdraw the same shares: must never return more of either token.
    function roundTrip(uint256 lpSeed, uint256 shares) external {
        address lp = lps[lpSeed % 2];
        shares = bound(shares, 1, hook.shares().totalSupply() * 2);
        uint256 s0 = stock.balanceOf(lp);
        uint256 u0 = usd.balanceOf(lp);
        vm.startPrank(lp);
        try hook.deposit(shares, type(uint256).max, type(uint256).max, lp) {
            hook.withdraw(shares, 0, 0, lp);
            if (stock.balanceOf(lp) > s0 || usd.balanceOf(lp) > u0) roundTripProfit = true;
        } catch {}
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // Market
    // ---------------------------------------------------------------------

    function moveOracle(int256 bps, uint256 statusSeed) external {
        bps = bound(bps, -800, 800);
        price = uint256(int256(price) * (10_000 + bps) / 10_000);
        if (price < 20e18) price = 20e18;
        if (price > 2000e18) price = 2000e18;
        status = _statuses[statusSeed % 5];
        _push();
    }

    function haltOrResume(bool doHalt) external {
        vm.prank(oracleOwner); // the test contract is the venue
        if (doHalt) {
            hook.halt();
            halts++;
        } else {
            hook.resume();
        }
    }

    function passTime(uint256 secs, bool refreshOracle) external {
        secs = bound(secs, 1, 2 hours);
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1 + secs / 12);
        if (refreshOracle) _push();
    }

    function poke() external {
        try hook.poke() {} catch {}
    }

    /// The curator's fees can be claimed at any point; this must never fail or touch the LPs' share.
    function claimCuratorFees() external {
        vm.prank(hook.curator());
        hook.claimCuratorFees();
        claims++;
    }

    function _push() internal {
        vm.prank(oracleOwner);
        oracle.push(status, price, 10);
    }
}

contract AfterbellInvariantTest is AfterbellFixture {
    using StateLibrary for IPoolManager;

    Handler handler;

    function setUp() public override {
        super.setUp();
        _seed();
        // Run everything with a 10% curator performance fee accruing.
        hook.setPerformanceFeeCap(200_000);
        vm.prank(curator);
        hook.setPerformanceFee(100_000);
        uint256 half = hook.shares().totalSupply() / 2;
        vm.prank(bob);
        hook.deposit(half, type(uint256).max, type(uint256).max, bob);

        handler = new Handler(hook, swapRouter, oracle, stock, usd, key, address(this), alice, bob);
        targetContract(address(handler));
    }

    /// Every LP can always withdraw everything, whatever happened before, and gets its pro-rata share of every token:
    /// never more, and never less than one unit of rounding.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 120
    function invariant_everyoneCanExitWithTheirShare() public {
        address[2] memory lps = [alice, bob];
        for (uint256 i; i < 2; i++) {
            uint256 shares = hook.shares().balanceOf(lps[i]);
            if (shares == 0) continue;
            (uint256 t0, uint256 t1) = lens.totalAmounts(hook);
            uint256 supply = hook.shares().totalSupply();

            uint256 snap = vm.snapshotState();
            vm.prank(lps[i]);
            (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, lps[i]);
            vm.revertToState(snap);

            uint256 fair0 = t0 * shares / supply;
            uint256 fair1 = t1 * shares / supply;
            (uint256 tol0, uint256 tol1) = _oneLiquidityUnit();
            // `fair` is computed from totals in which each range's amount is already rounded down, so the exact share
            // can sit up to one wei per range above it (two ranges plus the idle balance).
            assertLe(out0, fair0 + 3, "exit paid more than its share (token0)");
            assertLe(out1, fair1 + 3, "exit paid more than its share (token1)");
            assertGe(out0 + tol0, fair0, "exit paid less than its share (token0)");
            assertGe(out1 + tol1, fair1, "exit paid less than its share (token1)");
        }
    }

    /// Withdrawals remove whole units of liquidity, rounded down. One unit is worth (range amount / range liquidity)
    /// of each token, which for an 18-decimal token in a narrow range is a few thousand wei. Two units per range,
    /// plus a few wei for the idle-token rounding.
    function _oneLiquidityUnit() internal view returns (uint256 tol0, uint256 tol1) {
        tol0 = 10;
        tol1 = 10;
        (uint160 sqrtP,,,) = manager.getSlot0(poolId);
        for (uint256 i; i < 2; i++) {
            (int24 lo, int24 hi) = i == 0 ? hook.baseRange() : hook.limitRange();
            bytes32 salt = bytes32(i);
            uint128 l = _liq(lo, hi, salt);
            if (l == 0) continue;
            (uint256 a0, uint256 a1) = lens.rangeAmounts(manager, poolId, address(hook), sqrtP, lo, hi, salt);
            tol0 += 2 * (a0 / l + 1);
            tol1 += 2 * (a1 / l + 1);
        }
    }

    /// All liquidity in the pool belongs to the hook: active pool liquidity equals the hook's in-range liquidity.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 120
    function invariant_allLiquidityIsHookOwned() public view {
        (, int24 tick,,) = manager.getSlot0(poolId);
        uint128 inRange;
        (int24 lo, int24 hi) = hook.baseRange();
        if (lo != hi && lo <= tick && tick < hi) inRange += _liq(lo, hi, bytes32(0));
        (lo, hi) = hook.limitRange();
        if (lo != hi && lo <= tick && tick < hi) inRange += _liq(lo, hi, bytes32(uint256(1)));
        assertEq(manager.getLiquidity(poolId), inRange);
    }

    /// Ranges are either empty or valid, spacing-aligned intervals.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 120
    function invariant_rangesAreAligned() public view {
        (int24 lo, int24 hi) = hook.baseRange();
        assertTrue(lo == hi || (lo < hi && lo % SPACING == 0 && hi % SPACING == 0));
        (lo, hi) = hook.limitRange();
        assertTrue(lo == hi || (lo < hi && lo % SPACING == 0 && hi % SPACING == 0));
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 120
    function invariant_noSwapWhileHalted() public view {
        assertFalse(handler.swapDuringHalt());
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 120
    function invariant_roundTripNeverProfits() public view {
        assertFalse(handler.roundTripProfit());
    }

    /// The curator's fees are always fully backed by tokens the hook holds, so a claim can always be paid.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 120
    function invariant_curatorFeesAreBacked() public view {
        assertGe(key.currency0.balanceOf(address(hook)), hook.curatorFees0());
        assertGe(key.currency1.balanceOf(address(hook)), hook.curatorFees1());
    }

    /// The burned minimum shares never move.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 120
    function invariant_minSharesStayBurned() public view {
        assertEq(hook.shares().balanceOf(address(0xdEaD)), hook.MIN_SHARES());
    }

    function _liq(int24 lo, int24 hi, bytes32 salt) internal view returns (uint128 l) {
        (l,,) = manager.getPositionInfo(poolId, address(hook), lo, hi, salt);
    }
}
