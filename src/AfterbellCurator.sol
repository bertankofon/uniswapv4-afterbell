// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import {AfterbellHook} from "./AfterbellHook.sol";
import {AfterbellConfig} from "./AfterbellConfig.sol";
import {Session, SESSION_COUNT} from "./libraries/SessionLib.sol";

/// @title AfterbellCurator
/// @notice A timelocked curator for an Afterbell pool. The venue appoints this contract as the hook's curator; the
/// strategist then runs the pool through it.
///
/// Changes that only make the pool safer for LPs apply at once: a higher fee, a wider range, a tighter drift
/// threshold, switching a session off, a lower performance fee. Anything else waits `timelock` seconds, during which
/// LPs can see it coming and leave, and the guardian can revoke it. The guardian can also switch a session off at any
/// time. This follows the curator/sentinel split of Morpho Vault V2.
contract AfterbellCurator {
    using SafeERC20 for IERC20;

    struct PendingParams {
        AfterbellConfig.SessionParams params;
        uint64 validAt; // 0 when nothing is pending
    }

    struct PendingValue {
        uint64 value;
        uint64 validAt;
    }

    error NotOwner();
    error NotGuardian();
    error NothingPending();
    error TimelockNotElapsed(uint64 validAt);
    error InvalidTimelock();

    event ParamsSubmitted(Session indexed session, AfterbellConfig.SessionParams params, uint64 validAt);
    event ParamsApplied(Session indexed session, AfterbellConfig.SessionParams params);
    event ParamsRevoked(Session indexed session, address by);
    event PerformanceFeeSubmitted(uint24 fee, uint64 validAt);
    event PerformanceFeeApplied(uint24 fee);
    event PerformanceFeeRevoked(address by);
    event TimelockSubmitted(uint64 timelock, uint64 validAt);
    event TimelockApplied(uint64 timelock);
    event TimelockRevoked(address by);
    event SessionDisabled(Session indexed session, address by);
    event GuardianSet(address guardian);
    event FeesForwarded(address indexed to, uint256 amount0, uint256 amount1);

    /// @notice Longest timelock allowed, so a strategist cannot lock the pool's settings for good.
    uint64 public constant MAX_TIMELOCK = 30 days;

    AfterbellHook public immutable hook;
    /// @notice The strategist: proposes changes and receives the performance fees.
    address public immutable owner;
    /// @notice Can revoke pending changes and switch sessions off.
    address public guardian;
    /// @notice Delay before a risk-increasing change can be applied (seconds).
    uint64 public timelock;

    mapping(Session => PendingParams) internal _pendingParams;
    PendingValue public pendingPerformanceFee;
    PendingValue public pendingTimelock;

    constructor(AfterbellHook hook_, address owner_, address guardian_, uint64 timelock_) {
        if (timelock_ > MAX_TIMELOCK) revert InvalidTimelock();
        hook = hook_;
        owner = owner_;
        guardian = guardian_;
        timelock = timelock_;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyOwnerOrGuardian() {
        if (msg.sender != owner && msg.sender != guardian) revert NotGuardian();
        _;
    }

    // ---------------------------------------------------------------------
    // Session parameters
    // ---------------------------------------------------------------------

    /// @notice Proposes new parameters for `session`. Applied at once if they only reduce risk, queued otherwise.
    /// A new proposal replaces a pending one.
    function submitSessionParams(Session session, AfterbellConfig.SessionParams calldata p) external onlyOwner {
        if (reducesRisk(session, p)) {
            delete _pendingParams[session];
            _applyParams(session, p);
            return;
        }
        uint64 validAt = uint64(block.timestamp) + timelock;
        _pendingParams[session] = PendingParams(p, validAt);
        emit ParamsSubmitted(session, p, validAt);
    }

    /// @notice Applies a queued change once its timelock has passed. Anyone can call.
    function acceptSessionParams(Session session) external {
        PendingParams memory pending = _pendingParams[session];
        _checkElapsed(pending.validAt);
        delete _pendingParams[session];
        _applyParams(session, pending.params);
    }

    function revokeSessionParams(Session session) external onlyOwnerOrGuardian {
        if (_pendingParams[session].validAt == 0) revert NothingPending();
        delete _pendingParams[session];
        emit ParamsRevoked(session, msg.sender);
    }

    /// @notice Emergency brake: stops the pool quoting in `session` right away, keeping the other parameters.
    function disableSession(Session session) external onlyOwnerOrGuardian {
        AfterbellConfig.SessionParams memory p = hook.effectiveParams(session);
        p.enabled = false;
        delete _pendingParams[session];
        _applyParams(session, p);
        emit SessionDisabled(session, msg.sender);
    }

    /// @notice True if moving `session` to `p` cannot make the pool riskier for LPs: not switching a session on, no
    /// lower fee, no narrower range, no looser drift threshold.
    /// @dev Checked against both what applies now (clamped to the venue's bounds) and the stored choice that applies
    /// again once the venue relaxes its bounds. Otherwise, while the venue clamps, the owner could replace the stored
    /// values with riskier ones that look equal to the clamped ones, and they would take effect without a timelock as
    /// soon as the venue lifted the clamp.
    function reducesRisk(Session session, AfterbellConfig.SessionParams calldata p) public view returns (bool) {
        return _noRiskier(p, hook.effectiveParams(session)) && _noRiskier(p, hook.sessionParams(session));
    }

    function _noRiskier(AfterbellConfig.SessionParams calldata p, AfterbellConfig.SessionParams memory c)
        internal
        pure
        returns (bool)
    {
        return (!p.enabled || c.enabled) && p.fee >= c.fee && p.halfWidth >= c.halfWidth && p.driftTicks <= c.driftTicks;
    }

    function pendingParams(Session session) external view returns (PendingParams memory) {
        return _pendingParams[session];
    }

    // ---------------------------------------------------------------------
    // Performance fee
    // ---------------------------------------------------------------------

    /// @notice A lower fee applies at once; a higher one waits for the timelock.
    function submitPerformanceFee(uint24 fee) external onlyOwner {
        if (fee <= hook.performanceFee()) {
            delete pendingPerformanceFee;
            _applyPerformanceFee(fee);
            return;
        }
        uint64 validAt = uint64(block.timestamp) + timelock;
        pendingPerformanceFee = PendingValue(fee, validAt);
        emit PerformanceFeeSubmitted(fee, validAt);
    }

    function acceptPerformanceFee() external {
        PendingValue memory pending = pendingPerformanceFee;
        _checkElapsed(pending.validAt);
        delete pendingPerformanceFee;
        _applyPerformanceFee(uint24(pending.value));
    }

    function revokePerformanceFee() external onlyOwnerOrGuardian {
        if (pendingPerformanceFee.validAt == 0) revert NothingPending();
        delete pendingPerformanceFee;
        emit PerformanceFeeRevoked(msg.sender);
    }

    /// @notice Collects the accrued performance fees from the hook and forwards everything this contract holds in
    /// the pool's tokens to the owner (also fees the hook paid out when the venue replaced this curator). Anyone can
    /// call.
    function claimFees() external returns (uint256 amount0, uint256 amount1) {
        if (hook.curator() == address(this)) hook.claimCuratorFees();
        (Currency c0, Currency c1,,,) = hook.poolKey();
        amount0 = IERC20(Currency.unwrap(c0)).balanceOf(address(this));
        amount1 = IERC20(Currency.unwrap(c1)).balanceOf(address(this));
        if (amount0 > 0) IERC20(Currency.unwrap(c0)).safeTransfer(owner, amount0);
        if (amount1 > 0) IERC20(Currency.unwrap(c1)).safeTransfer(owner, amount1);
        emit FeesForwarded(owner, amount0, amount1);
    }

    // ---------------------------------------------------------------------
    // Timelock and guardian
    // ---------------------------------------------------------------------

    /// @notice A longer timelock applies at once; a shorter one has to wait out the current timelock.
    function submitTimelock(uint64 newTimelock) external onlyOwner {
        if (newTimelock > MAX_TIMELOCK) revert InvalidTimelock();
        if (newTimelock >= timelock) {
            delete pendingTimelock;
            timelock = newTimelock;
            emit TimelockApplied(newTimelock);
            return;
        }
        uint64 validAt = uint64(block.timestamp) + timelock;
        pendingTimelock = PendingValue(newTimelock, validAt);
        emit TimelockSubmitted(newTimelock, validAt);
    }

    function acceptTimelock() external {
        PendingValue memory pending = pendingTimelock;
        _checkElapsed(pending.validAt);
        delete pendingTimelock;
        timelock = pending.value;
        emit TimelockApplied(pending.value);
    }

    function revokeTimelock() external onlyOwnerOrGuardian {
        if (pendingTimelock.validAt == 0) revert NothingPending();
        delete pendingTimelock;
        emit TimelockRevoked(msg.sender);
    }

    /// @notice The guardian protects LPs from the owner, so only the guardian can hand the role on (or renounce it
    /// with address zero). The owner cannot remove it.
    function setGuardian(address guardian_) external {
        if (msg.sender != guardian) revert NotGuardian();
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _applyParams(Session session, AfterbellConfig.SessionParams memory p) internal {
        hook.setSessionParams(session, p);
        emit ParamsApplied(session, p);
    }

    function _applyPerformanceFee(uint24 fee) internal {
        hook.setPerformanceFee(fee);
        emit PerformanceFeeApplied(fee);
    }

    function _checkElapsed(uint64 validAt) internal view {
        if (validAt == 0) revert NothingPending();
        if (block.timestamp < validAt) revert TimelockNotElapsed(validAt);
    }
}
