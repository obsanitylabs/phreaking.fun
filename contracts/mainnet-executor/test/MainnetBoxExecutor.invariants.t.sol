// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {MainnetBoxExecutor} from "../src/MainnetBoxExecutor.sol";

import {MysteryBox} from "obs/MysteryBox.sol";
import {BoxTokenRegistry} from "obs/BoxTokenRegistry.sol";
import {TokenPricer} from "obs/TokenPricer.sol";
import {RolePriceSource} from "obs/RolePriceSource.sol";

import {TestToken, MockWETH, MockRouter, DualQuote} from "./MainnetBoxExecutor.t.sol";

/// @notice OBS-670 §7 delta-form invariants. The handler drives real `MysteryBox` deposits and forced
///         dust injections; the invariant functions assert the executor's balances always return to the
///         tracked pre-action snapshots (no deposit-attributable residual), so a future custody bug fails
///         CI. Dust is *expected* to persist — the deltas are snapshots, not absolute-zero checks (D-1).
contract MainnetBoxExecutorHandler is Test {
    MainnetBoxExecutor public executor;
    MysteryBox public box;
    TestToken public token;
    TestToken public outToken;
    MockWETH public weth;
    MockRouter public router;

    address public constant USER = address(0xB0B);

    uint256 public expectedTokenBalance;
    uint256 public expectedNativeBalance;
    uint256 public expectedWethBalance;
    bool public onlyBoxesSettled = true;

    constructor(
        MainnetBoxExecutor executor_,
        MysteryBox box_,
        TestToken token_,
        TestToken outToken_,
        MockWETH weth_,
        MockRouter router_
    ) {
        executor = executor_;
        box = box_;
        token = token_;
        outToken = outToken_;
        weth = weth_;
        router = router_;
        _syncExpected();
    }

    function _syncExpected() internal {
        expectedTokenBalance = token.balanceOf(address(executor));
        expectedNativeBalance = address(executor).balance;
        expectedWethBalance = weth.balanceOf(address(executor));
    }

    function depositErc20(uint256 amount) external {
        amount = bound(amount, 1e12, 10 ether);
        token.mint(USER, amount);
        vm.prank(USER);
        token.approve(address(box), amount);

        uint256 preToken = token.balanceOf(address(executor));
        uint256 preNative = address(executor).balance;
        uint256 preWeth = weth.balanceOf(address(executor));

        vm.prank(USER);
        try box.deposit(amount, address(token)) {} catch {}

        // A successful settlement leaves every executor balance unchanged; a failed one rolls back.
        expectedTokenBalance = preToken;
        expectedNativeBalance = preNative;
        expectedWethBalance = preWeth;
    }

    function depositNative(uint256 amount) external {
        amount = bound(amount, 1e12, 10 ether);
        vm.deal(USER, amount);

        uint256 preToken = token.balanceOf(address(executor));
        uint256 preNative = address(executor).balance;
        uint256 preWeth = weth.balanceOf(address(executor));

        vm.prank(USER);
        try box.deposit{value: amount}(amount, address(0)) {} catch {}

        expectedTokenBalance = preToken;
        expectedNativeBalance = preNative;
        expectedWethBalance = preWeth;
    }

    function injectTokenDust(uint256 dust) external {
        dust = bound(dust, 0, 1e6);
        token.mint(address(executor), dust);
        expectedTokenBalance = token.balanceOf(address(executor));
    }

    function injectNativeDust(uint256 dust) external {
        dust = bound(dust, 0, 1e6);
        vm.deal(address(executor), address(executor).balance + dust);
        expectedNativeBalance = address(executor).balance;
    }

    function injectWethDust(uint256 dust) external {
        dust = bound(dust, 0, 1e6);
        vm.deal(address(this), dust);
        weth.deposit{value: dust}();
        weth.transfer(address(executor), dust);
        expectedWethBalance = weth.balanceOf(address(executor));
    }

    /// @dev A direct, non-box settlement attempt must always revert (caller authentication).
    function tryDirectSettle() external {
        vm.prank(address(0xBAD));
        (bool ok,) = address(executor)
            .call(
                abi.encodeWithSelector(
                    MainnetBoxExecutor.execute.selector, USER, address(0xBAD), address(token), 1 ether, 2000e8
                )
            );
        if (ok) onlyBoxesSettled = false;
    }
}

