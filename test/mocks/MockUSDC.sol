// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title MockUSDC
/// @notice TEST ONLY. 6-decimal ERC-20 with an open mint. Lives under test/ so it is never part of
///         a deployment; on Arbitrum Sepolia use Circle's test USDC instead.
contract MockUSDC is ERC20 {
    constructor() ERC20("Mock USDC", "mUSDC") {}

    /// @notice USDC uses 6 decimals.
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @notice Mint any amount to any address (tests only).
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
