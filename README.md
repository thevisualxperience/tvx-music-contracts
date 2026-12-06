# TVX Music contracts (testnet v0.1)

Foundry project for **Arbitrum Sepolia (chain 421614)**. Nothing here is deployed yet.
Part of TVX Music by The Visual Experience (https://thevisualxperience.com).

## Quick start

```bash
cd contracts
npm ci                                   # pinned Solidity deps into node_modules/
~/.foundry/bin/forge build
~/.foundry/bin/forge test                # 73 tests
~/.foundry/bin/forge build --sizes       # production contracts must stay < 24 KB
```

Pinned dependencies (`package.json`, exact versions):

| Package | Version |
|---|---|
| `@fhenixprotocol/cofhe-contracts` | 1.0.0 |
| `@cofhe/foundry-plugin` | 0.8.0 |
| `@cofhe/mock-contracts` | 0.8.0 |
| `@openzeppelin/contracts` | 5.4.0 (the version the plugin requires) |
| `forge-std` | git `c0f966c` (the commit the plugin uses) |

Compiler: solc 0.8.25, EVM cancun, as the Fhenix Foundry docs ask.

## Contracts

| File | What it does |
|---|---|
| `src/TrackToken.sol` | ERC-20 "copies" for one track. 18 decimals. Its fixed supply is minted once, to the curve. It has no mint or burn function. |
| `src/TrackCurve.sol` | One linear bonding curve per track, priced in USDC (6 decimals). Has `buy`/`buyFor`/`sell` with slippage limits, a per-trade cap, a per-wallet cap, a fee to the treasury, pause, and events. |
| `src/TrackFactory.sol` | Owner-only. Creates the token and curve for a track id, once per id. |
| `src/ListenEscrow.sol` | Listen-to-own escrow. Holds the user's USDC and their rules. Each rule has an encrypted play counter (`euint32`). The keeper runs the check and settle steps, which buy on the curve with a `maxPrice` limit. |
| `src/PlayRegistry.sol` | Mode B `submitBatch` (relayer only, encrypted increments). Also the device-key registry (`registerKey` / `suspendKey`) and `checkDeviceSignature` for Mode A. |
| `src/libraries/P256Verifier.sol` | Wrapper for the P-256 precompile at `0x100` (RIP-7212 / EIP-7951). |
| `test/mocks/MockUSDC.sol` | **Test only.** 6-decimal ERC-20 that anyone can mint. |
| `script/Deploy.s.sol` | Deploy skeleton. It has not been run. |

## Curve formula

`x` is the number of copies sold, in base units (1e18 = 1 copy). Prices are in USDC base units (1e-6 USD) per whole copy.

```
price(x)   = p0 + slope * x / 1e36                      (slope/1e18 = price rise per copy sold)
cost(a, b) = (b - a) * (2e36*p0 + slope*(a + b)) / 2e54  (integral of price; one mulDiv, one rounding)
buy:  d = sqrt(B^2 + Q) - B - 1,  B = p0*1e36/slope + a,  Q = 2e54*C/slope   (C = USDC after fee)
```

**Why linear:**
1. Price can be shown in dollars and explained in one sentence: "+$0.000001 per copy sold".
2. The cost integral is a closed-form quadratic, so a buy needs one integer `sqrt`. An exponential curve needs `exp`/`ln` approximations, which add rounding risk.
3. Early backers get a predictable advantage that has a ceiling. On an exponential curve, late prices explode.

**Rounding always favours the reserve:**
- Buy output is the floor estimate minus 1 base unit. This is proven to be ≤ the exact real solution (see `_copiesForUsdc`).
- Sell output rounds down.
- Fees round up.

So `reserve >= cost(0, sold)` always holds, and every holder can always sell back. Fuzz tests check this.

**Overflow:** the constructor enforces bounds: `p0 ≤ 1e9`, `1e12 ≤ slope ≤ 1e30`, `supply ≤ 1e30`, and `maxTradeUsdc ≤ 1e12`. With these, every intermediate value stays below ~1e66, and `Math.mulDiv` does the 512-bit products.

**Price manipulation:** `sold` and `reserve` are tracked in storage, so USDC or tokens donated to the curve do not move the price.

**Example (used in tests):** `p0 = 10_000` ($0.01), `slope = 1e18` (+$0.000001 per copy), 1M copies, 1% fee.
- The first 1,000 copies cost $10.50.
- The last copy costs about $1.01.

## Mode B flow (what the code does)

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

## Fhenix CoFHE API findings

These were checked against the docs and the installed package (`node_modules/@fhenixprotocol/cofhe-contracts/FHE.sol`).

| Topic | Finding | Source |
|---|---|---|
| Versions | cofhe-contracts 1.0.0 with `@cofhe/*` 0.8.0. The Foundry plugin requires OZ 5.4.0. | [compatibility](https://cofhe-docs.fhenix.zone/cofhe/get-started/introduction/compatibility.md) |
| Inputs | `externalEuint32` + `bytes inputProof` → `FHE.asEuint32(x, proof)`. There is also a batch form, `FHE.asEuint32s(externalEuint32[], bytes)`, where one signature covers the whole batch. Inputs are bound to the consuming contract and to the sender (`msg.sender`). | [inputs](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/inputs.md), FHE.sol |
| Contract → contract | Pass values as `sharedEuint32`: `FHE.shareEuint32(v, receiver)` on one side, `FHE.receiveEuint32Param(shared)` on the other. A bare `euint32` parameter is the unsafe old pattern. | [inputs](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/inputs.md) |
| Decryption | `FHE.decrypt` has been removed. Use `allowPublic`, then off-chain `decryptForTx`, then `FHE.verifyDecryptResult` or `publishDecryptResult`. The docs table says `verifyDecryptResult` **reverts** on a bad signature and `verifyDecryptResultSafe` returns false. Both are declared `returns (bool)`. I use the `Safe` variant with a custom error. | [decryption](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/decryption-operations.md) |
| `FHE.sub` | **Exists** (`sub(euint32, euint32)` in FHE.sol 1.0.0, also used in the inputs docs). No add-then-reset workaround is needed. | FHE.sol, [inputs](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/inputs.md) |
| ACL | `allowThis`, `allow`, `allowPublic`. A new handle after each op needs a new `allowThis`. | [ACL](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/access-control.md) |
| Branching | You cannot branch on an `ebool`, so `FHE.select` is used. The contract branches only on the **verified plaintext** of `reached`. | [conditions](https://cofhe-docs.fhenix.zone/cofhe/fhe-library/core-concepts/conditions.md) |
| Foundry mocks | `CofheTest` / `CofheClient` from `@cofhe/foundry-plugin` (official). They need `code_size_limit` raised (test only) and the `hardhat/` → forge-std remapping. | [foundry plugin](https://cofhe-docs.fhenix.zone/cofhe/client-sdk/foundry-plugin/getting-started.md), [reference](https://cofhe-docs.fhenix.zone/cofhe/client-sdk/reference/foundry-reference.md), [testing](https://cofhe-docs.fhenix.zone/cofhe/client-sdk/foundry-plugin/testing.md) |

### Deviations from the spec sketch (section 9)

- `submitBatch` takes an extra `batchId`, which must equal `nextBatchId` so the same batch cannot be submitted twice. Rule ids must be strictly increasing, which blocks duplicates.
- Increments are clamped on-chain with `FHE.min`. This is an encrypted per-rule, per-batch cap; the spec's per-key daily cap is a Mode A idea.
- `settle(ruleId, reached, signature)` takes no `bytes32` handle. The contract keeps the pending handle itself, so a keeper cannot point it at a different ciphertext.
- When a triggered buy is skipped, the counter is **not** rolled over. The plays carry into the next settle. The spec left this open.
- Mode A `submitPlay` (on-chain zk verifier, per-key daily cap, nonce set) is **not implemented**. Only its P-256 building block is (`P256Verifier`, `checkDeviceSignature`).

## Tested vs untested

**Tested (`forge test`, 73 passing):**
- Curve math:
  - hand-computed costs;
  - buy, sell, and round trip;
  - fee rounding and the zero-fee case;
  - slippage on buy and sell;
  - trade cap, wallet cap, supply limit;
  - pause, donations ignored, `buyFor`, events, owner-only admin.
- Curve fuzz (1,000 runs each):
  - a buy never overpays and is within 3 base units of optimal;
  - a round trip never makes a profit;
  - solvency: arbitrary buys, then everyone sells everything;
  - quote equals execution.
- Factory: create, duplicate id, owner only, parameter bounds, event, treasury.
- Escrow and registry **on the official CoFHE mocks**:
  - rule lifecycle and cancel refunds;
  - batch increments for listeners and non-listeners (both handles change);
  - clamping, accumulation, batch-id sequencing, duplicate ids, length checks;
  - inputs signed for another sender are rejected;
  - cancelled rules are skipped inside a batch;
  - the user can `decryptForView` their own counter;
  - not reached → no buy; reached → buy, and the counter rolls over;
  - the 10th play triggers a buy;
  - cap spent → the rule completes and the rest is refunded;
  - price above max, curve rejection, and the daily track cap all skip correctly;
  - a wrong plaintext, a signature for another handle, and a replay are all rejected;
  - relayer, keeper, registry, and owner access control.
- P-256: valid and invalid signatures, wrong key, no precompile (returns false), fuzz. Also key registry and suspension.

**Untested or risky:**
- **Real CoFHE behaviour.** The mocks compute in plaintext and decrypt synchronously. Gas, latency of the real Teecryptor, and ciphertext-handle limits per transaction have not been measured. Spec spikes 3 and 4 (100-rule batch gas) still need a run on Arbitrum Sepolia.
- **The P-256 test uses a stand-in.** It is a mock at `0x100` built on OZ `P256.verifySolidity`, which rejects high-s signatures. The real precompile accepts them. The live precompile was confirmed separately (spec F7) but is not exercised here.
- **Trust in the operator.** The relayer decides the real counts (Mode B, by design), and the keeper chooses when to settle. A compromised relayer can add up to `maxIncrementPerBatch` plays per rule per batch. The damage is bounded: it only spends that user's own escrow, at `maxPrice` or better.
- **Front-running.** The buy size and `maxPrice` are public, and the settle transaction sits in the mempool. A searcher can push the price up to `maxPrice` first. Keep `maxPrice` tight.
- **Wallet cap is incomplete.** It is checked only on curve buys. Plain ERC-20 transfers can move holdings past it.
- **Not audited.** Testnet only.

## Deploy to Arbitrum Sepolia (later; not done)

1. Get test ETH from <https://www.alchemy.com/faucets/arbitrum-sepolia> or <https://faucets.chain.link/arbitrum-sepolia>.
2. Get test USDC from Circle's faucet: <https://faucet.circle.com> (docs: <https://developers.circle.com/wallets/developer-console-faucet>). The USDC contract on Arbitrum Sepolia is `0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d` (checked 2026-11-20 on [Circle addresses](https://developers.circle.com/stablecoins/usdc-contract-addresses)).
3. `cp .env.example .env` and fill in the role addresses. **No private keys in files.**
4. Import the deployer into an encrypted keystore: `cast wallet import tvx-deployer --interactive`.
5. Dry run:

   ```bash
   forge script script/Deploy.s.sol --rpc-url arbitrum_sepolia --account tvx-deployer
   ```

6. Deploy:

   ```bash
   forge script script/Deploy.s.sol --rpc-url arbitrum_sepolia --account tvx-deployer --broadcast
   ```

   The script refuses any chain other than 421614.
7. Create tracks with `factory.createTrack(trackId, name, symbol, params)` from the owner account.