/// @notice Invariant target. See `MainnetBoxExecutorHandler` for the action model.
contract MainnetBoxExecutorInvariants is Test {
    MainnetBoxExecutor internal executor;
    BoxTokenRegistry internal registry;
    TokenPricer internal pricer;
    DualQuote internal dual;
    MockWETH internal weth;
    MockRouter internal router;
    MysteryBox internal box;
    TestToken internal token;
    TestToken internal outToken;
    MainnetBoxExecutorHandler internal handler;

    address internal admin = address(0xA11CE);
    address internal guardian = address(0x6A2D);
    address internal keeperA = address(0xEEEEEE11);
    address internal keeperB = address(0xEEEEEE22);

    uint16 internal constant MIN_OUTPUT_VALUE_BPS = 5_000;
    uint24 internal constant FEE = 3_000;

    function setUp() public {
        dual = new DualQuote();
        registry = new BoxTokenRegistry(admin);
        pricer = dual.deploy(admin, keeperA, keeperB);
        weth = new MockWETH();
        router = new MockRouter();
        box = new MysteryBox(registry, pricer, admin);
        token = new TestToken(18);
        outToken = new TestToken(18);

        dual.quote(address(token), 2000e8, 18);
        dual.quote(address(outToken), 2000e8, 18);
        dual.quote(address(weth), 2000e8, 18);
        dual.quote(address(0), 2000e8, 18);

        router.setRate(address(token), address(outToken), 1e18);
        router.setRate(address(weth), address(outToken), 1e18);
        outToken.mint(address(router), 1_000_000 ether);

        vm.startPrank(admin);
        registry.registerToken(address(token), 18);
        registry.registerToken(address(outToken), 18);
        registry.registerToken(address(weth), 18);
        registry.registerToken(address(0), 18);
        registry.setPoolMembership(BoxTokenRegistry.BoxType.MYSTERY, address(token), true);
        registry.setPoolMembership(BoxTokenRegistry.BoxType.MYSTERY, address(outToken), true);
        registry.setPoolMembership(BoxTokenRegistry.BoxType.MYSTERY, address(weth), true);
        registry.setPoolMembership(BoxTokenRegistry.BoxType.MYSTERY, address(0), true);
        vm.stopPrank();

        address[] memory boxes = new address[](1);
        boxes[0] = address(box);
        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](2);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(token),
            path: abi.encodePacked(address(token), FEE, address(outToken)),
            tokenOut: address(outToken),
            outputValueBps: 10_000,
            slippageBps: 100
        });
        routes[1] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(0),
            path: abi.encodePacked(address(weth), FEE, address(outToken)),
            tokenOut: address(outToken),
            outputValueBps: 10_000,
            slippageBps: 100
        });

        executor = new MainnetBoxExecutor(
            admin, guardian, address(router), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
        vm.prank(admin);
        box.setExecutor(address(executor));

        handler = new MainnetBoxExecutorHandler(executor, box, token, outToken, weth, router);
        targetContract(address(handler));

        bytes4[] memory selectors = new bytes4[](6);
        selectors[0] = MainnetBoxExecutorHandler.depositErc20.selector;
        selectors[1] = MainnetBoxExecutorHandler.depositNative.selector;
        selectors[2] = MainnetBoxExecutorHandler.injectTokenDust.selector;
        selectors[3] = MainnetBoxExecutorHandler.injectNativeDust.selector;
        selectors[4] = MainnetBoxExecutorHandler.injectWethDust.selector;
        selectors[5] = MainnetBoxExecutorHandler.tryDirectSettle.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @notice No deposit-attributable ERC-20 residual: the executor's input-token balance always
    ///         equals the pre-action snapshot (forced dust included in the snapshot is tolerated).
    function invariant_ExecutorHoldsNoDepositAttributableTokenBalance() public view {
        assertEq(
            token.balanceOf(address(executor)), handler.expectedTokenBalance(), "deposit-attributable token residual"
        );
    }

    /// @notice No deposit-attributable native residual.
    function invariant_ExecutorHoldsNoDepositAttributableNative() public view {
        assertEq(address(executor).balance, handler.expectedNativeBalance(), "deposit-attributable native residual");
    }

    /// @notice No WETH residual on the native path (delta form).
    function invariant_ExecutorHoldsNoWethResidual() public view {
        assertEq(weth.balanceOf(address(executor)), handler.expectedWethBalance(), "WETH residual");
    }

    /// @notice Every state-changing settlement had `msg.sender == boxType` and `msg.sender ∈ isBox`.
    function invariant_OnlyBoxesCanSettle() public view {
        assertTrue(handler.onlyBoxesSettled(), "a non-box caller settled a deposit");
    }
}
