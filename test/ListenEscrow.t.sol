// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {CofheTest} from "@cofhe/foundry-plugin/contracts/CofheTest.sol";
import {CofheClient} from "@cofhe/foundry-plugin/contracts/CofheClient.sol";
import {ACP} from "@cofhe/mock-contracts/contracts/Permissioned.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {euint32, externalEuint32, sharedEuint32} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

import {TrackFactory} from "../src/TrackFactory.sol";
import {TrackCurve} from "../src/TrackCurve.sol";
import {TrackToken} from "../src/TrackToken.sol";
import {ListenEscrow} from "../src/ListenEscrow.sol";
import {PlayRegistry} from "../src/PlayRegistry.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

/// @notice Mode B end-to-end tests on the official CoFHE Foundry mocks (@cofhe/foundry-plugin 0.8.0).
contract ListenEscrowTest is CofheTest {
    MockUSDC usdc;
    TrackFactory factory;
    TrackCurve curve;
    TrackToken token;
    ListenEscrow escrow;
    PlayRegistry registry;

    CofheClient relayerClient;
    CofheClient keeperClient;
    CofheClient aliceClient;
    CofheClient bobClient;

    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address attestor = makeAddr("attestor");
    address guardian = makeAddr("guardian");
    address relayer;
    address keeper;
    address alice;
    address bob;

    uint256 constant TRACK = 42;
    uint256 constant COPY = 1e18;
    uint256 constant USD = 1e6;
    uint32 constant MAX_INC = 5;

    function setUp() public {
        deployMocks();
        relayerClient = createCofheClient();
        relayerClient.connect(0xBEEF01);
        keeperClient = createCofheClient();
        keeperClient.connect(0xBEEF02);
        aliceClient = createCofheClient();
        aliceClient.connect(0xA11CE);
        bobClient = createCofheClient();
        bobClient.connect(0xB0B);
        relayer = relayerClient.account();
        keeper = keeperClient.account();
        alice = aliceClient.account();
        bob = bobClient.account();

        usdc = new MockUSDC();
        factory = new TrackFactory(owner, usdc, treasury);
        vm.prank(owner);
        curve = factory.createTrack(
            TRACK,
            "TVX Copy: Test",
            "TVX42",
            TrackCurve.CurveParams({
                p0: 10_000,
                slope: 1e18,
                supply: 1_000_000 * COPY,
                feeBps: 100,
                maxTradeUsdc: 1_000 * USD,
                maxWalletCopies: 100_000 * COPY
            })
        );
        token = curve.token();

        escrow = new ListenEscrow(owner, usdc, factory, keeper);
        registry = new PlayRegistry(owner, escrow, relayer, attestor, guardian, MAX_INC);
        vm.prank(owner);
        escrow.setRegistry(address(registry));

        _fund(alice, 1_000 * USD);
        _fund(bob, 1_000 * USD);
    }

    // ================================================================ helpers

    function _fund(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.prank(who);
        usdc.approve(address(escrow), type(uint256).max);
    }

    /// @dev Default rule: every 3 plays buy $10, cap $25, max $0.02 per copy.
    function _rule(address who) internal returns (uint256) {
        vm.prank(who);
        return escrow.setRule(TRACK, 3, 10 * USD, 25 * USD, 20_000);
    }

    function _batch1(uint256 ruleId, uint32 value) internal {
        uint256[] memory ids = new uint256[](1);
        uint32[] memory vals = new uint32[](1);
        ids[0] = ruleId;
        vals[0] = value;
        _batch(ids, vals);
    }

    function _batch(uint256[] memory ids, uint32[] memory vals) internal {
        (externalEuint32[] memory hashes, bytes memory proof) = relayerClient.createEuint32sBatch(vals, address(registry));
        uint256 batchId = registry.nextBatchId();
        vm.prank(relayer);
        registry.submitBatch(batchId, ids, hashes, proof);
    }

    /// @dev Keeper flow steps 1-2: encrypted gte + allowPublic on-chain, then decryptForTx off-chain.
    function _requestAndDecrypt(uint256 ruleId) internal returns (bool reached, bytes memory sig) {
        vm.prank(keeper);
        bytes32 h = escrow.requestCheck(ruleId);
        uint256 plaintext;
        (, plaintext, sig) = keeperClient.decryptForTx_withoutACP(h);
        reached = plaintext == 1;
    }

    function _checkAndSettle(uint256 ruleId) internal returns (bool reached) {
        bytes memory sig;
        (reached, sig) = _requestAndDecrypt(ruleId);
        vm.prank(keeper);
        escrow.settle(ruleId, reached, sig);
    }

    // ================================================================ rule lifecycle

    function test_SetRule_DepositsAndZeroCounter() public {
        uint256 id = _rule(alice);
        assertEq(id, 1);
        assertEq(usdc.balanceOf(address(escrow)), 25 * USD);
        ListenEscrow.Rule memory r = escrow.getRule(id);
        assertEq(r.user, alice);
        assertEq(r.n, 3);
        assertTrue(r.active);
        expectPlaintext(escrow.countOf(id), uint32(0));
    }

    function test_SetRule_Invalid() public {
        vm.startPrank(alice);
        vm.expectRevert(ListenEscrow.InvalidRule.selector);
        escrow.setRule(TRACK, 0, 10 * USD, 25 * USD, 20_000);
        vm.expectRevert(ListenEscrow.InvalidRule.selector);
        escrow.setRule(TRACK, 3, 30 * USD, 25 * USD, 20_000);
        vm.expectRevert(ListenEscrow.InvalidRule.selector);
        escrow.setRule(TRACK, 3, 10 * USD, 25 * USD, 0);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.UnknownTrack.selector, 999));
        escrow.setRule(999, 3, 10 * USD, 25 * USD, 20_000);
        vm.stopPrank();
    }

    function test_Cancel_RefundsUnspent() public {
        uint256 id = _rule(alice);
        uint256 before = usdc.balanceOf(alice);
        vm.prank(alice);
        escrow.cancel(id);
        assertEq(usdc.balanceOf(alice) - before, 25 * USD);
        assertFalse(escrow.isActive(id));
    }

    function test_Cancel_AfterBuy_KeepsCopiesRefundsRest() public {
        uint256 id = _rule(alice);
        _batch1(id, 3);
        assertTrue(_checkAndSettle(id));
        uint256 copies = token.balanceOf(alice);
        assertGt(copies, 0);
        uint256 before = usdc.balanceOf(alice);
        vm.prank(alice);
        escrow.cancel(id);
        assertEq(usdc.balanceOf(alice) - before, 15 * USD);
        assertEq(token.balanceOf(alice), copies);
    }

    function test_Cancel_OnlyOwnerOfRule_AndOnce() public {
        uint256 id = _rule(alice);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.NotRuleOwner.selector, id));
        escrow.cancel(id);
        vm.prank(alice);
        escrow.cancel(id);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.RuleNotActive.selector, id));
        escrow.cancel(id);
    }

    // ================================================================ Mode B batches

    function test_Batch_ListenerAndNonListenerBothUpdated() public {
        uint256 a = _rule(alice);
        uint256 b = _rule(bob);
        bytes32 aBefore = euint32.unwrap(escrow.countOf(a));
        bytes32 bBefore = euint32.unwrap(escrow.countOf(b));

        uint256[] memory ids = new uint256[](2);
        uint32[] memory vals = new uint32[](2);
        ids[0] = a;
        ids[1] = b;
        vals[0] = 2; // alice listened twice
        vals[1] = 0; // bob did not listen: encrypted zero

        (externalEuint32[] memory hashes, bytes memory proof) = relayerClient.createEuint32sBatch(vals, address(registry));
        vm.expectEmit(true, false, false, true, address(registry));
        emit PlayRegistry.BatchSubmitted(1, 2);
        vm.prank(relayer);
        registry.submitBatch(1, ids, hashes, proof);

        // both handles change, so the chain cannot tell who listened
        assertTrue(euint32.unwrap(escrow.countOf(a)) != aBefore);
        assertTrue(euint32.unwrap(escrow.countOf(b)) != bBefore);
        expectPlaintext(escrow.countOf(a), uint32(2));
        expectPlaintext(escrow.countOf(b), uint32(0));
    }

    function test_Batch_ClampsToMaxIncrement() public {
        uint256 id = _rule(alice);
        _batch1(id, 1_000);
        expectPlaintext(escrow.countOf(id), uint32(MAX_INC));
    }

    function test_Batch_Accumulates() public {
        uint256 id = _rule(alice);
        _batch1(id, 1);
        _batch1(id, 2);
        expectPlaintext(escrow.countOf(id), uint32(3));
        assertEq(registry.nextBatchId(), 3);
    }

    function test_Batch_OnlyRelayer() public {
        uint256 id = _rule(alice);
        uint32[] memory vals = new uint32[](1);
        vals[0] = 1;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        (externalEuint32[] memory hashes, bytes memory proof) = aliceClient.createEuint32sBatch(vals, address(registry));
        vm.prank(alice);
        vm.expectRevert(PlayRegistry.NotRelayer.selector);
        registry.submitBatch(1, ids, hashes, proof);
    }

    function test_Batch_InputsFromAnotherSenderRejected() public {
        // inputs signed for alice as sender cannot be submitted by the relayer
        uint256 id = _rule(alice);
        uint32[] memory vals = new uint32[](1);
        vals[0] = 1;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        (externalEuint32[] memory hashes, bytes memory proof) = aliceClient.createEuint32sBatch(vals, address(registry));
        vm.prank(relayer);
        vm.expectRevert();
        registry.submitBatch(1, ids, hashes, proof);
    }

    function test_Batch_WrongBatchId() public {
        uint256 id = _rule(alice);
        uint32[] memory vals = new uint32[](1);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        (externalEuint32[] memory hashes, bytes memory proof) = relayerClient.createEuint32sBatch(vals, address(registry));
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(PlayRegistry.WrongBatchId.selector, 2, 1));
        registry.submitBatch(2, ids, hashes, proof);
    }

    function test_Batch_RejectsDuplicateOrUnsortedIds() public {
        uint256 a = _rule(alice);
        uint256[] memory ids = new uint256[](2);
        uint32[] memory vals = new uint32[](2);
        ids[0] = a;
        ids[1] = a;
        (externalEuint32[] memory hashes, bytes memory proof) = relayerClient.createEuint32sBatch(vals, address(registry));
        vm.prank(relayer);
        vm.expectRevert(PlayRegistry.RuleIdsNotStrictlyIncreasing.selector);
        registry.submitBatch(1, ids, hashes, proof);
    }

    function test_Batch_LengthMismatchAndEmpty() public {
        uint256[] memory ids = new uint256[](2);
        uint32[] memory vals = new uint32[](1);
        (externalEuint32[] memory hashes, bytes memory proof) = relayerClient.createEuint32sBatch(vals, address(registry));
        vm.startPrank(relayer);
        vm.expectRevert(PlayRegistry.LengthMismatch.selector);
        registry.submitBatch(1, ids, hashes, proof);
        vm.expectRevert(PlayRegistry.EmptyBatch.selector);
        registry.submitBatch(1, new uint256[](0), new externalEuint32[](0), proof);
        vm.stopPrank();
    }

    function test_Batch_SkipsCancelledRule() public {
        uint256 a = _rule(alice);
        uint256 b = _rule(bob);
        vm.prank(bob);
        escrow.cancel(b);
        uint256[] memory ids = new uint256[](2);
        uint32[] memory vals = new uint32[](2);
        ids[0] = a;
        ids[1] = b;
        vals[0] = 1;
        vals[1] = 1;
        _batch(ids, vals); // does not revert
        expectPlaintext(escrow.countOf(a), uint32(1));
    }

    function test_ApplyIncrement_OnlyRegistry() public {
        uint256 id = _rule(alice);
        vm.prank(relayer);
        vm.expectRevert(ListenEscrow.NotRegistry.selector);
        escrow.applyIncrement(id, sharedEuint32.wrap(bytes32(uint256(1))));
    }

    function test_UserCanDecryptOwnCounter() public {
        uint256 id = _rule(alice);
        _batch1(id, 2);
        ACP memory acp = aliceClient.ACP_createSelf();
        uint256 v = aliceClient.decryptForView(euint32.unwrap(escrow.countOf(id)), acp);
        assertEq(v, 2);
    }

    // ================================================================ threshold + settle

    function test_Settle_NotReached_NoBuy() public {
        uint256 id = _rule(alice);
        _batch1(id, 2);
        assertFalse(_checkAndSettle(id));
        assertEq(token.balanceOf(alice), 0);
        assertEq(escrow.getRule(id).spent, 0);
        expectPlaintext(escrow.countOf(id), uint32(2));
    }

    function test_Settle_Reached_BuysAndRollsOver() public {
        uint256 id = _rule(alice);
        _batch1(id, 4);
        (uint256 quoted,) = curve.quoteBuy(10 * USD);
        assertTrue(_checkAndSettle(id));
        assertEq(token.balanceOf(alice), quoted);
        assertEq(escrow.getRule(id).spent, 10 * USD);
        assertEq(usdc.balanceOf(address(escrow)), 15 * USD);
        expectPlaintext(escrow.countOf(id), uint32(1)); // 4 - 3
        assertEq(usdc.allowance(address(escrow), address(curve)), 0);
    }

    function test_Settle_TenthPlayLeadsToBuy() public {
        // spec "done when": the 10th verified play leads to a buy in the next batch
        vm.prank(alice);
        uint256 id = escrow.setRule(TRACK, 10, 5 * USD, 50 * USD, 20_000);
        for (uint256 i; i < 9; ++i) _batch1(id, 1);
        assertFalse(_checkAndSettle(id));
        _batch1(id, 1);
        assertTrue(_checkAndSettle(id));
        assertGt(token.balanceOf(alice), 0);
        expectPlaintext(escrow.countOf(id), uint32(0));
    }

    function test_Settle_CapSpent_CompletesAndRefundsDust() public {
        uint256 id = _rule(alice); // $10 per buy, $25 cap
        _batch1(id, 3);
        assertTrue(_checkAndSettle(id));
        _batch1(id, 3);
        uint256 before = usdc.balanceOf(alice);
        assertTrue(_checkAndSettle(id));
        assertFalse(escrow.isActive(id));
        assertEq(usdc.balanceOf(alice) - before, 5 * USD);
        assertEq(usdc.balanceOf(address(escrow)), 0);
    }

    function test_Settle_PriceAboveMax_SkipsAndKeepsMoneyAndPlays() public {
        vm.prank(alice);
        uint256 id = escrow.setRule(TRACK, 3, 10 * USD, 25 * USD, 9_000); // below $0.01 spot
        _batch1(id, 3);
        (bool reached, bytes memory sig) = _requestAndDecrypt(id);
        assertTrue(reached);
        vm.expectEmit(true, true, false, true, address(escrow));
        emit ListenEscrow.AutoBuySkipped(id, TRACK, ListenEscrow.SkipReason.PriceAboveMax);
        vm.prank(keeper);
        escrow.settle(id, reached, sig);
        assertEq(token.balanceOf(alice), 0);
        assertEq(escrow.getRule(id).spent, 0);
        assertEq(usdc.balanceOf(address(escrow)), 25 * USD);
        expectPlaintext(escrow.countOf(id), uint32(3)); // plays kept for the next settle
    }

    function test_Settle_CurveRejects_Skips() public {
        // wallet cap so low the auto-buy cannot fit
        vm.prank(owner);
        curve.setCaps(1_000 * USD, 1 * COPY);
        uint256 id = _rule(alice);
        _batch1(id, 3);
        (bool reached, bytes memory sig) = _requestAndDecrypt(id);
        assertTrue(reached);
        vm.expectEmit(true, true, false, true, address(escrow));
        emit ListenEscrow.AutoBuySkipped(id, TRACK, ListenEscrow.SkipReason.CurveRejected);
        vm.prank(keeper);
        escrow.settle(id, reached, sig);
        assertEq(escrow.getRule(id).spent, 0);
        assertEq(usdc.balanceOf(address(escrow)), 25 * USD);
        assertEq(usdc.allowance(address(escrow), address(curve)), 0);
    }

    function test_Settle_TrackDailyCap() public {
        vm.prank(owner);
        escrow.setTrackDailyCap(1);
        uint256 a = _rule(alice);
        uint256 b = _rule(bob);
        uint256[] memory ids = new uint256[](2);
        uint32[] memory vals = new uint32[](2);
        ids[0] = a;
        ids[1] = b;
        vals[0] = 3;
        vals[1] = 3;
        _batch(ids, vals);
        _checkAndSettle(a);
        (bool reached, bytes memory sig) = _requestAndDecrypt(b);
        vm.expectEmit(true, true, false, true, address(escrow));
        emit ListenEscrow.AutoBuySkipped(b, TRACK, ListenEscrow.SkipReason.TrackDailyCapReached);
        vm.prank(keeper);
        escrow.settle(b, reached, sig);
        assertEq(token.balanceOf(bob), 0);
        vm.warp(block.timestamp + 1 days);
        _checkAndSettle(b);
        assertGt(token.balanceOf(bob), 0);
    }

    function test_Settle_WrongPlaintextRejected() public {
        uint256 id = _rule(alice);
        _batch1(id, 3);
        vm.prank(keeper);
        bytes32 h = escrow.requestCheck(id);
        (, uint256 plaintext, bytes memory sig) = keeperClient.decryptForTx_withoutACP(h);
        assertEq(plaintext, 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.InvalidDecryptResult.selector, id));
        escrow.settle(id, false, sig); // lie about the result
    }

    function test_Settle_SignatureForOtherHandleRejected() public {
        uint256 a = _rule(alice);
        uint256 b = _rule(bob);
        _batch1(a, 3);
        vm.prank(keeper);
        bytes32 ha = escrow.requestCheck(a);
        vm.prank(keeper);
        escrow.requestCheck(b);
        (,, bytes memory sigA) = keeperClient.decryptForTx_withoutACP(ha);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.InvalidDecryptResult.selector, b));
        escrow.settle(b, true, sigA);
    }

    function test_Settle_NoReplay() public {
        uint256 id = _rule(alice);
        _batch1(id, 3);
        vm.prank(keeper);
        bytes32 h = escrow.requestCheck(id);
        (,, bytes memory sig) = keeperClient.decryptForTx_withoutACP(h);
        vm.prank(keeper);
        escrow.settle(id, true, sig);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.NoPendingCheck.selector, id));
        escrow.settle(id, true, sig);
    }

    function test_Settle_RequiresPendingCheck() public {
        uint256 id = _rule(alice);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.NoPendingCheck.selector, id));
        escrow.settle(id, true, "");
    }

    function test_Settle_AfterCancelReverts() public {
        uint256 id = _rule(alice);
        _batch1(id, 3);
        vm.prank(keeper);
        bytes32 h = escrow.requestCheck(id);
        (,, bytes memory sig) = keeperClient.decryptForTx_withoutACP(h);
        vm.prank(alice);
        escrow.cancel(id);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ListenEscrow.RuleNotActive.selector, id));
        escrow.settle(id, true, sig);
    }

    // ================================================================ access control

    function test_Keeper_Only() public {
        uint256 id = _rule(alice);
        vm.startPrank(alice);
        vm.expectRevert(ListenEscrow.NotKeeper.selector);
        escrow.requestCheck(id);
        vm.expectRevert(ListenEscrow.NotKeeper.selector);
        escrow.settle(id, true, "");
        vm.stopPrank();
    }

    function test_EscrowAdmin_OnlyOwner() public {
        vm.startPrank(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        escrow.setKeeper(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        escrow.setTrackDailyCap(1);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        escrow.setRegistry(alice);
        vm.stopPrank();
        vm.prank(owner);
        vm.expectRevert(ListenEscrow.RegistryAlreadySet.selector);
        escrow.setRegistry(alice);
    }

    function test_RegistryAdmin_OnlyOwner() public {
        vm.startPrank(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        registry.setRelayer(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        registry.setAttestor(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        registry.setGuardian(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        registry.setMaxIncrementPerBatch(9);
        vm.stopPrank();

        vm.prank(owner);
        registry.setRelayer(bob);
        assertEq(registry.relayer(), bob);
        vm.prank(owner);
        vm.expectRevert(PlayRegistry.InvalidMaxIncrement.selector);
        registry.setMaxIncrementPerBatch(0);
    }
}
