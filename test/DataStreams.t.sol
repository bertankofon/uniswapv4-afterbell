// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {AfterbellHook} from "../src/AfterbellHook.sol";
import {IAfterbellOracle, MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";
import {DataStreamsOracle} from "../src/oracles/DataStreamsOracle.sol";
import {MockVerifierProxy} from "../src/mocks/MockVerifierProxy.sol";

/// @notice Signs reports in the Chainlink Data Streams payload layout with a test key standing in for the DON.
abstract contract StreamsSigner is AfterbellFixture {
    /// v11 feed ids start with the schema version, 0x000b.
    bytes32 constant FEED = bytes32((uint256(0x000b) << 240) | 0xA11CE);
    uint256 constant DON_KEY = 0xD0D0;

    function _signedReport(uint32 status, uint256 price, uint256 observedAt) internal pure returns (bytes memory) {
        return _signedReportFor(FEED, DON_KEY, status, price, observedAt);
    }

    function _signedReportFor(bytes32 feed, uint256 signerKey, uint32 status, uint256 price, uint256 observedAt)
        internal
        pure
        returns (bytes memory)
    {
        int192 mid = int192(int256(price));
        int192 half = int192(int256(price / 2000)); // 10 bp spread
        DataStreamsOracle.ReportV11 memory r = DataStreamsOracle.ReportV11({
            feedId: feed,
            validFromTimestamp: uint32(observedAt),
            observationsTimestamp: uint32(observedAt),
            nativeFee: 0,
            linkFee: 0,
            expiresAt: uint32(observedAt + 1 hours),
            mid: mid,
            lastSeenTimestampNs: uint64(observedAt) * 1e9,
            bid: mid - half,
            bidVolume: 0,
            ask: mid + half,
            askVolume: 0,
            lastTradedPrice: 0,
            marketStatus: status
        });
        bytes memory reportData = abi.encode(r);
        bytes32[3] memory context = [bytes32(uint256(1)), bytes32(observedAt), bytes32(0)];
        bytes32 digest = keccak256(abi.encodePacked(keccak256(reportData), context));
        (uint8 v, bytes32 rr, bytes32 ss) = vm.sign(signerKey, digest);
        bytes32[] memory rs = new bytes32[](1);
        bytes32[] memory sss = new bytes32[](1);
        rs[0] = rr;
        sss[0] = ss;
        return abi.encode(context, reportData, rs, sss, bytes32(uint256(v - 27) << 248));
    }
}

/// @notice Afterbell on a pull-based Chainlink Data Streams v11 feed: reports are verified onchain, and a trader can
/// attach the latest one to the swap so the hook re-centres on it before the trade.
contract DataStreamsTest is StreamsSigner {
    using PoolIdLibrary for PoolKey;

    MockVerifierProxy verifier;
    DataStreamsOracle streams;

    function setUp() public override {
        super.setUp(); // a pool on the mock oracle; replaced below by one on the Data Streams oracle

        verifier = new MockVerifierProxy(vm.addr(DON_KEY));
        streams = new DataStreamsOracle(verifier, FEED);
        streams.update(_signedReport(MarketStatus.REGULAR, START_PRICE, block.timestamp));

        address at = address(uint160(FLAGS) | (uint160(1) << 150)); // same permission bits, another address
        deployCodeTo("AfterbellHook.sol", abi.encode(manager, streams, address(stock), venue), at);
        hook = AfterbellHook(at);
        lpToken = hook.shares();
        _configure();
        key = PoolKey(key.currency0, key.currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, IHooks(at));
        poolId = key.toId();
        manager.initialize(key, SQRT_PRICE_1_1);
        _fund(alice);
        _fund(address(this));

        (uint256 a0, uint256 a1) = _amounts(1000e18, 200_000e6);
        vm.prank(alice);
        hook.depositInitial(a0, a1, alice);

        // Past the opening reopen window, with a fresh report brought by a keeper.
        vm.roll(vm.getBlockNumber() + 1);
        skip(hook.reopenWindow() + 1);
        streams.update(_signedReport(MarketStatus.REGULAR, START_PRICE, vm.getBlockTimestamp()));
        hook.poke();
    }

    // ---------------------------------------------------------------------
    // Oracle
    // ---------------------------------------------------------------------

    function test_onlyV11Feeds() public {
        bytes32 v3Feed = bytes32((uint256(0x0003) << 240) | 1);
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracle.WrongSchema.selector, v3Feed));
        new DataStreamsOracle(verifier, v3Feed);
    }

    function test_storesTheVerifiedReport() public {
        uint256 t = vm.getBlockTimestamp() + 5;
        vm.warp(t);
        assertTrue(streams.update(_signedReport(MarketStatus.OVERNIGHT, 201e18, t)));

        IAfterbellOracle.MarketReport memory r = streams.latestReport();
        assertEq(r.mid, int192(201e18));
        assertEq(r.bid, int192(201e18 - 201e18 / 2000));
        assertEq(r.ask, int192(201e18 + 201e18 / 2000));
        assertEq(r.marketStatus, MarketStatus.OVERNIGHT);
        assertEq(r.observationsTimestamp, t);
        assertEq(r.expiresAt, t + 1 hours);
        assertEq(r.lastSeenTimestampNs, uint64(t) * 1e9);
    }

    function test_rejectsReportsNotSignedByTheDON() public {
        bytes memory forged = _signedReportFor(FEED, 0xBAD, MarketStatus.REGULAR, 1e18, vm.getBlockTimestamp());
        vm.expectRevert(MockVerifierProxy.BadSignature.selector);
        streams.update(forged);
    }

    function test_rejectsReportsOfAnotherFeed() public {
        bytes32 other = bytes32((uint256(0x000b) << 240) | 0xB0B);
        bytes memory report = _signedReportFor(other, DON_KEY, MarketStatus.REGULAR, 1e18, vm.getBlockTimestamp());
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracle.WrongFeed.selector, other));
        streams.update(report);
    }

    /// Nobody can roll the price back with an older (validly signed) report.
    function test_ignoresOlderReports() public {
        uint256 t = vm.getBlockTimestamp();
        bytes memory old = _signedReport(MarketStatus.REGULAR, 150e18, t - 60);
        assertFalse(streams.update(old));
        assertEq(streams.latestReport().mid, int192(int256(START_PRICE)));
    }

    function test_ignoresExpiredReports() public {
        uint256 t = vm.getBlockTimestamp();
        bytes memory report = _signedReport(MarketStatus.REGULAR, 210e18, t + 1);
        vm.warp(t + 1 + 1 hours + 1);
        assertFalse(streams.update(report));
    }

    function test_pushOracleIgnoresOfferedReports() public view {
        assertFalse(oracle.update(hex"1234"));
    }

    // ---------------------------------------------------------------------
    // Reports carried by swaps
    // ---------------------------------------------------------------------

    /// The core case. The stock jumps 3% elsewhere and nobody has pushed that onchain yet. An arbitrageur who trades
    /// without the report buys at the stale price; if the swap carries the report (or anyone else's swap in front of
    /// it did), the hook moves liquidity to the new price first and there is nothing to pick off.
    function test_swapWithReportRecentresBeforeTheTrade() public {
        uint256 newPrice = 206e18;
        vm.roll(vm.getBlockNumber() + 1);
        skip(60);
        bytes memory report = _signedReport(MarketStatus.REGULAR, newPrice, vm.getBlockTimestamp());

        uint256 snap = vm.snapshotState();
        uint256 staleProfit = _arbProfit("", newPrice);
        vm.revertToState(snap);
        uint256 freshProfit = _arbProfit(report, newPrice);

        assertGt(staleProfit, 300e6, "stale range: the arbitrageur makes > $300 on $20,000");
        assertEq(freshProfit, 0, "fresh range: buying at the new price loses the fee");
        assertEq(hook.anchorTick(), _oracleTick(newPrice), "range centred on the reported price");
    }

    /// With the stored report too old to trust, the pool refuses to trade; a swap that brings a fresh report goes
    /// through.
    function test_staleOracleTradesOnlyWithAFreshReport() public {
        vm.roll(vm.getBlockNumber() + 1);
        skip(hook.maxStaleness() + 1);

        vm.expectRevert(
            _wrapped(IHooks.beforeSwap.selector, abi.encodeWithSelector(AfterbellHook.TradingHalted.selector))
        );
        _swapWith(1_000e6, "");

        _swapWith(1_000e6, _signedReport(MarketStatus.REGULAR, START_PRICE, vm.getBlockTimestamp()));
    }

    /// Two swaps in one block carrying the same report: the second report is simply not newer, and the swap goes on.
    function test_reusedReportDoesNotBlockTheSwap() public {
        vm.roll(vm.getBlockNumber() + 1);
        skip(30);
        bytes memory report = _signedReport(MarketStatus.REGULAR, 201e18, vm.getBlockTimestamp());
        _swapWith(1_000e6, report);
        _swapWith(1_000e6, report);
    }

    /// A swap carrying a forged report reverts as a whole.
    function test_forgedReportRevertsTheSwap() public {
        bytes memory forged = _signedReportFor(FEED, 0xBAD, MarketStatus.REGULAR, 1e18, vm.getBlockTimestamp() + 1);
        vm.expectRevert();
        _swapWith(1_000e6, forged);
    }

    /// The report a swap brings can also switch the session: a CLOSED report moves the pool to weekend settings.
    function test_reportCanChangeTheSession() public {
        vm.roll(vm.getBlockNumber() + 1);
        skip(60);
        uint24 regularFee = hook.currentFee();
        _swapWith(1_000e6, _signedReport(MarketStatus.CLOSED, START_PRICE, vm.getBlockTimestamp()));
        assertGt(hook.currentFee(), regularFee);
        assertEq(uint8(hook.lastMarketSession()), uint8(3)); // Session.CLOSED
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// Buys $20,000 of stock with `hookData`, values it at `truePrice`, returns the gain in USD units (0 if a loss).
    function _arbProfit(bytes memory hookData, uint256 truePrice) internal returns (uint256) {
        uint256 usdIn = 20_000e6;
        uint256 stockOut = _swapWith(usdIn, hookData);
        uint256 worth = stockOut * truePrice / 1e18 / 1e12; // 18-dec stock * 18-dec price -> 6-dec USD
        return worth > usdIn ? worth - usdIn : 0;
    }

    /// Spends `usdIn` on stock in a swap carrying `hookData`. Returns stock received.
    function _swapWith(uint256 usdIn, bytes memory hookData) internal returns (uint256) {
        bool zeroForOne = !_stockIs0();
        BalanceDelta d = swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(usdIn),
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
            }),
            settings,
            hookData
        );
        return uint256(int256(_stockIs0() ? d.amount0() : d.amount1()));
    }
}

contract DataStreamsFlippedTest is DataStreamsTest {
    function _stockIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
