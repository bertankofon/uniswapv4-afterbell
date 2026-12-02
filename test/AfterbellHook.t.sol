// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {AfterbellHook} from "../src/AfterbellHook.sol";
import {MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";
import {Session} from "../src/libraries/SessionLib.sol";

/// @notice Pool binding, hook-owned liquidity, deployment of the first deposit, per-session fees and drift.
contract AfterbellHookTest is AfterbellFixture {
    // ---------------------------------------------------------------------
    // Binding
    // ---------------------------------------------------------------------

    function test_bindsPoolAtInitialize() public view {
        assertTrue(hook.isBound());
        assertEq(hook.stockIsCurrency0(), _stockIs0());
        (Currency c0, Currency c1, uint24 fee, int24 spacing, IHooks hooks) = hook.poolKey();
        assertEq(Currency.unwrap(c0), Currency.unwrap(key.currency0));
        assertEq(Currency.unwrap(c1), Currency.unwrap(key.currency1));
        assertEq(fee, LPFeeLibrary.DYNAMIC_FEE_FLAG);
        assertEq(spacing, SPACING);
        assertEq(address(hooks), address(hook));
    }

    function test_onlyVenueCanCreateThePool() public {
        AfterbellHook fresh = _freshHook();
        PoolKey memory k = PoolKey(key.currency0, key.currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, fresh);
        vm.prank(alice);
        vm.expectRevert(_wrappedFor(fresh, IHooks.beforeInitialize.selector, AfterbellHook.NotPoolInitializer.selector));
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    function test_refusesStaticFeePool() public {
        AfterbellHook fresh = _freshHook();
        PoolKey memory k = PoolKey(key.currency0, key.currency1, 3000, SPACING, fresh);
        vm.expectRevert(_wrappedFor(fresh, IHooks.beforeInitialize.selector, AfterbellHook.MustUseDynamicFee.selector));
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    function test_refusesPoolWithoutTheStock() public {
        AfterbellHook fresh = _freshHook();
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        (Currency c0, Currency c1) = address(other) < address(usd)
            ? (Currency.wrap(address(other)), Currency.wrap(address(usd)))
            : (Currency.wrap(address(usd)), Currency.wrap(address(other)));
        PoolKey memory k = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, fresh);
        vm.expectRevert(_wrappedFor(fresh, IHooks.beforeInitialize.selector, AfterbellHook.InvalidPoolTokens.selector));
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    function test_refusesSecondPool() public {
        PoolKey memory other = PoolKey(key.currency0, key.currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, hook);
        vm.expectRevert(
            _wrapped(IHooks.beforeInitialize.selector, abi.encodeWithSelector(AfterbellHook.PoolAlreadyBound.selector))
        );
        manager.initialize(other, SQRT_PRICE_1_1);
    }

    // ---------------------------------------------------------------------
    // Hook-owned liquidity
    // ---------------------------------------------------------------------

    function testFuzz_blocksAnyExternalLiquidityChange(int24 lower, int24 upper, int128 delta) public {
        vm.assume(delta != 0);
        lower = int24(bound(lower, -887220, 887100)) / 60 * 60;
        upper = int24(bound(upper, int256(lower) + 60, 887220)) / 60 * 60;
        vm.assume(upper > lower);

        ModifyLiquidityParams memory params =
            ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: delta, salt: bytes32(0)});
        bytes4 cb = delta > 0 ? IHooks.beforeAddLiquidity.selector : IHooks.beforeRemoveLiquidity.selector;

        vm.expectRevert(_wrapped(cb, abi.encodeWithSelector(AfterbellHook.ExternalLiquidityNotAllowed.selector)));
        modifyLiquidityRouter.modifyLiquidity(key, params, ZERO_BYTES);
    }

    // ---------------------------------------------------------------------
    // First deposit
    // ---------------------------------------------------------------------

    function test_firstDepositMovesPriceToOracleAndCentresRange() public {
        assertEq(_poolSqrtPrice(), SQRT_PRICE_1_1, "pool starts at a nonsense price");

        _seed();

        int24 oracleTick = _oracleTick(START_PRICE);
        assertLe(_absDiff(_poolTick(), oracleTick), 1, "pool price moved to the oracle");

        (int24 lower, int24 upper) = hook.baseRange();
        assertEq(lower % SPACING, 0);
        assertEq(upper % SPACING, 0);
        assertLe(lower, oracleTick);
        assertGt(upper, oracleTick);
        assertEq(upper - lower, 2 * HW_REGULAR, "regular-session width");
        assertEq(uint8(hook.positionSession()), uint8(Session.REGULAR));
    }

    function test_firstDepositBurnsMinimumShares() public {
        _seed();
        assertEq(lpToken.balanceOf(address(0xdEaD)), hook.MIN_SHARES());
        assertEq(lpToken.totalSupply(), lpToken.balanceOf(alice) + hook.MIN_SHARES());
    }

    function test_vaultHoldsWhatWasDeposited() public {
        _seed();
        // Nothing is lost when the deposit is deployed: idle + ranges == deposit (up to rounding dust).
        (uint256 t0, uint256 t1) = lens.totalAmounts(hook);
        (uint256 d0, uint256 d1) = _amounts(1000e18, 200_000e6);
        assertApproxEqAbs(t0, d0, 10);
        assertApproxEqAbs(t1, d1, 10);
    }

    function test_leftoverGoesIntoLimitRange() public {
        // Deposit twice as much stock as the main range can use at $200: the surplus stock is offered above the price.
        (uint256 a0, uint256 a1) = _amounts(2000e18, 200_000e6);
        vm.prank(alice);
        hook.depositInitial(a0, a1, alice);

        (int24 lower, int24 upper) = hook.limitRange();
        assertTrue(lower != upper, "limit range placed");
        int24 tick = _poolTick();
        if (_stockIs0()) assertGt(lower, tick, "stock is token0: sold above the price");
        else assertLe(upper, tick, "stock is token1: sold below the tick (higher stock price)");
    }

    // ---------------------------------------------------------------------
    // Fees by session
    // ---------------------------------------------------------------------

    function test_regularSessionFee() public {
        _seed();
        assertEq(_swapAndGetFee(true, 1e6), FEE_REGULAR);
    }

    function test_feeFollowsSession() public {
        _seed();

        _push(MarketStatus.POST_MARKET, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_EXTENDED);

        _push(MarketStatus.OVERNIGHT, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_OVERNIGHT);

        _push(MarketStatus.PRE_MARKET, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_EXTENDED);
    }

    function test_rangeWidensOvernight() public {
        _seed();
        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.OVERNIGHT, START_PRICE);
        hook.poke();
        (int24 lower, int24 upper) = hook.baseRange();
        assertEq(upper - lower, 2 * HW_OVERNIGHT);
        assertEq(uint8(hook.positionSession()), uint8(Session.OVERNIGHT));
    }

    function test_feeNeverBelowHalfTheQuotedSpread() public {
        _seed();
        // 1% quoted spread -> half spread 0.5% = 5000 pips, above the 0.30% regular fee.
        oracle.push(MarketStatus.REGULAR, START_PRICE, 100);
        assertEq(_swapAndGetFee(true, 1e6), 5000);
    }

    function test_spreadFloorCappedByVenueMaxFee() public {
        _seed();
        // 20% spread -> floor 10% = 100_000 pips, capped by the venue's 5% max.
        oracle.push(MarketStatus.REGULAR, START_PRICE, 2000);
        assertEq(_swapAndGetFee(true, 1e6), 50_000);
    }

    function test_currentFeeMatchesAppliedFee() public {
        _seed();
        _push(MarketStatus.OVERNIGHT, START_PRICE);
        uint24 quoted = hook.currentFee();
        assertEq(_swapAndGetFee(false, 1e6), quoted);
    }

    // ---------------------------------------------------------------------
    // Drift
    // ---------------------------------------------------------------------

    function test_smallOracleMoveKeepsTheRange() public {
        _seed();
        (int24 lowerBefore,) = hook.baseRange();
        vm.roll(vm.getBlockNumber() + 1);

        // +0.5% is ~50 ticks, under the 120-tick regular drift threshold.
        _push(MarketStatus.REGULAR, START_PRICE * 1005 / 1000);
        _swapExactIn(true, 1e6);

        (int24 lowerAfter,) = hook.baseRange();
        assertEq(lowerAfter, lowerBefore);
    }

    function test_largeOracleMoveRecentresBeforeTheTrade() public {
        _seed();
        vm.roll(vm.getBlockNumber() + 1);

        uint256 newPrice = START_PRICE * 105 / 100; // +5%
        _push(MarketStatus.REGULAR, newPrice);
        _swapExactIn(true, 1e6); // tiny trade; the hook moves first

        int24 oracleTick = _oracleTick(newPrice);
        assertEq(hook.anchorTick(), oracleTick, "re-centred on the new oracle price");
        (int24 lower, int24 upper) = hook.baseRange();
        assertLe(lower, oracleTick);
        assertGt(upper, oracleTick);
    }

    /// A second oracle move in the same block is applied right away: the range always follows the latest oracle.
    function test_secondOracleMoveInSameBlockIsApplied() public {
        _seed();
        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.REGULAR, START_PRICE * 105 / 100);
        _swapExactIn(true, 1e6);

        _push(MarketStatus.REGULAR, START_PRICE * 110 / 100);
        _swapExactIn(true, 1e6);
        assertEq(hook.anchorTick(), _oracleTick(START_PRICE * 110 / 100));
    }

    /// Found in review: with a once-per-block rebalance limit, a `poke` just before an oracle update used up the
    /// block's rebalance and left the old range in place for the rest of the block. The update must still apply.
    function test_pokeCannotPinAStaleRangeForTheBlock() public {
        _seed();
        vm.roll(vm.getBlockNumber() + 1);
        skip(1);
        _push(MarketStatus.REGULAR, START_PRICE * 1013 / 1000);
        hook.poke(); // rebalances on the +1.3% move

        uint256 newPrice = START_PRICE * 105 / 100;
        _push(MarketStatus.REGULAR, newPrice); // +5%, same block
        uint256 stockOut = _buyStock(20_000e6);
        assertLt(stockOut * newPrice / 1e18 / 1e12, 20_000e6, "no profit from the stale range");
    }

    /// Re-deploying after a rebalance that placed nothing is the one trigger limited to once per block.
    function test_emptyVaultDoesNotRebalanceInALoop() public {
        _seed();
        uint256 shares = lpToken.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(shares, 0, 0, alice); // only the burned MIN_SHARES' dust is left
        vm.roll(vm.getBlockNumber() + 1);
        hook.poke();
        hook.poke(); // must not revert or loop
    }

    function test_movingThePoolPriceDoesNotMoveTheRange() public {
        _seed();
        (int24 lowerBefore,) = hook.baseRange();
        vm.roll(vm.getBlockNumber() + 1);

        // Push the pool price around with real trades; the oracle stays put, so the ranges stay put.
        _buyStock(50_000e6);
        vm.roll(vm.getBlockNumber() + 1);
        _swapExactIn(true, 1e6);

        (int24 lowerAfter,) = hook.baseRange();
        assertEq(lowerAfter, lowerBefore);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _freshHook() internal returns (AfterbellHook fresh) {
        address at = address(FLAGS | (uint160(1) << 100));
        deployCodeTo("AfterbellHook.sol", abi.encode(manager, oracle, address(stock), venue), at);
        fresh = AfterbellHook(at);
    }

    function _wrappedFor(AfterbellHook h, bytes4 hookSelector, bytes4 reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            bytes4(keccak256("WrappedError(address,bytes4,bytes,bytes)")),
            address(h),
            hookSelector,
            abi.encodeWithSelector(reason),
            abi.encodeWithSelector(bytes4(keccak256("HookCallFailed()")))
        );
    }
}

/// @notice Same tests with the stock as currency1, where the pool price is the inverse of the oracle price.
contract AfterbellHookFlippedTest is AfterbellHookTest {
    function _stockIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
