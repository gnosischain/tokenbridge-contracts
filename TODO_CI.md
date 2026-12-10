# TODO: CI and Foundry test migration

Branch: `feat/glamsterdam` (PR #9)

## 1. Get the current CI green

- [x] Bump deprecated GitHub Actions (`actions/cache@v2` now fails every job): `cache`, `checkout` and `setup-node` moved to `@v4` in `main.yml` and `release.yml`; `cache-hit` check changed to `!= 'true'`. Pushed in `14d7738`. `lint` now passes.
- [ ] `test` job fails with `docker-compose: command not found`: GitHub's `ubuntu-latest` runners no longer ship the standalone `docker-compose`, only `docker compose`.
  - Fix committed locally in `d2dcfe9`: `test/test.sh` uses `docker-compose` if installed, else `docker compose`.
  - Not pushed yet and not verified: run the suite locally with Node 10.18 and `docker-compose` hidden from `PATH`, then push.
- [ ] Watch for Node 10 issues: the workflows still use Node 10 via `setup-node@v4`.
- [ ] Optional: GitHub warns that the `@v4` actions target Node 20, which is deprecated on runners; move to newer major versions when available.

## 2. Add Foundry to CI

- [ ] Add a `forge test` job to `.github/workflows/main.yml` (e.g. with `foundry-rs/foundry-toolchain`). Today no Foundry test runs in CI, including the existing ones in `test-foundry/`.
- [ ] Decide what to do with the untracked tests in `test/foundry/` (outside the configured `test = 'test-foundry'` directory, so plain `forge test` skips them).

## 3. Port the AMB gas tests to Foundry (scope of this branch)

Estimate: about 4–5 engineer-days.

### What the branch changes

The check in `MessageProcessor._passMessage` now requires the receiver to get at least the signed header gas limit, including in auto-gas mode. Entry functions that reach it:

| Side | Entry function | What changes |
|---|---|---|
| Foreign | `executeSignatures`, `safeExecuteSignatures` | Header gas limit is now also the minimum |
| Foreign | `safeExecuteSignaturesWithGasLimit` | New `require(_gas >= gasLimit)` |
| Foreign | `safeExecuteSignaturesWithAutoGasLimit` | Must leave at least the header gas limit for the receiver |
| Home | `executeAffirmation` → `handleMessage` | Header gas limit passed as both limit and minimum |

The mediator tests in `test/amb_erc677_to_erc677/*` use `AMBMock`, which does not go through this code, so they are out of scope.

### JS tests to port (24 cases, ~830 lines)

- `test/arbitrary_message/foreign_bridge.test.js:382-887`, `describe('executeSignatures')`, 14 cases: the four foreign entry functions, failed and out-of-gas calls, replays, version and chain-id checks, multi-signature paths.
- `test/arbitrary_message/home_bridge.test.js:368-690`, `describe('executeAffirmation')`, 10 cases: affirmations from validators, failed and out-of-gas calls, double execution, version and chain-id checks.

### Tasks

- [ ] Shared base test: deploy both AMBs behind proxies plus validators, signing and message-building helpers (reuse `test-foundry/ForeignAMBHeaderGas.t.sol`). ~1 day
- [ ] Port the 14 foreign cases, merging with the ~8 gas cases already in `ForeignAMBHeaderGas.t.sol`. ~1–1.5 days
- [ ] Port the 10 home cases. ~1 day
- [ ] New gas-boundary tests on the home side (no Foundry coverage today). ~0.5 day
  - [ ] Confirm that a header `gasLimit = 0xffffffff` cannot reach `executeAffirmation`. With the new check it would always revert (needs > ~4.29B gas); before this branch it meant "pass all available gas". Should be unreachable because `requireToPassMessage` caps it at `maxGasPerTx`.
- [ ] Delete the ported JS cases once the Foundry versions match them. ~0.5 day (with the CI job above)

## 4. Later: migrate the whole suite to Foundry

Estimate: about 25–30 engineer-days. 17 JS test files, ~10,900 lines, 342 cases, ~20 mock contracts.

| Area | Files | Lines | Cases | Days |
|---|---|---|---|---|
| Shared setup: interfaces, signing and message helpers, proxy deploy | `helpers.js`, `setup.js` | ~230 | – | 3 |
| Libraries | `address`, `arbitraryMessage` | ~170 | 4 | 0.5 |
| Tokens | `poa20_test`, `erc677MultiBridgeToken` | ~990 | 62 | 2.5 |
| Validators | `validators_test`, `rewardable_validators_test` | ~630 | 37 | 1.5 |
| AMB home and foreign | `arbitrary_message/*` | ~2,220 | 80 | 4 |
| AMB ERC677↔ERC677 (shared behaviour) | `amb_erc677_to_erc677/*` | ~1,800 | 47 | 3 |
| ERC-to-native home | `erc_to_native/home_bridge` | ~3,540 | 107 | 5 |
| ERC-to-native foreign, with Compound | `erc_to_native/foreign_bridge` | ~980 | 24 | 3 |
| GSN | `foreign_bridge_gsn` | ~310 | 7 | 2–3 |
| CI, coverage, gas report, checking nothing was lost | – | – | – | 2 |

Points that make it harder than a line-by-line port:

- Contracts are Solidity 0.4.24 and forge-std needs a newer compiler: tests must be 0.8 contracts using `deployCode(...)` and hand-written interfaces (as in `test-foundry/`).
- Compound: the foreign-bridge tests rely on a Docker image deploying Compound at fixed addresses. Replace with a mock of cDAI and the Comptroller (or a mainnet fork).
- GSN: the OpenGSN relay client has to be rebuilt with `vm.sign` against a RelayHub. Riskiest part; keeping it in JS or dropping it are options.
- `shouldBehaveLike...` shared tests become abstract base test contracts.
- Each ported file needs a check that cases and assertions match the original.

Once done, ganache, Docker and `test/test.sh` are no longer needed for tests.
