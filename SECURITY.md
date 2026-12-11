# Security model & honest caveats

> **Status:** experimental, unaudited example code. Do not use in production.

These examples are designed to be *honest* about what Gas Killer does and does not give you. Read this
before using the pattern for anything real.

## What `verifyAndUpdate` actually checks

When an operator submits a storage diff, `GasKillerSDK.verifyAndUpdate` checks only:

1. the reference block is recent (`referenceBlockNumber < block.number` and within `blockStaleMeasure`,
   default 300 blocks);
2. the transition index is the next one (`transitionIndex + 1 == stateTransitionCount()`);
3. it rebuilds the digest the operators signed from the submitted fields —
   `sha256(abi.encode(transitionIndex, block.chainid, address(this), targetFunction, storageUpdates))`,
   with `msg.value` appended when it is non-zero — so a signature covers exactly one transition, on one
   chain, for one contract and function, and can't be replayed with different fields;
4. **the `SchnorrStakeRegistry` accepts one aggregate Schnorr signature over that digest**: the reference
   block is at or after the registry's last operator-set change, the listed non-signers are registered
   operators, the remaining signers hold at least the registry's `thresholdNum / thresholdDen` share of
   total registered weight (fixed per registry deployment, e.g. 2/3), and the signature verifies against
   the aggregate key minus the non-signers' keys;

…and then it applies the diff as `sstore` / `call` / `log` operations, under two limits the contract
sets:

- the **storage guard** rejects any write that would change a protected bit. By default that covers only
  the SDK's own state, such as its configuration and the transition counter, which a write may move
  forward but never back. A consumer adds its own slots by overriding
  `_protectedRanges`;
- the **call policy** decides which calls the diff may make and how much ETH it may send. By default it
  blocks only calls back into the contract itself: any other call is allowed, with no ETH cap. A consumer
  gets real limits by overriding `_authorizeCall` and `_maxOutgoingValue`. None of these examples does.

Those limits bound *where* a signed diff can write and *what* it can call, not whether its values are
right. That is the **entire** check. In particular:

- **There is no on-chain re-execution** of your computation. The chain never recomputes the result to
  see if the operator's diff is correct.
- **There is no fraud proof, no challenge window, and no bisection protocol.** A submission is final and
  instant once a quorum signs.
- **There is no slashing logic in the SDK or the AVS contracts.** Accountability rests entirely on the
  off-chain operator set and whatever slashing the AVS configures out of band.

So the security is **crypto-economic attestation under an honest-supermajority assumption**: if operators
holding the registry's stake threshold sign a wrong diff, the chain applies it and nothing on-chain can
prove it was wrong.
This is a different (weaker, in the objective sense) guarantee than an optimistic rollup's fraud proofs
or a validity rollup's zk proofs.

## Three places the block gas limit still bites

A common misconception is "the computation is off-chain, so the block gas limit no longer applies."
That is only partly true. There are three distinct boundaries:

| Boundary | Bounded by the ~30M block limit? | Status today |
|---|---|---|
| On-chain re-execution for **objective slashing** | It *would* be (single-shot re-execution must fit a block; bisection could lift it) | **Not implemented** — there are no on-chain fraud proofs at all |
| **Off-chain simulation** by operators | **Yes under the default profile** (`GK_SIM_PROFILE=chain`): the analyzer simulates with `tx.gas_limit = block.gas_limit`, so a function that out-of-gases at 30M can't be simulated/diffed either. `GK_SIM_PROFILE=unbounded` lifts that to `1 << 40` gas (~24,000× a block) and instead prices the *payload* against EIP-7825's 2^24 cap — see `gas-analyzer/docs/UNBOUNDED_MODE.md` | `chain` is the default and **`unbounded` is explicitly not production-ready** — see the note below |
| On-chain **diff application** | **Always** — applying *K* storage writes costs ≈ *K × 22k* gas plus a fixed verification floor, so a large diff must be chunked across multiple `verifyAndUpdate` calls | Hard, permanent |

### What `GK_SIM_PROFILE=unbounded` actually requires

Some numbers in [`docs/GAS-REPORT.md`](./docs/GAS-REPORT.md) describe functions that cost more than a
block to execute directly — Quicksort at 209M gas on ordered input, a 36M-gas `SortedOracle` commit.
**Those settle only under `GK_SIM_PROFILE=unbounded`, which is not the default and is not ready for a
production fleet.** Stated plainly, from `service/example.env` and `service/common/src/config.rs`:

