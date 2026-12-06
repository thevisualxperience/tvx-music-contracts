// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

/// @title P256Verifier
/// @notice Minimal helper for the secp256r1 (P-256) signature-verification precompile at 0x100
///         (RIP-7212; same address and I/O as EIP-7951). Used by the optional Mode A path
///         (on-chain per-play verification of device-key signatures).
/// @dev Input: 160 bytes = hash || r || s || x || y (each 32 bytes, big-endian).
///      Output: 32 bytes equal to 1 when the signature is valid; empty output otherwise.
///      On a chain without the precompile, the call hits an empty account and returns empty data,
///      so this library returns `false` (it never falls back to a Solidity verifier).
///      The precompile accepts high-s signatures; callers that need non-malleable signatures
///      (e.g. as replay keys) must use a nonce instead of the signature bytes, as PlayRegistry does.
///      Gas: 3,450 under RIP-7212, 6,900 under EIP-7951 (spec F7).
library P256Verifier {
    /// @notice Precompile address (RIP-7212 / EIP-7951).
    address internal constant PRECOMPILE = address(0x100);

    /// @notice Verify a P-256 signature over `hash` for public key (x, y).
    /// @return valid True only when the precompile returned exactly 32 bytes equal to 1.
    function verify(bytes32 hash, bytes32 r, bytes32 s, bytes32 x, bytes32 y) internal view returns (bool valid) {
        (bool ok, bytes memory out) = PRECOMPILE.staticcall(abi.encodePacked(hash, r, s, x, y));
        valid = ok && out.length == 32 && abi.decode(out, (uint256)) == 1;
    }
}
