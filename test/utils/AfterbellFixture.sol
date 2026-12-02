// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {AfterbellHook} from "../../src/AfterbellHook.sol";
import {AfterbellConfig} from "../../src/AfterbellConfig.sol";
import {AfterbellLens} from "../../src/AfterbellLens.sol";
import {AfterbellShares} from "../../src/AfterbellShares.sol";
import {MockMarketOracle} from "../../src/mocks/MockMarketOracle.sol";
import {MarketStatus} from "../../src/interfaces/IAfterbellOracle.sol";
import {Session} from "../../src/libraries/SessionLib.sol";
import {OraclePriceLib} from "../../src/libraries/OraclePriceLib.sol";

/// @notice Shared setup: a tokenized stock (18 decimals) against a USD stablecoin (6 decimals), a mock v11 oracle,
/// an Afterbell hook with a realistic per-session configuration, and helpers to trade and move the market.
abstract contract AfterbellFixture is Test, Deployers {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG
    );
    int24 constant SPACING = 60;

    // Per-session strategy used in tests (fees in pips, widths in ticks; 100 ticks ~ 1%).
    uint24 constant FEE_REGULAR = 3000; // 0.30%
    uint24 constant FEE_EXTENDED = 5000; // 0.50%
    uint24 constant FEE_OVERNIGHT = 8000; // 0.80%
    uint24 constant FEE_CLOSED = 15000; // 1.50%
    uint24 constant FEE_SURGE = 30000; // 3.00% at the start of a reopen window
    int24 constant HW_REGULAR = 600; // +-6%
    int24 constant HW_EXTENDED = 1000;
    int24 constant HW_OVERNIGHT = 1500;
    int24 constant HW_CLOSED = 3000;
    int24 constant HW_REOPEN = 2000;

    uint256 constant START_PRICE = 200e18; // $200 per share

    MockERC20 stock;
    MockERC20 usd;
    MockMarketOracle oracle;
    AfterbellHook hook;
    AfterbellShares lpToken;
    AfterbellLens lens;
    PoolId poolId;

    address venue = address(this);
    address curator = makeAddr("curator");
    address relay = makeAddr("relay");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    PoolSwapTest.TestSettings settings = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

    function setUp() public virtual {
        vm.warp(1_750_000_000);
        deployFreshManagerAndRouters();

        // Fixed addresses so each test file can run with the stock as currency0 and, in a "Flipped" copy, currency1.
        (address stockAt, address usdAt) = _stockIsCurrency0()
            ? (address(0x1000000000000000000000000000000000000001), address(0x2000000000000000000000000000000000000002))
            : (address(0x2000000000000000000000000000000000000001), address(0x1000000000000000000000000000000000000002));
        deployCodeTo("MockERC20.sol:MockERC20", abi.encode("Tokenized Stock", "xSTK", uint8(18)), stockAt);
        deployCodeTo("MockERC20.sol:MockERC20", abi.encode("USD Coin", "USDC", uint8(6)), usdAt);
        stock = MockERC20(stockAt);
        usd = MockERC20(usdAt);
        oracle = new MockMarketOracle();
        oracle.push(MarketStatus.REGULAR, START_PRICE, 10);

        deployCodeTo("AfterbellHook.sol", abi.encode(manager, oracle, address(stock), venue), address(FLAGS));
        hook = AfterbellHook(address(FLAGS));
        lpToken = hook.shares();
        lens = new AfterbellLens();

        _configure();

        (Currency c0, Currency c1) = address(stock) < address(usd)
            ? (Currency.wrap(address(stock)), Currency.wrap(address(usd)))
            : (Currency.wrap(address(usd)), Currency.wrap(address(stock)));
        key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, IHooks(address(hook)));
        poolId = key.toId();
        // Deliberately initialised at a nonsense price: the first rebalance moves it to the oracle.
        manager.initialize(key, SQRT_PRICE_1_1);

        _fund(address(this));
        _fund(alice);
        _fund(bob);
        stock.approve(address(swapRouter), type(uint256).max);
        usd.approve(address(swapRouter), type(uint256).max);
    }

    /// Override to run a test file with the stock as currency1.
    function _stockIsCurrency0() internal pure virtual returns (bool) {
        return true;
    }

    function _configure() internal {
        hook.setCurator(curator);
        hook.setHaltRelay(relay);
        hook.setAllowedLP(alice, true);
        hook.setAllowedLP(bob, true);

        _setSession(Session.REGULAR, FEE_REGULAR, HW_REGULAR, 120);
        _setSession(Session.EXTENDED, FEE_EXTENDED, HW_EXTENDED, 200);
        _setSession(Session.OVERNIGHT, FEE_OVERNIGHT, HW_OVERNIGHT, 300);
        _setSession(Session.CLOSED, FEE_CLOSED, HW_CLOSED, 600);
        _setSession(Session.REOPEN, FEE_SURGE, HW_REOPEN, 400);
    }

    function _setSession(Session s, uint24 fee, int24 halfWidth, int24 drift) internal {
        hook.setBounds(
            s,
            AfterbellConfig.SessionBounds({
                allowed: true, minFee: 100, maxFee: 50_000, minHalfWidth: SPACING, maxHalfWidth: 6000
            })
        );
        vm.prank(curator);
        hook.setSessionParams(
            s, AfterbellConfig.SessionParams({enabled: true, fee: fee, halfWidth: halfWidth, driftTicks: drift})
        );
    }

    function _fund(address who) internal {
        stock.mint(who, 1_000_000e18);
        usd.mint(who, 1_000_000_000e6);
        vm.startPrank(who);
        stock.approve(address(hook), type(uint256).max);
        usd.approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // Vault helpers
    // ---------------------------------------------------------------------

    function _stockIs0() internal view returns (bool) {
        return address(stock) < address(usd);
    }

    /// (stock, usd) -> (amount0, amount1)
    function _amounts(uint256 stockAmount, uint256 usdAmount) internal view returns (uint256, uint256) {
        return _stockIs0() ? (stockAmount, usdAmount) : (usdAmount, stockAmount);
    }

    /// Alice seeds the vault with 1,000 shares of stock and $200,000, then we skip the opening reopen window.
    function _seed() internal {
        (uint256 a0, uint256 a1) = _amounts(1000e18, 200_000e6);
        vm.prank(alice);
        hook.depositInitial(a0, a1, alice);
        _skipReopen();
    }

    function _skipReopen() internal {
        vm.roll(vm.getBlockNumber() + 1);
        skip(hook.reopenWindow() + 1);
        oracle.push(oracle.latestReport().marketStatus, uint256(uint192(oracle.latestReport().mid)), 10);
        hook.poke();
    }

    function _value(uint256 price18) internal view returns (uint256) {
        return lens.totalValueInQuote(hook, price18);
    }

    // ---------------------------------------------------------------------
    // Market helpers
    // ---------------------------------------------------------------------

    function _push(uint32 status, uint256 price) internal {
        oracle.push(status, price, 10);
    }

    function _poolSqrtPrice() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolId);
    }

    function _poolTick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(poolId);
    }

    function _oracleTick(uint256 price18) internal view returns (int24) {
        return TickMath.getTickAtSqrtPrice(OraclePriceLib.toSqrtPriceX96(price18, _stockIs0(), _dec0(), _dec1()));
    }

    function _dec0() internal view returns (uint8) {
        return _stockIs0() ? 18 : 6;
    }

    function _dec1() internal view returns (uint8) {
        return _stockIs0() ? 6 : 18;
    }

    // ---------------------------------------------------------------------
    // Trading helpers (the test contract trades through PoolSwapTest)
    // ---------------------------------------------------------------------

    /// Spend `usdIn` USD on stock. Returns stock received.
    function _buyStock(uint256 usdIn) internal returns (uint256 stockOut) {
        BalanceDelta d = _swapExactIn(!_stockIs0(), usdIn);
        stockOut = uint256(int256(_stockIs0() ? d.amount0() : d.amount1()));
    }

    /// Sell `stockIn` stock for USD. Returns USD received.
    function _sellStock(uint256 stockIn) internal returns (uint256 usdOut) {
        BalanceDelta d = _swapExactIn(_stockIs0(), stockIn);
        usdOut = uint256(int256(_stockIs0() ? d.amount1() : d.amount0()));
    }

    function _swapExactIn(bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        return swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
            }),
            settings,
            ZERO_BYTES
        );
    }

    /// Swaps and returns the LP fee the PoolManager applied, from the trader's Swap event (the last one: the hook's
    /// own price move, if any, emits an earlier Swap event).
    function _swapAndGetFee(bool zeroForOne, uint256 amountIn) internal returns (uint24 fee) {
        vm.recordLogs();
        _swapExactIn(zeroForOne, amountIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; i--) {
            Vm.Log memory l = logs[i - 1];
            if (l.emitter == address(manager) && l.topics[0] == IPoolManager.Swap.selector) {
                (,,,,, fee) = abi.decode(l.data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("Swap event not found");
    }

    /// The PoolManager wraps a hook's revert reason in CustomRevert.WrappedError.
    function _wrapped(bytes4 hookSelector, bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            hookSelector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _absDiff(int24 a, int24 b) internal pure returns (int24) {
        return a > b ? a - b : b - a;
    }
}
