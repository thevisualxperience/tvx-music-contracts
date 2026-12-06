// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

import {TrackFactory} from "../src/TrackFactory.sol";
import {TrackCurve} from "../src/TrackCurve.sol";
import {TrackToken} from "../src/TrackToken.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

/// @dev Shared fixture: $0.01 start, +$0.000001 per copy, 1M copies, 1% fee, $1,000 trade cap, 100k copies wallet cap.
abstract contract CurveFixture is Test {
    MockUSDC usdc;
    TrackFactory factory;
    TrackCurve curve;
    TrackToken token;

    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint256 constant TRACK = 42;
    uint256 constant COPY = 1e18;
    uint256 constant USD = 1e6;

    function defaultParams() internal pure returns (TrackCurve.CurveParams memory p) {
        p = TrackCurve.CurveParams({
            p0: 10_000, // $0.01
            slope: 1e18, // +1 USDC unit ($0.000001) per copy sold
            supply: 1_000_000 * COPY,
            feeBps: 100, // 1%
            maxTradeUsdc: 1_000 * USD,
            maxWalletCopies: 100_000 * COPY
        });
    }

    function _deploy(TrackCurve.CurveParams memory p) internal {
        usdc = new MockUSDC();
        factory = new TrackFactory(owner, usdc, treasury);
        vm.prank(owner);
        curve = factory.createTrack(TRACK, "TVX Copy: Test", "TVX42", p);
        token = curve.token();
    }

    function _fund(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.prank(who);
        usdc.approve(address(curve), type(uint256).max);
        vm.prank(who);
        token.approve(address(curve), type(uint256).max);
    }
}

