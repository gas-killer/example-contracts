// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {LifeTestKit} from "./examples/OnchainLife.t.sol";
import {OnchainLife} from "../src/examples/onchain-life/OnchainLife.sol";
import {OnchainLifeExposed} from "./exposed/OnchainLifeExposed.sol";

/// @notice Pins that the benchmarks' apply figures are production-shaped.
///
///         Under EIP-2200/2929 a slot whose value at transaction start was zero is a "dirty" slot, so an
///         SSTORE to it is charged 100 gas instead of the 5,000 a real, already-deployed contract pays to
///         overwrite a non-zero word. A target deployed in the same transaction as the apply would take
///         that discount and understate the apply cost — the one number Gas Killer's pitch rests on.
///
///         foundry.toml declares `isolate`, so every top-level call a test makes is its own transaction,
///         deploys included: a target deployed in the test is already committed when the apply runs.
///         This test applies one diff to a target deployed in the test and to one deployed in `setUp`,
///         and requires the two to cost the same. Both targets are first moved one generation in, so
///         the measured apply overwrites the generation word as a live board's does, rather than
///         writing it from zero.
contract ColdApplyMeasureTest is LifeTestKit {
    OnchainLife internal computed; // stepped, to source the diff
    OnchainLifeExposed internal target; // deployed+seeded in setUp => production-shaped storage

    /// @dev Steps `computed` one generation and returns the diff, which also moves the targets one
    ///      generation in; then steps it `gens` more and returns the diff the test measures.
    function setUpCold(uint32 gens) internal returns (bytes memory warmup, bytes memory diff) {
        uint256[16] memory seed = _randomSeed(42);
        computed = new OnchainLife(avs, address(registry), seed);
        computed.step(1);
        warmup = _buildLifeDiff(computed);
        computed.step(gens);
        diff = _buildLifeDiff(computed);
    }

    /// @dev A target deployed from the test body. Under `isolate` the deploy is its own transaction,
    ///      so its storage is committed before the apply runs; the test pins that this matches a
    ///      target deployed in `setUp`. Calling this from `setUp` instead would test nothing.
    function _coldTarget() internal returns (OnchainLifeExposed t) {
        uint256[16] memory seed = _randomSeed(42);
        t = new OnchainLifeExposed(avs, address(registry), seed);
    }

    /// @notice Same diff, applied to a target deployed in the test vs one deployed in `setUp`.
    function test_applyGas_inTxVsProductionShaped() public {
        (bytes memory warmup, bytes memory diff) = setUpCold(1);

        // (A) target created in the test body, as several .bench measurements create theirs.
        OnchainLifeExposed inTestTarget = _coldTarget();
        inTestTarget.applyDiff(warmup);
        target.applyDiff(warmup);
        inTestTarget.applyDiff(diff);
        uint256 inTest = vm.lastCallGas().gasTotalUsed;

        // (B) target created in setUp (prior tx) — production-shaped.
        target.applyDiff(diff);
        uint256 cold = vm.lastCallGas().gasTotalUsed;

        emit log_named_uint("apply, target deployed in the test", inTest);
        emit log_named_uint("apply, target deployed in setUp (production)", cold);
        emit log_named_uint("production + QUORUM_VERIFY (lower bound)", cold + QUORUM_VERIFY_FIXED_GAS);

        // Under `isolate` (foundry.toml) the deploy is its own transaction too, so its storage is
        // committed before the apply and the discount is gone. If this fails, isolation is off and
        // every `.bench` apply figure is understated.
        assertEq(inTest, cold, "a target deployed in the test must apply at production cost");
    }

    /// @dev Foundry runs `setUp` in its own transaction before each test, so `target`'s board words are
    ///      already committed and non-zero when the measured call runs — the production shape.
    function setUp() public override {
        super.setUp();
        uint256[16] memory seed = _randomSeed(42);
        target = new OnchainLifeExposed(avs, address(registry), seed);
    }
}
