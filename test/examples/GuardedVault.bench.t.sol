// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {VaultTestKit} from "./GuardedVault.t.sol";
import {GuardedVault} from "../../src/examples/guarded-vault/GuardedVault.sol";
import {GuardedVaultExposed} from "../exposed/GuardedVaultExposed.sol";
import {CheckFreeRegistry} from "../mocks/CheckFreeRegistry.sol";
import {OffchainPayloadBuilder} from "../helpers/OffchainPayloadBuilder.sol";
import {StateUpdateType} from "gas-killer-sdk/StateChangeHandlerLib.sol";

/// @notice Honest gas benchmarks for GuardedVault. The expensive thing is the GLOBAL INVARIANT
///         CHECK (O(N) over all depositors), which a naive guarded vault would re-run on every
///         transaction. The benchmark proves it crosses a 30M mainnet block at a few thousand
///         depositors — so you simply cannot re-validate global safety on-chain at scale. With Gas
///         Killer the operator runs it off-chain and only the tiny O(K) share diff lands, collapsing
///         a 2-account settle from tens of millions of gas to a few thousand.
///
/// @dev Vaults are seeded with `vm.store` in `setUp()` (a separate, committed transaction) so the
///      measured invariant/settle calls hit cold slots — realistic costs. The measured ~4.6k gas per
///      depositor in checkInvariant confirms cold SLOADs (two per depositor), not warm reads.
contract GuardedVaultBench is VaultTestKit {
    uint256[3] internal SIZES = [uint256(1000), 2000, 3000];
    GuardedVaultExposed[3] internal sweepVaults;

    uint256 internal constant BIG_N = 8000;
    GuardedVaultExposed internal bigVault;

    function setUp() public override {
        super.setUp();
        for (uint256 i = 0; i < SIZES.length; i++) {
            sweepVaults[i] = _newVault();
            _seedViaStore(sweepVaults[i], SIZES[i], 1000);
        }
        bigVault = _newVault();
        _seedViaStore(bigVault, BIG_N, 1000);
    }

    /// @dev Fast seeding via direct storage writes (cheatcode), committed before the test body.
    function _seedViaStore(GuardedVaultExposed v, uint256 n, uint256 perUser) internal {
        for (uint256 i = 0; i < n; i++) {
            address d = _depositor(i);
            vm.store(address(v), OffchainPayloadBuilder.dynamicArraySlot(3, i), OffchainPayloadBuilder.addressTopic(d));
            vm.store(address(v), OffchainPayloadBuilder.mappingSlot(d, SHARES_SLOT), bytes32(perUser));
            vm.store(address(v), OffchainPayloadBuilder.mappingSlot(d, 4), bytes32(uint256(1))); // isDepositor
        }
        vm.store(address(v), bytes32(uint256(3)), bytes32(n)); // depositors.length
        vm.store(address(v), bytes32(TOTAL_SHARES_SLOT), bytes32(n * perUser));
        vm.store(address(v), bytes32(TOTAL_ASSETS_SLOT), bytes32(n * perUser));
    }

    function _gasOfCheck(GuardedVaultExposed v) internal returns (uint256 used) {
        v.checkInvariant();
        used = vm.lastCallGas().gasTotalUsed;
    }

    /// @notice The O(N) invariant grows linearly with depositors and crosses a 30M mainnet block.
    function test_checkInvariant_isLinearAndCrossesBlock() public {
        uint256 last;
        for (uint256 i = 0; i < SIZES.length; i++) {
            uint256 g = _gasOfCheck(sweepVaults[i]);
            emit log_named_uint(string.concat("checkInvariant ", _label(SIZES[i]), " gas"), g);
            if (i > 0) assertGt(g, last, "invariant cost should grow with depositors");
            last = g;
        }
        uint256 big = _gasOfCheck(bigVault);
        emit log_named_uint(string.concat("checkInvariant ", _label(BIG_N), " gas"), big);
        emit log_named_uint("mainnet block gas", MAINNET_BLOCK_GAS);
        assertGt(big, MAINNET_BLOCK_GAS, "re-validating the invariant over 8000 depositors exceeds a 30M block");
    }

    /// @notice Sweep depositor count: the naive guarded settle climbs with N (it re-validates the O(N)
    ///         invariant on-chain) while the apply cost stays bounded — the diff is always the two
    ///         changed share slots + one log.
    ///
    /// @dev Each vault here is seeded inside the test body, but under `isolate` the seeding and the
    ///      settle are separate transactions, so the settle reads every slot cold, as the setUp-seeded
    ///      vaults' calls do. "apply + verify" adds `QUORUM_VERIFY_FIXED_GAS` to the apply, which
    ///      leaves out the rest of a settlement (the signature's calldata, the SDK's digest and
    ///      transition counter), so it and the factor derived from it are a lower bound on the
    ///      settlement cost; `test_settlementGas_productionShaped` measures the whole thing.
    function test_sweep_naiveGrowsWithDepositorsApplyStaysFlat() public {
        address[] memory users = new address[](2);
        users[0] = _depositor(0);
        users[1] = _depositor(1);
        int256[] memory deltas = new int256[](2);
        deltas[0] = -200;
        deltas[1] = 200;
        uint256 firstApply;

        for (uint256 i = 0; i < SIZES.length; i++) {
            uint256 n = SIZES[i];

            GuardedVaultExposed naiveVault = _newVault();
            _seedViaStore(naiveVault, n, 1000);
            naiveVault.settle(users, deltas);
            uint256 naive = vm.lastCallGas().gasTotalUsed;

            GuardedVaultExposed applyVault = _newVault();
            _seedViaStore(applyVault, n, 1000);
            bytes memory diff = _buildSettleDiff(naiveVault, users);
            applyVault.applyDiff(diff);
            uint256 applied = vm.lastCallGas().gasTotalUsed;
            uint256 prod = applied + QUORUM_VERIFY_FIXED_GAS;

            emit log_named_uint("depositors               ", n);
            emit log_named_uint("  naive guarded settle   ", naive);
            emit log_named_uint("  apply-diff gas         ", applied);
            emit log_named_uint("  apply + verify (lower bound)", prod);
            emit log_named_uint("  factor (naive / lower bound)", naive / prod);

            if (i == 0) firstApply = applied;
            // The diff is the same at every N — two share slots + one log — so applying it must cost
            // exactly the same whatever the depositor count.
            assertEq(applied, firstApply, "apply-diff must not change with the depositor count");
            assertLt(applied, naive / 20, "apply-diff must stay far below the naive guarded settle");
        }
    }

    /// @notice A tiny 2-account settle: naive (which re-runs the O(N) guard) is gas-explosive, while
    ///         the Gas Killer apply-diff (2 share writes + a log) is a few thousand gas — the operator
    ///         paid the invariant cost off-chain.
    function test_costCollapse_guardOffloaded() public {
        address[] memory users = new address[](2);
        users[0] = _depositor(0);
        users[1] = _depositor(1);
        int256[] memory deltas = new int256[](2);
        deltas[0] = -200;
        deltas[1] = 200;

        // Naive guarded settle on the big vault: dominated by the O(N) invariant re-check.
        bigVault.settle(users, deltas);
        uint256 naive = vm.lastCallGas().gasTotalUsed;

        // Gas Killer apply-diff: just the two changed share slots + a Settled log.
        bytes memory diff = _buildSettleDiff(bigVault, users); // bigVault already at post-settle state
        GuardedVaultExposed fresh = _newVault();
        _seedViaStore(fresh, BIG_N, 1000);
        fresh.applyDiff(diff);
        uint256 applyGas = vm.lastCallGas().gasTotalUsed;

        emit log_named_uint("naive guarded settle gas    ", naive);
        emit log_named_uint("apply diff gas              ", applyGas);
        emit log_named_uint("apply + QUORUM_VERIFY (lower bound)", applyGas + QUORUM_VERIFY_FIXED_GAS);

        assertGt(naive, MAINNET_BLOCK_GAS, "naive guarded settle exceeds a 30M block at 8000 depositors");
        assertLt(applyGas, 200_000, "apply-diff is a few thousand gas regardless of depositor count");
        assertLt(applyGas, naive / 100, "Gas Killer collapses the guard cost by >100x");
    }

    /// @notice A steady-state 2-account settlement, priced as production pays it (see
    ///         `_settlementGas`). The figure docs/GAS-REPORT.md quotes; independent of N.
    function test_settlementGas_productionShaped() public {
        GuardedVaultExposed target = new GuardedVaultExposed(avs, address(new CheckFreeRegistry()), MAX_BPS);
        _seedViaStore(target, SIZES[0], 1000);
        // A first settlement leaves the SDK's transition counter non-zero, as on a live vault.
        _verify(target, _settledDiff(0, 1), GuardedVault.settle.selector);

        uint256 settled = _settlementGas(target, _settledDiff(2, 3), GuardedVault.settle.selector);
        emit log_named_uint("settlement, 2-account settle (production)", settled);
        assertLt(settled, MAINNET_BLOCK_GAS, "settlement must fit in a block");
    }

    /// @notice Where Gas Killer starts to pay: a steady-state naive settle at small depositor counts
    ///         against the measured settlement. Both sides are whole transactions, so the comparison
    ///         is total against total; the crossover docs/GAS-REPORT.md quotes is read from this log.
    function test_crossover_smallN() public {
        GuardedVaultExposed target = new GuardedVaultExposed(avs, address(new CheckFreeRegistry()), MAX_BPS);
        _seedViaStore(target, SIZES[0], 1000);
        _verify(target, _settledDiff(0, 1), GuardedVault.settle.selector);
        uint256 settled = _settlementGas(target, _settledDiff(2, 3), GuardedVault.settle.selector);
        emit log_named_uint("Gas Killer settlement     ", settled);

        // 3 is the smallest vault this settle fits: the 50% concentration cap rejects moving 200 of
        // 2,000 shares to one of two depositors.
        uint256[6] memory ns = [uint256(3), 5, 10, 25, 50, 100];
        uint256 last;
        for (uint256 i = 0; i < ns.length; i++) {
            GuardedVaultExposed v = _newVault();
            _seedViaStore(v, ns[i], 1000);
            // A first settle leaves the SDK's transition counter non-zero, as on a live vault; the
            // measured one moves the shares back, so no account drifts toward the cap.
            _naiveSettle(v, 0, 1);
            _naiveSettle(v, 1, 0);
            uint256 naive = vm.lastCallGas().gasTotalUsed;
            emit log_named_uint("depositors               ", ns[i]);
            emit log_named_uint("  naive settle (steady)  ", naive);
            if (i > 0) assertGt(naive, last, "the naive settle must grow with depositors");
            last = naive;
        }
    }

    function _naiveSettle(GuardedVaultExposed v, uint256 a, uint256 b) internal {
        address[] memory users = new address[](2);
        users[0] = _depositor(a);
        users[1] = _depositor(b);
        int256[] memory deltas = new int256[](2);
        deltas[0] = -200;
        deltas[1] = 200;
        v.settle(users, deltas);
    }

    /// @dev The diff of moving 200 shares from depositor `a` to depositor `b` on a seeded vault.
    function _settledDiff(uint256 a, uint256 b) internal returns (bytes memory) {
        GuardedVaultExposed v = _newVault();
        _seedViaStore(v, SIZES[0], 1000);
        address[] memory users = new address[](2);
        users[0] = _depositor(a);
        users[1] = _depositor(b);
        int256[] memory deltas = new int256[](2);
        deltas[0] = -200;
        deltas[1] = 200;
        v.settle(users, deltas);
        return _buildSettleDiff(v, users);
    }
}