- **The default is `chain`.** `SimProfile::default()` is `Chain` (pinned by a test), and the compose files
  set `GK_SIM_PROFILE=${GK_SIM_PROFILE:-chain}`. Under it, the above-block-limit rows are not analyzable.
- **The value is `unbounded`, not `unbounded-v1`.** The hyphenated form was the development-era spelling
  and now **panics at startup** by design, rather than silently falling back to `chain` and forking the
  quorum's task digest.
- **It is a coordinated fleet-wide flip, not a rolling one.** The profile changes the derived
  `storage_updates` and therefore the task digest, so it must be identical on every node *and* the router
  or every signature fails to verify.
- **It needs a cap-lifted RPC** (`anvil --disable-block-gas-limit`, or `geth --rpc.gascap=0`), or the heavy
  call OOGs inside the tracer and extraction fails, and it should be paired with
  `STATE_ENCODING=prestate-net`, because the struct-log encodings cost O(execution steps).
- **Three preconditions are open**, tracked in `gas-killer/service#356`: (1) the SP1 fraud-proof guest must
  bind the same lifted limits (`sp1-contract-call#12`) — a guest checking real header limits while
  operators simulate under lifted ones would judge an honest payload invalid, i.e. **false slashing**;
  (2) the payload gate's per-byte dispatch constant needs re-measuring against a real `verifyAndUpdate`
  (`gas-analyzer#166`); (3) every operator's `debug_traceCall` RPC needs its execution cap lifted.

So treat those rows as *what the mechanism will buy once that profile ships*, not as something today's
default fleet will settle for you.

The upshot: Gas Killer's clean win is **computation that collapses to a small diff** — heavy to compute,
cheap to apply. When the diff is as large as the work (a flat airdrop, a full re-sort), the on-chain
apply cost is comparable to (or worse than) doing it directly, and the value is structural rather than a
raw-gas saving.

## Two regimes, shown honestly

These examples deliberately cover both:

- **Cost-collapse (compute ≫ diff).** `OnchainLife` steps a 64×64 Game of Life board. One generation
  already costs ~16.9M gas on-chain and two exceed a 30M block, yet the resulting diff is at most 16
  changed words — so the apply cost is **flat (~154k as a transaction of its own, on a board already one generation in) whether the
  operator stepped 1 generation or 8**.
  This is where Gas Killer shines.

- **Trust-only, unbounded.** Because nothing on-chain re-checks the result, an operator can submit the
  board at "generation 1,000,000" — a computation that could never run on-chain and that today's
  analyzer (block-gas-limited) could not even simulate. The apply is still ~16 words. The
  `test_trustOnly_unboundedGenerationIsCheapButUnverified` test demonstrates this **and warns**: its
  correctness rests *entirely* on the signing quorum being honest. There is no objective recourse if it is
  not.

