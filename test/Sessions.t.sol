// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {AfterbellHook} from "../src/AfterbellHook.sol";
import {AfterbellConfig} from "../src/AfterbellConfig.sol";
import {IAfterbellOracle, MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";
import {Session} from "../src/libraries/SessionLib.sol";

/// @notice Halts, reopenings, oracle failures and the venue/curator split.
contract SessionsTest is AfterbellFixture {
    using StateLibrary for IPoolManager;

    function setUp() public override {
        super.setUp();
        _seed();
    }

    // ---------------------------------------------------------------------
    // Halts
    // ---------------------------------------------------------------------

    function test_haltBlocksSwaps() public {
        vm.prank(relay);
        hook.halt();

        vm.expectRevert(
            _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(AfterbellHook.TradingHalted.selector))
        );
        _swapExactIn(true, 1e6);
    }

    function test_onlyRelayOrVenueCanHalt() public {
        vm.prank(alice);
        vm.expectRevert(AfterbellConfig.NotHaltAuthority.selector);
        hook.halt();

        vm.prank(relay);
        hook.halt();
        assertTrue(hook.halted());
        vm.prank(relay);
        hook.resume();
        assertFalse(hook.halted());
    }

    /// Found in review: the relay could lift a halt the venue had imposed.
    function test_relayCannotLiftAVenueHalt() public {
        hook.halt(); // venue
        vm.prank(relay);
        vm.expectRevert(AfterbellConfig.HaltedByVenue.selector);
        hook.resume();

        hook.resume(); // venue
        assertFalse(hook.halted());
    }

    function test_pokeDuringHaltPullsLiquidity() public {
        uint256 valueBefore = _value(START_PRICE);
        vm.prank(relay);
        hook.halt();
        vm.roll(vm.getBlockNumber() + 1);
        hook.poke();

        (int24 lower, int24 upper) = hook.baseRange();
        assertEq(lower, upper, "no range during a halt");
        assertApproxEqRel(_value(START_PRICE), valueBefore, 1e12, "tokens are back in the vault");
    }

    function test_withdrawWorksDuringHaltButDepositDoesNot() public {
        vm.prank(relay);
        hook.halt();

        uint256 shares = lpToken.balanceOf(alice) / 10;
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        assertGt(out0 + out1, 0);

        vm.prank(bob);
        vm.expectRevert(AfterbellHook.TradingHalted.selector);
        hook.deposit(1e18, type(uint256).max, type(uint256).max, bob);
    }

    // ---------------------------------------------------------------------
    // Reopen
    // ---------------------------------------------------------------------

    function test_resumeStartsReopenWithDecayingSurgeFee() public {
        vm.prank(relay);
        hook.halt();
        vm.roll(vm.getBlockNumber() + 1);
        skip(1 hours);
        _push(MarketStatus.REGULAR, START_PRICE);

        vm.prank(relay);
        hook.resume();

        assertEq(_swapAndGetFee(true, 1e6), FEE_SURGE, "full surge right after the reopen");
        assertEq(uint8(hook.currentSnapshot().session), uint8(Session.REOPEN));

        skip(hook.reopenWindow() / 2);
        _push(MarketStatus.REGULAR, START_PRICE); // keep the oracle fresh (10-minute staleness limit)
        uint24 mid = _swapAndGetFee(true, 1e6);
        assertApproxEqAbs(mid, (FEE_SURGE + FEE_REGULAR) / 2, 10, "half-way through the window");

        skip(hook.reopenWindow() / 2 + 1);
        _push(MarketStatus.REGULAR, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_REGULAR, "back to normal");
    }

    function test_reopenRangeIsWiderThenTightens() public {
        vm.prank(relay);
        hook.halt();
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(relay);
        hook.resume();
        hook.poke();

        (int24 lower, int24 upper) = hook.baseRange();
        assertEq(upper - lower, 2 * 2040, "reopen width (2000 rounded up to the 60 spacing)");

        vm.roll(vm.getBlockNumber() + 1);
        skip(hook.reopenWindow() + 1);
        _push(MarketStatus.REGULAR, START_PRICE);
        hook.poke();
        (lower, upper) = hook.baseRange();
        assertEq(upper - lower, 2 * HW_REGULAR);
    }

    /// The core promise: when the market comes back at a different price, the first trader trades against
    /// liquidity that is already at the new price. There is no stale quote to pick off.
    function test_gapIsNotArbitragedAtReopen() public {
        vm.prank(relay);
        hook.halt();
        vm.roll(vm.getBlockNumber() + 1);
        skip(2 hours);

        uint256 newPrice = START_PRICE * 108 / 100; // news during the halt: +8%
        _push(MarketStatus.REGULAR, newPrice);
        vm.prank(relay);
        hook.resume();

        // An arbitrageur buys $20k of stock the moment trading resumes.
        uint256 stockOut = _buyStock(20_000e6);
        uint256 worthAtNewPrice = stockOut * newPrice / 1e18 / 1e12; // in USD (6 decimals)

        assertLt(worthAtNewPrice, 20_000e6, "arbitrageur gets less than they paid: no gap profit");
        assertLe(_absDiff(hook.anchorTick(), _oracleTick(newPrice)), 1);
    }

    function test_closeThenOpenStartsReopen() public {
        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.CLOSED, START_PRICE);
        hook.poke();
        assertEq(uint8(hook.lastMarketSession()), uint8(Session.CLOSED));

        vm.roll(vm.getBlockNumber() + 1);
        skip(2 days);
        _push(MarketStatus.OVERNIGHT, START_PRICE);
        hook.poke();
        assertEq(uint8(hook.currentSnapshot().session), uint8(Session.REOPEN));
        assertEq(hook.reopenUntil(), vm.getBlockTimestamp() + hook.reopenWindow());
    }

    /// Even with an odd venue setup (reopen capped below the regular fee), the spread floor never lowers a fee.
    function test_spreadFloorNeverLowersTheFee() public {
        hook.setBounds(
            Session.REOPEN,
            AfterbellConfig.SessionBounds({
                allowed: true, minFee: 100, maxFee: 1000, minHalfWidth: SPACING, maxHalfWidth: 6000
            })
        );
        vm.prank(relay);
        hook.halt();
        vm.prank(relay);
        hook.resume();
        oracle.push(MarketStatus.REGULAR, START_PRICE, 100); // half spread 0.5% > reopen cap 0.1%

        assertEq(_swapAndGetFee(true, 1e6), FEE_REGULAR);
    }

    /// Found in review: a halted swap reverts, so it cannot record the outage. Without a keeper, the recovery was not
    /// treated as a reopen. The silence rule catches it.
    function test_oracleOutageWithoutKeeperStillReopens() public {
        skip(hook.maxStaleness() + 1);
        vm.expectRevert(
            _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(AfterbellHook.TradingHalted.selector))
        );
        _swapExactIn(true, 1e6);

        skip(2 hours); // the outage lasts longer than reopenAfterSilence (1 hour)
        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.REGULAR, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_SURGE);
    }

    /// Weekend with the CLOSED session switched off and nobody poking: the Sunday open is still a reopen.
    function test_weekendWithoutKeeperStillReopens() public {
        vm.prank(curator);
        hook.setSessionParams(
            Session.CLOSED,
            AfterbellConfig.SessionParams({enabled: false, fee: FEE_CLOSED, halfWidth: HW_CLOSED, driftTicks: 600})
        );
        _push(MarketStatus.CLOSED, START_PRICE);
        skip(2 days);
        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.OVERNIGHT, START_PRICE * 97 / 100);

        assertEq(_swapAndGetFee(true, 1e6), FEE_SURGE);
        assertLe(_absDiff(hook.anchorTick(), _oracleTick(START_PRICE * 97 / 100)), 1);
    }

    function test_shortQuietSpellIsNotAReopen() public {
        skip(30 minutes);
        _push(MarketStatus.REGULAR, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_REGULAR);
    }

    /// Found in review: `currentFee` did not show a reopen the hook had not recorded yet.
    function test_currentFeeShowsPendingReopen() public {
        vm.prank(relay);
        hook.halt();
        vm.prank(relay);
        hook.resume();
        assertEq(hook.currentFee(), FEE_SURGE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_SURGE);
    }

    /// Found in review: without REOPEN bounds the reopen range fell back to one tick spacing. It now follows the
    /// market session.
    function test_unconfiguredReopenFollowsTheMarketSession() public {
        hook.setBounds(
            Session.REOPEN,
            AfterbellConfig.SessionBounds({allowed: false, minFee: 0, maxFee: 0, minHalfWidth: 1, maxHalfWidth: 1})
        );
        vm.prank(relay);
        hook.halt();
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(relay);
        hook.resume();

        assertEq(_swapAndGetFee(true, 1e6), FEE_REGULAR, "no surge configured");
        (int24 lower, int24 upper) = hook.baseRange();
        assertEq(upper - lower, 2 * HW_REGULAR, "regular width, not one tick spacing");
    }

    // ---------------------------------------------------------------------
    // Disabled sessions
    // ---------------------------------------------------------------------

    function test_disabledSessionRefusesSwapsAndPokePullsLiquidity() public {
        vm.prank(curator);
        hook.setSessionParams(
            Session.CLOSED,
            AfterbellConfig.SessionParams({enabled: false, fee: FEE_CLOSED, halfWidth: HW_CLOSED, driftTicks: 600})
        );
        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.CLOSED, START_PRICE);

        vm.expectRevert(
            _wrapped(
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(AfterbellHook.SessionDisabled.selector, Session.CLOSED)
            )
        );
        _swapExactIn(true, 1e6);

        hook.poke();
        (int24 lower, int24 upper) = hook.baseRange();
        assertEq(lower, upper);
    }

    function test_closedSessionCanTradeWideAndExpensive() public {
        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.CLOSED, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_CLOSED);
        (int24 lower, int24 upper) = hook.baseRange();
        assertEq(upper - lower, 2 * HW_CLOSED);
    }

    // ---------------------------------------------------------------------
    // Oracle failures
    // ---------------------------------------------------------------------

    function test_staleOracleHaltsTrading() public {
        skip(hook.maxStaleness() + 1);
        vm.expectRevert(
            _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(AfterbellHook.TradingHalted.selector))
        );
        _swapExactIn(true, 1e6);
    }

    function test_unknownStatusHaltsTrading() public {
        _push(MarketStatus.UNKNOWN, START_PRICE);
        vm.expectRevert(
            _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(AfterbellHook.TradingHalted.selector))
        );
        _swapExactIn(true, 1e6);
    }

    function test_expiredReportHaltsTrading() public {
        IAfterbellOracle.MarketReport memory r = oracle.latestReport();
        r.expiresAt = uint32(vm.getBlockTimestamp() - 1);
        oracle.setReport(r);
        vm.expectRevert(
            _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(AfterbellHook.TradingHalted.selector))
        );
        _swapExactIn(true, 1e6);
    }

    function test_zeroMidFallsBackToBidAskMidpoint() public {
        vm.roll(vm.getBlockNumber() + 1);
        uint256 newPrice = START_PRICE * 106 / 100;
        IAfterbellOracle.MarketReport memory r = oracle.latestReport();
        r.mid = 0;
        r.bid = int192(int256(newPrice - 1e18));
        r.ask = int192(int256(newPrice + 1e18));
        r.marketStatus = MarketStatus.OVERNIGHT;
        oracle.setReport(r);

        _swapExactIn(true, 1e6);
        assertEq(hook.anchorTick(), _oracleTick(newPrice), "centred on the bid/ask midpoint");
    }

    function test_zeroMidAndNoBookHaltsTrading() public {
        IAfterbellOracle.MarketReport memory r = oracle.latestReport();
        r.mid = 0;
        r.bid = 0;
        r.ask = 0;
        oracle.setReport(r);
        vm.expectRevert(
            _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(AfterbellHook.TradingHalted.selector))
        );
        _swapExactIn(true, 1e6);
    }

    function test_oracleRecoveryAfterStalenessStartsReopen() public {
        skip(hook.maxStaleness() + 1);
        vm.roll(vm.getBlockNumber() + 1);
        hook.poke(); // a keeper records the outage
        assertEq(uint8(hook.lastMarketSession()), uint8(Session.HALTED));

        _push(MarketStatus.REGULAR, START_PRICE);
        assertEq(_swapAndGetFee(true, 1e6), FEE_SURGE);
    }

    // ---------------------------------------------------------------------
    // Venue and curator
    // ---------------------------------------------------------------------

    function test_curatorCannotLeaveVenueBounds() public {
        vm.startPrank(curator);
        vm.expectRevert(AfterbellConfig.OutsideBounds.selector);
        hook.setSessionParams(
            Session.REGULAR,
            AfterbellConfig.SessionParams({enabled: true, fee: 60_000, halfWidth: HW_REGULAR, driftTicks: 120})
        );
        vm.expectRevert(AfterbellConfig.OutsideBounds.selector);
        hook.setSessionParams(
            Session.REGULAR,
            AfterbellConfig.SessionParams({enabled: true, fee: FEE_REGULAR, halfWidth: 10_000, driftTicks: 120})
        );
        vm.stopPrank();
    }

    function test_onlyCuratorSetsStrategy() public {
        vm.prank(alice);
        vm.expectRevert(AfterbellConfig.NotCurator.selector);
        hook.setSessionParams(
            Session.REGULAR,
            AfterbellConfig.SessionParams({enabled: true, fee: FEE_REGULAR, halfWidth: HW_REGULAR, driftTicks: 120})
        );
    }

    function test_onlyVenueSetsBoundsAndRoles() public {
        vm.startPrank(curator);
        vm.expectRevert(AfterbellConfig.NotVenue.selector);
        hook.setBounds(
            Session.REGULAR,
            AfterbellConfig.SessionBounds({allowed: true, minFee: 0, maxFee: 1e6, minHalfWidth: 1, maxHalfWidth: 1e5})
        );
        vm.expectRevert(AfterbellConfig.NotVenue.selector);
        hook.setCurator(curator);
        vm.expectRevert(AfterbellConfig.NotVenue.selector);
        hook.setAllowedLP(curator, true);
        vm.stopPrank();
    }

    /// Found in review: the curator could set a drift so large the range never re-centred.
    function test_curatorDriftCannotExceedTheRange() public {
        vm.prank(curator);
        vm.expectRevert(AfterbellConfig.OutsideBounds.selector);
        hook.setSessionParams(
            Session.REGULAR,
            AfterbellConfig.SessionParams({
                enabled: true, fee: FEE_REGULAR, halfWidth: HW_REGULAR, driftTicks: 8_000_000
            })
        );
    }

    function test_venueTighteningAppliesImmediately() public {
        // The curator's 0.30% fee is above the venue's new 0.20% cap: the cap applies at once, no curator action.
        hook.setBounds(
            Session.REGULAR,
            AfterbellConfig.SessionBounds({
                allowed: true, minFee: 100, maxFee: 2000, minHalfWidth: SPACING, maxHalfWidth: 6000
            })
        );
        assertEq(_swapAndGetFee(true, 1e6), 2000);
    }

    function test_venueCanSwitchASessionOff() public {
        hook.setBounds(
            Session.REGULAR,
            AfterbellConfig.SessionBounds({
                allowed: false, minFee: 100, maxFee: 50_000, minHalfWidth: SPACING, maxHalfWidth: 6000
            })
        );
        vm.expectRevert(
            _wrapped(
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(AfterbellHook.SessionDisabled.selector, Session.REGULAR)
            )
        );
        _swapExactIn(true, 1e6);
    }

    function test_venueCannotConfigureHaltedSession() public {
        vm.expectRevert(AfterbellConfig.InvalidSession.selector);
        hook.setBounds(
            Session.HALTED,
            AfterbellConfig.SessionBounds({allowed: true, minFee: 0, maxFee: 1, minHalfWidth: 1, maxHalfWidth: 1})
        );
    }
}

contract SessionsFlippedTest is SessionsTest {
    function _stockIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
