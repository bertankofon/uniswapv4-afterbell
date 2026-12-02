// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {AfterbellHook} from "../src/AfterbellHook.sol";
import {AfterbellConfig} from "../src/AfterbellConfig.sol";
import {IAfterbellOracle, MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";
import {Session} from "../src/libraries/SessionLib.sol";

/// @notice Deposits and withdrawals: pro-rata, in kind, rounded in the vault's favour, always exitable.
contract VaultTest is AfterbellFixture {
    function setUp() public override {
        super.setUp();
        _seed();
    }

    // ---------------------------------------------------------------------
    // Access and setup
    // ---------------------------------------------------------------------

    function test_onlyAllowlistedLPsCanDeposit() public {
        address carol = makeAddr("carol");
        _fund(carol);
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(AfterbellConfig.NotAllowedLP.selector, carol));
        hook.deposit(1e18, type(uint256).max, type(uint256).max, carol);
    }

    function test_firstDepositOnlyOnce() public {
        vm.prank(bob);
        vm.expectRevert(AfterbellHook.AlreadyInitialized.selector);
        hook.depositInitial(1e18, 1e18, bob);
    }

    function test_cannotWithdrawSomeoneElsesShares() public {
        uint256 shares = lpToken.balanceOf(alice);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, shares));
        hook.withdraw(shares, 0, 0, bob);
    }

    /// Shares are securities-adjacent: only allowlisted LPs may hold them.
    function test_sharesCannotBeTransferredOutsideTheAllowlist() public {
        address carol = makeAddr("carol");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AfterbellConfig.NotAllowedLP.selector, carol));
        lpToken.transfer(carol, 1);

        vm.prank(alice);
        lpToken.transfer(bob, 1); // bob is allowlisted
        assertEq(lpToken.balanceOf(bob), 1);
    }

    function test_cannotDepositForSomeoneOutsideTheAllowlist() public {
        address carol = makeAddr("carol");
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(AfterbellConfig.NotAllowedLP.selector, carol));
        hook.deposit(1e15, type(uint256).max, type(uint256).max, carol);
    }

    function test_delistedLPCanStillWithdraw() public {
        hook.setAllowedLP(alice, false);
        uint256 shares = lpToken.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        assertGt(out0, 0);
        assertGt(out1, 0);
    }

    // ---------------------------------------------------------------------
    // Pro-rata in kind
    // ---------------------------------------------------------------------

    function test_depositPaysTheSameFractionOfEverything() public {
        (uint256 t0, uint256 t1) = lens.totalAmounts(hook);
        uint256 supply = lpToken.totalSupply();
        uint256 shares = supply / 4;

        vm.prank(bob);
        (uint256 paid0, uint256 paid1) = hook.deposit(shares, type(uint256).max, type(uint256).max, bob);

        // At least the exact fraction, and no more than a few wei above it.
        assertGe(paid0 + 2, t0 * shares / supply);
        assertGe(paid1 + 2, t1 * shares / supply);
        // One unit of liquidity is worth a few thousand wei of an 18-decimal token: equal to 1e-12 relative.
        _assertClose(paid0, t0 * shares / supply);
        _assertClose(paid1, t1 * shares / supply);
        assertEq(lpToken.balanceOf(bob), shares);
    }

    function test_withdrawReturnsTheSameFractionOfEverything() public {
        (uint256 t0, uint256 t1) = lens.totalAmounts(hook);
        uint256 supply = lpToken.totalSupply();
        uint256 shares = lpToken.balanceOf(alice) / 3;

        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);

        assertLe(out0, t0 * shares / supply + 1);
        assertLe(out1, t1 * shares / supply + 1);
        _assertClose(out0, t0 * shares / supply);
        _assertClose(out1, t1 * shares / supply);
    }

    /// Bunni v2 was drained by repeating a small rounding gain. Here a deposit followed by a withdrawal of the same
    /// shares can never return more of either token than was paid.
    function testFuzz_roundTripNeverProfits(uint256 shares) public {
        shares = bound(shares, 1, lpToken.totalSupply() * 10);
        uint256 usdBefore = usd.balanceOf(bob);
        uint256 stockBefore = stock.balanceOf(bob);

        vm.startPrank(bob);
        hook.deposit(shares, type(uint256).max, type(uint256).max, bob);
        hook.withdraw(shares, 0, 0, bob);
        vm.stopPrank();

        assertLe(usd.balanceOf(bob), usdBefore, "no usd gained");
        assertLe(stock.balanceOf(bob), stockBefore, "no stock gained");
    }

    /// Many tiny withdrawals must not add up to more than one big one.
    function test_manySmallWithdrawalsDoNotBeatOneLarge() public {
        uint256 supply = lpToken.totalSupply();
        vm.prank(bob);
        hook.deposit(supply, type(uint256).max, type(uint256).max, bob);
        uint256 shares = lpToken.balanceOf(bob) / 2;

        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        (uint256 big0, uint256 big1) = hook.withdraw(shares, 0, 0, bob);
        vm.revertToState(snap);

        uint256 small0;
        uint256 small1;
        uint256 piece = shares / 50;
        vm.startPrank(bob);
        for (uint256 i; i < 50; i++) {
            (uint256 a, uint256 b) = hook.withdraw(piece, 0, 0, bob);
            small0 += a;
            small1 += b;
        }
        vm.stopPrank();

        assertLe(small0, big0);
        assertLe(small1, big1);
    }

    function test_exitEveryoneLeavesOnlyDust() public {
        uint256 half = lpToken.totalSupply() / 2;
        vm.prank(bob);
        hook.deposit(half, type(uint256).max, type(uint256).max, bob);
        _noise(20);

        uint256 aliceShares = lpToken.balanceOf(alice);
        uint256 bobShares = lpToken.balanceOf(bob);
        vm.prank(alice);
        hook.withdraw(aliceShares, 0, 0, alice);
        vm.prank(bob);
        hook.withdraw(bobShares, 0, 0, bob);

        assertEq(lpToken.totalSupply(), hook.MIN_SHARES(), "only the burned shares remain");
        // What is left backs the burned MIN_SHARES and is worth cents, not dollars.
        assertLt(_value(START_PRICE), 1e6, "under $1 left behind");
    }

    // ---------------------------------------------------------------------
    // Slippage and price checks
    // ---------------------------------------------------------------------

    function test_depositSlippage() public {
        uint256 supply = lpToken.totalSupply();
        vm.prank(bob);
        vm.expectRevert(AfterbellHook.Slippage.selector);
        hook.deposit(supply, 1, type(uint256).max, bob);
    }

    function test_withdrawSlippage() public {
        uint256 shares = lpToken.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(AfterbellHook.Slippage.selector);
        hook.withdraw(shares, type(uint256).max, 0, alice);
    }

    function test_depositRefusedWhenPoolPriceIsFarFromOracle() public {
        _buyStock(150_000e6); // a large buy moves the pool well above the oracle
        vm.prank(bob);
        vm.expectPartialRevert(AfterbellHook.PriceDeviation.selector);
        hook.deposit(1e18, type(uint256).max, type(uint256).max, bob);
    }

    /// Found in review: with a session switched off, liquidity pulled and the oracle moving on, deposits were stuck on
    /// the price check although nothing deployed depended on the price.
    function test_depositWorksWhileSessionIsOffAndOracleMoves() public {
        vm.prank(curator);
        hook.setSessionParams(
            Session.CLOSED,
            AfterbellConfig.SessionParams({enabled: false, fee: 15000, halfWidth: 3000, driftTicks: 600})
        );
        vm.roll(vm.getBlockNumber() + 1);
        oracle.push(MarketStatus.CLOSED, START_PRICE, 10);
        hook.poke(); // pulls liquidity
        oracle.push(MarketStatus.CLOSED, START_PRICE * 103 / 100, 10);

        vm.prank(bob);
        hook.deposit(1e15, type(uint256).max, type(uint256).max, bob);
    }

    /// Found in review: the pool legitimately trails the oracle by up to the drift threshold; deposits must work there.
    function test_depositWorksWhilePoolTrailsOracleWithinDrift() public {
        vm.roll(vm.getBlockNumber() + 1);
        oracle.push(MarketStatus.REGULAR, START_PRICE * 1011 / 1000, 10); // ~110 ticks, under the 120 drift
        vm.prank(bob);
        hook.deposit(1e15, type(uint256).max, type(uint256).max, bob);
    }

    function test_withdrawAllowedEvenWhenPoolPriceIsFarFromOracle() public {
        _buyStock(150_000e6);
        uint256 shares = lpToken.balanceOf(alice) / 2;
        vm.prank(alice);
        hook.withdraw(shares, 0, 0, alice);
    }

    function test_withdrawWorksWhenOracleIsDead() public {
        // Expired report and an unknown status: trading stops, exits do not.
        IAfterbellOracle.MarketReport memory r = oracle.latestReport();
        r.marketStatus = MarketStatus.UNKNOWN;
        r.expiresAt = 0;
        oracle.setReport(r);

        uint256 shares = lpToken.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        assertGt(out0, 0);
        assertGt(out1, 0);
    }

    // ---------------------------------------------------------------------
    // Fees
    // ---------------------------------------------------------------------

    function test_swapFeesGrowTheVault() public {
        uint256 before = _value(START_PRICE);
        _noise(40);
        assertGt(_value(START_PRICE), before, "fees earned");
    }

    function test_newDepositorDoesNotGetPastFees() public {
        _noise(40); // fees accrue to alice only
        uint256 supply = lpToken.totalSupply();
        uint256 aliceValueBefore = _value(START_PRICE) * lpToken.balanceOf(alice) / supply;

        vm.prank(bob);
        hook.deposit(supply, type(uint256).max, type(uint256).max, bob); // doubles the vault

        uint256 aliceValueAfter = _value(START_PRICE) * lpToken.balanceOf(alice) / lpToken.totalSupply();
        assertGe(aliceValueAfter + 2, aliceValueBefore, "alice keeps her fees");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// Within one unit of liquidity: a few wei, or 1e-12 relative for 18-decimal amounts.
    function _assertClose(uint256 a, uint256 b) internal pure {
        uint256 tolerance = b / 1e12 > 10 ? b / 1e12 : 10;
        assertApproxEqAbs(a, b, tolerance);
    }

    /// Alternating buys and sells around the oracle price: pure fee income, no net price move.
    function _noise(uint256 rounds) internal {
        for (uint256 i; i < rounds; i++) {
            uint256 stockOut = _buyStock(5_000e6);
            _sellStock(stockOut);
        }
    }
}

contract VaultFlippedTest is VaultTest {
    function _stockIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
