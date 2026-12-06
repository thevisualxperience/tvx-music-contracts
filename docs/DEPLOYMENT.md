# Deployment

The contracts are not deployed yet. These are the steps for Arbitrum Sepolia (chain 421614).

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

---
[← Back to README](../README.md)
