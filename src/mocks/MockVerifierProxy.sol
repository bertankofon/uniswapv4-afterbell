// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import {IVerifierProxy} from "../oracles/DataStreamsOracle.sol";

/// @title MockVerifierProxy
/// @notice Stand-in for Chainlink's Data Streams VerifierProxy, for tests and testnet demos (Data Streams has no free
/// tier). It accepts the same payload layout as the real verifier and checks one signature from a known key instead
/// of a DON quorum:
///
///   payload = abi.encode(bytes32[3] reportContext, bytes reportData, bytes32[] rs, bytes32[] ss, bytes32 rawVs)
///   signed digest = keccak256(abi.encodePacked(keccak256(reportData), reportContext))
///   v of signature i = uint8(rawVs[i]) + 27
///
/// On success it returns `reportData`, like the real verifier.
contract MockVerifierProxy is IVerifierProxy {
    error BadSignature();

    /// @notice The key standing in for the DON.
    address public immutable signer;

    constructor(address signer_) {
        signer = signer_;
    }

    function verify(bytes calldata payload, bytes calldata) external payable returns (bytes memory) {
        (bytes32[3] memory context, bytes memory reportData, bytes32[] memory rs, bytes32[] memory ss, bytes32 rawVs) =
            abi.decode(payload, (bytes32[3], bytes, bytes32[], bytes32[], bytes32));
        if (rs.length == 0 || rs.length != ss.length) revert BadSignature();

        bytes32 digest = keccak256(abi.encodePacked(keccak256(reportData), context));
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, uint8(rawVs[0]) + 27, rs[0], ss[0]);
        if (err != ECDSA.RecoverError.NoError || recovered != signer) revert BadSignature();
        return reportData;
    }
}
