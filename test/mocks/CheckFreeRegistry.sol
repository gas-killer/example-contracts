// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {MockSchnorrStakeRegistry} from "./MockSchnorrStakeRegistry.sol";

/// @notice A registry whose signature check costs (almost) nothing: it reads no storage and accepts
///         every signature. Settlement benchmarks wire their targets to it so that a measured
///         `verifyAndUpdate` carries everything a real settlement pays except the check itself, which
///         `BenchmarkBase._settlementGas` then adds back from a traced settlement. The few hundred
///         gas this check still spends decoding its arguments keep the result on the high side.
contract CheckFreeRegistry is MockSchnorrStakeRegistry {
    function isValidSignature(bytes32, uint256, address, address[] calldata, uint256)
        external
        pure
        override
        returns (bool)
    {
        return true;
    }
}
