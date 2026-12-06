// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TrackToken
/// @notice ERC-20 "copies" of one TVX Music track. The full, fixed supply is minted once, at
///         construction, to the track's bonding curve. There is no mint or burn function, so the
///         supply can never change after deployment.
/// @dev 18 decimals: 1e18 base units = 1 copy. Fractional copies are allowed so that any USDC
///      amount can buy an exact position on the curve; the app shows whole/decimal copies.
contract TrackToken is ERC20 {
    /// @notice The TVX track id this token represents (off-chain catalogue id).
    uint256 public immutable trackId;

    /// @notice The bonding curve that received the full supply.
    address public immutable curve;

    /// @param name_ ERC-20 name, e.g. "TVX Copy: <track title>".
    /// @param symbol_ ERC-20 symbol.
    /// @param trackId_ Off-chain track id.
    /// @param supply_ Fixed total supply in base units (1e18 = 1 copy).
    /// @param curve_ Recipient of the entire supply (the TrackCurve).
    constructor(string memory name_, string memory symbol_, uint256 trackId_, uint256 supply_, address curve_)
        ERC20(name_, symbol_)
    {
        trackId = trackId_;
        curve = curve_;
        _mint(curve_, supply_);
    }
}
