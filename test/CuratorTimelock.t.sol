// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {AfterbellConfig} from "../src/AfterbellConfig.sol";
import {AfterbellCurator} from "../src/AfterbellCurator.sol";
import {Session} from "../src/libraries/SessionLib.sol";

/// @notice The timelocked curator: safer changes apply at once, riskier ones wait and can be revoked.
contract CuratorTimelockTest is AfterbellFixture {
    AfterbellCurator cur;
    address strategist = makeAddr("strategist");
    address guardian = makeAddr("guardian");

    function setUp() public override {
        super.setUp();
        _seed();
        cur = new AfterbellCurator(hook, strategist, guardian, 1 days);
        hook.setCurator(address(cur)); // the venue appoints the timelock as curator
        hook.setPerformanceFeeCap(200_000);
    }

    // ---------------------------------------------------------------------
    // Session parameters
    // ---------------------------------------------------------------------

    function test_saferChangeAppliesAtOnce() public {
        AfterbellConfig.SessionParams memory p = _regular();
        p.fee = 4000; // higher fee
        p.halfWidth = 800; // wider
        p.driftTicks = 100; // re-centre sooner
        vm.prank(strategist);
        cur.submitSessionParams(Session.REGULAR, p);
        assertEq(hook.effectiveParams(Session.REGULAR).fee, 4000);
        assertEq(cur.pendingParams(Session.REGULAR).validAt, 0);
    }

    function test_riskierChangeWaitsForTheTimelock() public {
        AfterbellConfig.SessionParams memory p = _regular();
        p.fee = 1000; // lower fee
        vm.prank(strategist);
        cur.submitSessionParams(Session.REGULAR, p);
        assertEq(hook.effectiveParams(Session.REGULAR).fee, FEE_REGULAR, "not applied yet");

        uint64 validAt = uint64(vm.getBlockTimestamp()) + 1 days;
        vm.expectRevert(abi.encodeWithSelector(AfterbellCurator.TimelockNotElapsed.selector, validAt));
        cur.acceptSessionParams(Session.REGULAR);

        vm.warp(validAt);
        cur.acceptSessionParams(Session.REGULAR); // anyone can apply it once due
        assertEq(hook.effectiveParams(Session.REGULAR).fee, 1000);
    }

    /// One riskier field is enough to queue the whole change.
    function test_mixedChangeIsQueued() public {
        AfterbellConfig.SessionParams memory p = _regular();
        p.fee = 5000; // safer
        p.halfWidth = 300; // but narrower
        vm.prank(strategist);
        cur.submitSessionParams(Session.REGULAR, p);
        assertEq(hook.effectiveParams(Session.REGULAR).fee, FEE_REGULAR);
        assertGt(cur.pendingParams(Session.REGULAR).validAt, 0);
    }

    function test_switchingASessionOnIsQueued() public {
        AfterbellConfig.SessionParams memory p = _regular();
        p.enabled = false;
        vm.prank(strategist);
        cur.submitSessionParams(Session.REGULAR, p); // off: immediate
        assertFalse(hook.effectiveParams(Session.REGULAR).enabled);

        p.enabled = true;
        vm.prank(strategist);
        cur.submitSessionParams(Session.REGULAR, p); // back on: queued
        assertFalse(hook.effectiveParams(Session.REGULAR).enabled);
    }

    function test_guardianRevokesAPendingChange() public {
        AfterbellConfig.SessionParams memory p = _regular();
        p.fee = 1000;
        vm.prank(strategist);
        cur.submitSessionParams(Session.REGULAR, p);

        vm.prank(guardian);
        cur.revokeSessionParams(Session.REGULAR);
        skip(1 days);
        vm.expectRevert(AfterbellCurator.NothingPending.selector);
        cur.acceptSessionParams(Session.REGULAR);
        assertEq(hook.effectiveParams(Session.REGULAR).fee, FEE_REGULAR);
    }

    function test_guardianCanSwitchASessionOffAtOnce() public {
        vm.prank(guardian);
        cur.disableSession(Session.OVERNIGHT);
        assertFalse(hook.effectiveParams(Session.OVERNIGHT).enabled);
        assertEq(hook.effectiveParams(Session.OVERNIGHT).fee, FEE_OVERNIGHT, "other settings kept");
    }

    function test_onlyOwnerSubmits() public {
        vm.prank(guardian);
        vm.expectRevert(AfterbellCurator.NotOwner.selector);
        cur.submitSessionParams(Session.REGULAR, _regular());
    }

    function test_strangersCannotRevokeOrDisable() public {
        vm.expectRevert(AfterbellCurator.NotGuardian.selector);
        cur.disableSession(Session.REGULAR);
    }

    /// The venue's bounds still apply: the timelock cannot push parameters outside them.
    function test_venueBoundsStillApply() public {
        AfterbellConfig.SessionParams memory p = _regular();
        p.fee = 60_000; // above the venue's max of 50,000
        vm.prank(strategist);
        vm.expectRevert(AfterbellConfig.OutsideBounds.selector);
        cur.submitSessionParams(Session.REGULAR, p);
    }

    /// Found in review: while the venue clamps a session, parameters equal to the clamped ones looked "no riskier"
    /// and applied at once, then took effect when the venue relaxed its bounds. They now have to be no riskier than
    /// the stored choice too.
    function test_venueClampOpensNoTimelockBypass() public {
        AfterbellConfig.SessionBounds memory b = hook.sessionBounds(Session.REGULAR);
        uint24 maxFee = b.maxFee;
        int24 maxWidth = b.maxHalfWidth;
        b.maxFee = 1000;
        b.maxHalfWidth = 120;
        hook.setBounds(Session.REGULAR, b);

        AfterbellConfig.SessionParams memory p =
            AfterbellConfig.SessionParams({enabled: true, fee: 1000, halfWidth: 120, driftTicks: 120});
        vm.prank(strategist);
        cur.submitSessionParams(Session.REGULAR, p);
        assertGt(cur.pendingParams(Session.REGULAR).validAt, 0, "queued, not applied");

        b.maxFee = maxFee;
        b.maxHalfWidth = maxWidth;
        hook.setBounds(Session.REGULAR, b);
        assertEq(hook.effectiveParams(Session.REGULAR).fee, FEE_REGULAR, "LPs keep the terms they were given");
        assertEq(hook.effectiveParams(Session.REGULAR).halfWidth, HW_REGULAR);
    }

    /// Found in review: fees the hook paid to this contract outside `claimFees` (for example when the venue replaced
    /// it as curator) were stuck. `claimFees` now forwards everything it holds.
    function test_feesPaidOnReplacementReachTheOwner() public {
        vm.prank(strategist);
        cur.submitPerformanceFee(100_000);
        skip(1 days);
        cur.acceptPerformanceFee();
        _skipReopen();
        _skipReopen();
        for (uint256 i; i < 10; i++) {
            _sellStock(_buyStock(5_000e6));
        }
        hook.setCurator(makeAddr("nextCurator")); // the hook pays the outgoing curator contract
        uint256 held0 = key.currency0.balanceOf(address(cur));
        uint256 held1 = key.currency1.balanceOf(address(cur));
        assertGt(held0 + held1, 0);

        uint256 before0 = key.currency0.balanceOf(strategist);
        uint256 before1 = key.currency1.balanceOf(strategist);
        cur.claimFees();
        assertEq(key.currency0.balanceOf(strategist) - before0, held0);
        assertEq(key.currency1.balanceOf(strategist) - before1, held1);
    }

    // ---------------------------------------------------------------------
    // Performance fee, timelock, guardian
    // ---------------------------------------------------------------------

    function test_performanceFeeIncreaseIsQueuedDecreaseIsNot() public {
        vm.prank(strategist);
        cur.submitPerformanceFee(100_000);
        assertEq(hook.performanceFee(), 0, "raise queued");
        skip(1 days);
        cur.acceptPerformanceFee();
        assertEq(hook.performanceFee(), 100_000);

        vm.prank(strategist);
        cur.submitPerformanceFee(50_000);
        assertEq(hook.performanceFee(), 50_000, "cut applies at once");
    }

    function test_feesAreForwardedToTheOwner() public {
        vm.prank(strategist);
        cur.submitPerformanceFee(100_000);
        skip(1 days);
        cur.acceptPerformanceFee();
        _skipReopen(); // a day without observations: this first poke opens a reopen window
        _skipReopen(); // and this one closes it

        for (uint256 i; i < 10; i++) {
            _sellStock(_buyStock(5_000e6));
        }
        _push(2, START_PRICE * 102 / 100);
        hook.poke(); // collects

        uint256 owed0 = hook.curatorFees0();
        uint256 owed1 = hook.curatorFees1();
        assertGt(owed0 + owed1, 0);
        uint256 before0 = key.currency0.balanceOf(strategist);
        uint256 before1 = key.currency1.balanceOf(strategist);
        cur.claimFees();
        assertEq(key.currency0.balanceOf(strategist) - before0, owed0);
        assertEq(key.currency1.balanceOf(strategist) - before1, owed1);
    }

    function test_shorterTimelockMustWaitLongerIsImmediate() public {
        vm.prank(strategist);
        cur.submitTimelock(2 days);
        assertEq(cur.timelock(), 2 days);

        vm.prank(strategist);
        cur.submitTimelock(1 hours);
        assertEq(cur.timelock(), 2 days, "queued");
        skip(2 days);
        cur.acceptTimelock();
        assertEq(cur.timelock(), 1 hours);
    }

    function test_timelockIsBounded() public {
        vm.prank(strategist);
        vm.expectRevert(AfterbellCurator.InvalidTimelock.selector);
        cur.submitTimelock(31 days);
    }

    function test_ownerCannotRemoveTheGuardian() public {
        vm.prank(strategist);
        vm.expectRevert(AfterbellCurator.NotGuardian.selector);
        cur.setGuardian(address(0));

        vm.prank(guardian);
        cur.setGuardian(address(0)); // the guardian itself can step down
        assertEq(cur.guardian(), address(0));
    }

    function _regular() internal pure returns (AfterbellConfig.SessionParams memory) {
        return AfterbellConfig.SessionParams({enabled: true, fee: FEE_REGULAR, halfWidth: HW_REGULAR, driftTicks: 120});
    }
}
