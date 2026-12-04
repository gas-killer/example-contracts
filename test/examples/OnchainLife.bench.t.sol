// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {LifeTestKit} from "./OnchainLife.t.sol";
import {OnchainLife} from "../../src/examples/onchain-life/OnchainLife.sol";
import {OnchainLifeExposed} from "../exposed/OnchainLifeExposed.sol";
import {CheckFreeRegistry} from "../mocks/CheckFreeRegistry.sol";

/// @notice Honest gas benchmarks for OnchainLife. The headline: the naive on-chain `step` grows with
///         the number of generations and crosses a 30M mainnet block within ~2 generations, while the
///         Gas Killer apply-diff cost is bounded by a small constant (always <=16 board words + the
///         generation word + one LOG2) regardless of how many generations were computed off-chain.
///
///         Each call is measured as its own transaction (see BenchmarkBase). Apply-diff numbers
///         exclude the rest of a settlement, which is constant in N, so the shape is unchanged.
///         "apply + verify" adds only the signature check (`QUORUM_VERIFY_FIXED_GAS`) and is a lower
///         bound; `test_settlementGas_productionShaped` measures a whole settlement.
contract OnchainLifeBench is LifeTestKit {
    uint256 internal constant APPLY_DIFF_CEILING = 600_000; // generous bound on 16 STOREs + gen + log

    function _gasOfStep(OnchainLife c, uint32 gens) internal returns (uint256 used) {
        c.step(gens);
        used = vm.lastCallGas().gasTotalUsed;
    }

    function _gasOfApply(OnchainLifeExposed c, bytes memory diff) internal returns (uint256 used) {
        c.applyDiff(diff);
        used = vm.lastCallGas().gasTotalUsed;
    }

    /// @dev A naive board and an apply target, both already one generation in, as a live board is.
    ///      A board that has never stepped writes its generation word (and the SDK's transition
    ///      counter) from zero on its first step or apply; every later one overwrites them. Measuring
    ///      from here prices both sides in steady state.
    function _liveBoards(uint256[16] memory seed) internal returns (OnchainLife a, OnchainLifeExposed e) {
        a = new OnchainLife(avs, address(registry), seed);
        a.step(1);
        e = new OnchainLifeExposed(avs, address(registry), seed);
        e.applyDiff(_buildLifeDiff(a));
    }

    /// @notice Naive cost scales with generations; apply-diff stays bounded and far cheaper.
    function test_costCollapse_applyDiffBoundedVsNaiveGrowing() public {
        uint256[16] memory seed = _randomSeed(42);

        (OnchainLife a1, OnchainLifeExposed e1) = _liveBoards(seed);
        uint256 naive1 = _gasOfStep(a1, 1);

        (OnchainLife a8, OnchainLifeExposed e8) = _liveBoards(seed);
        uint256 naive8 = _gasOfStep(a8, 8);

        bytes memory diff1 = _buildLifeDiff(a1);
        bytes memory diff8 = _buildLifeDiff(a8);

        uint256 apply1 = _gasOfApply(e1, diff1);
        uint256 apply8 = _gasOfApply(e8, diff8);

        emit log_named_uint("naive step(1) gas         ", naive1);
        emit log_named_uint("naive step(8) gas         ", naive8);
        emit log_named_uint("apply diff(1 gen) gas     ", apply1);
        emit log_named_uint("apply diff(8 gens) gas    ", apply8);
        emit log_named_uint("apply(8) + QUORUM_VERIFY (lower bound)", apply8 + QUORUM_VERIFY_FIXED_GAS);

        // Naive grows ~linearly with generations.
        assertGt(naive8, naive1 * 6, "naive cost should scale with generations");
        // Apply-diff is bounded by a small constant no matter how many generations were computed.
        assertLt(apply1, APPLY_DIFF_CEILING, "apply-diff(1) should be small");
        assertLt(apply8, APPLY_DIFF_CEILING, "apply-diff(8) should be small");
        // Even one naive generation dwarfs applying the diff.
        assertLt(apply1, naive1 / 10, "apply-diff should be >=10x cheaper than a single naive generation");
        assertLt(apply8, naive8 / 100, "apply-diff of an 8-gen result is >=100x cheaper than computing it");
    }

    /// @notice The headline curve: sweep generations and show naive cost climbing linearly (blowing past
    ///         a 30M block after one generation) while the apply cost stays pinned at a constant — the
    ///         diff is always <=16 board words + the generation word + one LOG2, no matter how much
    ///         compute produced it. This is the single clearest demonstration of the cost collapse, and
    ///         the numbers it prints are the ones quoted in docs/GAS-REPORT.md.
    function test_sweep_naiveGrowsApplyStaysFlat() public {
        uint32[5] memory gens = [uint32(1), 2, 4, 8, 16];
        uint256[16] memory seed = _randomSeed(42);
        uint256 firstApply;

        for (uint256 i = 0; i < gens.length; i++) {
            (OnchainLife a, OnchainLifeExposed e) = _liveBoards(seed);
            uint256 naive = _gasOfStep(a, gens[i]);
            uint256 applied = _gasOfApply(e, _buildLifeDiff(a));
            uint256 prod = applied + QUORUM_VERIFY_FIXED_GAS;

            emit log_named_uint("generations              ", gens[i]);
            emit log_named_uint("  naive gas              ", naive);
            emit log_named_uint("  apply-diff gas         ", applied);
            emit log_named_uint("  apply + verify (lower bound)", prod);
            emit log_named_uint("  factor (naive / lower bound)", naive / prod);

            if (i == 0) firstApply = applied;
            // The whole point: apply cost does not grow with the compute that produced the diff.
            assertApproxEqAbs(applied, firstApply, 5_000, "apply-diff must stay flat across generations");
            assertLt(prod, naive, "Gas Killer must be cheaper than computing it on-chain");
        }
    }

    /// @notice Two generations of 64x64 Life already exceed a 30M mainnet block — proof this contract
    ///         is unshippable as written, yet trivial to drive via Gas Killer.
    function test_naive_exceedsMainnetBlockGas() public {
        uint256[16] memory seed = _randomSeed(42);
        (OnchainLife a,) = _liveBoards(seed);
        uint256 naive = _gasOfStep(a, 2);
        emit log_named_uint("naive step(2) gas", naive);
        emit log_named_uint("mainnet block gas", MAINNET_BLOCK_GAS);
        assertGt(naive, MAINNET_BLOCK_GAS, "two generations already exceed a 30M mainnet block");
    }

    /// @notice A steady-state settlement of one generation, priced as production pays it (see
    ///         `_settlementGas`). These are the settlement figures docs/GAS-REPORT.md quotes.
    function test_settlementGas_productionShaped() public {
        uint256[16] memory seed = _randomSeed(42);
        OnchainLife source = new OnchainLife(avs, address(registry), seed);
        OnchainLifeExposed target = new OnchainLifeExposed(avs, address(new CheckFreeRegistry()), seed);
        // A first settlement leaves the SDK's transition counter non-zero, as on a live board.
        source.step(1);
        _verify(target, _buildLifeDiff(source), OnchainLife.step.selector);

        source.step(1);
        uint256 settled = _settlementGas(target, _buildLifeDiff(source), OnchainLife.step.selector);
        emit log_named_uint("settlement, one generation (production)", settled);
        assertLt(settled, MAINNET_BLOCK_GAS, "settlement must fit in a block");
    }
}
