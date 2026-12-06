# Security

> Testnet v0.1. **Not audited.** Do not use with real funds.

## Test coverage

73 tests pass (`forge test`):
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

## Known limits and trust assumptions
- **Real CoFHE behaviour.** The mocks compute in plaintext and decrypt synchronously. Gas, latency of the real Teecryptor, and ciphertext-handle limits per transaction have not been measured. Gas for a 100-rule batch still needs to be measured on Arbitrum Sepolia.
- **The P-256 test uses a stand-in.** It is a mock at `0x100` built on OZ `P256.verifySolidity`, which rejects high-s signatures. The real precompile accepts them. The live precompile has been confirmed on Arbitrum Sepolia but is not exercised by these tests.
- **Trust in the operator.** The relayer decides the real counts (Mode B, by design), and the keeper chooses when to settle. A compromised relayer can add up to `maxIncrementPerBatch` plays per rule per batch. The damage is bounded: it only spends that user's own escrow, at `maxPrice` or better.
- **Front-running.** The buy size and `maxPrice` are public, and the settle transaction sits in the mempool. A searcher can push the price up to `maxPrice` first. Keep `maxPrice` tight.
- **Wallet cap is incomplete.** It is checked only on curve buys. Plain ERC-20 transfers can move holdings past it.
- **Not audited.** Testnet only.

## Reporting a vulnerability

Please email [info@thevisualxperience.com](mailto:info@thevisualxperience.com) rather than opening a public issue.

---
[← Back to README](../README.md)
