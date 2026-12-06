# Fhenix CoFHE notes

The play counters use [Fhenix CoFHE](https://cofhe-docs.fhenix.zone) encrypted integers. These findings were checked against the docs and the installed package (`@fhenixprotocol/cofhe-contracts/FHE.sol`).

These were checked against the docs and the installed package (`node_modules/@fhenixprotocol/cofhe-contracts/FHE.sol`).

| Topic | Finding | Source |
|---|---|---|
| Versions | cofhe-contracts 1.0.0 with `@cofhe/*` 0.8.0. The Foundry plugin requires OZ 5.4.0. | [compatibility](https://cofhe-docs.fhenix.zone/cofhe/get-started/introduction/compatibility.md) |
| Inputs | `externalEuint32` + `bytes inputProof` → `FHE.asEuint32(x, proof)`. There is also a batch form, `FHE.asEuint32s(externalEuint32[], bytes)`, where one signature covers the whole batch. Inputs are bound to the consuming contract and to the sender (`msg.sender`). | [inputs](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/inputs.md), FHE.sol |
| Contract → contract | Pass values as `sharedEuint32`: `FHE.shareEuint32(v, receiver)` on one side, `FHE.receiveEuint32Param(shared)` on the other. A bare `euint32` parameter is the unsafe old pattern. | [inputs](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/inputs.md) |
| Decryption | `FHE.decrypt` has been removed. Use `allowPublic`, then off-chain `decryptForTx`, then `FHE.verifyDecryptResult` or `publishDecryptResult`. The docs table says `verifyDecryptResult` **reverts** on a bad signature and `verifyDecryptResultSafe` returns false. Both are declared `returns (bool)`. The contracts use the `Safe` variant with a custom error. | [decryption](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/decryption-operations.md) |
| `FHE.sub` | **Exists** (`sub(euint32, euint32)` in FHE.sol 1.0.0, also used in the inputs docs). No add-then-reset workaround is needed. | FHE.sol, [inputs](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/inputs.md) |
| ACL | `allowThis`, `allow`, `allowPublic`. A new handle after each op needs a new `allowThis`. | [ACL](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/access-control.md) |
| Branching | You cannot branch on an `ebool`, so `FHE.select` is used. The contract branches only on the **verified plaintext** of `reached`. | [conditions](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/conditions.md) |
| Foundry mocks | `CofheTest` / `CofheClient` from `@cofhe/foundry-plugin` (official). They need `code_size_limit` raised (test only) and the `hardhat/` → forge-std remapping. | [foundry plugin](https://cofhe-docs.fhenix.zone/cofhe/client-sdk/foundry-plugin/getting-started.md), [reference](https://cofhe-docs.fhenix.zone/cofhe/client-sdk/reference/foundry-reference.md), [testing](https://cofhe-docs.fhenix.zone/cofhe/client-sdk/foundry-plugin/testing.md) |

## Design choices

- `submitBatch` takes an extra `batchId`, which must equal `nextBatchId` so the same batch cannot be submitted twice. Rule ids must be strictly increasing, which blocks duplicates.
- Increments are clamped on-chain with `FHE.min`. This is an encrypted per-rule, per-batch cap. A per-device daily cap belongs to Mode A.
- `settle(ruleId, reached, signature)` takes no `bytes32` handle. The contract keeps the pending handle itself, so a keeper cannot point it at a different ciphertext.
- When a triggered buy is skipped, the counter is **not** rolled over. The plays carry into the next settle.
- Mode A `submitPlay` (on-chain zk verifier, per-key daily cap, nonce set) is **not implemented**. Only its P-256 building block is (`P256Verifier`, `checkDeviceSignature`).

---
[← Back to README](../README.md)
