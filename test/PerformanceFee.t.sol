// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {Position} from "v4-core/src/libraries/Position.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {AfterbellConfig} from "../src/AfterbellConfig.sol";
import {MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";

/// @notice The curator's performance fee: a cut of the swap fees the vault earns, never of principal, capped by the
/// venue, kept apart from the vault until claimed.
contract PerformanceFeeTest is AfterbellFixture {
    using StateLibrary for IPoolManager;

    uint24 constant PF = 100_000; // 10% of swap fees

    function setUp() public override {
        super.setUp();
        _seed();
        hook.setPerformanceFeeCap(200_000);
        vm.prank(curator);
        hook.setPerformanceFee(PF);
    }

    // ---------------------------------------------------------------------
    // Permissions and caps
    // ---------------------------------------------------------------------

    function test_venueCapIsAtMost20Percent() public {
        vm.expectRevert(AfterbellConfig.InvalidBounds.selector);
        hook.setPerformanceFeeCap(200_001);
    }

    function test_onlyVenueSetsTheCap() public {
        vm.prank(curator);
        vm.expectRevert(AfterbellConfig.NotVenue.selector);
        hook.setPerformanceFeeCap(1);
    }

    function test_onlyCuratorSetsTheFee() public {
        vm.expectRevert(AfterbellConfig.NotCurator.selector);
        hook.setPerformanceFee(1);
    }

    function test_curatorCannotExceedTheCap() public {
        vm.prank(curator);
        vm.expectRevert(AfterbellConfig.OutsideBounds.selector);
        hook.setPerformanceFee(200_001);
    }

    /// Like the session bounds, the cap applies at read time: lowering it takes effect without the curator.
    function test_loweringTheCapAppliesImmediately() public {
        hook.setPerformanceFeeCap(50_000);
        assertEq(hook.performanceFee(), PF, "stored choice unchanged");
        assertEq(hook.effectivePerformanceFee(), 50_000, "but clamped");
    }

    // ---------------------------------------------------------------------
    // Accrual
    // ---------------------------------------------------------------------

    /// When the hook collects, exactly the fee share of what it collected is set aside for the curator.
    function test_curatorGetsItsShareOfCollectedFees() public {
        _trade(20);
        (uint256 f0, uint256 f1, uint256 cut0, uint256 cut1) = _uncollectedFees();
        assertGt(f0 + f1, 0, "trades earned fees");

        _forceCollect();

        assertEq(hook.curatorFees0(), cut0, "token0 cut");
        assertEq(hook.curatorFees1(), cut1, "token1 cut");
        assertApproxEqAbs(cut0, f0 * PF / 1e6, 2);
        assertApproxEqAbs(cut1, f1 * PF / 1e6, 2);
    }

    /// Deposits and withdrawals without any trading never pay the curator: the fee is on earnings, not principal.
    function test_noFeeOnPrincipal() public {
        uint256 supply = lpToken.totalSupply();
        vm.startPrank(bob);
        hook.deposit(supply, type(uint256).max, type(uint256).max, bob);
        hook.withdraw(supply, 0, 0, bob);
        vm.stopPrank();
        _forceCollect();
        assertEq(hook.curatorFees0() + hook.curatorFees1(), 0);
    }

    /// The lens (and so an LP's fair share) excludes the curator's part, collected or not.
    function test_vaultTotalsExcludeTheCuratorsPart() public {
        _trade(20);
        (uint256 before0, uint256 before1) = lens.totalAmounts(hook);
        _forceCollect();
        (uint256 after0, uint256 after1) = lens.totalAmounts(hook);
        // Collecting moves fees from "uncollected" to "idle" and the cut to the curator: LP totals do not jump.
        // Per-range rounding of the cut can differ from the lens by a wei per range; a rebalance's own rounding
        // (re-adding liquidity) costs a few wei more.
        assertApproxEqAbs(after0, before0, 1e3);
        assertApproxEqAbs(after1, before1, 1e3);
    }

    /// A withdrawing LP pays the cut on the fees its exit collects, and gets the rest.
    function test_withdrawCollectsAndSplitsFees() public {
        _trade(20);
        (,, uint256 cut0, uint256 cut1) = _uncollectedFees();
        uint256 shares = lpToken.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(shares / 2, 0, 0, alice);
        assertEq(hook.curatorFees0(), cut0);
        assertEq(hook.curatorFees1(), cut1);
    }

    // ---------------------------------------------------------------------
    // Claiming
    // ---------------------------------------------------------------------

    function test_claimPaysTheCuratorAndResets() public {
        _trade(20);
        _forceCollect();
        uint256 owed0 = hook.curatorFees0();
        uint256 owed1 = hook.curatorFees1();
        (uint256 c0, uint256 c1) = _curatorBalances();

        vm.prank(curator);
        (uint256 paid0, uint256 paid1) = hook.claimCuratorFees();
        (uint256 d0, uint256 d1) = _curatorBalances();

        assertEq(paid0, owed0);
        assertEq(paid1, owed1);
        assertEq(d0 - c0, owed0);
        assertEq(d1 - c1, owed1);
        assertEq(hook.curatorFees0() + hook.curatorFees1(), 0);
    }

    /// Everyone can leave and the curator can still be paid: LP exits never dip into the curator's fees, and the
    /// curator's claim never dips into what is left for LPs.
    function test_curatorFeesStayPayableAfterEveryoneExits() public {
        _trade(20);
        uint256 shares = lpToken.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(shares, 0, 0, alice);
        assertGt(hook.curatorFees0() + hook.curatorFees1(), 0);

        vm.prank(curator);
        hook.claimCuratorFees();
        assertEq(hook.curatorFees0() + hook.curatorFees1(), 0);
    }

    /// Claiming mid-life does not change an LP's exit.
    function test_claimDoesNotChangeLPExit() public {
        _trade(20);
        _forceCollect();
        uint256 shares = lpToken.balanceOf(alice);

        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (uint256 a0, uint256 a1) = hook.withdraw(shares, 0, 0, alice);
        vm.revertToState(snap);

        vm.prank(curator);
        hook.claimCuratorFees();
        vm.prank(alice);
        (uint256 b0, uint256 b1) = hook.withdraw(shares, 0, 0, alice);
        assertEq(a0, b0);
        assertEq(a1, b1);
    }

    /// Found in review: if anyone could claim, a curator contract that forwards what its own claim returns would
    /// receive the tokens unannounced and never forward them.
    function test_onlyTheCuratorClaims() public {
        _trade(5);
        vm.prank(alice);
        vm.expectRevert(AfterbellConfig.NotCurator.selector);
        hook.claimCuratorFees();
    }

    /// Claiming also collects what the positions earned so far, so the curator is paid up to date.
    function test_claimCollectsFirst() public {
        _trade(20);
        (,, uint256 cut0, uint256 cut1) = _uncollectedFees();
        (uint256 c0, uint256 c1) = _curatorBalances();
        vm.prank(curator);
        hook.claimCuratorFees();
        (uint256 d0, uint256 d1) = _curatorBalances();
        assertEq(d0 - c0, cut0);
        assertEq(d1 - c1, cut1);
    }

    /// Found in review: a fee raise used to apply to fees earned before it but not yet collected. Now fees are
    /// collected at the old rate before the rate changes.
    function test_feeChangeIsNotRetroactive() public {
        vm.prank(curator);
        hook.setPerformanceFee(0);
        _trade(20); // earned at 0%
        vm.prank(curator);
        hook.setPerformanceFee(200_000);
        _forceCollect();
        assertEq(hook.curatorFees0() + hook.curatorFees1(), 0, "nothing earned at 0% goes to the curator");

        _trade(20); // earned at 20%
        (,, uint256 cut0, uint256 cut1) = _uncollectedFeesAt(200_000);
        hook.setPerformanceFeeCap(0); // the venue cutting the cap is not retroactive either
        assertEq(hook.curatorFees0(), cut0);
        assertEq(hook.curatorFees1(), cut1);
    }

    /// When the venue replaces the curator, the outgoing one is paid what it earned and the new one starts from zero.
    function test_replacedCuratorIsPaidUpToDate() public {
        _trade(20);
        (,, uint256 cut0, uint256 cut1) = _uncollectedFees();
        (uint256 c0, uint256 c1) = _curatorBalances();
        address next = makeAddr("nextCurator");
        hook.setCurator(next);
        (uint256 d0, uint256 d1) = _curatorBalances();
        assertEq(d0 - c0, cut0);
        assertEq(d1 - c1, cut1);
        assertEq(hook.curatorFees0() + hook.curatorFees1(), 0);
    }

    /// With the fee at zero nothing accrues (the default).
    function test_zeroFeeAccruesNothing() public {
        vm.prank(curator);
        hook.setPerformanceFee(0);
        _trade(20);
        _forceCollect();
        assertEq(hook.curatorFees0() + hook.curatorFees1(), 0);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _trade(uint256 rounds) internal {
        for (uint256 i; i < rounds; i++) {
            uint256 stockOut = _buyStock(5_000e6);
            _sellStock(stockOut);
        }
    }

    /// Moves the oracle past the drift threshold so the next poke removes (and so collects) every range.
    function _forceCollect() internal {
        uint256 p = uint256(uint192(oracle.latestReport().mid));
        _push(MarketStatus.REGULAR, p * 102 / 100);
        hook.poke();
    }

    function _uncollectedFees() internal view returns (uint256 f0, uint256 f1, uint256 cut0, uint256 cut1) {
        return _uncollectedFeesAt(PF);
    }

    /// Fees the hook's ranges have earned but not collected, and the cut at `pf`, range by range.
    function _uncollectedFeesAt(uint256 pf) internal view returns (uint256 f0, uint256 f1, uint256 cut0, uint256 cut1) {
        for (uint256 i; i < 2; i++) {
            (uint256 r0, uint256 r1) = _rangeFees(i);
            f0 += r0;
            f1 += r1;
            cut0 += r0 * pf / 1e6;
            cut1 += r1 * pf / 1e6;
        }
    }

    function _rangeFees(uint256 i) internal view returns (uint256 r0, uint256 r1) {
        (int24 lo, int24 hi) = i == 0 ? hook.baseRange() : hook.limitRange();
        if (lo == hi) return (0, 0);
        (uint128 liq, uint256 last0, uint256 last1) =
            manager.getPositionInfo(poolId, Position.calculatePositionKey(address(hook), lo, hi, bytes32(i)));
        if (liq == 0) return (0, 0);
        (uint256 in0, uint256 in1) = manager.getFeeGrowthInside(poolId, lo, hi);
        unchecked {
            r0 = FullMath.mulDiv(in0 - last0, liq, FixedPoint128.Q128);
            r1 = FullMath.mulDiv(in1 - last1, liq, FixedPoint128.Q128);
        }
    }

    function _curatorBalances() internal view returns (uint256, uint256) {
        return (key.currency0.balanceOf(curator), key.currency1.balanceOf(curator));
    }
}

contract PerformanceFeeFlippedTest is PerformanceFeeTest {
    function _stockIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