- **Invariant guard (validation ≫ diff).** `GuardedVault` re-validates an expensive O(N) global
  invariant (conservation + solvency + per-depositor concentration cap) on every state transition.
  Honest operators run `checkInvariant()` on the *simulated post-state* before signing, so a quorum
  signature is an attestation that *this transition preserves the invariant* — a whole class of exploits
  (anything that breaks a global invariant the contract can't afford to re-check on-chain) can never
  land. **But this inherits the trust model above:** there is no on-chain re-check, so the guarantee is
  only as strong as the honest-supermajority assumption. A malicious quorum at the stake threshold could
  sign an invariant-violating diff and nothing on-chain would stop it. The on-chain `checkInvariant()` exists
  as the spec/oracle and to *prove the guard is load-bearing* (the tests apply a bad diff and show the
  state is then detectably corrupt); production `verifyAndUpdate` does not call it. Note also that an
  invariant is only as complete as the state it enumerates: `checkInvariant` sums only addresses in
  `depositors[]`, so a diff that writes shares to a never-registered address escapes the conservation
  check (shown by `test_guard_limitation_phantomOnNonDepositorEscapes`). Honest operators never build
  such a diff, but it is a reminder to design invariants to cover all reachable state.

- **Pure compute (no diff at all).** `Quicksort` is `pure` — no storage, no logs, no calls — so it
  contributes *nothing* to a payload and settles for zero at any N and any input. `SortedOracle` pairs it
  with a six-word commit. This inherits the trust model above with no mitigation: nothing on-chain re-runs
  the sort, so a quorum that commits a wrong median or a root of a badly-sorted array is not contradicted
  by anything. Note precisely what `isCommittedOrder` does and does not buy you — it proves a witness
  array matches what was committed, **not** that the committed array was correctly sorted or that it was
  the true observation set. It binds the quorum to one answer; it does not make that answer verifiable.

- **Write-bound (compute ≈ diff) — where Gas Killer LOSES.** When the diff scales with the work, there is
  no compute to collapse: you pay to write the same words *plus* the fixed quorum overhead. Two such
  examples (a bulk airdrop and a sorted leaderboard) were built here and **removed** after measuring as
  net losses — 25.2M naive → 30.7M via Gas Killer, and 24.5M → 36.8M respectively. Both naive loops do
  cross a 30M block (at ~1.2k and ~1.8k entries), so they can't ship as one transaction either way, and
  such designs can still have *structural* value — one attested batch instead of N user claim
  transactions, no Merkle infrastructure, work chunked across multiple `verifyAndUpdate` calls. But they
  are not a gas win, and this repo no longer presents them as one. If your diff scales with your
  computation, Gas Killer is the wrong tool. The contrast with `SortedOracle` is the whole lesson: it runs
  the same class of computation the deleted leaderboard did, but stores a commitment plus four order
  statistics instead of the sorted array, so its diff is six words at any N. What you write decides the
  verdict, not what you compute.

## Marketing vs. code

Gas Killer's landing page advertises "objective on-chain slashing" and "infinite computation? no
problem!". As of the SDK revision these examples pin (`gas-killer/solidity-sdk@1231ce7`), the code backs
**neither**: there is no on-chain slashing or fraud proof, and the default simulation profile
(`GK_SIM_PROFILE=chain`) stays within a block's gas. A `1 << 40`-gas profile exists but is opt-in, still
bounded by what a *payload* can carry, and explicitly not production-ready — see the profile note above.
Treat the unbounded-computation framing as the *trust-only* regime above, not as a verified guarantee.

## Benchmark honesty

- Apply-diff gas in the tests is measured against `MockSchnorrStakeRegistry`, which does **no**
  cryptography. Those numbers therefore **exclude** the fixed cost of real quorum verification.
  Add `QUORUM_VERIFY_FIXED_GAS` (16,568: the 13,968 the registry's aggregate-Schnorr check used in
  traced Sepolia settlements, plus 2,600 for the cold call to it) for a **lower bound** on a settlement:
  a settlement also pays the signature's calldata and the SDK's digest, transition counter and latch,
  about 13k more in the examples measured. It is constant in N, so it does not change the shape of any
  comparison. Each example's
  `test_settlementGas_productionShaped` measures a whole settlement instead; see `docs/GAS-REPORT.md`.
- Each measured call is its own transaction (`isolate`, declared in `foundry.toml`) and is read with
  `vm.lastCallGas()`: base cost, calldata and execution, with storage priced cold. A `gasleft()` bracket
  around the call would also count harness accounting outside it, and the `vm.startSnapshotGas` cheatcode
  returned unreliable numbers on an earlier Foundry nightly.

## The Sepolia deployment (shut down)

A Gas Killer AVS stack ran on Sepolia, with operators registered against a `SchnorrStakeRegistry`,
until the hosted testnet was shut down on 2026-12-11. Its contracts remain on chain, but no operators
sign. It was **ephemeral test infrastructure** that was redeployed over time — a
redeployment provisions a new registry, and targets wired to the old one (including anything wired to
an earlier BLS-era `BLSSignatureChecker`) cannot settle — **not a hosted service with operators signing
on demand**.

Nothing in this repo tests against it. Settlement against a real operator set is verified from the
service repo's [`scripts/examples`][harness] harness, which builds these contracts, deploys them
against a running AVS, and drives tasks through the router until the transition lands on chain. Treat
the Sepolia addresses as a testnet integration target, not a production SLA.

[harness]: https://github.com/gas-killer/service/tree/main/scripts/examples

## What the local suite does not prove

Both ends of the production pipeline are stand-ins here. Diffs are hand-built by
`test/helpers/OffchainPayloadBuilder.sol` rather than extracted from a trace, and they are applied
through a `MockSchnorrStakeRegistry` that does no cryptography. So a green `forge test` establishes the
examples' *semantics* — applying the operator's diff reproduces the naive function's storage and events
byte for byte — and nothing about extraction or signing.

Extraction is [gas-analyzer](https://github.com/gas-killer/gas-analyzer)'s concern and is tested there.
Real extraction plus a real signing quorum meet these contracts in the service repo's
[`scripts/examples`][harness] harness. Do not read a green run here as evidence about either, or as
evidence that the trust model is stronger than described above.
