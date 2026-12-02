// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IAfterbellOracle} from "../interfaces/IAfterbellOracle.sol";

/// @notice The part of Chainlink's Data Streams VerifierProxy that Afterbell uses.
/// @dev `verify` checks the DON signatures on a full report payload and returns the signed report data.
/// Under subscription billing `parameterPayload` is empty and no fee is paid onchain.
interface IVerifierProxy {
    function verify(bytes calldata payload, bytes calldata parameterPayload)
        external
        payable
        returns (bytes memory verifierResponse);
}

/// @title DataStreamsOracle
/// @notice Pull-based Afterbell oracle for one Chainlink Data Streams v11 (RWA Advanced) feed.
///
/// Data Streams does not push prices onchain: whoever needs a price fetches a signed report offchain and brings it.
/// This contract verifies such reports through the VerifierProxy and keeps the newest one. The Afterbell hook
/// forwards each swap's `hookData` to {update}, so a trader can attach the latest report to the trade itself and the
/// hook re-centres on that price before the trade executes. Keepers can call {update} directly too.
///
/// Older reports are ignored rather than rejected, so nobody can roll the price back, and a swap that carries a
/// report someone else already used in the same block still goes through.
contract DataStreamsOracle is IAfterbellOracle {
    /// @notice Report body of the v11 (RWA Advanced) schema, field order as published by Chainlink.
    struct ReportV11 {
        bytes32 feedId;
        uint32 validFromTimestamp;
        uint32 observationsTimestamp;
        uint192 nativeFee;
        uint192 linkFee;
        uint32 expiresAt;
        int192 mid;
        uint64 lastSeenTimestampNs;
        int192 bid;
        int192 bidVolume;
        int192 ask;
        int192 askVolume;
        int192 lastTradedPrice;
        uint32 marketStatus;
    }

    error WrongSchema(bytes32 feedId);
    error WrongFeed(bytes32 feedId);

    event ReportAccepted(uint32 indexed observationsTimestamp, uint32 marketStatus, int192 mid, int192 bid, int192 ask);

    IVerifierProxy public immutable verifier;
    /// @notice The feed this oracle follows. Its first two bytes are the schema version (0x000b for v11).
    bytes32 public immutable feedId;

    MarketReport internal _report;

    constructor(IVerifierProxy verifier_, bytes32 feedId_) {
        if (uint16(bytes2(feedId_)) != 11) revert WrongSchema(feedId_);
        verifier = verifier_;
        feedId = feedId_;
    }

    function latestReport() external view returns (MarketReport memory) {
        return _report;
    }

    /// @inheritdoc IAfterbellOracle
    /// @dev Reverts if the signatures do not verify or the report belongs to another feed. Returns false, without
    /// storing anything, for a report that is not newer than the stored one or not valid at this block.
    function update(bytes calldata signedReport) external returns (bool) {
        ReportV11 memory r = abi.decode(verifier.verify(signedReport, ""), (ReportV11));
        if (r.feedId != feedId) revert WrongFeed(r.feedId);

        if (r.observationsTimestamp <= _report.observationsTimestamp) return false;
        if (block.timestamp < r.validFromTimestamp || block.timestamp > r.expiresAt) return false;

        _report = MarketReport({
            mid: r.mid,
            bid: r.bid,
            ask: r.ask,
            lastSeenTimestampNs: r.lastSeenTimestampNs,
            marketStatus: r.marketStatus,
            observationsTimestamp: r.observationsTimestamp,
            expiresAt: r.expiresAt
        });
        emit ReportAccepted(r.observationsTimestamp, r.marketStatus, r.mid, r.bid, r.ask);
        return true;
    }
}
