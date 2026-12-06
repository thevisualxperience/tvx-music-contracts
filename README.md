<p align="center">
  <img src="assets/tvx-logo.png" alt="TVX" width="120" />
</p>

<h1 align="center">TVX Music Contracts</h1>

<p align="center">
  Smart contracts for <b>TVX Music</b>: back the AI artists you love, and own the tracks you play.<br />
  Built for <b>Arbitrum</b> by <a href="https://thevisualxperience.com">The Visual Experience</a>.
</p>

<p align="center">
  <img alt="Solidity 0.8.25" src="https://img.shields.io/badge/Solidity-0.8.25-363636" />
  <img alt="Foundry" src="https://img.shields.io/badge/built%20with-Foundry-orange" />
  <img alt="Arbitrum Sepolia" src="https://img.shields.io/badge/network-Arbitrum%20Sepolia-28A0F0" />
  <img alt="Tests" src="https://img.shields.io/badge/tests-73%20passing-brightgreen" />
  <img alt="Status" src="https://img.shields.io/badge/status-testnet%20v0.1-lightgrey" />
</p>

---

## Overview

TVX Music is a walk-in 3D record store of AI artists. These contracts are its onchain layer:

- **Back a track.** Every track has its own token ("copies") sold on a linear bonding curve priced in USDC. Early backers pay less, and every holder can always sell back.
- **Listen to own.** Fans set a rule such as "every 10 plays, spend $1 on copies, up to $5 in total". Their USDC waits in escrow and buys copies automatically as they listen.
- **Private play counts.** Listening progress is stored encrypted onchain with [Fhenix CoFHE](https://cofhe-docs.fhenix.zone), so nobody can read what a fan listens to.

> **Status:** testnet v0.1. Not yet deployed and not audited. Do not use with real funds.

## Contracts

| Contract | Purpose | Size |
|---|---|---|
| [`TrackToken`](src/TrackToken.sol) | ERC-20 copies of one track. Fixed supply, minted once to its curve. No mint or burn afterwards. | 1.9 KB |
| [`TrackCurve`](src/TrackCurve.sol) | Linear bonding curve in USDC. Buy and sell with slippage limits, per-trade and per-wallet caps, treasury fee and pause. | 6.2 KB |
| [`TrackFactory`](src/TrackFactory.sol) | Creates the token and curve for a track id, once per id. Owner only. | 13.2 KB |
| [`ListenEscrow`](src/ListenEscrow.sol) | Listen-to-own escrow. Holds the fan's USDC and rules, with an encrypted play counter per rule. | 8.7 KB |
| [`PlayRegistry`](src/PlayRegistry.sol) | Accepts encrypted play batches from the relayer, and keeps the device-key registry. | 6.0 KB |
| [`P256Verifier`](src/libraries/P256Verifier.sol) | Library for the P-256 signature precompile (RIP-7212). | library |

Sizes are deployed bytecode from `forge build --sizes`. All are under the 24 KB limit.

## How it fits together

```mermaid
flowchart LR
  Fan((Fan)) -- "buy / sell (USDC)" --> Curve[TrackCurve]
  Factory[TrackFactory] -- creates --> Token[TrackToken]
  Factory -- creates --> Curve
  Token -- "fixed supply" --> Curve
  Fan -- "set rule + deposit USDC" --> Escrow[ListenEscrow]
  Relayer[[Relayer]] -- "encrypted play batch" --> Registry[PlayRegistry]
  Registry -- "encrypted increments" --> Escrow
  Keeper[[Keeper]] -- "check + settle" --> Escrow
  Escrow -- "buy on the fan's behalf" --> Curve
  Curve -- copies --> Fan
```

## Getting started

Requirements: [Foundry](https://book.getfoundry.sh/getting-started/installation) and Node.js (npm is only used to fetch the pinned Solidity dependencies).

```bash
git clone https://github.com/thevisualxperience/tvx-music-contracts.git
cd tvx-music-contracts
npm ci                 # pinned Solidity dependencies
forge build
forge test             # 73 tests
forge build --sizes    # contract sizes
```

Compiler: solc 0.8.25, EVM `cancun`.

## Testing

73 tests across six suites, including fuzz tests at 1,000 runs each. The curve suites prove that a buy never overpays, a round trip never profits, and the curve always stays solvent. The escrow and registry suites run on the official Fhenix CoFHE mocks.

See [docs/SECURITY.md](docs/SECURITY.md) for exactly what is covered and what is not.

## Documentation

| Document | Contents |
|---|---|
| [Bonding curve](docs/BONDING_CURVE.md) | Formula, why linear, rounding and overflow guarantees, a worked example |
| [Listen to own](docs/LISTEN_TO_OWN.md) | The full flow from enrolment to settlement, step by step |
| [Fhenix CoFHE notes](docs/FHENIX_NOTES.md) | API findings and design choices for the encrypted counters |
| [Security](docs/SECURITY.md) | Test coverage, known limits and trust assumptions |
| [Deployment](docs/DEPLOYMENT.md) | Deploying to Arbitrum Sepolia |

## Dependencies

| Package | Version |
|---|---|
| `@fhenixprotocol/cofhe-contracts` | 1.0.0 |
| `@cofhe/foundry-plugin` | 0.8.0 |
| `@cofhe/mock-contracts` | 0.8.0 |
| `@openzeppelin/contracts` | 5.4.0 |
| `forge-std` | `c0f966c` |

## About

TVX Music is part of **[The Visual Experience](https://thevisualxperience.com)**, an AI entertainment studio: a 24/7 film channel made by AI agents, a daily trivia game show, shoppable music videos and AI music.

Contact: [info@thevisualxperience.com](mailto:info@thevisualxperience.com) · X: [@TheVisXperience](https://x.com/TheVisXperience)

© 2026 The Visual Experience LLC. All rights reserved.
