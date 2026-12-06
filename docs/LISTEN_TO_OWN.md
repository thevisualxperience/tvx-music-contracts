# Listen to own

A fan deposits USDC and sets a rule: after every `n` plays, spend `amount` on copies, up to `cap` in total, never above `maxPrice`. Play counts stay encrypted. Code: [`ListenEscrow.sol`](../src/ListenEscrow.sol), [`PlayRegistry.sol`](../src/PlayRegistry.sol).

The current version uses **Mode B**: a trusted relayer verifies plays off-chain and submits them encrypted. **Mode A** (devices sign each play, verified onchain) is planned; only its P-256 building block exists today.

## Flow

1. **Enrol.** The attestation service calls `PlayRegistry.registerKey(user, keccak256(x‖y), tier, x, y)`. The guardian can call `suspendKey`.
2. **Rule.** The user approves USDC, then calls `ListenEscrow.setRule(trackId, n, amount, cap, maxPrice)`.
   - The full `cap` is deposited.
   - The counter starts as `FHE.asEuint32(0)`, with `allowThis` and `allow(user)` (so the user can `decryptForView` their progress).
3. **Batch.** The relayer checks each play off-chain. On a schedule it encrypts one value per enrolled rule (the real count, or 0) in a single `encryptInputs([...]).setConsumingContract(registry)` call, so all values share one proof. Then it calls `submitBatch(batchId, ruleIds, inc[], inputProof)`. The registry:
   - converts the inputs with `FHE.asEuint32s(inc, proof)`;
   - clamps each one with `FHE.min(inc, maxIncrementPerBatch)`;
   - hands each to the escrow with `FHE.shareEuint32` → `FHE.receiveEuint32Param`;
   - emits one `BatchSubmitted(batchId, count)`, with no per-rule events.

   Listeners and non-listeners get the same kind of update.
4. **Check.** The keeper calls `requestCheck(ruleId)`. This computes `reached = FHE.gte(count, n)`, calls `allowThis` and `allowPublic`, and emits the handle.
5. **Decrypt off-chain.** `client.decryptForTx(handle).withoutACP().execute()` returns `(value, signature)`.
6. **Settle.** The keeper calls `settle(ruleId, value, signature)`. The contract checks the result with `FHE.verifyDecryptResultSafe` and clears the pending check, so it cannot be replayed. If `reached` is true:
   - It buys `min(amount, cap - spent)` with `minCopies = spend*1e18/maxPrice`. Copies go to the user.
   - If the buy succeeds, it rolls the counter over: `count = FHE.select(reached, FHE.sub(count, n), count)`.
   - If the price is above `maxPrice`, the per-track daily cap is hit, or the curve rejects the buy (for example the wallet cap), the buy is **skipped**. The money and the plays both stay.
   - When the remaining budget is below `amount`, the rule completes and the rest is refunded.
7. **Cancel.** `cancel(ruleId)` refunds `cap - spent` at any time. Copies already bought stay with the user.

---
[← Back to README](../README.md)
