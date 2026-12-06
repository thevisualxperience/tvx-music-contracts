// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Test} from "forge-std/Test.sol";
import {P256} from "@openzeppelin/contracts/utils/cryptography/P256.sol";

import {P256Verifier} from "../src/libraries/P256Verifier.sol";
import {PlayRegistry} from "../src/PlayRegistry.sol";
import {ListenEscrow} from "../src/ListenEscrow.sol";

/// @notice TEST ONLY stand-in for the RIP-7212 / EIP-7951 precompile, etched at 0x100.
/// @dev Same I/O as the precompile (160-byte input, 32-byte 1 on success, empty on failure), backed
///      by OpenZeppelin's pure-Solidity P-256 verifier. Difference: OZ rejects high-s signatures,
///      while the real precompile accepts them; tests therefore sign with low-s.
contract P256PrecompileMock {
    fallback(bytes calldata input) external returns (bytes memory) {
        if (input.length != 160) return "";
        (bytes32 h, bytes32 r, bytes32 s, bytes32 x, bytes32 y) = abi.decode(input, (bytes32, bytes32, bytes32, bytes32, bytes32));
        if (P256.verifySolidity(h, r, s, x, y)) return abi.encode(uint256(1));
        return "";
    }
}

/// @dev Exposes the internal library for testing.
contract P256Harness {
    function verify(bytes32 h, bytes32 r, bytes32 s, bytes32 x, bytes32 y) external view returns (bool) {
        return P256Verifier.verify(h, r, s, x, y);
    }
}

contract P256VerifierTest is Test {
    uint256 constant N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551;
    uint256 constant PK = 0xC0FFEE;

    P256Harness harness;
    bytes32 x;
    bytes32 y;
    bytes32 digest = keccak256("log commitment C");

    function setUp() public {
        harness = new P256Harness();
        (uint256 px, uint256 py) = vm.publicKeyP256(PK);
        x = bytes32(px);
        y = bytes32(py);
    }

    function _etchPrecompile() internal {
        vm.etch(address(0x100), address(new P256PrecompileMock()).code);
    }

    function _sign(bytes32 h) internal pure returns (bytes32 r, bytes32 s) {
        (r, s) = vm.signP256(PK, h);
        if (uint256(s) > N / 2) s = bytes32(N - uint256(s)); // low-s
    }

    function test_NoPrecompile_ReturnsFalse() public view {
        // local EVM (cancun) has no code at 0x100: must not report valid
        (bytes32 r, bytes32 s) = _sign(digest);
        assertFalse(harness.verify(digest, r, s, x, y));
    }

    function test_ValidSignature() public {
        _etchPrecompile();
        (bytes32 r, bytes32 s) = _sign(digest);
        assertTrue(harness.verify(digest, r, s, x, y));
    }

    function test_WrongDigest() public {
        _etchPrecompile();
        (bytes32 r, bytes32 s) = _sign(digest);
        assertFalse(harness.verify(keccak256("other"), r, s, x, y));
    }

    function test_WrongKey() public {
        _etchPrecompile();
        (bytes32 r, bytes32 s) = _sign(digest);
        (uint256 ox, uint256 oy) = vm.publicKeyP256(PK + 1);
        assertFalse(harness.verify(digest, r, s, bytes32(ox), bytes32(oy)));
    }

    function testFuzz_ValidSignatures(bytes32 h) public {
        _etchPrecompile();
        (bytes32 r, bytes32 s) = _sign(h);
        assertTrue(harness.verify(h, r, s, x, y));
    }
}

/// @notice Device-key registry and the Mode A signature check on PlayRegistry.
contract PlayRegistryKeysTest is Test {
    uint256 constant N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551;
    uint256 constant PK = 0xD3F1CE;

    PlayRegistry registry;
    address attestor = makeAddr("attestor");
    address guardian = makeAddr("guardian");
    address user = makeAddr("user");
    bytes32 x;
    bytes32 y;
    bytes32 keyHash;

    function setUp() public {
        // escrow address only needs to be non-zero for the key tests
        registry = new PlayRegistry(address(this), ListenEscrow(address(0xE5C)), address(0x1), attestor, guardian, 5);
        (uint256 px, uint256 py) = vm.publicKeyP256(PK);
        x = bytes32(px);
        y = bytes32(py);
        keyHash = keccak256(abi.encodePacked(x, y));
        vm.etch(address(0x100), address(new P256PrecompileMock()).code);
    }

    function _sign(bytes32 h) internal pure returns (bytes32 r, bytes32 s) {
        (r, s) = vm.signP256(PK, h);
        if (uint256(s) > N / 2) s = bytes32(N - uint256(s));
    }

    function test_RegisterKey_OnlyAttestor() public {
        vm.prank(user);
        vm.expectRevert(PlayRegistry.NotAttestor.selector);
        registry.registerKey(user, keyHash, PlayRegistry.Tier.Web, x, y);
    }

    function test_RegisterKey_HashMismatch() public {
        vm.prank(attestor);
        vm.expectRevert(PlayRegistry.KeyHashMismatch.selector);
        registry.registerKey(user, bytes32(uint256(1)), PlayRegistry.Tier.Web, x, y);
    }

    function test_RegisterKey_NoDuplicates() public {
        vm.startPrank(attestor);
        registry.registerKey(user, keyHash, PlayRegistry.Tier.Native, x, y);
        vm.expectRevert(abi.encodeWithSelector(PlayRegistry.KeyExists.selector, keyHash));
        registry.registerKey(user, keyHash, PlayRegistry.Tier.Native, x, y);
        vm.stopPrank();
    }

    function test_CheckDeviceSignature_AndSuspend() public {
        vm.prank(attestor);
        registry.registerKey(user, keyHash, PlayRegistry.Tier.Web, x, y);
        bytes32 c = keccak256("commitment");
        (bytes32 r, bytes32 s) = _sign(c);
        assertTrue(registry.checkDeviceSignature(keyHash, c, r, s));
        assertFalse(registry.checkDeviceSignature(keyHash, keccak256("other"), r, s));

        vm.prank(user);
        vm.expectRevert(PlayRegistry.NotGuardian.selector);
        registry.suspendKey(keyHash);

        vm.prank(guardian);
        registry.suspendKey(keyHash);
        assertFalse(registry.checkDeviceSignature(keyHash, c, r, s));
    }

    function test_CheckDeviceSignature_UnknownKey() public view {
        assertFalse(registry.checkDeviceSignature(keyHash, bytes32(0), bytes32(0), bytes32(0)));
    }
}
