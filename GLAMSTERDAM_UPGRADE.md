# Glamsterdam upgrade: enforce the signed gas limit on the Ethereum AMB

Before Ethereum's Glamsterdam hard fork, the Foreign AMB on Ethereum must be upgraded so that every claim gives the receiving contract at least the gas limit signed into the message. Today two of the three claim functions let the caller pass less. Glamsterdam makes contract callbacks more expensive, and a claim with too little gas can then be recorded as delivered while the bridged funds stay stuck in an intermediate contract. The fix adds one check to the Foreign AMB. It ships together with higher gas limits for the affected messages.

|                        |                                                                                                                                                      |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| Contract to upgrade    | Foreign AMB proxy [`0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e`](https://etherscan.io/address/0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e) (Ethereum) |
| Current implementation | `0x098f51bdfb5D6d319DD4FDf06b64773d25bD1316`, version 6, built from `master` at `4787340`                                                            |
| New implementation     | `ForeignAMB` from branch `feat/glamsterdam`                                                                                                          |
| Proxy owner            | Ethereum Safe `0x42F38ec5A75acCEc50054671233dfAC9C0E7A3F6`                                                                                           |
| Code changed           | `BasicForeignAMB.sol`, `MessageProcessor.sol` (and a signature-only change in `BasicHomeAMB.sol`)                                                    |

## How a Gnosis → Ethereum message is executed

A message sent from Gnosis to Ethereum carries a **header gas limit**: the gas the sender asked for, chosen by the sending contract and capped by the Home AMB's `maxGasPerTx`. Bridge validators sign the whole message, header included. On Ethereum, anyone holding the signatures can claim the message on the Foreign AMB through one of three functions:

| Claim function                                              | Gas given to the executor today                                                  |
| ----------------------------------------------------------- | -------------------------------------------------------------------------------- |
| `executeSignatures(data, signatures)`                       | Exactly the header gas limit                                                     |
| `safeExecuteSignaturesWithGasLimit(data, signatures, _gas)` | The `_gas` chosen by the caller, even below the header gas limit                 |
| `safeExecuteSignaturesWithAutoGasLimit(data, signatures)`   | Everything left in the transaction (`_gas = 0xffffffff`), however little that is |

Claims are permissionless, and signatures are public once validators submit them. Whoever sends the claim transaction therefore decides how much gas the executor gets on the last two routes, including for someone else's message.

For token transfers the executor is an Omnibridge mediator. The mediator delivers the tokens and, for transfers "and call", calls a receiver contract. One example is a WETH-to-ETH unwrap, where the receiver unwraps WETH and sends ETH to the user. For most receivers the mediator ignores a failed callback and returns successfully.

## The issue

**A caller can starve the receiver while the message is recorded as delivered.** If the mediator gets enough gas to finish but the receiver's callback runs out, then:

1. the callback fails and the mediator ignores it;
2. the mediator call succeeds, so the AMB marks the message as relayed with status `true`;
3. the tokens stay in the receiver contract. The message cannot be claimed again or refunded, and only the receiver's owner can recover the funds by hand.

The `safe…` functions revert when the executor call fails, but here the executor call does not fail, so they give no protection.

**Raising the header gas limit does not help on its own.** The two routes above ignore the header gas limit entirely. A higher limit protects only `executeSignatures`.

**Why it matters now.** Glamsterdam (EIP-8037 and EIP-8038) makes creating state much more expensive: new storage slots, new accounts and deployed code. Receiver callbacks that create state need more gas than before, and the gas limits signed into messages today become too small for some of them.

- Measured in mainnet fork tests under Glamsterdam rules, the WETH-to-ETH unwrap callback needs up to 635,666 gas when the user is an EIP-7702 account. WETH-to-ETH messages carry 600,000.
- With the current AMB, such a claim is stranded when `_gas` is between 480,710 and 635,718, or when an auto-gas claim is sent with between 1,041,662 and 1,206,748 transaction gas.

Because claims are permissionless, this does not need a careless relayer: anyone can strand another user's withdrawal on purpose by choosing the gas.

## The fix

The Foreign AMB now treats the signed header gas limit as a **minimum** on every claim route. A caller can add gas, never take it away.

| Claim function                          | Before                               | After                                                          |
| --------------------------------------- | ------------------------------------ | -------------------------------------------------------------- |
| `executeSignatures`                     | Executor gets exactly the header gas | Unchanged                                                      |
| `safeExecuteSignaturesWithGasLimit`     | Any `_gas` accepted                  | Reverts if `_gas` < header gas limit                           |
| `safeExecuteSignaturesWithAutoGasLimit` | Forwards whatever is left            | Reverts unless the gas it forwards covers the header gas limit |

A reverted claim records nothing: the message stays claimable, and anyone can send it again with more gas.

### Code

`safeExecuteSignaturesWithGasLimit` reads the header gas limit and rejects a lower `_gas`. Both the chosen gas and the header gas are passed down:

```diff
-        (msgId, sender, executor, , dataType, chainIds, data) = ArbitraryMessage.unpackData(_data);
+        (msgId, sender, executor, gasLimit, dataType, chainIds, data) = ArbitraryMessage.unpackData(_data);
+
+        require(_gas >= gasLimit);

-        _executeMessage(keccak256(abi.encodePacked(_data)), msgId, sender, executor, _gas, dataType, chainIds, data);
+        _executeMessage(keccak256(abi.encodePacked(_data)), msgId, sender, executor, _gas, gasLimit, dataType, chainIds, data);
```

`_executeMessage` and `processMessage` take the header gas as a new `minGasLimit` argument. `executeSignatures` passes the header gas as both values.

In `MessageProcessor._passMessage`, the check just before the call to the executor now also covers auto gas:

```diff
-        require(_gas == 0xffffffff || (gasleft() * 63) / 64 > _gas);
+        require((gasleft() * 63) / 64 > (_gas == 0xffffffff ? _minGas : _gas));

         bool status = _contract.call.gas(_gas)(_data);
```

A call forwards at most 63/64 of the remaining gas (EIP-150). The old check skipped auto gas entirely; the new one requires the forwarded gas to exceed the header gas limit. For a fixed `_gas` the check is unchanged.

### Why the fix belongs in the AMB

- One check in the Foreign AMB protects every receiver on every claim route. Mediators need no list of receivers and no per-receiver logic.
- The Home AMB on Gnosis needs no upgrade. There, only validators execute messages, and they always forward exactly the header gas limit. `BasicHomeAMB.sol` changes only because it shares `processMessage`: it passes the header gas as both arguments, which keeps its behaviour identical.
- A header gas limit can never be `0xffffffff`, because senders are capped by `maxGasPerTx`. The auto-gas branch is therefore only reachable through `safeExecuteSignaturesWithAutoGasLimit`.

### What the fix does not do

- **It cannot protect a message whose header gas limit is itself too small.** The AMB guarantees the receiver the signed amount, nothing more. Messages already signed with limits too low for Glamsterdam must be claimed before the fork.
- **It does not raise any gas limit.** The limits that messages carry must be raised separately (next section).

## Gas limits raised with the upgrade

The fix guarantees the header gas limit; these changes make that limit large enough after Glamsterdam. Gas used does not change, only the gas reserved for each message.

| Chain    | Contract                                                                  | Parameter                                                                         | Now       | New       |
| -------- | ------------------------------------------------------------------------- | --------------------------------------------------------------------------------- | --------- | --------- |
| Gnosis   | Home AMB `0x75Df5AF045d91108662D8080fD1FEFAd6aA0bb59`                     | `maxGasPerTx` (cap for Gnosis → Ethereum messages)                                | 2,000,000 | 5,000,000 |
| Gnosis   | Omnibridge gas limit manager `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED` | limit for `handleNativeTokensAndCall` (`0x867f7a4d`), used by WETH-to-ETH unwraps | 600,000   | 1,000,000 |
| Ethereum | Foreign AMB `0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e`                  | `maxGasPerTx` (cap for Ethereum → Gnosis messages)                                | 4,000,000 | 5,000,000 |

Each `maxGasPerTx` must be raised before the limits below it, because the setters refuse values above the cap. The Omnibridge mediators are upgraded at the same time for a separate Glamsterdam issue (new token deployment), which raises further limits on the gas limit manager and the Ethereum mediator; that work is outside this repository.

With the 1,000,000 limit and the fix together, the mainnet fork tests under Glamsterdam rules found no strandable WETH-to-ETH claim, for regular accounts, EIP-7702 accounts and contract recipients. Below 1,000,000 a chosen `_gas` reverts; an auto-gas claim reverts below 1,590,547 transaction gas and pays above it.

## Upgrade procedure

All steps happen before the Glamsterdam fork.

1. **Deploy** the new `ForeignAMB` implementation from `feat/glamsterdam` (solc 0.4.24, optimizer on).
2. **Clear old messages.** Every Gnosis → Ethereum message signed with the old 600,000 limit must be claimed on Ethereum before the fork. Claiming is permissionless, so the bridge operator claims whatever users have not.
3. **Raise the gas limits** in the table above.
4. **Upgrade** from the Ethereum Safe: `upgradeTo(7, <new implementation>)` on the Foreign AMB proxy.

- Step 3 & 4 happens within a batch Safe tx.

The upgrade changes no storage layout and keeps all configuration (owner, validator set, chain ids, limits) and replay protection.

## Impact on relayers and integrators

| If you…                                            | What changes                                                     | What to do                                                                                |
| -------------------------------------------------- | ---------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| Claim with `executeSignatures`                     | Nothing in the AMB; WETH-to-ETH messages now carry 1,000,000 gas | Set the transaction gas limit to about 1.05M or more for unwraps                          |
| Claim with `safeExecuteSignaturesWithGasLimit`     | `_gas` below the header gas limit reverts                        | Pass `_gas` ≥ the message's header gas limit                                              |
| Claim with `safeExecuteSignaturesWithAutoGasLimit` | Reverts unless the executor gets at least the header gas limit   | Send about 1.6M or more transaction gas for a 1M message; on revert, send again with more |
| Estimate gas for claims                            | Estimates made before the fork are too low after it              | Estimate under Glamsterdam rules and keep a margin                                        |

Bridge users only need to claim pending Gnosis → Ethereum withdrawals before the fork. After the upgrade, a WETH-to-ETH claim either pays out or fails visibly and can be sent again; it can no longer be recorded as delivered while the funds stay behind.

## Tests

Foundry tests live in `test-foundry/`, outside `test/`, so the Truffle suite does not try to compile them. Initialise submodules recursively first (`git submodule update --init --recursive`).

| File                                       | What it checks                                                                                                                                                                                                |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `test-foundry/ForeignAMBHeaderGas.t.sol`   | Unit tests on a freshly deployed `ForeignAMB`: each claim route against the header gas limit, plus a fuzz test that an auto-gas claim never starves the executor                                              |
| `test-foundry/ForeignAMBUpgradeFork.t.sol` | Mainnet fork: upgrades the live proxy through the Ethereum Safe and checks configuration and replay protection survive; shows the live AMB strands a receiver and the upgraded AMB never does, on every route |

```sh
forge test --match-path test-foundry/ForeignAMBHeaderGas.t.sol
RPC_MAINNET=<url> forge test --match-path test-foundry/ForeignAMBUpgradeFork.t.sol
```

The fork test models a receiver whose callback needs 900,000 gas, behind a mediator that ignores failed callbacks, with a 1,000,000 header gas limit. It runs under the EVM rules Foundry currently ships, not Glamsterdam's, so its numbers differ from the figures above:

| Auto-gas claim, transaction gas | Live AMB                                    | Upgraded AMB |
| ------------------------------- | ------------------------------------------- | ------------ |
| below 163,000                   | reverts                                     | reverts      |
| 163,000 – 1,047,000             | **recorded as delivered, receiver starved** | reverts      |
| 1,048,000 – 1,155,000           | delivers                                    | reverts      |
| 1,156,000 and above             | delivers                                    | delivers     |
