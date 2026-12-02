// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IAfterbellOracle} from "../interfaces/IAfterbellOracle.sol";

/// @title MockMarketOracle
/// @notice Stand-in for a Chainlink Data Streams v11 feed, for tests and demos. Chainlink Data Streams has no free
/// tier, so the project runs against this. It publishes reports with the same fields and lets tests reproduce the
/// documented edge cases: `mid == 0` overnight, non-monotonic `lastSeenTimestampNs`, status 0, expired reports.
contract MockMarketOracle is IAfterbellOracle {
    error NotOwner();

    address public immutable owner;
    /// @notice How long a pushed report stays valid (seconds).
    uint32 public validFor = 1 hours;

    MarketReport internal _report;

    constructor() {
        owner = msg.sender;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function latestReport() external view returns (MarketReport memory) {
        return _report;
    }

    /// @notice Push-based: offered reports are ignored.
    function update(bytes calldata) external pure returns (bool) {
        return false;
    }

    /// @notice Publish an arbitrary report, for edge-case tests.
    function setReport(MarketReport calldata r) external onlyOwner {
        _report = r;
    }

    function setValidFor(uint32 seconds_) external onlyOwner {
        validFor = seconds_;
    }

    /// @notice Publish a fresh report observed now.
    /// @param status v11 `marketStatus`.
    /// @param mid 18-decimal mid price.
    /// @param spreadBps Full bid/ask spread in basis points around `mid`.
    function push(uint32 status, uint256 mid, uint256 spreadBps) external onlyOwner {
        int192 half = int192(int256(mid * spreadBps / 20_000));
        int192 m = int192(int256(mid));
        _report = MarketReport({
            mid: m,
            bid: m - half,
            ask: m + half,
            lastSeenTimestampNs: uint64(block.timestamp) * 1e9,
            marketStatus: status,
            observationsTimestamp: uint32(block.timestamp),
            expiresAt: uint32(block.timestamp) + validFor
        });
    }
}
