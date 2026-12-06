// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {FHE, euint32, externalEuint32} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

import {ListenEscrow} from "./ListenEscrow.sol";
import {P256Verifier} from "./libraries/P256Verifier.sol";

/// @title PlayRegistry
/// @notice Verified-play registry for listen-to-own (LISTEN_TO_OWN_SPEC.md).
///
///         Mode B (chosen): the relayer verifies each play off-chain (device-key signature + zkML
///         proof) and, on a fixed schedule, submits ONE batch containing an encrypted increment for
///         EVERY enrolled rule: the real play count for listeners, an encrypted 0 for everyone else.
///         All increments share one `inputProof` (CoFHE batch input). On-chain observers see the
///         same shape of update for listeners and non-listeners.
///
///         Each increment is clamped on-chain to `maxIncrementPerBatch` with `FHE.min`, so even a
///         faulty relayer cannot push more than that many plays per rule per batch (spec section 7).
///
///         Device keys (spec 4.1) are registered by the attestation service and can be suspended
///         by a guardian. In Mode B they are an audit/allow-list record; Mode A's per-play on-chain
///         verification is NOT implemented here, only its P-256 building block (`checkDeviceSignature`).
contract PlayRegistry is Ownable2Step {
    /// @notice Device tier; sets caps off-chain (spec section 8).
    enum Tier {
        None,
        Web,
        Native
    }

    /// @notice A registered device key.
    struct DeviceKey {
        address user;
        Tier tier;
        bool suspended;
        bytes32 pubX;
        bytes32 pubY;
    }

    /// @notice Escrow holding the encrypted counters.
    ListenEscrow public immutable escrow;

    /// @notice Address allowed to submit batches.
    address public relayer;
    /// @notice Attestation service allowed to register keys.
    address public attestor;
    /// @notice Guardian allowed to suspend keys.
    address public guardian;
    /// @notice Upper bound applied (encrypted, via FHE.min) to every increment.
    uint32 public maxIncrementPerBatch;
    /// @notice Id the next batch must carry (prevents double submission).
    uint256 public nextBatchId = 1;

    /// @notice keyHash = keccak256(pubX, pubY) => key record.
    mapping(bytes32 => DeviceKey) public keys;

    // ---------------------------------------------------------------- events
    /// @notice One event per batch; deliberately no per-rule data (privacy).
    event BatchSubmitted(uint256 indexed batchId, uint256 ruleCount);
    event KeyRegistered(bytes32 indexed keyHash, address indexed user, Tier tier);
    event KeySuspended(bytes32 indexed keyHash);
    event RelayerSet(address relayer);
    event AttestorSet(address attestor);
    event GuardianSet(address guardian);
    event MaxIncrementSet(uint32 maxIncrementPerBatch);

    // ---------------------------------------------------------------- errors
    error ZeroAddress();
    error NotRelayer();
    error NotAttestor();
    error NotGuardian();
    error LengthMismatch();
    error EmptyBatch();
    error RuleIdsNotStrictlyIncreasing();
    error WrongBatchId(uint256 got, uint256 expected);
    error KeyExists(bytes32 keyHash);
    error UnknownKey(bytes32 keyHash);
    error KeyHashMismatch();
    error InvalidTier();
    error InvalidMaxIncrement();

    /// @param initialOwner Admin.
    /// @param escrow_ ListenEscrow (its owner must then call escrow.setRegistry(this)).
    /// @param relayer_ Batch submitter.
    /// @param attestor_ Key registrar.
    /// @param guardian_ Key suspender.
    /// @param maxIncrementPerBatch_ Per-rule per-batch play cap (> 0).
    constructor(
        address initialOwner,
        ListenEscrow escrow_,
        address relayer_,
        address attestor_,
        address guardian_,
        uint32 maxIncrementPerBatch_
    ) Ownable(initialOwner) {
        if (address(escrow_) == address(0) || relayer_ == address(0) || attestor_ == address(0) || guardian_ == address(0)) {
            revert ZeroAddress();
        }
        if (maxIncrementPerBatch_ == 0) revert InvalidMaxIncrement();
        escrow = escrow_;
        relayer = relayer_;
        attestor = attestor_;
        guardian = guardian_;
        maxIncrementPerBatch = maxIncrementPerBatch_;
        emit RelayerSet(relayer_);
        emit AttestorSet(attestor_);
        emit GuardianSet(guardian_);
        emit MaxIncrementSet(maxIncrementPerBatch_);
    }

    // ================================================================ Mode B

    /// @notice Submit one encrypted increment per rule. Relayer only.
    /// @dev Client side (relayer): encrypt all values in ONE call so they share a proof:
    ///      `client.encryptInputs(values.map(Encryptable.uint32)).setConsumingContract(registry).execute()`
    ///      (docs: inputs.md / client-sdk encrypting-inputs). The inputs are bound to this contract and
    ///      to the relayer as sender, so they cannot be replayed elsewhere.
    /// @param batchId Must equal `nextBatchId`.
    /// @param ruleIds Rule ids, strictly increasing (no duplicates).
    /// @param inc Encrypted increments, same order as `ruleIds`.
    /// @param inputProof Shared proof (signature) for all `inc` handles.
    function submitBatch(uint256 batchId, uint256[] calldata ruleIds, externalEuint32[] calldata inc, bytes calldata inputProof)
        external
    {
        if (msg.sender != relayer) revert NotRelayer();
        if (batchId != nextBatchId) revert WrongBatchId(batchId, nextBatchId);
        uint256 len = ruleIds.length;
        if (len == 0) revert EmptyBatch();
        if (len != inc.length) revert LengthMismatch();
        nextBatchId = batchId + 1;

        euint32[] memory values = FHE.asEuint32s(inc, inputProof);
        euint32 maxInc = FHE.asEuint32(maxIncrementPerBatch);
        uint256 prev;
        for (uint256 i; i < len; ++i) {
            uint256 ruleId = ruleIds[i];
            if (ruleId <= prev) revert RuleIdsNotStrictlyIncreasing();
            prev = ruleId;
            euint32 clamped = FHE.min(values[i], maxInc);
            escrow.applyIncrement(ruleId, FHE.shareEuint32(clamped, address(escrow)));
        }
        emit BatchSubmitted(batchId, len);
    }

    // ================================================================ device keys

    /// @notice Register a device key after off-chain attestation (spec 4.1). Attestor only.
    /// @param user Account the key belongs to.
    /// @param keyHash Must equal keccak256(abi.encodePacked(pubX, pubY)).
    /// @param tier Web or Native.
    /// @param pubX P-256 public key x.
    /// @param pubY P-256 public key y.
    function registerKey(address user, bytes32 keyHash, Tier tier, bytes32 pubX, bytes32 pubY) external {
        if (msg.sender != attestor) revert NotAttestor();
        if (user == address(0)) revert ZeroAddress();
        if (tier == Tier.None) revert InvalidTier();
        if (keccak256(abi.encodePacked(pubX, pubY)) != keyHash) revert KeyHashMismatch();
        if (keys[keyHash].user != address(0)) revert KeyExists(keyHash);
        keys[keyHash] = DeviceKey({user: user, tier: tier, suspended: false, pubX: pubX, pubY: pubY});
        emit KeyRegistered(keyHash, user, tier);
    }

    /// @notice Suspend a flagged key (spec section 7, layer 4). Guardian only. Irreversible in v0.1.
    function suspendKey(bytes32 keyHash) external {
        if (msg.sender != guardian) revert NotGuardian();
        if (keys[keyHash].user == address(0)) revert UnknownKey(keyHash);
        keys[keyHash].suspended = true;
        emit KeySuspended(keyHash);
    }

    /// @notice Mode A building block: check a device-key P-256 signature over a log commitment.
    /// @return True if the key exists, is not suspended, and the 0x100 precompile accepts the signature.
    function checkDeviceSignature(bytes32 keyHash, bytes32 commitment, bytes32 r, bytes32 s) external view returns (bool) {
        DeviceKey storage k = keys[keyHash];
        if (k.user == address(0) || k.suspended) return false;
        return P256Verifier.verify(commitment, r, s, k.pubX, k.pubY);
    }

    // ================================================================ admin

    function setRelayer(address relayer_) external onlyOwner {
        if (relayer_ == address(0)) revert ZeroAddress();
        relayer = relayer_;
        emit RelayerSet(relayer_);
    }

    function setAttestor(address attestor_) external onlyOwner {
        if (attestor_ == address(0)) revert ZeroAddress();
        attestor = attestor_;
        emit AttestorSet(attestor_);
    }

    function setGuardian(address guardian_) external onlyOwner {
        if (guardian_ == address(0)) revert ZeroAddress();
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    function setMaxIncrementPerBatch(uint32 maxIncrementPerBatch_) external onlyOwner {
        if (maxIncrementPerBatch_ == 0) revert InvalidMaxIncrement();
        maxIncrementPerBatch = maxIncrementPerBatch_;
        emit MaxIncrementSet(maxIncrementPerBatch_);
    }
}
