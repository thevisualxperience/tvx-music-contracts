# Bonding curve

Each track has one linear bonding curve, priced in USDC (6 decimals). Code: [`src/TrackCurve.sol`](../src/TrackCurve.sol).

## Formula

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
- Buy output is the floor estimate minus 1 base unit. This is proven to be ≤ the exact real solution (see `_copiesForUsdc` in `TrackCurve.sol`).
- Sell output rounds down.
- Fees round up.

So `reserve >= cost(0, sold)` always holds, and every holder can always sell back. Fuzz tests check this.

**Overflow:** the constructor enforces bounds: `p0 ≤ 1e9`, `1e12 ≤ slope ≤ 1e30`, `supply ≤ 1e30`, and `maxTradeUsdc ≤ 1e12`. With these, every intermediate value stays below ~1e66, and `Math.mulDiv` does the 512-bit products.

**Price manipulation:** `sold` and `reserve` are tracked in storage, so USDC or tokens donated to the curve do not move the price.

**Example (used in tests):** `p0 = 10_000` ($0.01), `slope = 1e18` (+$0.000001 per copy), 1M copies, 1% fee.
- The first 1,000 copies cost $10.50.
- The last copy costs about $1.01.

---
[← Back to README](../README.md)
