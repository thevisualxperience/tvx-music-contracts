// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {TrackCurve} from "./TrackCurve.sol";
import {TrackToken} from "./TrackToken.sol";

/// @title TrackFactory
/// @notice Owner-controlled registry that creates one TrackToken + TrackCurve pair per track id.
/// @dev The curve deploys its own token and receives the whole supply in the token constructor.
///      Each curve's admin is set to this factory's owner at creation time (a later factory
///      ownership transfer does not move existing curves; transfer those individually).
contract TrackFactory is Ownable2Step {
    /// @notice USDC used by every curve created by this factory.
    IERC20 public immutable usdc;
    /// @notice Fee recipient given to new curves.
    address public treasury;

    /// @notice trackId => curve (zero if not created).
    mapping(uint256 => TrackCurve) public curveOf;
    /// @notice trackId => token (zero if not created).
    mapping(uint256 => TrackToken) public tokenOf;
    /// @notice All track ids in creation order (for indexers without event history).
    uint256[] public trackIds;

    /// @notice Emitted when a track market is created.
    event TrackCreated(
        uint256 indexed trackId,
        address indexed curve,
        address indexed token,
        string name,
        string symbol,
        uint256 p0,
        uint256 slope,
        uint256 supply,
        uint16 feeBps
    );
    /// @notice Emitted when the default treasury for new curves changes.
    event TreasuryUpdated(address treasury);

    error ZeroAddress();
    error TrackExists(uint256 trackId);

    /// @param initialOwner Factory owner (also becomes admin of each new curve).
    /// @param usdc_ USDC token address (Circle test USDC on Arbitrum Sepolia; MockUSDC in tests).
    /// @param treasury_ Fee recipient for new curves.
    constructor(address initialOwner, IERC20 usdc_, address treasury_) Ownable(initialOwner) {
        if (address(usdc_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        usdc = usdc_;
        treasury = treasury_;
    }

    /// @notice Create the token and curve for `trackId`. Owner only; one market per track id.
    /// @return curve The new curve.
    function createTrack(uint256 trackId, string calldata name, string calldata symbol, TrackCurve.CurveParams calldata params)
        external
        onlyOwner
        returns (TrackCurve curve)
    {
        if (address(curveOf[trackId]) != address(0)) revert TrackExists(trackId);
        curve = new TrackCurve(owner(), usdc, treasury, trackId, name, symbol, params);
        TrackToken token = curve.token();
        curveOf[trackId] = curve;
        tokenOf[trackId] = token;
        trackIds.push(trackId);
        emit TrackCreated(trackId, address(curve), address(token), name, symbol, params.p0, params.slope, params.supply, params.feeBps);
    }

    /// @notice Set the treasury used for curves created from now on.
    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasuryUpdated(treasury_);
    }

    /// @notice Number of tracks created.
    function trackCount() external view returns (uint256) {
        return trackIds.length;
    }
}
