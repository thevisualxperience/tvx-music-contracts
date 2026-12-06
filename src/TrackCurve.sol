// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {TrackToken} from "./TrackToken.sol";

/// @title TrackCurve
/// @notice One linear bonding curve per track, priced in USDC (6 decimals). The curve holds the
///         whole fixed supply of the track's TrackToken and sells/buys copies against a USDC reserve.
///
/// @dev ## Price formula (linear in sold supply)
///      Let `x` be copies sold so far, in token base units (1e18 = 1 copy). Spot price, in USDC base
///      units (1e-6 USD) per whole copy:
///
///          price(x) = p0 + slope * x / 1e36
///
///      so `slope / 1e18` is the price increase (USDC units) per copy sold. The USDC cost of moving
///      the sold supply from `a` to `b` (b > a) is the integral of the price:
///
///          cost(a, b) = (b - a) * (2e36 * p0 + slope * (a + b)) / 2e54
///
///      computed with one full-precision `mulDiv` (512-bit intermediate, single rounding step).
///
///      Buying with a net amount C solves cost(a, a + d) = C for d:
///
///          B = p0 * 1e36 / slope + a,   Q = 2e54 * C / slope,   d = sqrt(B^2 + Q) - B
///
///      ## Rounding (always in favour of the protocol / reserve)
///      - Buy:  copies out = floor estimate minus 1 base unit, which provably never exceeds the exact
///              real solution (see `_copiesForUsdc`). Fee is rounded up.
///      - Sell: USDC out = cost rounded down. Fee is rounded up.
///      Hence `reserve >= cost(0, sold)` always holds and every holder can always sell back.
///
///      ## Overflow bounds (enforced in the constructor and setters)
///      p0 <= 1e9, 1e12 <= slope <= 1e30, supply <= 1e30, maxTradeUsdc <= 1e12. With these, B^2 <= ~1e66
///      and Q <= ~2e54, far inside uint256.
contract TrackCurve is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeERC20 for TrackToken;

    /// @notice Price parameters plus initial caps and fee, fixed by the factory at creation.
    struct CurveParams {
        uint256 p0; // starting price, USDC base units per whole copy
        uint256 slope; // price increase per copy sold, scaled by 1e18 (USDC units * 1e18 per copy)
        uint256 supply; // total copies, token base units (1e18 = 1 copy)
        uint16 feeBps; // fee on every trade, basis points, max MAX_FEE_BPS
        uint256 maxTradeUsdc; // per-trade cap, USDC base units (gross buy input / gross sell output)
        uint256 maxWalletCopies; // per-wallet cap on copies held after a curve buy, base units
    }

    // ---------------------------------------------------------------- constants
    uint256 public constant MAX_FEE_BPS = 1_000; // 10%
    uint256 public constant MAX_P0 = 1e9; // $1,000 per copy
    uint256 public constant MIN_SLOPE = 1e12;
    uint256 public constant MAX_SLOPE = 1e30;
    uint256 public constant MAX_SUPPLY = 1e30; // 1e12 copies
    uint256 public constant MAX_TRADE_CAP = 1e12; // $1,000,000
    uint256 private constant BPS = 10_000;
    uint256 private constant ONE_E36 = 1e36;
    uint256 private constant TWO_E36 = 2e36;
    uint256 private constant TWO_E54 = 2e54;

    // ---------------------------------------------------------------- immutables
    /// @notice The USDC token used as the quote asset.
    IERC20 public immutable usdc;
    /// @notice The track's copies token (full supply held by this contract at creation).
    TrackToken public immutable token;
    /// @notice Off-chain track id.
    uint256 public immutable trackId;
    /// @notice Starting price (USDC units per copy).
    uint256 public immutable p0;
    /// @notice Slope (see contract docs).
    uint256 public immutable slope;
    /// @notice Fixed total supply of copies.
    uint256 public immutable supply;

    // ---------------------------------------------------------------- state
    /// @notice Copies sold out of the curve (base units). Tracked explicitly; donations do not move price.
    uint256 public sold;
    /// @notice USDC held as backing for sells. Tracked explicitly; donations are ignored.
    uint256 public reserve;
    /// @notice Fee in basis points.
    uint16 public feeBps;
    /// @notice Fee recipient.
    address public treasury;
    /// @notice Per-trade cap in USDC base units.
    uint256 public maxTradeUsdc;
    /// @notice Per-wallet cap on copies held after a curve buy (base units).
    uint256 public maxWalletCopies;

    // ---------------------------------------------------------------- events
    /// @notice Emitted on every buy.
    /// @param payer Address that paid the USDC.
    /// @param recipient Address that received the copies.
    /// @param usdcIn Gross USDC paid (including fee).
    /// @param fee USDC fee sent to treasury.
    /// @param copiesOut Copies received (base units).
    /// @param soldAfter Sold supply after the trade.
    /// @param spotPriceAfter Spot price after the trade (USDC units per copy).
    event Bought(
        address indexed payer,
        address indexed recipient,
        uint256 usdcIn,
        uint256 fee,
        uint256 copiesOut,
        uint256 soldAfter,
        uint256 spotPriceAfter
    );
    /// @notice Emitted on every sell.
    event Sold(
        address indexed seller,
        uint256 copiesIn,
        uint256 usdcGross,
        uint256 fee,
        uint256 usdcOut,
        uint256 soldAfter,
        uint256 spotPriceAfter
    );
    /// @notice Emitted when caps change.
    event CapsUpdated(uint256 maxTradeUsdc, uint256 maxWalletCopies);
    /// @notice Emitted when the fee changes.
    event FeeUpdated(uint16 feeBps);
    /// @notice Emitted when the treasury changes.
    event TreasuryUpdated(address treasury);

    // ---------------------------------------------------------------- errors
    error InvalidParams();
    error ZeroAddress();
    error ZeroAmount();
    error ZeroOutput();
    error SlippageExceeded(uint256 actual, uint256 limit);
    error TradeCapExceeded(uint256 amount, uint256 cap);
    error WalletCapExceeded(uint256 balanceAfter, uint256 cap);
    error InsufficientSupply(uint256 requested, uint256 available);
    error InsufficientSold(uint256 requested, uint256 sold);

    /// @param initialOwner Admin (pause, caps, fee, treasury).
    /// @param usdc_ Quote token (6 decimals).
    /// @param treasury_ Fee recipient.
    /// @param trackId_ Off-chain track id.
    /// @param name_ Token name.
    /// @param symbol_ Token symbol.
    /// @param params Curve parameters (validated against the overflow bounds above).
    constructor(
        address initialOwner,
        IERC20 usdc_,
        address treasury_,
        uint256 trackId_,
        string memory name_,
        string memory symbol_,
        CurveParams memory params
    ) Ownable(initialOwner) {
        if (address(usdc_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (params.p0 == 0 || params.p0 > MAX_P0) revert InvalidParams();
        if (params.slope < MIN_SLOPE || params.slope > MAX_SLOPE) revert InvalidParams();
        if (params.supply == 0 || params.supply > MAX_SUPPLY) revert InvalidParams();
        _validateCaps(params.maxTradeUsdc, params.maxWalletCopies, params.supply);
        if (params.feeBps > MAX_FEE_BPS) revert InvalidParams();

        usdc = usdc_;
        treasury = treasury_;
        trackId = trackId_;
        p0 = params.p0;
        slope = params.slope;
        supply = params.supply;
        feeBps = params.feeBps;
        maxTradeUsdc = params.maxTradeUsdc;
        maxWalletCopies = params.maxWalletCopies;
        token = new TrackToken(name_, symbol_, trackId_, params.supply, address(this));
    }

    // ================================================================ views

    /// @notice Current spot price in USDC base units per whole copy.
    function spotPrice() public view returns (uint256) {
        return _priceAt(sold);
    }

    /// @notice Copies still held by the curve.
    function available() public view returns (uint256) {
        return supply - sold;
    }

    /// @notice USDC cost of moving sold supply from `a` to `b` (b >= a), rounded up.
    /// @dev Exposed for the app and tests; this is the exact integral with a single ceil rounding.
    function costBetween(uint256 a, uint256 b) external view returns (uint256) {
        return _cost(a, b, Math.Rounding.Ceil);
    }

    /// @notice Quote a buy of `usdcIn` gross USDC at the current state.
    /// @return copiesOut Copies the buyer would receive.
    /// @return fee Fee that would go to treasury.
    function quoteBuy(uint256 usdcIn) public view returns (uint256 copiesOut, uint256 fee) {
        fee = _fee(usdcIn);
        copiesOut = _copiesForUsdc(sold, usdcIn - fee);
    }

    /// @notice Quote a sell of `copiesIn` at the current state.
    /// @return usdcOut Net USDC the seller would receive.
    /// @return fee Fee that would go to treasury.
    function quoteSell(uint256 copiesIn) public view returns (uint256 usdcOut, uint256 fee) {
        if (copiesIn > sold) revert InsufficientSold(copiesIn, sold);
        uint256 gross = _cost(sold - copiesIn, sold, Math.Rounding.Floor);
        fee = _fee(gross);
        usdcOut = gross - fee;
    }

    // ================================================================ trading

    /// @notice Buy copies for yourself with exactly `usdcIn` USDC (fee included).
    /// @param usdcIn Gross USDC to spend (caller must approve this contract).
    /// @param minCopiesOut Slippage guard: revert if fewer copies would be received.
    /// @return copiesOut Copies received.
    function buy(uint256 usdcIn, uint256 minCopiesOut) external returns (uint256 copiesOut) {
        return buyFor(msg.sender, usdcIn, minCopiesOut);
    }

    /// @notice Buy copies for `recipient`, paid by the caller. Used by ListenEscrow.
    /// @dev The per-wallet cap applies to `recipient`.
    function buyFor(address recipient, uint256 usdcIn, uint256 minCopiesOut)
        public
        nonReentrant
        whenNotPaused
        returns (uint256 copiesOut)
    {
        if (recipient == address(0)) revert ZeroAddress();
        if (usdcIn == 0) revert ZeroAmount();
        if (usdcIn > maxTradeUsdc) revert TradeCapExceeded(usdcIn, maxTradeUsdc);

        uint256 fee = _fee(usdcIn);
        uint256 net = usdcIn - fee;
        uint256 soldBefore = sold;
        copiesOut = _copiesForUsdc(soldBefore, net);

        if (copiesOut == 0) revert ZeroOutput();
        if (copiesOut > supply - soldBefore) revert InsufficientSupply(copiesOut, supply - soldBefore);
        if (copiesOut < minCopiesOut) revert SlippageExceeded(copiesOut, minCopiesOut);
        uint256 balanceAfter = token.balanceOf(recipient) + copiesOut;
        if (balanceAfter > maxWalletCopies) revert WalletCapExceeded(balanceAfter, maxWalletCopies);

        // effects
        sold = soldBefore + copiesOut;
        reserve += net;

        // interactions
        usdc.safeTransferFrom(msg.sender, address(this), net);
        if (fee != 0) usdc.safeTransferFrom(msg.sender, treasury, fee);
        token.safeTransfer(recipient, copiesOut);

        emit Bought(msg.sender, recipient, usdcIn, fee, copiesOut, soldBefore + copiesOut, _priceAt(soldBefore + copiesOut));
    }

    /// @notice Sell `copiesIn` copies back to the curve.
    /// @param copiesIn Copies to sell (caller must approve this contract on the TrackToken).
    /// @param minUsdcOut Slippage guard: revert if less net USDC would be received.
    /// @return usdcOut Net USDC received.
    function sell(uint256 copiesIn, uint256 minUsdcOut) external nonReentrant whenNotPaused returns (uint256 usdcOut) {
        if (copiesIn == 0) revert ZeroAmount();
        uint256 soldBefore = sold;
        if (copiesIn > soldBefore) revert InsufficientSold(copiesIn, soldBefore);

        uint256 gross = _cost(soldBefore - copiesIn, soldBefore, Math.Rounding.Floor);
        if (gross > maxTradeUsdc) revert TradeCapExceeded(gross, maxTradeUsdc);
        uint256 fee = _fee(gross);
        usdcOut = gross - fee;
        if (usdcOut == 0) revert ZeroOutput();
        if (usdcOut < minUsdcOut) revert SlippageExceeded(usdcOut, minUsdcOut);

        // effects
        sold = soldBefore - copiesIn;
        reserve -= gross; // cannot underflow: reserve >= cost(0, sold) >= gross (see contract docs)

        // interactions
        token.safeTransferFrom(msg.sender, address(this), copiesIn);
        usdc.safeTransfer(msg.sender, usdcOut);
        if (fee != 0) usdc.safeTransfer(treasury, fee);

        emit Sold(msg.sender, copiesIn, gross, fee, usdcOut, soldBefore - copiesIn, _priceAt(soldBefore - copiesIn));
    }

    // ================================================================ admin

    /// @notice Update per-trade and per-wallet caps.
    function setCaps(uint256 maxTradeUsdc_, uint256 maxWalletCopies_) external onlyOwner {
        _validateCaps(maxTradeUsdc_, maxWalletCopies_, supply);
        maxTradeUsdc = maxTradeUsdc_;
        maxWalletCopies = maxWalletCopies_;
        emit CapsUpdated(maxTradeUsdc_, maxWalletCopies_);
    }

    /// @notice Update the trade fee (max 10%).
    function setFee(uint16 feeBps_) external onlyOwner {
        if (feeBps_ > MAX_FEE_BPS) revert InvalidParams();
        feeBps = feeBps_;
        emit FeeUpdated(feeBps_);
    }

    /// @notice Update the fee recipient.
    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasuryUpdated(treasury_);
    }

    /// @notice Pause buys and sells.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Resume buys and sells.
    function unpause() external onlyOwner {
        _unpause();
    }

    // ================================================================ internal math

    function _priceAt(uint256 x) internal view returns (uint256) {
        return p0 + Math.mulDiv(slope, x, ONE_E36);
    }

    /// @dev cost(a, b) = (b - a) * (2e36 * p0 + slope * (a + b)) / 2e54, single rounding.
    function _cost(uint256 a, uint256 b, Math.Rounding rounding) internal view returns (uint256) {
        return Math.mulDiv(b - a, TWO_E36 * p0 + slope * (a + b), TWO_E54, rounding);
    }

    /// @dev Largest safe d with cost(a, a + d) <= c (exact, real-valued).
    ///      Exact solution d* = sqrt(B^2 + Q) - B with B = p0*1e36/slope + a, Q = 2e54*c/slope.
    ///      Flooring B (by < 1) raises the estimate by < 1, because d/dB(sqrt(B^2+Q) - B) is in (-1, 0].
    ///      Flooring Q and the square root only lower it. So est < d* + 1 and est - 1 < d*.
    function _copiesForUsdc(uint256 a, uint256 c) internal view returns (uint256) {
        if (c == 0) return 0;
        uint256 b = Math.mulDiv(p0, ONE_E36, slope) + a;
        uint256 q = Math.mulDiv(TWO_E54, c, slope);
        uint256 est = Math.sqrt(b * b + q) - b;
        return est == 0 ? 0 : est - 1;
    }

    function _fee(uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(amount, feeBps, BPS, Math.Rounding.Ceil);
    }

    function _validateCaps(uint256 maxTrade, uint256 maxWallet, uint256 supply_) internal pure {
        if (maxTrade == 0 || maxTrade > MAX_TRADE_CAP) revert InvalidParams();
        if (maxWallet == 0 || maxWallet > supply_) revert InvalidParams();
    }
}
