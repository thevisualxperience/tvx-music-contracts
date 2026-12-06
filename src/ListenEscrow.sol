// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FHE, euint32, ebool, sharedEuint32} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

import {TrackFactory} from "./TrackFactory.sol";
import {TrackCurve} from "./TrackCurve.sol";

/// @title ListenEscrow
/// @notice Listen-to-own escrow (LISTEN_TO_OWN_SPEC.md, Mode B). A listener deposits their own
///         USDC and sets a rule: "every `n` verified full plays of `trackId`, spend `amount` on the
///         track's curve, up to `cap` in total, never paying more than `maxPrice` per copy".
///         The play counter is an encrypted `euint32` (Fhenix CoFHE). Increments arrive only from
///         PlayRegistry (relayer batches). A keeper asks for an encrypted threshold check, gets the
///         boolean decrypted off-chain (`decryptForTx`), then calls `settle` with the Teecryptor
///         signature, which this contract verifies with `FHE.verifyDecryptResultSafe`.
/// @dev Rule amounts are public in v0.1 (spec section 6). The counter is private.
///      Counter rollover after a buy: count = FHE.select(reached, FHE.sub(count, n), count).
///      `FHE.sub` exists in cofhe-contracts 1.0.0, so no add-then-reset workaround
///      is needed. `sub` cannot underflow here: `reached` was true for an earlier snapshot of the
///      counter, and the counter only grows between `requestCheck` and `settle`.
contract ListenEscrow is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice One listen-to-own rule.
    struct Rule {
        address user; // listener; receives the copies and any refund
        uint32 n; // plays per buy
        bool active; // false once cancelled or cap spent
        uint256 trackId;
        uint256 amount; // USDC per buy (gross, fee included)
        uint256 cap; // total USDC deposited for this rule
        uint256 spent; // USDC spent so far
        uint256 maxPrice; // max average USDC units per whole copy (fee included)
        euint32 count; // encrypted verified-play counter
        ebool pendingReached; // encrypted threshold result awaiting settle (zero handle if none)
    }

    /// @notice Why a triggered buy did not happen (money stays in escrow).
    enum SkipReason {
        PriceAboveMax,
        TrackDailyCapReached,
        CurveRejected
    }

    /// @notice USDC token (same one the curves use).
    IERC20 public immutable usdc;
    /// @notice Factory used to look up each track's curve.
    TrackFactory public immutable factory;

    /// @notice PlayRegistry, the only address allowed to add plays.
    address public registry;
    /// @notice Keeper allowed to request checks and settle.
    address public keeper;
    /// @notice Max auto-buys per track per UTC day across all users (0 = unlimited). Spec section 7.
    uint256 public maxAutoBuysPerTrackPerDay;

    /// @notice Next rule id (ids start at 1).
    uint256 public nextRuleId = 1;
    mapping(uint256 => Rule) internal _rules;
    /// @notice trackId => day (block.timestamp / 1 days) => auto-buys executed.
    mapping(uint256 => mapping(uint256 => uint256)) public autoBuysOn;

    // ---------------------------------------------------------------- events
    event RuleSet(
        uint256 indexed ruleId,
        address indexed user,
        uint256 indexed trackId,
        uint32 n,
        uint256 amount,
        uint256 cap,
        uint256 maxPrice
    );
    event RuleCancelled(uint256 indexed ruleId, address indexed user, uint256 refund);
    event RuleCompleted(uint256 indexed ruleId, address indexed user, uint256 refund);
    /// @notice Emitted when a keeper asks for a threshold check; `reachedHandle` is the ciphertext
    ///         handle to pass to `decryptForTx` off-chain.
    event CheckRequested(uint256 indexed ruleId, bytes32 reachedHandle);
    /// @notice Emitted on every settle (reached true or false).
    event Settled(uint256 indexed ruleId, bool reached);
    event AutoBuy(uint256 indexed ruleId, address indexed user, uint256 indexed trackId, uint256 usdcIn, uint256 copiesOut);
    event AutoBuySkipped(uint256 indexed ruleId, uint256 indexed trackId, SkipReason reason);
    event RegistrySet(address registry);
    event KeeperSet(address keeper);
    event TrackDailyCapSet(uint256 maxAutoBuysPerTrackPerDay);

    // ---------------------------------------------------------------- errors
    error ZeroAddress();
    error InvalidRule();
    error UnknownTrack(uint256 trackId);
    error RuleNotActive(uint256 ruleId);
    error NotRuleOwner(uint256 ruleId);
    error NotRegistry();
    error NotKeeper();
    error NoPendingCheck(uint256 ruleId);
    error InvalidDecryptResult(uint256 ruleId);
    error RegistryAlreadySet();

    modifier onlyKeeper() {
        if (msg.sender != keeper) revert NotKeeper();
        _;
    }

    /// @param initialOwner Admin.
    /// @param usdc_ USDC token.
    /// @param factory_ TrackFactory.
    /// @param keeper_ Keeper address.
    constructor(address initialOwner, IERC20 usdc_, TrackFactory factory_, address keeper_) Ownable(initialOwner) {
        if (address(usdc_) == address(0) || address(factory_) == address(0) || keeper_ == address(0)) {
            revert ZeroAddress();
        }
        usdc = usdc_;
        factory = factory_;
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    // ================================================================ user

    /// @notice Create a rule and deposit `cap` USDC (caller must approve this contract first).
    /// @param trackId Track to auto-back (must exist in the factory).
    /// @param n Verified plays per buy (> 0).
    /// @param amount USDC per buy, fee included (> 0, <= cap).
    /// @param cap Total USDC to deposit and spend at most.
    /// @param maxPrice Max average price per whole copy in USDC units (fee included); the buy is
    ///        skipped, and the money kept, if the curve is more expensive.
    /// @return ruleId New rule id.
    function setRule(uint256 trackId, uint32 n, uint256 amount, uint256 cap, uint256 maxPrice)
        external
        nonReentrant
        returns (uint256 ruleId)
    {
        if (n == 0 || amount == 0 || cap < amount || maxPrice == 0) revert InvalidRule();
        if (address(factory.curveOf(trackId)) == address(0)) revert UnknownTrack(trackId);

        ruleId = nextRuleId++;
        Rule storage r = _rules[ruleId];
        r.user = msg.sender;
        r.n = n;
        r.active = true;
        r.trackId = trackId;
        r.amount = amount;
        r.cap = cap;
        r.maxPrice = maxPrice;

        euint32 zero = FHE.asEuint32(0);
        FHE.allowThis(zero);
        FHE.allow(zero, msg.sender);
        r.count = zero;

        emit RuleSet(ruleId, msg.sender, trackId, n, amount, cap, maxPrice);
        usdc.safeTransferFrom(msg.sender, address(this), cap);
    }

    /// @notice Cancel your rule and get back the unspent deposit. Copies already bought stay with you.
    function cancel(uint256 ruleId) external nonReentrant {
        Rule storage r = _rules[ruleId];
        if (r.user != msg.sender) revert NotRuleOwner(ruleId);
        if (!r.active) revert RuleNotActive(ruleId);
        uint256 refund = r.cap - r.spent;
        r.active = false;
        r.pendingReached = ebool.wrap(0);
        emit RuleCancelled(ruleId, msg.sender, refund);
        if (refund != 0) usdc.safeTransfer(msg.sender, refund);
    }

    // ================================================================ registry (Mode B batches)

    /// @notice Add an encrypted increment to a rule's counter. PlayRegistry only.
    /// @dev The value arrives as `sharedEuint32` and is unwrapped with `FHE.receiveEuint32Param`,
    ///      which checks that the sharer is the caller (docs: inputs.md, "Passing encrypted values
    ///      between contracts"). Inactive rules are skipped silently so that a cancel between batch
    ///      build and submission cannot revert the whole batch.
    function applyIncrement(uint256 ruleId, sharedEuint32 inc) external {
        if (msg.sender != registry) revert NotRegistry();
        Rule storage r = _rules[ruleId];
        if (!r.active) return;
        euint32 value = FHE.receiveEuint32Param(inc);
        euint32 next = FHE.add(r.count, value);
        FHE.allowThis(next);
        FHE.allow(next, r.user); // lets the listener decryptForView their own progress
        r.count = next;
    }

    // ================================================================ keeper

    /// @notice Compute the encrypted "count >= n" and make it publicly decryptable.
    /// @dev Off-chain the keeper then calls `client.decryptForTx(handle).withoutACP().execute()`.
    function requestCheck(uint256 ruleId) external onlyKeeper returns (bytes32 reachedHandle) {
        Rule storage r = _rules[ruleId];
        if (!r.active) revert RuleNotActive(ruleId);
        ebool reached = FHE.gte(r.count, FHE.asEuint32(r.n));
        FHE.allowThis(reached);
        FHE.allowPublic(reached);
        r.pendingReached = reached;
        reachedHandle = ebool.unwrap(reached);
        emit CheckRequested(ruleId, reachedHandle);
    }

    /// @notice Settle a pending check with the decrypted value and its Teecryptor signature.
    ///         If reached: try to buy `amount` (capped by remaining budget) on the track curve with
    ///         maxPrice protection; on success roll the counter over with FHE.select.
    ///         If the buy is skipped (price, daily cap, curve rejection) the money and the plays are kept.
    /// @param ruleId Rule to settle.
    /// @param reached Plaintext of the pending `ebool`.
    /// @param signature Signature returned by `decryptForTx`.
    function settle(uint256 ruleId, bool reached, bytes calldata signature) external onlyKeeper nonReentrant {
        Rule storage r = _rules[ruleId];
        if (!r.active) revert RuleNotActive(ruleId);
        ebool pending = r.pendingReached;
        if (ebool.unwrap(pending) == bytes32(0)) revert NoPendingCheck(ruleId);
        if (!FHE.verifyDecryptResultSafe(pending, reached, signature)) revert InvalidDecryptResult(ruleId);
        r.pendingReached = ebool.wrap(0); // one settle per check (no replay)

        emit Settled(ruleId, reached);
        if (!reached) return;

        if (_tryBuy(ruleId, r)) {
            euint32 rolled = FHE.select(pending, FHE.sub(r.count, FHE.asEuint32(r.n)), r.count);
            FHE.allowThis(rolled);
            FHE.allow(rolled, r.user);
            r.count = rolled;

            if (r.cap - r.spent < r.amount) {
                // Budget can no longer fund a full buy: close the rule and refund the dust.
                uint256 refund = r.cap - r.spent;
                r.active = false;
                emit RuleCompleted(ruleId, r.user, refund);
                if (refund != 0) usdc.safeTransfer(r.user, refund);
            }
        }
    }

    // ================================================================ views

    /// @notice Read a rule.
    function getRule(uint256 ruleId) external view returns (Rule memory) {
        return _rules[ruleId];
    }

    /// @notice Encrypted counter handle of a rule (for decryptForView by the rule owner).
    function countOf(uint256 ruleId) external view returns (euint32) {
        return _rules[ruleId].count;
    }

    /// @notice Whether a rule exists and is active.
    function isActive(uint256 ruleId) external view returns (bool) {
        return _rules[ruleId].active;
    }

    // ================================================================ admin

    /// @notice Set the PlayRegistry once.
    function setRegistry(address registry_) external onlyOwner {
        if (registry_ == address(0)) revert ZeroAddress();
        if (registry != address(0)) revert RegistryAlreadySet();
        registry = registry_;
        emit RegistrySet(registry_);
    }

    /// @notice Replace the keeper.
    function setKeeper(address keeper_) external onlyOwner {
        if (keeper_ == address(0)) revert ZeroAddress();
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    /// @notice Set the per-track daily auto-buy cap (0 = unlimited).
    function setTrackDailyCap(uint256 cap_) external onlyOwner {
        maxAutoBuysPerTrackPerDay = cap_;
        emit TrackDailyCapSet(cap_);
    }

    // ================================================================ internal

    /// @dev Returns true if the buy executed. Never reverts on curve-side failures.
    function _tryBuy(uint256 ruleId, Rule storage r) internal returns (bool) {
        uint256 trackId = r.trackId;
        uint256 day = block.timestamp / 1 days;
        if (maxAutoBuysPerTrackPerDay != 0 && autoBuysOn[trackId][day] >= maxAutoBuysPerTrackPerDay) {
            emit AutoBuySkipped(ruleId, trackId, SkipReason.TrackDailyCapReached);
            return false;
        }

        TrackCurve curve = factory.curveOf(trackId);
        uint256 spend = Math.min(r.amount, r.cap - r.spent);
        // average price (fee included) <= maxPrice  <=>  copies >= spend * 1e18 / maxPrice
        uint256 minCopies = Math.mulDiv(spend, 1e18, r.maxPrice, Math.Rounding.Ceil);

        try curve.quoteBuy(spend) returns (uint256 quoted, uint256) {
            if (quoted < minCopies) {
                emit AutoBuySkipped(ruleId, trackId, SkipReason.PriceAboveMax);
                return false;
            }
        } catch {
            emit AutoBuySkipped(ruleId, trackId, SkipReason.CurveRejected);
            return false;
        }

        // effects before the external call (CEI); rolled back below if the curve rejects
        r.spent += spend;
        autoBuysOn[trackId][day] += 1;
        usdc.forceApprove(address(curve), spend);
        try curve.buyFor(r.user, spend, minCopies) returns (uint256 copiesOut) {
            emit AutoBuy(ruleId, r.user, trackId, spend, copiesOut);
            return true;
        } catch {
            usdc.forceApprove(address(curve), 0);
            r.spent -= spend;
            autoBuysOn[trackId][day] -= 1;
            emit AutoBuySkipped(ruleId, trackId, SkipReason.CurveRejected);
            return false;
        }
    }
}
