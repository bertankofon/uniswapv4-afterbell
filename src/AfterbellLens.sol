// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {SqrtPriceMath} from "v4-core/src/libraries/SqrtPriceMath.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";

import {AfterbellHook} from "./AfterbellHook.sol";

/// @title AfterbellLens
/// @notice Read-only helpers for an Afterbell vault, kept out of the hook so the hook stays under the 24 KB limit.
contract AfterbellLens {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    bytes32 internal constant BASE_SALT = bytes32(0);
    bytes32 internal constant LIMIT_SALT = bytes32(uint256(1));

    /// @notice Everything the vault holds, in kind, at the current pool price: idle tokens, both ranges, and the LPs'
    /// part of fees earned but not yet collected. The curator's performance fees are not part of the vault.
    function totalAmounts(AfterbellHook hook) public view returns (uint256 total0, uint256 total1) {
        IPoolManager manager = hook.poolManager();
        PoolKey memory key = _key(hook);
        PoolId id = key.toId();
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(id);

        total0 = key.currency0.balanceOf(address(hook)) - hook.curatorFees0();
        total1 = key.currency1.balanceOf(address(hook)) - hook.curatorFees1();

        uint256 fees0;
        uint256 fees1;
        (int24 lower, int24 upper) = hook.baseRange();
        (uint256[4] memory r) = _range(manager, id, address(hook), sqrtPriceX96, lower, upper, BASE_SALT);
        (total0, total1, fees0, fees1) = (total0 + r[0], total1 + r[1], r[2], r[3]);
        (lower, upper) = hook.limitRange();
        r = _range(manager, id, address(hook), sqrtPriceX96, lower, upper, LIMIT_SALT);
        (total0, total1, fees0, fees1) = (total0 + r[0], total1 + r[1], fees0 + r[2], fees1 + r[3]);

        // The hook takes the curator's cut separately on each range when it collects; computing it on the sum can
        // differ from that by a wei per range.
        uint256 pf = hook.effectivePerformanceFee();
        total0 += fees0 - fees0 * pf / 1e6;
        total1 += fees1 - fees1 * pf / 1e6;
    }

    /// @notice Value of the vault in quote-token units at a given 18-decimal stock price.
    function totalValueInQuote(AfterbellHook hook, uint256 price18) external view returns (uint256) {
        (uint256 total0, uint256 total1) = totalAmounts(hook);
        PoolKey memory key = _key(hook);
        return valueInQuote(key, hook.stockToken(), total0, total1, price18);
    }

    /// @notice Values (amount0, amount1) in quote-token raw units at a 18-decimal stock price.
    function valueInQuote(PoolKey memory key, address stock, uint256 amount0, uint256 amount1, uint256 price18)
        public
        view
        returns (uint256)
    {
        bool stockIs0 = Currency.unwrap(key.currency0) == stock;
        (uint256 stockAmount, uint256 quoteAmount) = stockIs0 ? (amount0, amount1) : (amount1, amount0);
        uint8 stockDecimals = _decimals(stockIs0 ? key.currency0 : key.currency1);
        return quoteAmount
            + FullMath.mulDiv(
            stockAmount, price18, 10 ** (18 + stockDecimals - _decimals(stockIs0 ? key.currency1 : key.currency0))
        );
    }

    /// @notice Tokens in one of the hook's ranges at `sqrtPriceX96`, plus all of its uncollected fees.
    function rangeAmounts(
        IPoolManager manager,
        PoolId id,
        address owner,
        uint160 sqrtPriceX96,
        int24 lower,
        int24 upper,
        bytes32 salt
    ) public view returns (uint256 amount0, uint256 amount1) {
        uint256[4] memory r = _range(manager, id, owner, sqrtPriceX96, lower, upper, salt);
        return (r[0] + r[2], r[1] + r[3]);
    }

    /// @dev [principal0, principal1, fees0, fees1] of one range.
    function _range(
        IPoolManager manager,
        PoolId id,
        address owner,
        uint160 sqrtPriceX96,
        int24 lower,
        int24 upper,
        bytes32 salt
    ) internal view returns (uint256[4] memory r) {
        if (lower == upper) return r;
        (uint128 liquidity,,) = manager.getPositionInfo(id, owner, lower, upper, salt);
        if (liquidity == 0) return r;

        (r[0], r[1]) = _principal(sqrtPriceX96, lower, upper, liquidity);
        (r[2], r[3]) = _fees(manager, id, Position.calculatePositionKey(owner, lower, upper, salt), lower, upper);
    }

    function _principal(uint160 sqrtPriceX96, int24 lower, int24 upper, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(upper);
        if (sqrtPriceX96 <= sqrtA) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtA, sqrtB, liquidity, false);
        } else if (sqrtPriceX96 < sqrtB) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtB, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtPriceX96, liquidity, false);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtB, liquidity, false);
        }
    }

    function _fees(IPoolManager manager, PoolId id, bytes32 positionId, int24 lower, int24 upper)
        internal
        view
        returns (uint256 fees0, uint256 fees1)
    {
        (uint128 liquidity, uint256 last0, uint256 last1) = manager.getPositionInfo(id, positionId);
        (uint256 inside0, uint256 inside1) = manager.getFeeGrowthInside(id, lower, upper);
        unchecked {
            fees0 = FullMath.mulDiv(inside0 - last0, liquidity, FixedPoint128.Q128);
            fees1 = FullMath.mulDiv(inside1 - last1, liquidity, FixedPoint128.Q128);
        }
    }

    function _key(AfterbellHook hook) internal view returns (PoolKey memory key) {
        (Currency c0, Currency c1, uint24 fee, int24 spacing, IHooks hooks) = hook.poolKey();
        key = PoolKey(c0, c1, fee, spacing, hooks);
    }

    function _decimals(Currency c) internal view returns (uint8) {
        (bool ok, bytes memory data) = Currency.unwrap(c).staticcall(abi.encodeWithSignature("decimals()"));
        return ok ? abi.decode(data, (uint8)) : 18;
    }
}