contract TrackCurveTest is CurveFixture {
    function setUp() public {
        _deploy(defaultParams());
        _fund(alice, 1_000_000 * USD);
        _fund(bob, 1_000_000 * USD);
    }

    // ------------------------------------------------------------ math

    function test_InitialState() public view {
        assertEq(token.totalSupply(), 1_000_000 * COPY);
        assertEq(token.balanceOf(address(curve)), 1_000_000 * COPY);
        assertEq(curve.sold(), 0);
        assertEq(curve.spotPrice(), 10_000);
        assertEq(token.trackId(), TRACK);
        assertEq(token.curve(), address(curve));
    }

    function test_CostFormula_HandComputed() public view {
        // cost(0, 1000 copies) = 1000 * $0.01 + 1 unit * 1000^2 / 2 = $10 + $0.50
        assertEq(curve.costBetween(0, 1000 * COPY), 10_500_000);
        // cost(1000, 2000) = 1000 * (0.01 + 0.001) + 0.5 * 1000^2 * 1e-6 = 11 + 0.5 = $11.50
        assertEq(curve.costBetween(1000 * COPY, 2000 * COPY), 11_500_000);
        // spot price after 1000 copies = 10_000 + 1000 = 11_000
    }

    function test_Buy_Basic() public {
        uint256 usdcIn = 101 * USD; // $1.01 fee (1%, rounded up) + $99.99 net
        (uint256 quoted, uint256 qFee) = curve.quoteBuy(usdcIn);
        vm.prank(alice);
        uint256 out = curve.buy(usdcIn, quoted);

        assertEq(out, quoted);
        assertEq(qFee, 1_010_000);
        assertEq(token.balanceOf(alice), out);
        assertEq(curve.sold(), out);
        assertEq(usdc.balanceOf(treasury), qFee);
        assertEq(curve.reserve(), usdcIn - qFee);
        assertEq(usdc.balanceOf(address(curve)), usdcIn - qFee);
        // never overpays: ceil(exact cost) <= net
        assertLe(curve.costBetween(0, out), usdcIn - qFee);
        // and is tight to within 3 base units of copies
        assertGt(curve.costBetween(0, out + 3), usdcIn - qFee);
        assertEq(curve.spotPrice(), 10_000 + out / COPY);
    }

    function test_Sell_Basic() public {
        vm.prank(alice);
        uint256 copies = curve.buy(500 * USD, 0);
        uint256 half = copies / 2;
        (uint256 quoted, uint256 fee) = curve.quoteSell(half);
        uint256 balBefore = usdc.balanceOf(alice);
        uint256 treasuryBefore = usdc.balanceOf(treasury);

        vm.prank(alice);
        uint256 out = curve.sell(half, quoted);

        assertEq(out, quoted);
        assertEq(usdc.balanceOf(alice) - balBefore, out);
        assertEq(usdc.balanceOf(treasury) - treasuryBefore, fee);
        assertEq(curve.sold(), copies - half);
        assertEq(token.balanceOf(alice), copies - half);
    }

    function test_RoundTrip_NoProfit() public {
        uint256 start = usdc.balanceOf(alice);
        vm.startPrank(alice);
        uint256 copies = curve.buy(1_000 * USD, 0);
        curve.sell(copies, 0);
        vm.stopPrank();
        assertLt(usdc.balanceOf(alice), start);
        assertEq(curve.sold(), 0);
    }

    function test_PriceRisesWithBuys() public {
        uint256 p0 = curve.spotPrice();
        vm.prank(alice);
        uint256 a = curve.buy(100 * USD, 0);
        uint256 p1 = curve.spotPrice();
        vm.prank(bob);
        uint256 b = curve.buy(100 * USD, 0);
        assertGt(p1, p0);
        assertLt(b, a, "same USDC buys fewer copies later");
    }

    // ------------------------------------------------------------ slippage

    function test_Buy_RevertsOnSlippage() public {
        (uint256 quoted,) = curve.quoteBuy(100 * USD);
        // someone front-runs
        vm.prank(bob);
        curve.buy(500 * USD, 0);
        vm.prank(alice);
        vm.expectPartialRevert(TrackCurve.SlippageExceeded.selector);
        curve.buy(100 * USD, quoted);
    }

    function test_Sell_RevertsOnSlippage() public {
        vm.prank(alice);
        uint256 copies = curve.buy(100 * USD, 0);
        (uint256 quoted,) = curve.quoteSell(copies);
        vm.prank(alice);
        vm.expectPartialRevert(TrackCurve.SlippageExceeded.selector);
        curve.sell(copies, quoted + 1);
    }

    // ------------------------------------------------------------ caps

    function test_Buy_TradeCap() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TrackCurve.TradeCapExceeded.selector, 1_000 * USD + 1, 1_000 * USD));
        curve.buy(1_000 * USD + 1, 0);
    }

    function test_Sell_TradeCap() public {
        vm.prank(owner);
        curve.setCaps(1_000 * USD, 1_000_000 * COPY);
        vm.startPrank(alice);
        uint256 c1 = curve.buy(1_000 * USD, 0);
        uint256 c2 = curve.buy(1_000 * USD, 0);
        vm.expectPartialRevert(TrackCurve.TradeCapExceeded.selector);
        curve.sell(c1 + c2, 0);
        vm.stopPrank();
    }

    function test_Buy_WalletCap() public {
        vm.prank(owner);
        curve.setCaps(1_000 * USD, 5_000 * COPY);
        vm.prank(alice);
        curve.buy(40 * USD, 0); // ~3,800 copies
        vm.prank(alice);
        vm.expectPartialRevert(TrackCurve.WalletCapExceeded.selector);
        curve.buy(40 * USD, 0);
    }

    function test_Buy_InsufficientSupply() public {
        TrackCurve.CurveParams memory p = defaultParams();
        p.supply = 100 * COPY;
        p.maxWalletCopies = 100 * COPY;
        _deploy(p);
        _fund(alice, 1_000 * USD);
        vm.prank(alice);
        vm.expectPartialRevert(TrackCurve.InsufficientSupply.selector);
        curve.buy(10 * USD, 0);
    }

    function test_ZeroAmounts() public {
        vm.startPrank(alice);
        vm.expectRevert(TrackCurve.ZeroAmount.selector);
        curve.buy(0, 0);
        vm.expectRevert(TrackCurve.ZeroAmount.selector);
        curve.sell(0, 0);
        vm.stopPrank();
    }

    function test_Sell_MoreThanSold() public {
        vm.prank(alice);
        vm.expectPartialRevert(TrackCurve.InsufficientSold.selector);
        curve.sell(1, 0);
    }

    // ------------------------------------------------------------ fees

    function test_Fee_RoundsUp() public view {
        (, uint256 fee) = curve.quoteBuy(1); // 1 unit * 1% = 0.01 -> 1
        assertEq(fee, 1);
        (, fee) = curve.quoteBuy(100);
        assertEq(fee, 1);
        (, fee) = curve.quoteBuy(101);
        assertEq(fee, 2);
    }

    function test_Fee_ZeroFee() public {
        vm.prank(owner);
        curve.setFee(0);
        vm.prank(alice);
        curve.buy(100 * USD, 0);
        assertEq(usdc.balanceOf(treasury), 0);
        assertEq(curve.reserve(), 100 * USD);
    }

    function test_SetFee_Bounds() public {
        vm.prank(owner);
        vm.expectRevert(TrackCurve.InvalidParams.selector);
        curve.setFee(1_001);
    }

    // ------------------------------------------------------------ admin / access

    function test_Admin_OnlyOwner() public {
        vm.startPrank(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        curve.setFee(10);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        curve.setCaps(1, 1);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        curve.setTreasury(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        curve.pause();
        vm.stopPrank();
    }

    function test_Pause() public {
        vm.prank(owner);
        curve.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        curve.buy(1 * USD, 0);
        vm.prank(owner);
        curve.unpause();
        vm.prank(alice);
        curve.buy(1 * USD, 0);
    }

    function test_DonationDoesNotMovePrice() public {
        usdc.mint(address(curve), 1_000 * USD);
        assertEq(curve.spotPrice(), 10_000);
        assertEq(curve.reserve(), 0);
    }

    function test_BuyFor_RecipientGetsCopies() public {
        vm.prank(alice);
        uint256 out = curve.buyFor(bob, 10 * USD, 0);
        assertEq(token.balanceOf(bob), out);
        assertEq(token.balanceOf(alice), 0);
    }

    function test_Events_Bought() public {
        (uint256 q, uint256 fee) = curve.quoteBuy(10 * USD);
        vm.expectEmit(true, true, false, true, address(curve));
        emit TrackCurve.Bought(alice, alice, 10 * USD, fee, q, q, 10_000 + q / COPY);
        vm.prank(alice);
        curve.buy(10 * USD, 0);
    }
}

/// @notice Fuzz tests on the curve math with caps opened up.
contract TrackCurveFuzzTest is CurveFixture {
    function setUp() public {
        TrackCurve.CurveParams memory p = defaultParams();
        p.maxTradeUsdc = 1_000_000 * USD;
        p.maxWalletCopies = p.supply;
        p.supply = 1_000_000_000 * COPY; // large so supply rarely binds
        p.maxWalletCopies = p.supply;
        _deploy(p);
        _fund(alice, 100_000_000 * USD);
        _fund(bob, 100_000_000 * USD);
    }

    /// @dev Copies out never cost more than the net USDC paid, and are near-optimal.
    function testFuzz_BuyNeverOverpays(uint256 preBuy, uint256 usdcIn) public {
        preBuy = bound(preBuy, 0, 1_000_000 * USD);
        usdcIn = bound(usdcIn, 1, 1_000_000 * USD);
        if (preBuy > 0) {
            (uint256 pq,) = curve.quoteBuy(preBuy);
            if (pq > 0) {
                vm.prank(bob);
                curve.buy(preBuy, 0);
            }
        }
        uint256 a = curve.sold();
        (uint256 d, uint256 fee) = curve.quoteBuy(usdcIn);
        uint256 net = usdcIn - fee;
        assertLe(curve.costBetween(a, a + d), net, "overpaid");
        assertGt(curve.costBetween(a, a + d + 3), net, "not near-optimal");
    }

    /// @dev Buy then immediately sell everything never returns more USDC than was paid.
    function testFuzz_RoundTripNeverProfits(uint256 preBuy, uint256 usdcIn) public {
        preBuy = bound(preBuy, 0, 1_000_000 * USD);
        usdcIn = bound(usdcIn, 1 * USD, 1_000_000 * USD);
        if (preBuy >= 1 * USD) {
            vm.prank(bob);
            curve.buy(preBuy, 0);
        }
        uint256 start = usdc.balanceOf(alice);
        vm.startPrank(alice);
        uint256 copies = curve.buy(usdcIn, 0);
        (uint256 out,) = curve.quoteSell(copies);
        if (out > 0) curve.sell(copies, 0);
        vm.stopPrank();
        assertLe(usdc.balanceOf(alice), start);
    }

    /// @dev After arbitrary buys by two users, both can always sell everything back (solvency),
    ///      and the reserve covers the exact integral of the remaining sold supply.
    function testFuzz_Solvency(uint256[6] memory amounts, uint256 sellFirst) public {
        for (uint256 i; i < amounts.length; ++i) {
            uint256 amt = bound(amounts[i], 1 * USD, 500_000 * USD);
            vm.prank(i % 2 == 0 ? alice : bob);
            curve.buy(amt, 0);
            assertGe(curve.reserve(), curve.costBetween(0, curve.sold()) - 1, "reserve below curve integral");
        }
        address first = sellFirst % 2 == 0 ? alice : bob;
        address second = first == alice ? bob : alice;
        uint256 b1 = token.balanceOf(first);
        uint256 b2 = token.balanceOf(second);
        _sellAll(first, b1);
        _sellAll(second, b2);
        assertEq(curve.sold(), 0);
        // whatever dust remains is protocol rounding, never negative
        assertEq(usdc.balanceOf(address(curve)), curve.reserve());
    }

    /// @dev Sell a position in 8 chunks so each stays under the per-trade cap.
    function _sellAll(address who, uint256 amount) internal {
        uint256 chunk = amount / 8;
        vm.startPrank(who);
        for (uint256 i; i < 7; ++i) {
            if (chunk > 0) curve.sell(chunk, 0);
        }
        curve.sell(amount - chunk * 7, 0);
        vm.stopPrank();
    }

    /// @dev Quote and execution agree.
    function testFuzz_QuoteMatchesExecution(uint256 usdcIn) public {
        usdcIn = bound(usdcIn, 1 * USD, 1_000_000 * USD);
        (uint256 q,) = curve.quoteBuy(usdcIn);
        vm.prank(alice);
        uint256 out = curve.buy(usdcIn, q);
        assertEq(out, q);
    }
}

contract TrackFactoryTest is CurveFixture {
    function setUp() public {
        _deploy(defaultParams());
    }

    function test_CreateTrack_Registers() public view {
        assertEq(address(factory.curveOf(TRACK)), address(curve));
        assertEq(address(factory.tokenOf(TRACK)), address(token));
        assertEq(factory.trackCount(), 1);
        assertEq(factory.trackIds(0), TRACK);
        assertEq(curve.owner(), owner);
        assertEq(curve.treasury(), treasury);
        assertEq(address(curve.usdc()), address(usdc));
        assertEq(token.name(), "TVX Copy: Test");
        assertEq(token.symbol(), "TVX42");
        assertEq(token.decimals(), 18);
    }

    function test_CreateTrack_Duplicate() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TrackFactory.TrackExists.selector, TRACK));
        factory.createTrack(TRACK, "x", "x", defaultParams());
    }

    function test_CreateTrack_OnlyOwner() public {
        vm.prank(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        factory.createTrack(7, "x", "x", defaultParams());
    }

    function test_CreateTrack_EmitsEvent() public {
        TrackCurve.CurveParams memory p = defaultParams();
        vm.expectEmit(true, false, false, false, address(factory));
        emit TrackFactory.TrackCreated(7, address(0), address(0), "", "", 0, 0, 0, 0);
        vm.prank(owner);
        factory.createTrack(7, "Seven", "S7", p);
    }

    function test_CreateTrack_RejectsBadParams() public {
        TrackCurve.CurveParams memory p = defaultParams();
        p.slope = 1; // below MIN_SLOPE
        vm.prank(owner);
        vm.expectRevert(TrackCurve.InvalidParams.selector);
        factory.createTrack(8, "x", "x", p);

        p = defaultParams();
        p.p0 = 0;
        vm.prank(owner);
        vm.expectRevert(TrackCurve.InvalidParams.selector);
        factory.createTrack(8, "x", "x", p);

        p = defaultParams();
        p.feeBps = 1_001;
        vm.prank(owner);
        vm.expectRevert(TrackCurve.InvalidParams.selector);
        factory.createTrack(8, "x", "x", p);

        p = defaultParams();
        p.maxWalletCopies = p.supply + 1;
        vm.prank(owner);
        vm.expectRevert(TrackCurve.InvalidParams.selector);
        factory.createTrack(8, "x", "x", p);
    }

    function test_SetTreasury() public {
        vm.prank(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        factory.setTreasury(alice);
        vm.prank(owner);
        factory.setTreasury(bob);
        vm.prank(owner);
        TrackCurve c2 = factory.createTrack(9, "x", "x", defaultParams());
        assertEq(c2.treasury(), bob);
        assertEq(curve.treasury(), treasury, "existing curve unchanged");
    }
}
