// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";

import {Session, SESSION_COUNT} from "./libraries/SessionLib.sol";

/// @title AfterbellConfig
/// @notice Roles and risk parameters for an Afterbell pool.
/// @dev Three roles, separated on purpose:
///  - venue: the regulated operator. Sets per-session bounds, timings and the LP allowlist, appoints the other roles,
///    and can halt. Bounds are applied at read time, so tightening them takes effect immediately.
///  - curator: runs the strategy. Picks per-session fee and range width, but only inside the venue's bounds.
///  - halt relay: mirrors trading halts of the underlying stock (no oracle publishes halts), can halt and resume.
abstract contract AfterbellConfig {
    /// @notice Strategy chosen by the curator for one session.
    /// @param enabled Whether the pool quotes during this session (ignored for REOPEN, which follows the market).
    /// @param fee LP fee in pips (1_000_000 = 100%). For REOPEN, the surge fee at the start of the window.
    /// @param halfWidth Half the width of the main range, in ticks, around the oracle price.
    /// @param driftTicks How far the oracle may move from the range centre before the range is moved.
    struct SessionParams {
        bool enabled;
        uint24 fee;
        int24 halfWidth;
        int24 driftTicks;
    }

    /// @notice Limits set by the venue for one session.
    struct SessionBounds {
        bool allowed;
        uint24 minFee;
        uint24 maxFee;
        int24 minHalfWidth;
        int24 maxHalfWidth;
    }

    error NotVenue();
    error NotCurator();
    error NotHaltAuthority();
    error InvalidBounds();
    error OutsideBounds();
    error InvalidSession();
    error InvalidTiming();
    error NotAllowedLP(address account);
    error HaltedByVenue();

    event CuratorSet(address curator);
    event HaltRelaySet(address relay);
    event BoundsSet(Session indexed session, SessionBounds bounds);
    event ParamsSet(Session indexed session, SessionParams params);
    event TimingSet(uint32 reopenWindow, uint32 maxStaleness, int24 maxDeviationTicks, uint32 reopenAfterSilence);
    event LPAllowed(address indexed account, bool allowed);
    event PerformanceFeeCapSet(uint24 cap);
    event PerformanceFeeSet(uint24 fee);
    event Halted(address indexed by);
    event Resumed(address indexed by);

    address public immutable venue;
    address public curator;
    address public haltRelay;

    /// @notice True while the underlying stock is halted. Swaps and deposits revert, withdrawals stay open.
    bool public halted;
    /// @notice True when the venue itself halted: only the venue can then resume.
    bool public haltedByVenue;

    /// @notice Length of the reopen window after CLOSED or HALTED (seconds).
    uint32 public reopenWindow = 30 minutes;
    /// @notice Max age of an oracle report before the pool treats the market as halted (seconds).
    uint32 public maxStaleness = 10 minutes;
    /// @notice Max distance (ticks) between pool price and oracle price for deposits and withdrawals.
    int24 public maxDeviationTicks = 100;
    /// @notice If the hook has not observed the market for this long, the next observation in an open session starts
    /// a reopen window (seconds).
    uint32 public reopenAfterSilence = 1 hours;

    /// @notice Hard cap on the curator's performance fee: 20% of the swap fees the vault earns.
    uint24 public constant MAX_PERFORMANCE_FEE = 200_000;
    /// @notice Cap the venue allows for the performance fee (pips of swap fees, 1_000_000 = 100%).
    uint24 public performanceFeeCap;
    /// @notice Share of swap fees the curator takes, set by the curator up to the venue's cap.
    uint24 public performanceFee;

    mapping(address => bool) public isAllowedLP;

    SessionParams[SESSION_COUNT] internal _params;
    SessionBounds[SESSION_COUNT] internal _bounds;

    constructor(address venue_) {
        venue = venue_;
        curator = venue_;
        haltRelay = venue_;
    }

    modifier onlyVenue() {
        if (msg.sender != venue) revert NotVenue();
        _;
    }

    // ---------------------------------------------------------------------
    // Venue
    // ---------------------------------------------------------------------

    /// @notice Fees the outgoing curator earned are collected and paid to it first: a new curator never receives
    /// fees from before its time.
    function setCurator(address curator_) external onlyVenue {
        _settleCuratorFees();
        curator = curator_;
        emit CuratorSet(curator_);
    }

    function setHaltRelay(address relay) external onlyVenue {
        haltRelay = relay;
        emit HaltRelaySet(relay);
    }

    function setBounds(Session session, SessionBounds calldata b) external onlyVenue {
        if (session == Session.HALTED) revert InvalidSession();
        if (b.minFee > b.maxFee || b.maxFee > LPFeeLibrary.MAX_LP_FEE) revert InvalidBounds();
        if (b.minHalfWidth <= 0 || b.minHalfWidth > b.maxHalfWidth) revert InvalidBounds();
        _bounds[uint8(session)] = b;
        emit BoundsSet(session, b);
    }

    function setTiming(uint32 reopenWindow_, uint32 maxStaleness_, int24 maxDeviationTicks_, uint32 reopenAfterSilence_)
        external
        onlyVenue
    {
        if (reopenWindow_ == 0 || maxStaleness_ == 0 || maxDeviationTicks_ <= 0 || reopenAfterSilence_ == 0) {
            revert InvalidTiming();
        }
        reopenWindow = reopenWindow_;
        maxStaleness = maxStaleness_;
        maxDeviationTicks = maxDeviationTicks_;
        reopenAfterSilence = reopenAfterSilence_;
        emit TimingSet(reopenWindow_, maxStaleness_, maxDeviationTicks_, reopenAfterSilence_);
    }

    /// @notice Lowering the cap takes effect immediately, also on a fee the curator already set.
    function setPerformanceFeeCap(uint24 cap) external onlyVenue {
        if (cap > MAX_PERFORMANCE_FEE) revert InvalidBounds();
        _collectFees();
        performanceFeeCap = cap;
        emit PerformanceFeeCapSet(cap);
    }

    function setAllowedLP(address account, bool allowed) external onlyVenue {
        isAllowedLP[account] = allowed;
        emit LPAllowed(account, allowed);
    }

    // ---------------------------------------------------------------------
    // Curator
    // ---------------------------------------------------------------------

    /// @notice Sets the strategy for one session. Must sit inside the venue's bounds at the time it is set; if the
    /// venue later tightens the bounds, the stored values are clamped when read (see {effectiveParams}).
    function setSessionParams(Session session, SessionParams calldata p) external {
        if (msg.sender != curator) revert NotCurator();
        if (session == Session.HALTED) revert InvalidSession();
        SessionBounds memory b = _bounds[uint8(session)];
        if (p.enabled && !b.allowed) revert OutsideBounds();
        if (p.fee < b.minFee || p.fee > b.maxFee) revert OutsideBounds();
        if (p.halfWidth < b.minHalfWidth || p.halfWidth > b.maxHalfWidth) revert OutsideBounds();
        // Re-centre at the latest when the oracle reaches the edge of the range.
        if (p.driftTicks <= 0 || p.driftTicks > p.halfWidth) revert OutsideBounds();
        _params[uint8(session)] = p;
        emit ParamsSet(session, p);
    }

    /// @notice The curator's cut of the swap fees earned from now on. Fees are only ever taken from swap fees the
    /// vault collects, never from principal. Fees earned so far are collected at the old rate first, so a change
    /// never reaches back.
    function setPerformanceFee(uint24 fee) external {
        if (msg.sender != curator) revert NotCurator();
        if (fee > performanceFeeCap) revert OutsideBounds();
        _collectFees();
        performanceFee = fee;
        emit PerformanceFeeSet(fee);
    }

    // ---------------------------------------------------------------------
    // Halts
    // ---------------------------------------------------------------------

    function halt() external {
        if (msg.sender != haltRelay && msg.sender != venue) revert NotHaltAuthority();
        halted = true;
        if (msg.sender == venue) haltedByVenue = true;
        _onHaltChange(true);
        emit Halted(msg.sender);
    }

    function resume() external {
        if (msg.sender != haltRelay && msg.sender != venue) revert NotHaltAuthority();
        if (haltedByVenue && msg.sender != venue) revert HaltedByVenue();
        halted = false;
        haltedByVenue = false;
        _onHaltChange(false);
        emit Resumed(msg.sender);
    }

    /// @dev Lets the hook record the halt as a market transition.
    function _onHaltChange(bool isHalted) internal virtual;

    /// @dev Collects every fee the vault's positions have earned, taking the curator's cut at the current rate.
    function _collectFees() internal virtual;

    /// @dev Collects, then pays everything owed to the current curator.
    function _settleCuratorFees() internal virtual;

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice The curator's stored choice for `session`, before clamping to the venue's bounds.
    function sessionParams(Session session) external view returns (SessionParams memory) {
        return _params[uint8(session)];
    }

    function sessionBounds(Session session) external view returns (SessionBounds memory) {
        return _bounds[uint8(session)];
    }

    /// @notice The performance fee in force: the curator's choice, capped by the venue's current cap.
    function effectivePerformanceFee() public view returns (uint24) {
        uint24 cap = performanceFeeCap;
        return performanceFee < cap ? performanceFee : cap;
    }

    /// @notice The curator's parameters for `session`, clamped to the venue's current bounds.
    /// A session is enabled only if both the curator enabled it and the venue allows it.
    function effectiveParams(Session session) public view returns (SessionParams memory p) {
        p = _params[uint8(session)];
        SessionBounds memory b = _bounds[uint8(session)];
        p.enabled = p.enabled && b.allowed;
        if (p.fee < b.minFee) p.fee = b.minFee;
        if (p.fee > b.maxFee) p.fee = b.maxFee;
        if (p.halfWidth < b.minHalfWidth) p.halfWidth = b.minHalfWidth;
        if (p.halfWidth > b.maxHalfWidth) p.halfWidth = b.maxHalfWidth;
        if (p.driftTicks <= 0 || p.driftTicks > p.halfWidth) p.driftTicks = p.halfWidth;
    }
}
