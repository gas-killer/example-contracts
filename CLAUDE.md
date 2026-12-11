# CLAUDE.md: gas-killer/example-contracts

Example Gas Killer integrations with measured gas reports. Maintainers with access to the private `gas-killer/roadmap` repo should read its `CLAUDE.md`
first for project-wide context.

## Commands

```bash
git submodule update --init --recursive   # lib/solidity-sdk, lib/forge-std
forge fmt --check
forge build --sizes
forge test -vvv
```

## Rules

- `lib/solidity-sdk` is a submodule pinned to an SDK commit. Bump it on purpose and say which SDK version
  the examples target (the last live router served v0.2.0; the service has been dormant since 2026-12-11).
- `docs/GAS-REPORT.md` numbers come from measured runs. Regenerate them, don't edit them by hand. They are
  priced under pre-Amsterdam gas rules (internal notes: `gas-killer/roadmap`, `ethereum-upgrades/README.md` §3.8).
- The README's "Status — what is and isn't verified" section must stay accurate when examples change.
- The `slashing-mvp` tag pins the revision used by the unmerged slashing MVP. Don't move it.
