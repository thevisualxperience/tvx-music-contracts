// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TrackFactory} from "../src/TrackFactory.sol";
import {ListenEscrow} from "../src/ListenEscrow.sol";
import {PlayRegistry} from "../src/PlayRegistry.sol";

/// @title Deploy (SKELETON - not run, nothing deployed yet)
/// @notice Deploys TrackFactory, ListenEscrow and PlayRegistry to Arbitrum Sepolia (421614).
///         All addresses come from the environment; no key or address is hardcoded.
///
///   Dry run (no broadcast, no key needed beyond a sender address):
///     forge script script/Deploy.s.sol --rpc-url arbitrum_sepolia --sender <deployer>
///   Real testnet deploy, using an encrypted keystore (preferred over a raw PRIVATE_KEY):
///     cast wallet import tvx-deployer --interactive
///     forge script script/Deploy.s.sol --rpc-url arbitrum_sepolia --account tvx-deployer --broadcast
///
///   Env: USDC_ADDRESS, TREASURY, RELAYER, KEEPER, ATTESTOR, GUARDIAN, optional MAX_INC_PER_BATCH.
///   After deploy the owner creates tracks with factory.createTrack(...) (separate script/tx).
contract Deploy is Script {
    uint256 internal constant ARBITRUM_SEPOLIA = 421614;

    function run() external {
        require(block.chainid == ARBITRUM_SEPOLIA, "Deploy: testnet only (Arbitrum Sepolia)");

        IERC20 usdc = IERC20(vm.envAddress("USDC_ADDRESS"));
        address treasury = vm.envAddress("TREASURY");
        address relayer = vm.envAddress("RELAYER");
        address keeper = vm.envAddress("KEEPER");
        address attestor = vm.envAddress("ATTESTOR");
        address guardian = vm.envAddress("GUARDIAN");
        uint32 maxInc = uint32(vm.envOr("MAX_INC_PER_BATCH", uint256(20)));

        vm.startBroadcast();
        address owner = msg.sender;
        TrackFactory factory = new TrackFactory(owner, usdc, treasury);
        ListenEscrow escrow = new ListenEscrow(owner, usdc, factory, keeper);
        PlayRegistry registry = new PlayRegistry(owner, escrow, relayer, attestor, guardian, maxInc);
        escrow.setRegistry(address(registry));
        vm.stopBroadcast();

        console2.log("TrackFactory ", address(factory));
        console2.log("ListenEscrow ", address(escrow));
        console2.log("PlayRegistry ", address(registry));
    }
}
