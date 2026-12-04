# Gas Killer — what it actually buys you

Three worked examples, all deliberately "dumb expensive": the kind of thing you'd sketch on a whiteboard,
realise costs more than a block, and abandon. Gas Killer makes them shippable.

The mechanism in one line: **an operator quorum runs the expensive function off-chain, and submits only the
resulting storage diff.** The chain pays to *apply a result*, never to *compute it*.

**The signature-verification cost is anchored in real transactions, not a model.** OnchainLife has
settled on Sepolia through the live operator quorum, under the aggregate-Schnorr SDK these examples pin:

> **[`0xc33248d1…71d5`](https://eth-sepolia.blockscout.com/tx/0xc33248d13cb0581dd62ca2619605e055d01603d73704cd639b67d442519f71d5)**
> — a real `verifyAndUpdate` on our `OnchainLife` (generation 1 → 2), **91,945 gas**, block 12259166.
> Its call trace shows the registry's aggregate-Schnorr check using **13,968 gas**, exactly what it
> used in the board's first settlement,
> [`0xac6c5a3f…284e`](https://eth-sepolia.blockscout.com/tx/0xac6c5a3f39d60a9bc02b9ca8173aac50b532fbea642d83b14ca7d16f6d20284e)
> (287,773 gas, block 12210839, which also paid every first-ever write).

That **13,968** is the whole price of the quorum's signature. It is fixed — it does not care how much
computation the operators did off-chain — which is the whole reason the economics work. Under the
earlier BLS SDK the same check cost 224,827
([`0x865bf3ab…fb7c`](https://eth-sepolia.blockscout.com/tx/0x865bf3ab1d23566bce98261c1096822fb9a7ff8a52fbd07da9b5e804ec17fb7c),
a GuardedVault settlement of 300,944 gas), 16× more.

That live board was seeded with a glider, so each settlement rewrites only a few words. The settlement
figures below are for these benchmarks' own targets, and they are **measured**, not built up from
estimates: each example's `test_settlementGas_productionShaped` runs the real SDK `verifyAndUpdate` as
its own transaction against storage that has already settled once, with a registry whose check is free,
and adds the traced 13,968 back.

All figures come from CI's log (`forge test -vvv`; run
`forge test --match-path 'test/**/*.bench.t.sol' -vv` for the benchmarks alone, the `algo/` suites sit
in a nested directory, so a single-level glob misses them) at SDK `1231ce7`. `foundry.toml` declares
`isolate`, so every call a test measures is its own transaction, read with `vm.lastCallGas()`: the
21,000 base, calldata and execution, with storage priced cold as a real transaction prices it. Declared
rather than inherited, the mode gives the same figures on every forge release. Apply-diff figures include
the SDK's storage guard and call policy, which cost more the more slots a diff writes: about 1.8k gas
fixed plus about 280 per `STORE`, by the SDK's own measurement.
**Read [Methodology & caveats](#methodology--caveats) before quoting any of them.**

---

## 1. OnchainLife — Conway's Game of Life, fully on-chain

### What it does

A 64×64 toroidal Life board (4,096 cells) packed into `uint256[16]`, one bit per cell. `step(generations)`
recomputes all 8 neighbours of all 4,096 cells, per generation — `O(generations × 4096 × 8)` — then writes
the board back and emits `GenerationStepped`.

### Why you'd never ship it

**One** generation costs **16.9M gas**. **Two** costs **33.7M** — past a 30M mainnet block. The contract is
literally unshippable beyond a single step. This is the autonomous-worlds problem in miniature: on-chain
simulation is the thing everyone wants and nobody can afford.

### Why Gas Killer is the perfect fit

The board is only ever **16 words**. However much compute you pour in, the *result* is 16 words plus a
generation counter plus one log. Compute explodes; the diff doesn't move. That gap is the entire product.

### The numbers

A one-generation settlement of the benchmark's board — a dense random seed, so all 16 words and the
generation counter are rewritten — measures **185,808 gas**: the quorum's signature check (13,968), the
transaction base and calldata, the SDK's digest and transition counter, and the diff's own apply
(154,476 as a transaction of its own). Both sides are measured in steady state: the board has already
stepped once, so the generation word and the SDK's transition counter are overwrites, as on a live board.

| Generations | Naive on-chain | Gas Killer settlement | Saving | Factor |
|---:|---:|---:|---:|---:|
| 1  | 16,891,248  | ~186,000 | 16.7M  | **91×** |
| 2  | 33,657,967  | ~186,000 | 33.5M  | **181×** |
| 4  | 67,167,715  | ~186,000 | 67.0M  | **362×** |
| 8  | 134,077,440 | ~186,000 | 133.9M | **722×** |
| 16 | 267,625,115 | ~186,000 | 267.4M | **1,440×** |

The settlement column is the point: it **does not move at all** as compute grows 16×. The board is 16
words whether the operator ran one generation or sixteen, so settling 16 generations costs the same as
settling one.

Naive grows linearly and forever. Gas Killer is **flat**. So the savings factor isn't a fixed discount —
it *doubles every time you double the work*, without limit.

### The part that isn't about money

At 2 generations the naive path stops being expensive and starts being **impossible** — it cannot fit in a
block at any price. Gas Killer settles 16 generations for ~186k gas, comfortably inside one. The win isn't
"cheaper", it's "possible at all".

---

## 2. GuardedVault — prove the invariant *before* the state lands

### What it does

A share vault with a concentration rule: no depositor may hold more than `maxConcentrationBps` of total
shares. `settle(users, deltas)` rebalances — and re-validates the invariant across **every** depositor, an
`O(N)` sweep, in the same transaction.

### Why you'd never ship it

The guard is the cost. Re-checking the invariant runs **4,649 gas per depositor**:

| Depositors | `checkInvariant` gas |
|---:|---:|
| 1,000 | 4,655,794 |
| 2,000 | 9,304,794 |
| 3,000 | 13,953,794 |
| 8,000 | **37,198,794** ← exceeds a 30M block |

`checkInvariant` is a view function, and `isolate` doesn't run view calls as transactions of their own,
so this column is the check alone, without the 21,000 base. The settle figures below, which run it, are
whole transactions.

So a real vault faces the usual miserable trade: check the invariant and blow the block, or skip it and
hope. Most protocols skip it, then write an incident report.

### Why Gas Killer is the perfect fit

This is the subtle one, and it's the more interesting example.

The operator runs `settle` off-chain, **applies the diff to simulated state, runs the full invariant on the
result, and only signs if it holds.** A violating settle reverts in simulation, so no valid diff is ever
produced — an honest operator has nothing to sign.

You get the guarantee of an expensive on-chain check while paying only to apply two share slots. The
invariant is enforced *before* anything lands, not verified after.

### The numbers

At 8,000 depositors — a settle moving 200 shares between two accounts:

| | Gas |
|---|---:|
| Naive guarded settle | **37,258,663** (doesn't fit in a block) |
| **Gas Killer settlement** | **73,637** |
| of which: aggregate-Schnorr signature check | 13,968 |
| **Saving** | **37,185,026 — 506×** |

The settlement is a steady-state 2-account settle, measured as described at the top. (Under the BLS SDK
a real one cost 300,944 on Sepolia, 224,827 of it signature verification.)

Because the diff is always "two share slots + one log", the apply cost is **independent of depositor
count** — 43,803 gas at 1,000, 2,000 and 3,000 depositors, identical to the unit — while the naive cost
scales linearly:

| Depositors | Naive guarded settle | Gas Killer settlement | Factor |
|---:|---:|---:|---:|
| 1,000 | 4,715,663 | 73,637 | 64× |
| 2,000 | 9,364,663 | 73,637 | 127× |
| 3,000 | 14,013,663 | 73,637 | 190× |
| 8,000 | 37,258,663 | 73,637 | **506×** |

**Below 6 depositors, do not use Gas Killer for this.** The ~74k settlement floor dominates, and a
plain on-chain check is cheaper: `test_crossover_smallN` measures a steady-state naive settle, as a
whole transaction, at 63,510 for 3 depositors (the smallest vault the 50% cap admits for this settle),
72,808 for 5 and 96,053 for 10, against the 73,637 settlement. The mechanism only starts to make sense
above that crossover, and the advantage then grows linearly with N. We would rather you learn that here than after integrating.

### The baseline objection — stated before you raise it

A sharp reader will notice that `settle` already reverts unless the deltas net to zero. `totalShares` is
therefore unchanged, so the concentration `cap` is unchanged, conservation holds by construction, and the
solvency check is O(1). It follows that **only the accounts the settle touched can newly breach the cap** —
so this particular invariant is reducible to an `O(K)` check over the K touched accounts, costing on the
order of tens of thousands of gas. That is **cheaper than routing it through Gas Killer.**

So the 506× above is measured against a deliberately naive baseline, and we are not going to pretend
otherwise. What GuardedVault actually demonstrates is the **pattern** — settle only what an operator has
already proven, and keep the proof off-chain — not that this specific invariant needs it.

The pattern pays when the invariant is *genuinely irreducible*: it depends on global state a settle can
change (so the cap moves), or on an aggregate with no incremental form (top-k concentration, a sort, a
graph traversal, a risk model over all positions). If your invariant can be maintained incrementally,
write the `O(K)` version — it will beat this. Treat the GuardedVault numbers as an illustration of the
mechanism's shape, and substitute your own invariant's real cost before drawing a conclusion.

---

## 3. Quicksort + SortedOracle — pure computation, priced at zero

### What it does

[`Quicksort`](../src/examples/algo/sort/Quicksort.sol) is a `pure` in-memory quicksort: an iterative
Lomuto implementation with an explicit stack and a last-element pivot. It touches no storage, emits no
logs and makes no external calls. [`SortedOracle`](../src/examples/sorted-oracle/SortedOracle.sol) is
the consumer that gives it something to settle: reporters push observations on-chain, and `commit()`
reads all N back, sorts them, and writes **six words** — a commitment to the sorted order plus min,
median, p95, max and an epoch counter — then emits one event.

### Why you'd never ship it

Two reasons, and the second is the interesting one.

**Size.** Sorting is superlinear, so the cost runs away on its own. 8,000 random values cost **44.9M
gas** to sort — before any storage is involved. Through `SortedOracle`, where each observation also
costs a cold 2,100-gas `SLOAD` to read back, a commit stops fitting in a 30M block just past **4,000
observations**.

**Input order.** A last-element pivot degrades to O(N²) on input that is already ascending. That is not
an exotic adversarial construction — *a steadily rising price feed produces it*. The same 400
observations cost **2.4M gas** in random order and **34.9M** in ascending order: the second does not fit
in a block. On-chain, that is a denial-of-service surface a reporter can trigger without submitting
anything that looks anomalous. A production on-chain sort would need median-of-three and an
insertion-sort cutoff purely to defend itself.

### Why Gas Killer is the perfect fit

This is the cleanest case in the repo, because the expensive part is not merely *small* in the diff —
it is **absent** from it.

A Gas Killer payload can carry only `STORE`, `LOG*`, `CALL` and `CREATE` operations, and the analyzer
prices exactly those (`gas-analyzer/crates/core/src/heuristic.rs`). Memory traffic, arithmetic,
comparisons and jumps have no representation in a payload at all. A pure algorithm therefore has a
settlement cost of **zero** — not a small constant, zero. `test_settlementContributionIsZeroAtEveryN`
asserts it directly: sorting 4,000 values burns ~21M gas on-chain and produces zero payload operations.

So the pivot's worst case stops being a security problem and becomes a scheduling detail. The operator
quorum absorbs 209M gas of work at N=1,000 on ordered input; the chain sees the same six-word diff it
would have seen for random input, byte for byte.

### The numbers

**The pure sort — on-chain cost vs. settlement contribution:**

| N | random input | ascending input | payload ops | settlement |
|---:|---:|---:|---:|---:|
| 250 | 823,893 | — | 0 | 0 |
| 500 | 1,838,942 | 52,743,983 | 0 | 0 |
| 1,000 | 4,027,829 | 209,741,975 | 0 | 0 |
| 2,000 | 8,885,039 | — | 0 | 0 |
| 4,000 | 20,954,662 | — | 0 | 0 |
| 8,000 | 44,945,460 | — | 0 | 0 |

Ascending input crosses a 30M block at **N=400** (33,855,439). Random input does not cross until somewhere
between 4,000 and 8,000 — an order of magnitude larger N, from nothing but the order the data arrived in.

**SortedOracle — the commit that settles it.** Observations are seeded in a prior transaction, so the
naive column pays production-rate cold reads; the apply column is measured against a target that had
already committed once, so its six words are overwrites rather than first-ever writes. A steady-state
settlement of that commit, measured as described at the top, costs **102,161 gas**:

| Observations | Naive commit | Apply diff | Settlement | Factor |
|---:|---:|---:|---:|---:|
| 250 | 1,522,725 | 71,940 | ~102,000 | 15× |
| 500 | 2,950,464 | 71,916 | ~102,000 | 29× |
| 1,000 | 6,444,288 | 71,916 | ~102,000 | 63× |
| 2,000 | 13,801,044 | 71,916 | ~102,000 | 135× |
| 5,000 | 36,120,264 (**> 30M block**) | 71,928 | ~102,000 | 354× |

A commit stops fitting in a block just past 4,000 observations: 4,000 measured 29,284,997 at an earlier
SDK revision and forge release; this table's method reads about 18k higher at every size measured both
ways, which leaves it under 30M.

And the same table for input order rather than size, at a fixed N=400:

| Input order | Naive commit | Apply diff |
|---|---:|---:|
| random | 2,414,372 | 71,916 |
| ascending | 34,942,061 (**> 30M block**) | 70,104 |

The two applies differ only in what calldata costs: the payloads are the same 1,376 bytes, but the
ascending set's small values carry 151 more zero bytes, which a transaction pays 4 gas for instead of
16: 151 × 12 = 1,812, exactly the gap between 71,916 and 70,104. `test_inputOrderChangesComputeNotSettlement`
takes that pricing out and requires the rest to be equal to the unit.

The apply column is the point. It does not move with N, and it does not move with how hard the sort
was. `test_applyCostIsIdenticalAcrossN` pins the strong form of that claim: payloads built from a
250-observation commit and a 2,000-observation commit apply for **71,928 gas each — identical to the
unit**, not merely similar. The encoded payload is 1,376 bytes in every case, because every argument
in it is fixed-width.

**Production settlement, measured.** The 102,161 above holds the quorum's signature check (13,968, from
the Sepolia traces), the transaction base and calldata for the 1,376-byte payload and `verifyAndUpdate`'s
other arguments, the SDK's digest and transition counter, and the production-shaped apply.

On "six words": that is the *consumer's* contribution to the diff, and it is what the payload carries. The
settlement transaction writes one slot more — the SDK's own `trackState` transition counter, in its
ERC-7201 namespace — which is why the settlement costs more than the apply alone.

A never-committed oracle pays more for its *first* settlement — 177,328 to apply instead of 71,928 —
because each of the six words takes the zero-to-non-zero `SSTORE` path once. Steady state is the figure
above.

**Where the crossover is.** Against that ~102,000 floor, a plain on-chain commit is cheaper only for a
handful of observations. `test_crossover_smallN` measures a steady-state naive commit (the oracle
committed before, then one more observation arrived), as a whole transaction: 60,022 at 2
observations, 71,217 at 5, 91,797 at 10 and 166,196 at 25. Interpolating, the crossover is at about 13.
Above it the advantage grows superlinearly, because the naive side is superlinear and the settlement
side is flat.

### The part that isn't about money

At N=400 with ordered input, and at N=5,000 with random input, the naive path stops being expensive and
becomes impossible — it cannot fit in a block at any gas price. More pointedly, the *first* of those is
reachable by ordinary well-behaved data. Gas Killer settles either one for ~102,000 gas, and the
algorithm's worst case becomes something the operator set schedules around rather than something an
attacker exploits.


---

## Why this is the right shape of problem

All three winners share one property:

> **Expensive computation that collapses to a small storage diff.**

Life: millions of gas of neighbour-counting → 16 words. GuardedVault: an O(N) invariant sweep → 2 slots
(with the baseline caveat above). SortedOracle: an O(N log N) sort — or O(N²) on ordered input — → 6 words.
Cost scales with *compute*; settlement scales with *bytes changed*. Gas Killer arbitrages that gap.

Quicksort sharpens the point to its limit. The other two examples collapse their computation into a *small*
diff; a `pure` function collapses it into **no diff at all**. Nothing an algorithm does in memory can appear
in a payload, so its settlement cost is not a small constant to be amortised — it is zero, at every N, for
every input. That is the ceiling of what this mechanism buys, and it is worth knowing where the ceiling is
before you design against it.

The corollary is the honest limit, and it's worth stating plainly. Two other examples were built and
**deliberately removed** from this repo because they measured as losses: a bulk airdrop (25.2M naive →
30.7M via Gas Killer) and a sorted leaderboard (24.5M → 36.8M). Both write a diff proportional to the work
done — there's no compute to collapse, so you pay to write the same words *plus* quorum overhead. Gas Killer
made them **worse**.

If your diff scales with your computation, this is the wrong tool. If your computation dwarfs your diff,
the savings are unbounded.

---

## Verification

Correctness isn't assumed, but the halves are established in different places.

Here, every benchmark asserts **equivalence**: running the naive function and applying the operator's
diff through the **real SDK** `verifyAndUpdate` produce byte-identical storage (slot by slot, via
`vm.load`) and identical events in emission order (`vm.recordLogs`). The diff is hand-built by
`OffchainPayloadBuilder`, so this pins the apply path — the half these gas numbers are about. That
holds for all three examples.

The naive computations have independent checks that do not run through the diff path:
`test_blinker_knownOracle` (a Conway blinker must rotate after one step, asserted via `getCell`),
`testFuzz_matchesReferenceSort` (Quicksort against a reference sort), and
`test_commit_knownOrderStatistics` (hand-computed order statistics).

That the **real analyzer** derives the same diff, and that a real operator quorum signs it, is verified
from the service repo. Its `scripts/examples/examples.toml` manifest names `OnchainLife` and
`GuardedVault`. `SortedOracle` is not in it, so the sort's settlement numbers rest on the Solidity
equivalence test alone; adding it to that manifest is outstanding work.

---

## Methodology & caveats

Stated plainly, because the headline numbers depend on them.

1. **Signature-verification cost is traced, not estimated.** Earlier drafts added a 250,000-gas guess,
   then the BLS SDK's traced 224,827. The figure used here, **13,968**, is the gas the
   `SchnorrStakeRegistry`'s `isValidSignature` sub-call used in two real Sepolia settlements of
   OnchainLife (`0xac6c5a3f…284e`, `0xc33248d1…71d5`), identical in both. It is for full participation;
   each non-signer adds to it. The test constant `QUORUM_VERIFY_FIXED_GAS` is that check plus the 2,600
   a settling contract pays for its cold first call to the registry (16,568). Added to an apply-only
   figure it gives a **lower bound**, not an estimate: a settlement also pays the signature's calldata,
   the SDK's digest, its transition-counter write and its latch, about 13k more for GuardedVault (60,371
   against 73,637) and SortedOracle (88,496 against 102,161). The tests' logs label that sum "lower
   bound"; the settlement figures quoted here are measured whole and don't use it.
2. **The settlements quoted are measured locally; the verification term is from Sepolia.** Each
   example's `test_settlementGas_productionShaped` runs the real SDK `verifyAndUpdate` as its own
   transaction, with full-entropy signature bytes, against a target that has already settled once (so
   the SDK's transition counter and the consumer's words are overwrites), wired to a `CheckFreeRegistry`
   whose check costs a few hundred gas; then it adds the traced 13,968. Those few hundred gas, counted
   twice, keep the figures slightly high. The tests compile for Cancun while Sepolia runs a later fork;
   the one later pricing change that touches calldata (EIP-7623's floor) only binds transactions
   dominated by calldata, which a settlement is not. The Sepolia board settled at 91,945 rather than
   ~186,000 because its glider changes a few words per generation, not all 16.
3. **Storage pricing — read this one carefully.** Under EIP-2200/2929 a slot whose value was zero at the
   *start of the transaction* is a "dirty" slot and costs 100 gas to write, versus 5,000 for overwriting a
   committed non-zero word. A benchmark that deployed its apply target inside the transaction it measured
   would take that discount. Under `isolate` the deploy is a transaction of its own, so every apply here
   is production-shaped; `test/ColdApplyMeasure.t.sol` pins it, requiring a target deployed in the test
   and one deployed in `setUp` to apply at the same cost (154,476 for OnchainLife, both one generation
   in, so the generation word is an overwrite as on a live board). The naive columns come
   from `setUp`-seeded (cold) state.
4. **Gas is each call's own transaction, read with `vm.lastCallGas()`.** A `gasleft()` bracket around the
   call would also count accounting outside it that grows with the test's own state: in the GuardedVault
   sweep it added about 4.7k gas per 1,000 depositors to an apply that is identical at every N. Because
   `isolate` is declared in `foundry.toml` rather than inherited (Forge 1.8 changed the default), forge
   1.5.1 and 1.10.1 log identical figures. CI pins forge v1.10.1 all the same, because the suite
   asserts exact gas equalities and this report quotes figures to the unit: a later release's metering
   should move them in a PR that bumps the pin, not silently.
5. **SortedOracle's naive column is cold; its apply column is steady-state.** Its observations are
   seeded in `setUp` — a prior transaction — so `commit` pays the 2,100-gas cold `SLOAD` per observation
   a live oracle pays. Each apply measurement uses its own target that was deployed *and* committed in
   `setUp`, so its six words are overwrites, as a live oracle's are.
6. **Apply figures differ only with calldata content.** Measured as transactions, two applies of payloads
   that differ in bytes but not length differ by the calldata pricing of those bytes (4 gas per zero
   byte, 16 per non-zero) and nothing else: the N=400 order pair differs by exactly its calldata
   pricing, the sweep tables' 24-gas spread across N is the same effect, and with byte-identical payloads `test_applyCostIsIdenticalAcrossN` measures
   **71,928 gas each, identical to the unit**. Where this report quotes a flat apply cost, that test is
   the claim.
7. **The above-block-limit rows need a simulation profile that is not the default.** Any figure here
   whose *naive* cost exceeds ~30M — Quicksort at 209M on ordered input, the 36.1M `SortedOracle` commit,
   OnchainLife past one generation — can only be analyzed under `GK_SIM_PROFILE=unbounded`. The default is
   `GK_SIM_PROFILE=chain`, which simulates at the real block limit and cannot extract a diff from those
   calls at all. `unbounded` additionally requires a cap-lifted `debug_traceCall` RPC, pairs with
   `STATE_ENCODING=prestate-net`, is a coordinated fleet-wide flip (it changes the task digest), and has
   three open preconditions tracked in `gas-killer/service#356` — including an SP1 guest that would
   otherwise judge honest payloads invalid. Read these rows as what the mechanism buys once that profile
   ships. See [`SECURITY.md`](../SECURITY.md#what-gk_sim_profileunbounded-actually-requires).
8. **The trust model is crypto-economic.** There is no on-chain re-execution, no fraud proof, and no
   slashing. Correctness rests on the honest-supermajority quorum. See [`SECURITY.md`](../SECURITY.md) —
   for GuardedVault in particular, the invariant guarantee is only as good as the operator set.
