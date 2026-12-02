// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {V4Quoter} from "v4-periphery/src/lens/V4Quoter.sol";
import {IV4Quoter} from "v4-periphery/src/interfaces/IV4Quoter.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {MockV4Router} from "v4-periphery/test/mocks/MockV4Router.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {AfterbellHook} from "../src/AfterbellHook.sol";
import {MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";

/// @notice Afterbell works with Uniswap's own periphery: the V4Quoter returns exactly what a swap pays out, including
/// swaps that trigger a rebalance, and the V4Router (the router behind the Universal Router) can trade the pool.
contract RoutingTest is AfterbellFixture {
    V4Quoter quoter;
    MockV4Router router;

    function setUp() public override {
        super.setUp();
        _seed();
        quoter = new V4Quoter(manager);
        router = new MockV4Router(manager);
        stock.approve(address(router), type(uint256).max);
        usd.approve(address(router), type(uint256).max);
    }

    // ---------------------------------------------------------------------
    // Quoter
    // ---------------------------------------------------------------------

    function test_quoteMatchesSwap() public {
        uint256 quoted = _quoteBuy(10_000e6);
        assertEq(_buyStock(10_000e6), quoted);
    }

    /// The quoter simulates the whole swap, so the hook's rebalance inside beforeSwap is part of the quote. And the
    /// simulation is reverted, so quoting does not move anything.
    function test_quoteIncludesThePendingRebalance() public {
        _push(MarketStatus.REGULAR, 206e18); // past the drift threshold: the next swap re-centres first
        int24 anchorBefore = hook.anchorTick();

        uint256 quoted = _quoteBuy(10_000e6);
        assertEq(hook.anchorTick(), anchorBefore, "quoting changed nothing");

        assertEq(_buyStock(10_000e6), quoted, "the swap pays exactly the quote");
        assertEq(hook.anchorTick(), _oracleTick(206e18), "and the swap did re-centre");
    }

    /// The quote also reflects the session fee: the same trade quotes less stock overnight.
    function test_quoteReflectsTheSessionFee() public {
        uint256 regular = _quoteBuy(10_000e6);
        _push(MarketStatus.OVERNIGHT, START_PRICE);
        uint256 overnight = _quoteBuy(10_000e6);
        assertLt(overnight, regular);
    }

    /// While halted the quote reverts, so a router simply finds no route through this pool.
    function test_quoteRevertsWhileHalted() public {
        vm.prank(relay);
        hook.halt();
        vm.expectRevert();
        _quoteBuy(10_000e6);
    }

    // ---------------------------------------------------------------------
    // V4Router
    // ---------------------------------------------------------------------

    function test_v4RouterExactIn() public {
        uint256 quoted = _quoteBuy(10_000e6);
        assertEq(_routerBuy(10_000e6), quoted);
    }

    /// The router settles after the swap, so the hook's own settlement during a rebalance does not interfere.
    function test_v4RouterExactInWithRebalance() public {
        _push(MarketStatus.REGULAR, 194e18);
        uint256 quoted = _quoteBuy(10_000e6);
        assertEq(_routerBuy(10_000e6), quoted);
        assertEq(hook.anchorTick(), _oracleTick(194e18));
    }

    function test_v4RouterExactOutWithRebalance() public {
        _push(MarketStatus.REGULAR, 206e18);
        (Currency usdC, Currency stockC) = _currencies();
        uint256 stockWanted = 10e18;
        uint256 usdBefore = usd.balanceOf(address(this));
        uint256 stockBefore = stock.balanceOf(address(this));

        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_OUT_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactOutputSingleParams({
                poolKey: key,
                zeroForOne: !_stockIs0(),
                amountOut: uint128(stockWanted),
                amountInMaximum: type(uint128).max,
                hookData: ""
            })
        );
        params[1] = abi.encode(usdC, type(uint256).max);
        params[2] = abi.encode(stockC, stockWanted);
        router.executeActions(abi.encode(actions, params));

        assertEq(stock.balanceOf(address(this)) - stockBefore, stockWanted);
        uint256 paid = usdBefore - usd.balanceOf(address(this));
        // Paid around the new oracle price plus the 0.30% fee, not the stale $200.
        assertGt(paid, 10 * 206e6);
        assertLt(paid, 10 * 208e6);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _quoteBuy(uint256 usdIn) internal returns (uint256 amountOut) {
        (amountOut,) = quoter.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: key, zeroForOne: !_stockIs0(), exactAmount: uint128(usdIn), hookData: ""
            })
        );
    }

    function _routerBuy(uint256 usdIn) internal returns (uint256) {
        (Currency usdC, Currency stockC) = _currencies();
        uint256 before = stock.balanceOf(address(this));
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key, zeroForOne: !_stockIs0(), amountIn: uint128(usdIn), amountOutMinimum: 0, hookData: ""
            })
        );
        params[1] = abi.encode(usdC, usdIn);
        params[2] = abi.encode(stockC, 0);
        router.executeActions(abi.encode(actions, params));
        return stock.balanceOf(address(this)) - before;
    }

    function _currencies() internal view returns (Currency usdC, Currency stockC) {
        (usdC, stockC) = (Currency.wrap(address(usd)), Currency.wrap(address(stock)));
    }
}

contract RoutingFlippedTest is RoutingTest {
    function _stockIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
