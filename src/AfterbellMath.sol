// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

import {OraclePriceLib} from "./libraries/OraclePriceLib.sol";

/// @title AfterbellMath
/// @notice Stateless price and liquidity math for the hook, deployed by the hook in its constructor.
/// @dev Lives in its own contract only because of the 24 KB code size limit: TickMath and the liquidity formulas are
/// large, and the hook only needs them a few times per rebalance and once per observation. Pure functions, called
/// with STATICCALL, so this contract has no state and no access control to get wrong.
contract AfterbellMath {
    /// @notice The oracle price as a pool sqrtPriceX96 and the tick it falls in.
    function oraclePrice(uint256 price18, bool stockIsCurrency0, uint8 decimals0, uint8 decimals1)
        external
        pure
        returns (uint160 sqrtPriceX96, int24 tick)
    {
        sqrtPriceX96 = OraclePriceLib.toSqrtPriceX96(price18, stockIsCurrency0, decimals0, decimals1);
        tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
    }

    /// @notice The most liquidity [lower, upper) can take at `sqrtPriceX96` from these amounts. A range entirely
    /// above the price only uses token0, one entirely below only token1.
    function liquidityFor(uint160 sqrtPriceX96, int24 lower, int24 upper, uint256 amount0, uint256 amount1)
        external
        pure
        returns (uint128)
    {
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), amount0, amount1
        );
    }

    function sqrt(uint256 x) external pure returns (uint256) {
        return Math.sqrt(x);
    }
}
