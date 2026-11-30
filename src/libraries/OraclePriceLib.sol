// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title OraclePriceLib
/// @notice Converts an oracle price (quote per stock, 18 decimals, whole-token units) into the pool's
/// sqrtPriceX96 (raw token1 per raw token0, Q64.96), and ticks into tick-spacing-aligned ranges.
library OraclePriceLib {
    uint256 private constant Q192 = 1 << 192;

    /// @param price18 Oracle price: how many quote tokens one stock token is worth, 18 decimals.
    /// @param stockIsCurrency0 Whether the stock token is the pool's currency0.
    /// @param decimals0 Decimals of currency0.
    /// @param decimals1 Decimals of currency1.
    function toSqrtPriceX96(uint256 price18, bool stockIsCurrency0, uint8 decimals0, uint8 decimals1)
        internal
        pure
        returns (uint160)
    {
        // Pool price = raw token1 per raw token0 = (whole token1 per whole token0) * 10^dec1 / 10^dec0.
        //   stock is token0: whole token1 per whole token0 = price18 / 1e18
        //   stock is token1: whole token1 per whole token0 = 1e18 / price18
        // priceX192 = pool price * 2^192, computed with one mulDiv so nothing overflows.
        uint256 priceX192 = stockIsCurrency0
            ? FullMath.mulDiv(price18 * 10 ** decimals1, Q192, 1e18 * 10 ** decimals0)
            : FullMath.mulDiv(1e18 * 10 ** decimals1, Q192, price18 * 10 ** decimals0);

        uint256 sqrtPrice = Math.sqrt(priceX192);
        if (sqrtPrice <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (sqrtPrice >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(sqrtPrice);
    }

    /// @notice Rounds `tick` down to a multiple of `spacing` (towards negative infinity, unlike Solidity's `/`).
    function floorTick(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 compressed = tick / spacing;
        if (tick < 0 && tick % spacing != 0) compressed--;
        return compressed * spacing;
    }

    /// @notice Rounds a positive tick distance up to a multiple of `spacing`, at least one spacing.
    function ceilWidth(int24 width, int24 spacing) internal pure returns (int24) {
        if (width <= spacing) return spacing;
        return ((width + spacing - 1) / spacing) * spacing;
    }

    /// @notice Clamps an aligned range to the usable tick bounds for `spacing`.
    function clampRange(int24 lower, int24 upper, int24 spacing) internal pure returns (int24, int24) {
        int24 minTick = TickMath.minUsableTick(spacing);
        int24 maxTick = TickMath.maxUsableTick(spacing);
        if (lower < minTick) lower = minTick;
        if (upper > maxTick) upper = maxTick;
        return (lower, upper);
    }
}
