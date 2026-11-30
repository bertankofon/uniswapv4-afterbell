// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

import {IAfterbellOracle, MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";
import {Session, SessionLib} from "../src/libraries/SessionLib.sol";
import {OraclePriceLib} from "../src/libraries/OraclePriceLib.sol";

contract SessionLibTest is Test {
    uint256 constant NOW = 1_750_000_000;
    uint256 constant STALE = 600;

    function _report(uint32 status, int192 mid) internal pure returns (IAfterbellOracle.MarketReport memory r) {
        r.mid = mid;
        r.bid = mid - 1e17;
        r.ask = mid + 1e17;
        r.marketStatus = status;
        r.observationsTimestamp = uint32(NOW);
        r.expiresAt = uint32(NOW + 3600);
    }

    function test_statusTable() public pure {
        _expect(MarketStatus.REGULAR, Session.REGULAR);
        _expect(MarketStatus.PRE_MARKET, Session.EXTENDED);
        _expect(MarketStatus.POST_MARKET, Session.EXTENDED);
        _expect(MarketStatus.OVERNIGHT, Session.OVERNIGHT);
        _expect(MarketStatus.CLOSED, Session.CLOSED);
        _expect(MarketStatus.UNKNOWN, Session.HALTED);
        _expect(9, Session.HALTED); // a status the schema might add later
    }

    function _expect(uint32 status, Session expected) internal pure {
        (Session s, uint256 price) = SessionLib.classify(_report(status, 200e18), NOW, STALE);
        assertEq(uint8(s), uint8(expected));
        assertEq(price, expected == Session.HALTED ? 0 : 200e18);
    }

    function test_staleAndExpiredReportsHalt() public pure {
        IAfterbellOracle.MarketReport memory r = _report(MarketStatus.REGULAR, 200e18);
        (Session s,) = SessionLib.classify(r, NOW + STALE, STALE);
        assertEq(uint8(s), uint8(Session.REGULAR), "exactly at the limit is fine");
        (s,) = SessionLib.classify(r, NOW + STALE + 1, STALE);
        assertEq(uint8(s), uint8(Session.HALTED));

        r.expiresAt = uint32(NOW - 1);
        (s,) = SessionLib.classify(r, NOW, STALE);
        assertEq(uint8(s), uint8(Session.HALTED));
    }

    function test_midZeroUsesBookMidpoint() public pure {
        IAfterbellOracle.MarketReport memory r = _report(MarketStatus.OVERNIGHT, 200e18);
        r.mid = 0;
        (Session s, uint256 price) = SessionLib.classify(r, NOW, STALE);
        assertEq(uint8(s), uint8(Session.OVERNIGHT));
        assertEq(price, 200e18);
    }

    function test_crossedOrMissingBookWithoutMidHalts() public pure {
        IAfterbellOracle.MarketReport memory r = _report(MarketStatus.REGULAR, 200e18);
        r.mid = 0;
        (r.bid, r.ask) = (201e18, 199e18); // crossed
        (Session s,) = SessionLib.classify(r, NOW, STALE);
        assertEq(uint8(s), uint8(Session.HALTED));

        r.mid = -1; // negative mid is never usable
        (r.bid, r.ask) = (0, 0);
        (s,) = SessionLib.classify(r, NOW, STALE);
        assertEq(uint8(s), uint8(Session.HALTED));
    }

    function test_spread() public pure {
        IAfterbellOracle.MarketReport memory r = _report(MarketStatus.REGULAR, 200e18);
        assertEq(SessionLib.spreadBps(r, 200e18), 10); // 0.2 / 200 = 10 bps
        r.ask = r.bid; // locked book
        assertEq(SessionLib.spreadBps(r, 200e18), 0);
    }

    function test_isOpen() public pure {
        assertTrue(SessionLib.isOpen(Session.REGULAR));
        assertTrue(SessionLib.isOpen(Session.EXTENDED));
        assertTrue(SessionLib.isOpen(Session.OVERNIGHT));
        assertFalse(SessionLib.isOpen(Session.CLOSED));
        assertFalse(SessionLib.isOpen(Session.HALTED));
        assertFalse(SessionLib.isOpen(Session.REOPEN));
    }
}

contract OraclePriceLibTest is Test {
    /// floorTick must round towards negative infinity; Solidity's `/` rounds towards zero (-7 / 60 == 0).
    function testFuzz_floorTick(int24 tick, uint8 spacingSeed) public pure {
        int24 spacing = int24(uint24(bound(spacingSeed, 1, 200)));
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        int24 f = OraclePriceLib.floorTick(tick, spacing);
        assertEq(f % spacing, 0);
        assertLe(f, tick);
        assertGt(f + spacing, tick);
    }

    function test_floorTickNegative() public pure {
        assertEq(OraclePriceLib.floorTick(-7, 60), -60);
        assertEq(OraclePriceLib.floorTick(-60, 60), -60);
        assertEq(OraclePriceLib.floorTick(-61, 60), -120);
        assertEq(OraclePriceLib.floorTick(59, 60), 0);
    }

    function test_ceilWidth() public pure {
        assertEq(OraclePriceLib.ceilWidth(0, 60), 60);
        assertEq(OraclePriceLib.ceilWidth(60, 60), 60);
        assertEq(OraclePriceLib.ceilWidth(61, 60), 120);
        assertEq(OraclePriceLib.ceilWidth(2000, 60), 2040);
    }

    /// $200 stock (18 dec) vs USDC (6 dec): a raw pool price of 2e-10 when the stock is token0, 5e9 when it is token1.
    function test_knownPrices() public pure {
        uint160 a = OraclePriceLib.toSqrtPriceX96(200e18, true, 18, 6);
        uint160 b = OraclePriceLib.toSqrtPriceX96(200e18, false, 6, 18);
        assertApproxEqRel(_rawPrice(a), 2e26, 1e9); // 2e-10 scaled by 1e36
        assertApproxEqRel(_rawPrice(b), 5e45, 1e9); // 5e9 scaled by 1e36
        // Inverse orders are mirror images: their ticks are negatives of each other.
        assertApproxEqAbs(TickMath.getTickAtSqrtPrice(a), -TickMath.getTickAtSqrtPrice(b), 1);
    }

    /// The conversion round-trips to within 1e-9 for prices from 1 cent to $1m, either token order, common decimals.
    function testFuzz_roundTrip(uint256 price, bool stockIs0, bool usd6) public pure {
        price = bound(price, 1e16, 1e24);
        (uint8 d0, uint8 d1) = usd6 ? (stockIs0 ? (18, 6) : (6, 18)) : (18, 18);
        uint160 sqrtP = OraclePriceLib.toSqrtPriceX96(price, stockIs0, d0, d1);

        // raw token1/token0 * 1e36
        uint256 raw = _rawPrice(sqrtP);
        uint256 back = stockIs0
            ? FullMath.mulDiv(raw, 10 ** d0, 10 ** d1 * 1e18)  // = price
            : FullMath.mulDiv(1e54, 10 ** d1, raw * 10 ** d0); // = price
        assertApproxEqRel(back, price, 1e9);
    }

    /// Raw pool price (token1 per token0) scaled by 1e36, so tiny prices like 2e-10 keep their precision.
    function _rawPrice(uint160 sqrtP) internal pure returns (uint256) {
        return FullMath.mulDiv(uint256(sqrtP) * sqrtP, 1e36, 1 << 192);
    }
}
