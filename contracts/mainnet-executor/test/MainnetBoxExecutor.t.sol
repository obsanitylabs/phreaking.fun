// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {MainnetBoxExecutor} from "../src/MainnetBoxExecutor.sol";
import {IMainnetSwapRouter} from "../src/interfaces/IMainnetSwapRouter.sol";
import {IWETH} from "../src/interfaces/IWETH.sol";

import {MysteryBox} from "obs/MysteryBox.sol";
import {MysteryBoxBase} from "obs/MysteryBoxBase.sol";
import {BoxTokenRegistry} from "obs/BoxTokenRegistry.sol";
import {TokenPricer} from "obs/TokenPricer.sol";
import {RolePriceSource} from "obs/RolePriceSource.sol";
import {IERC20} from "obs/interfaces/IERC20.sol";

// ---------------------------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------------------------

/// @dev Minimal ERC-20 with public mint, used for the box's input token and the executor's output.
contract TestToken {
    string public name = "Test Token";
    string public symbol = "TEST";
    uint8 public decimals;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public virtual returns (bool) {
        uint256 a = allowance[from][msg.sender];
        require(a >= amount, "TestToken: insufficient allowance");
        if (a != type(uint256).max) allowance[from][msg.sender] = a - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount, "TestToken: insufficient balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

/// @dev Minimal WETH implementing the executor's `IWETH` surface (deposit/withdraw + ERC-20).
contract MockWETH is IWETH {
    string public name = "Wrapped Ether";
    string public symbol = "WETH";
    uint8 public decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
        totalSupply += msg.value;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "MockWETH: withdraw failed");
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        require(a >= amount, "MockWETH: insufficient allowance");
        if (a != type(uint256).max) allowance[from][msg.sender] = a - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount, "MockWETH: insufficient balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

/// @dev Deterministic single-hop router. Pulls `amountIn` of the path's first token from the caller and
///      delivers `amountIn * outPerIn / 1e18` of the path's last token to `recipient`. Reverts when the
///      delivered amount is below `amountOutMinimum` (mirrors a real exactInput slippage guard).
contract MockRouter is IMainnetSwapRouter {
    mapping(address => mapping(address => uint256)) public outPerIn;

    function setRate(address tokenIn, address tokenOut, uint256 rate1e18) external {
        outPerIn[tokenIn][tokenOut] = rate1e18;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut) {
        address tokenIn = _first20(params.path);
        address tokenOut = _last20(params.path);
        uint256 rate = outPerIn[tokenIn][tokenOut];
        require(rate != 0, "MockRouter: no rate");
        amountOut = params.amountIn * rate / 1e18;
        require(amountOut >= params.amountOutMinimum, "MockRouter: insufficient output");
        require(IERC20(tokenIn).transferFrom(msg.sender, address(this), params.amountIn), "MockRouter: pull failed");
        require(IERC20(tokenOut).transfer(params.recipient, amountOut), "MockRouter: pay failed");
    }

    function _first20(bytes calldata path) internal pure returns (address token) {
        uint256 word;
        assembly {
            word := calldataload(path.offset)
        }
        token = address(uint160(word >> 96));
    }

    function _last20(bytes calldata path) internal pure returns (address token) {
        uint256 word;
        assembly {
            word := calldataload(add(path.offset, sub(path.length, 20)))
        }
        token = address(uint160(word >> 96));
    }
}

/// @dev Router that re-enters the executor during the swap to prove the nonReentrant guard holds.
contract ReentrantRouter is IMainnetSwapRouter {
    MainnetBoxExecutor public executor;
    bool public armed;

    function arm(MainnetBoxExecutor e) external {
        executor = e;
        armed = true;
    }

    function exactInput(ExactInputParams calldata) external payable returns (uint256) {
        if (armed) {
            armed = false;
            executor.execute(address(0x1111), address(this), address(this), 1, 1);
        }
        return 0;
    }
}

/// @dev Input token whose `transferFrom` re-enters the executor during the pull.
contract ReentrantToken is TestToken {
    MainnetBoxExecutor public executor;
    bool public armed;

    constructor() TestToken(18) {}

    function arm(MainnetBoxExecutor e) external {
        executor = e;
        armed = true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (armed && to == address(executor)) {
            armed = false;
            executor.execute(address(0x1111), address(this), address(this), amount, 1);
        }
        return super.transferFrom(from, to, amount);
    }
}

/// @dev Two independent keepers publishing the same quote, wired into the fleet `TokenPricer`.
contract DualQuote {
    TokenPricer public pricer;
    RolePriceSource public primary;
    RolePriceSource public secondary;

    function deploy(address admin, address keeperA, address keeperB) external returns (TokenPricer) {
        primary = new RolePriceSource(address(this));
        secondary = new RolePriceSource(address(this));
        pricer = new TokenPricer(admin, primary, secondary);
        primary.grantRole(primary.KEEPER_ROLE(), keeperA);
        secondary.grantRole(secondary.KEEPER_ROLE(), keeperB);
        primary.grantRole(primary.KEEPER_ROLE(), address(this));
        secondary.grantRole(secondary.KEEPER_ROLE(), address(this));
        primary.grantRole(primary.DEFAULT_ADMIN_ROLE(), admin);
        secondary.grantRole(secondary.DEFAULT_ADMIN_ROLE(), admin);
        return pricer;
    }

    function quote(address token, uint256 priceUSDPerWhole, uint8 decimals_) external {
        primary.setQuote(token, priceUSDPerWhole, decimals_);
        secondary.setQuote(token, priceUSDPerWhole, decimals_);
    }

    function quoteOnlyPrimary(address token, uint256 priceUSDPerWhole, uint8 decimals_) external {
        primary.setQuote(token, priceUSDPerWhole, decimals_);
    }
}

// ---------------------------------------------------------------------------------------------
// Unit / integration tests
// ---------------------------------------------------------------------------------------------

/// @notice OBS-670 §7 unit + integration suite for `MainnetBoxExecutor`, driven through the real
///         `MysteryBox` deposit pipeline so the frozen `IBoxExecutor` obligations are exercised.
contract MainnetBoxExecutorTest is Test {
    MainnetBoxExecutor internal executor;
    BoxTokenRegistry internal registry;
    TokenPricer internal pricer;
    DualQuote internal dual;
    MockWETH internal weth;
    MockRouter internal router;
    MysteryBox internal box;

    TestToken internal token; // input token for ERC-20 tests
    TestToken internal outToken; // settlement output token

    address internal admin = address(0xA11CE);
    address internal guardian = address(0x6A2D);
    address internal multisig = address(0x5AFE);
    address internal user = address(0xB0B);
    address internal keeperA = address(0xEEEEEE11);
    address internal keeperB = address(0xEEEEEE22);

    uint16 internal constant MIN_OUTPUT_VALUE_BPS = 5_000;
    uint24 internal constant FEE = 3_000;
    string internal constant REENTRANCY = "ReentrancyGuardReentrantCall()";

    function setUp() public {
        dual = new DualQuote();
        registry = new BoxTokenRegistry(admin);
        pricer = dual.deploy(admin, keeperA, keeperB);
        weth = new MockWETH();
        router = new MockRouter();
        box = new MysteryBox(registry, pricer, admin);
        token = new TestToken(18);
        outToken = new TestToken(18);

        // Quote both tokens at $2000 (1:1 parity) and native at $2000.
        dual.quote(address(token), 2000e8, 18);
        dual.quote(address(outToken), 2000e8, 18);
        dual.quote(address(weth), 2000e8, 18);
        dual.quote(address(0), 2000e8, 18);

        // Router delivers 1:1 by default.
        router.setRate(address(token), address(outToken), 1e18);
        router.setRate(address(weth), address(outToken), 1e18);

        // Fund the router's output reserve.
        outToken.mint(address(router), 1_000_000 ether);

        // Register + pool-membership for the box.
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

        executor = _deployExecutorBoth();
        vm.prank(admin);
        box.setExecutor(address(executor));
    }

    // ---- helpers -----------------------------------------------------------------------

    function _path(address tokenIn, address tokenOut) internal pure returns (bytes memory) {
        return abi.encodePacked(tokenIn, FEE, tokenOut);
    }

    /// @dev Executor with an ERC-20 route and a native route, both settling to `outToken`.
    function _deployExecutorBoth() internal returns (MainnetBoxExecutor) {
        address[] memory boxes = new address[](1);
        boxes[0] = address(box);

        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](2);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(token),
            path: _path(address(token), address(outToken)),
            tokenOut: address(outToken),
            outputValueBps: 10_000,
            slippageBps: 100
        });
        routes[1] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(0),
            path: _path(address(weth), address(outToken)),
            tokenOut: address(outToken),
            outputValueBps: 10_000,
            slippageBps: 100
        });

        return new MainnetBoxExecutor(
            admin, guardian, address(router), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
    }

    function _deployExecutor(address outputToken, bool quoteOutput) internal returns (MainnetBoxExecutor) {
        return _deployExecutorWithRoute(address(token), address(0), outputToken, quoteOutput, 10_000, 100);
    }

    function _deployExecutorWithRoute(
        address tokenIn,
        address nativeKey,
        address outputToken,
        bool quoteOutput,
        uint16 outputValueBps,
        uint16 slippageBps
    ) internal returns (MainnetBoxExecutor) {
        if (quoteOutput && !_isQuoted(outputToken)) {
            dual.quote(outputToken, 2000e8, 18);
        }
        address executorTokenIn = tokenIn == address(0) ? nativeKey : tokenIn;

        address[] memory boxes = new address[](1);
        boxes[0] = address(box);

        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](1);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: executorTokenIn,
            path: _path(tokenIn == address(0) ? address(weth) : tokenIn, outputToken),
            tokenOut: outputToken,
            outputValueBps: outputValueBps,
            slippageBps: slippageBps
        });

        return new MainnetBoxExecutor(
            admin, guardian, address(router), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
    }

    function _isQuoted(address t) internal view returns (bool) {
        (uint256 p,,) = dual.primary().quote(t);
        return p != 0;
    }

    function _fundErc20(uint256 amount) internal {
        token.mint(user, amount);
        vm.prank(user);
        token.approve(address(box), amount);
    }

    // ---- happy path --------------------------------------------------------------------

    function test_Erc20Deposit_Settles_AndPaysUserAtomically() public {
        _fundErc20(1 ether);
        uint256 outBefore = outToken.balanceOf(user);

        vm.prank(user);
        address tokenOut = box.deposit(1 ether, address(token));

        assertEq(tokenOut, address(outToken), "executor must return the real output token");
        assertEq(outToken.balanceOf(user), outBefore + 1 ether, "user must receive the swap output");
        assertEq(token.balanceOf(address(executor)), 0, "executor must retain no input");
        assertEq(outToken.balanceOf(address(executor)), 0, "executor must retain no output");
    }

    function test_NativeDeposit_Settles_AndPaysUserAtomically() public {
        vm.deal(user, 1 ether);
        uint256 outBefore = outToken.balanceOf(user);

        vm.prank(user);
        address tokenOut = box.deposit{value: 1 ether}(1 ether, address(0));

        assertEq(tokenOut, address(outToken), "native path must return a non-zero output token");
        assertEq(outToken.balanceOf(user), outBefore + 1 ether, "user must receive the swap output");
        assertEq(address(executor).balance, 0, "executor must retain no native");
        assertEq(weth.balanceOf(address(executor)), 0, "executor must retain no WETH");
    }

    function test_Erc20Deposit_ReturnsRealTokenOut_NonZero() public {
        _fundErc20(1 ether);
        vm.prank(user);
        address tokenOut = box.deposit(1 ether, address(token));
        assertTrue(tokenOut != address(0), "output must be non-zero (closes F3)");
    }

    function test_NativeDeposit_ReturnsRealTokenOut_NonZero() public {
        vm.deal(user, 1 ether);
        vm.prank(user);
        address tokenOut = box.deposit{value: 1 ether}(1 ether, address(0));
        assertTrue(tokenOut != address(0), "native output must be non-zero (closes F3)");
    }

    // ---- caller authentication / cross-box isolation -----------------------------------

    function test_Execute_RevertsWhen_CallerNotBox() public {
        vm.prank(user);
        vm.expectRevert(MainnetBoxExecutor.CallerNotBox.selector);
        executor.execute(user, address(box), address(token), 1, 1e8);
    }

    function test_Execute_RevertsWhen_BoxNotAllowlisted() public {
        address rogue = address(0xBEEF);
        vm.prank(rogue);
        vm.expectRevert(MainnetBoxExecutor.UnknownBox.selector);
        executor.execute(user, rogue, address(token), 1, 1e8);
    }

    function test_Execute_ForeignBox_CannotPullFromAnotherBox() public {
        _fundErc20(1 ether);
        address rogue = address(0xBEEF);
        // Rogue claims to be the real box: `msg.sender == boxType` is true but auth must still reject.
        vm.prank(rogue);
        vm.expectRevert(MainnetBoxExecutor.UnknownBox.selector);
        executor.execute(user, rogue, address(token), 1 ether, 2000e8);

        // A real box claiming to be a different box fails the equality check first.
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.CallerNotBox.selector);
        executor.execute(user, rogue, address(token), 1 ether, 2000e8);
    }

    function test_Execute_RevertsWhen_BoxTypeMismatch() public {
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.CallerNotBox.selector);
        executor.execute(user, address(0xDEAD), address(token), 1, 1e8);
    }

    // ---- slippage / output bound -------------------------------------------------------

    function test_Execute_RevertsWhen_OutputBelowMinOut() public {
        _fundErc20(1 ether);
        router.setRate(address(token), address(outToken), 0.5e18); // deliver half of parity

        vm.prank(user);
        vm.expectRevert("MockRouter: insufficient output");
        box.deposit(1 ether, address(token));

        assertEq(token.balanceOf(user), 1 ether, "user keeps the deposit on a failed settlement");
    }

    function test_Execute_SlippageBps_IsRespected_PerRoute() public {
        _fundErc20(1 ether);
        // Route with a 50% slippage bound accepts a 40% haircut ...
        MainnetBoxExecutor loose =
            _deployExecutorWithRoute(address(token), address(0), address(outToken), true, 10_000, 5_000);
        vm.prank(admin);
        box.setExecutor(address(loose));
        router.setRate(address(token), address(outToken), 0.6e18);
        vm.prank(user);
        address out = box.deposit(1 ether, address(token));
        assertEq(out, address(outToken), "loose route must settle");

        // ... while a tight 1% route reverts the same haircut.
        _fundErc20(1 ether);
        MainnetBoxExecutor tight =
            _deployExecutorWithRoute(address(token), address(0), address(outToken), true, 10_000, 100);
        vm.prank(admin);
        box.setExecutor(address(tight));
        router.setRate(address(token), address(outToken), 0.6e18);
        vm.prank(user);
        vm.expectRevert("MockRouter: insufficient output");
        box.deposit(1 ether, address(token));
    }

    function test_Execute_RevertsWhen_PricerStale() public {
        // Refresh only tokenIn's quote, leaving outToken's quote stale.
        vm.warp(block.timestamp + 2 hours);
        dual.quote(address(token), 2000e8, 18);
        vm.prank(address(box));
        vm.expectRevert(TokenPricer.StalePrice.selector);
        executor.execute(user, address(box), address(token), 1 ether, 2000e8);
    }

    function test_Execute_RevertsWhen_PricerZero() public {
        // Route to an output token quoted by only one source -> TokenPricer reverts UnknownToken.
        TestToken unquoted = new TestToken(18);
        dual.quoteOnlyPrimary(address(unquoted), 2000e8, 18);
        MainnetBoxExecutor e2 = _deployExecutor(address(unquoted), false);
        vm.prank(address(box));
        vm.expectRevert(TokenPricer.UnknownToken.selector);
        e2.execute(user, address(box), address(token), 1 ether, 2000e8);
    }

    function test_Execute_RevertsWhen_NoRoute() public {
        TestToken noRoute = new TestToken(18);
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.NoRoute.selector);
        executor.execute(user, address(box), address(noRoute), 1, 1e8);
    }

    function test_Execute_RevertsWhen_ZeroUser() public {
        _fundErc20(1 ether);
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.ZeroUser.selector);
        executor.execute(address(0), address(box), address(token), 1 ether, 2000e8);
    }

    function test_Execute_RevertsWhen_ZeroAmount() public {
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.ZeroAmount.selector);
        executor.execute(user, address(box), address(token), 0, 2000e8);
    }

    function test_Execute_RevertsWhen_ZeroValueUsd() public {
        _fundErc20(1 ether);
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.ZeroAmount.selector);
        executor.execute(user, address(box), address(token), 1 ether, 0);
    }

    function test_Execute_RevertsWhen_WrongNativeValue() public {
        vm.deal(address(box), 1 ether);
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.WrongNativeValue.selector);
        executor.execute{value: 0.5 ether}(user, address(box), address(0), 1 ether, 2000e8);
    }

    function test_Execute_RevertsWhen_Erc20WithNativeValue() public {
        vm.deal(address(box), 1 ether);
        vm.prank(address(box));
        vm.expectRevert(MainnetBoxExecutor.UnexpectedNativeValue.selector);
        executor.execute{value: 1 ether}(user, address(box), address(token), 1 ether, 2000e8);
    }

    // ---- constructor route validation (D-2) --------------------------------------------

    function _constructorReverts(address outputToken, uint16 outputValueBps, uint16 slippageBps, bytes memory path)
        internal
    {
        address[] memory boxes = new address[](1);
        boxes[0] = address(box);
        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](1);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(token),
            path: path,
            tokenOut: outputToken,
            outputValueBps: outputValueBps,
            slippageBps: slippageBps
        });
        vm.expectRevert(MainnetBoxExecutor.InvalidRoute.selector);
        new MainnetBoxExecutor(
            admin, guardian, address(router), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
    }

    function test_Constructor_RevertsWhen_SlippageBpsIs10000() public {
        _constructorReverts(address(outToken), 10_000, 10_000, _path(address(token), address(outToken)));
    }

    function test_Constructor_RevertsWhen_OutputValueBpsZero() public {
        _constructorReverts(address(outToken), 0, 100, _path(address(token), address(outToken)));
    }

    function test_Constructor_RevertsWhen_OutputValueBpsBelowFloor() public {
        _constructorReverts(address(outToken), MIN_OUTPUT_VALUE_BPS - 1, 100, _path(address(token), address(outToken)));
    }

    function test_Constructor_RevertsWhen_TokenOutNotLastPathBytes() public {
        TestToken other = new TestToken(18);
        _constructorReverts(address(outToken), 10_000, 100, _path(address(token), address(other)));
    }

    function test_Constructor_RevertsWhen_PathTooShort() public {
        _constructorReverts(address(outToken), 10_000, 100, new bytes(19));
    }

    function test_Constructor_RevertsWhen_TokenOutIsZero() public {
        address[] memory boxes = new address[](1);
        boxes[0] = address(box);
        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](1);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(token),
            path: _path(address(token), address(0)),
            tokenOut: address(0),
            outputValueBps: 10_000,
            slippageBps: 100
        });
        vm.expectRevert(MainnetBoxExecutor.ZeroAddress.selector);
        new MainnetBoxExecutor(
            admin, guardian, address(router), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
    }

    function test_Constructor_RevertsWhen_UnknownBoxInRoute() public {
        address[] memory boxes = new address[](0);
        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](1);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(token),
            path: _path(address(token), address(outToken)),
            tokenOut: address(outToken),
            outputValueBps: 10_000,
            slippageBps: 100
        });
        vm.expectRevert(MainnetBoxExecutor.UnknownBox.selector);
        new MainnetBoxExecutor(
            admin, guardian, address(router), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
    }

    function test_Constructor_RevertsWhen_DuplicateRoute() public {
        address[] memory boxes = new address[](1);
        boxes[0] = address(box);
        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](2);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(token),
            path: _path(address(token), address(outToken)),
            tokenOut: address(outToken),
            outputValueBps: 10_000,
            slippageBps: 100
        });
        routes[1] = routes[0];
        vm.expectRevert(MainnetBoxExecutor.InvalidRoute.selector);
        new MainnetBoxExecutor(
            admin, guardian, address(router), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
    }

    function test_RouteOf_ReturnsImmutableRoute() public {
        MainnetBoxExecutor.Route memory r = executor.routeOf(address(box), address(token));
        assertEq(r.tokenOut, address(outToken));
        assertEq(r.outputValueBps, 10_000);
        assertEq(r.slippageBps, 100);
        assertEq(r.path, _path(address(token), address(outToken)));
        assertEq(executor.minOutputValueBps(), MIN_OUTPUT_VALUE_BPS);
    }

    function test_IsBox_ImmutableAllowlist() public {
        assertTrue(executor.isBox(address(box)));
        assertFalse(executor.isBox(address(0xBEEF)));
    }

    // ---- caps stay in the box -----------------------------------------------------------

    function test_Cap_Semantics_Unchanged_FleetStillEnforcesCaps() public {
        vm.prank(admin);
        box.setPerTransactionCap(1); // $0.00000001 -> any real deposit reverts in the box
        _fundErc20(1 ether);
        vm.prank(user);
        vm.expectRevert("MysteryBoxBase: tx cap exceeded");
        box.deposit(1 ether, address(token));
    }

    // ---- pause / unpause ----------------------------------------------------------------

    function test_Pause_BlocksNewSettlements() public {
        vm.prank(guardian);
        executor.pause();
        _fundErc20(1 ether);
        vm.prank(user);
        vm.expectRevert(); // EnforcedPause from the executor
        box.deposit(1 ether, address(token));
    }

    function test_Unpause_RequiresTimelock() public {
        vm.prank(guardian);
        executor.pause();
        vm.prank(guardian);
        executor.queueUnpause();
        uint256 releaseAt = executor.unpauseReleaseAt();
        assertEq(releaseAt, block.timestamp + executor.UNPAUSE_DELAY());

        vm.expectRevert(MainnetBoxExecutor.TimelockNotElapsed.selector);
        executor.releaseUnpause();

        vm.warp(releaseAt);
        executor.releaseUnpause();
        assertFalse(executor.paused());
    }

    function test_ReleaseUnpause_IsPermissionlessAfterDelay() public {
        vm.prank(guardian);
        executor.pause();
        vm.prank(guardian);
        executor.queueUnpause();
        vm.warp(block.timestamp + executor.UNPAUSE_DELAY());
        vm.prank(address(0xCAFE));
        executor.releaseUnpause();
        assertFalse(executor.paused());
    }

    function test_QueueUnpause_RequiresGuardian() public {
        vm.prank(guardian);
        executor.pause();
        vm.prank(user);
        vm.expectRevert();
        executor.queueUnpause();
    }

    function test_QueueUnpause_RevertsWhenNotPaused() public {
        vm.prank(guardian);
        vm.expectRevert(); // ExpectedPause
        executor.queueUnpause();
    }

    function test_Pause_HoldsNoFunds_AndStrandsNoDeposit() public {
        vm.prank(guardian);
        executor.pause();
        _fundErc20(1 ether);
        vm.prank(user);
        vm.expectRevert();
        box.deposit(1 ether, address(token));
        assertEq(token.balanceOf(user), 1 ether, "no deposit stranded while paused");
        assertEq(address(executor).balance, 0, "no native stranded while paused");
    }

    function test_Pause_OnlyGuardian() public {
        vm.prank(user);
        vm.expectRevert();
        executor.pause();
    }

    // ---- residual / dust tolerance (D-1, T-1, T-4) --------------------------------------

    function test_Execute_RevertsNothing_AndDustTolerant_Erc20() public {
        // Forced pre-existing dust on the executor must not brick the route.
        token.mint(address(executor), 7 wei);
        _fundErc20(1 ether);
        vm.prank(user);
        address out = box.deposit(1 ether, address(token));
        assertEq(out, address(outToken), "dust must not brick the ERC-20 route");
        assertEq(token.balanceOf(address(executor)), 7 wei, "pre-existing dust must remain untouched");
    }

    function test_Execute_RevertsNothing_AndDustTolerant_Native() public {
        // Forced pre-existing ETH dust (selfdestruct-style) must not brick the native route.
        vm.deal(address(executor), 13 wei);
        vm.deal(user, 1 ether);
        vm.prank(user);
        address out = box.deposit{value: 1 ether}(1 ether, address(0));
        assertEq(out, address(outToken), "ETH dust must not brick the native route");
        assertEq(address(executor).balance, 13 wei, "pre-existing ETH dust must remain untouched");
    }

    function test_Execute_RevertsNothing_AndDustTolerant_Weth() public {
        // Forced pre-existing WETH dust must not brick the native route (delta, not absolute zero).
        weth.deposit{value: 5 wei}();
        weth.transfer(address(executor), 5 wei);
        vm.deal(user, 1 ether);
        vm.prank(user);
        address out = box.deposit{value: 1 ether}(1 ether, address(0));
        assertEq(out, address(outToken), "WETH dust must not brick the native route");
        assertEq(weth.balanceOf(address(executor)), 5 wei, "pre-existing WETH dust must remain untouched");
    }

    function test_Native_LeavesNoWethBalance() public {
        vm.deal(user, 1 ether);
        vm.prank(user);
        box.deposit{value: 1 ether}(1 ether, address(0));
        assertEq(weth.balanceOf(address(executor)), 0, "T-4: no WETH retained after a native settlement");
    }

    function test_Execute_LeavesNoDepositAttributableResidual_Erc20() public {
        _fundErc20(1 ether);
        vm.prank(user);
        box.deposit(1 ether, address(token));
        assertEq(token.balanceOf(address(executor)), 0, "no input residual");
        assertEq(outToken.balanceOf(address(executor)), 0, "no output residual");
    }

    function test_Execute_LeavesNoDepositAttributableResidual_Native() public {
        vm.deal(user, 1 ether);
        vm.prank(user);
        box.deposit{value: 1 ether}(1 ether, address(0));
        assertEq(address(executor).balance, 0, "no native residual");
        assertEq(weth.balanceOf(address(executor)), 0, "no WETH residual");
    }

    function test_Execute_PaysOnlyUser_NeverExecutorOrAdmin() public {
        _fundErc20(1 ether);
        uint256 userBefore = outToken.balanceOf(user);
        vm.prank(user);
        box.deposit(1 ether, address(token));
        assertEq(outToken.balanceOf(user), userBefore + 1 ether, "user is the only paid party");
        assertEq(outToken.balanceOf(address(executor)), 0, "executor is not paid");
        assertEq(outToken.balanceOf(admin), 0, "admin is not paid");
        assertEq(outToken.balanceOf(address(box)), 0, "box is not paid");
    }

    function testFuzz_Execute_RecipientIsAlwaysUser(uint96 amount) public {
        amount = uint96(bound(amount, 1e12, 100 ether));
        token.mint(user, amount);
        vm.prank(user);
        token.approve(address(box), amount);
        uint256 outBefore = outToken.balanceOf(user);

        vm.prank(user);
        box.deposit(amount, address(token));

        assertEq(outToken.balanceOf(user), outBefore + amount, "user always receives the output");
        assertEq(token.balanceOf(address(executor)), 0, "no input residual after fuzz");
    }

    // ---- no admin fund-movement surface -------------------------------------------------

    function test_Executor_HasNoSweepOrOwnerSelectors() public {
        bytes[5] memory calls = [
            abi.encodeWithSignature("sweep(address,address,uint256)"),
            abi.encodeWithSignature("rescue(address,address,uint256)"),
            abi.encodeWithSignature("recover(address,uint256)"),
            abi.encodeWithSignature("transferOwnership(address)"),
            abi.encodeWithSignature("renounceOwnership()")
        ];
        for (uint256 i = 0; i < calls.length; i++) {
            (bool ok,) = address(executor).call(calls[i]);
            assertFalse(ok, "executor must not expose an owner/sweep/rescue selector");
        }
        (bool ownerOk,) = address(executor).call(abi.encodeWithSignature("owner()"));
        assertFalse(ownerOk, "executor must not expose owner()");
    }

    function test_Executor_HasNoReceiveFallback() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(executor).call{value: 1 ether}("");
        assertFalse(ok, "a bare ETH transfer must revert: no receive()/fallback()");
    }

    // ---- allowance hygiene / reentrancy -------------------------------------------------

    function test_Erc20_RouterAllowanceResetToZero_AfterSettlement() public {
        _fundErc20(1 ether);
        vm.prank(user);
        box.deposit(1 ether, address(token));
        assertEq(token.allowance(address(executor), address(router)), 0, "router allowance must reset to zero");
    }

    function test_ReentrantToken_CannotDoubleSettle() public {
        ReentrantToken rt = new ReentrantToken();
        vm.startPrank(admin);
        registry.registerToken(address(rt), 18);
        registry.setPoolMembership(BoxTokenRegistry.BoxType.MYSTERY, address(rt), true);
        vm.stopPrank();
        dual.quote(address(rt), 2000e8, 18);
        router.setRate(address(rt), address(outToken), 1e18);

        // Route the reentrant token through a dedicated executor (the immutable route cannot be added
        // post-deploy), then drive it via the box.
        MainnetBoxExecutor eRe = _deployExecutorWithRoute(address(rt), address(0), address(outToken), true, 10_000, 100);
        rt.arm(eRe);
        vm.prank(admin);
        box.setExecutor(address(eRe));

        rt.mint(user, 1 ether);
        vm.prank(user);
        rt.approve(address(box), 1 ether);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSignature(REENTRANCY));
        box.deposit(1 ether, address(rt));
    }

    function test_ReentrantRouter_CannotReenter() public {
        ReentrantRouter rr = new ReentrantRouter();
        address[] memory boxes = new address[](1);
        boxes[0] = address(box);
        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](1);
        routes[0] = MainnetBoxExecutor.RouteConfig({
            box: address(box),
            tokenIn: address(token),
            path: _path(address(token), address(outToken)),
            tokenOut: address(outToken),
            outputValueBps: 10_000,
            slippageBps: 100
        });
        MainnetBoxExecutor eRe = new MainnetBoxExecutor(
            admin, guardian, address(rr), address(pricer), address(weth), MIN_OUTPUT_VALUE_BPS, boxes, routes
        );
        rr.arm(eRe);
        vm.prank(admin);
        box.setExecutor(address(eRe));

        _fundErc20(1 ether);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSignature(REENTRANCY));
        box.deposit(1 ether, address(token));
    }

    // ---- admin role rotation (no fund movement) -----------------------------------------

    function test_Admin_CanRotateGuardian() public {
        address newGuardian = address(0xF00D);
        bytes32 role = keccak256("GUARDIAN");
        vm.prank(admin);
        executor.grantRole(role, newGuardian);
        vm.prank(admin);
        executor.revokeRole(role, guardian);
        assertTrue(executor.hasRole(role, newGuardian));
        assertFalse(executor.hasRole(role, guardian));
    }

    function test_NonAdmin_CannotRotateGuardian() public {
        bytes32 role = keccak256("GUARDIAN");
        vm.prank(user);
        vm.expectRevert();
        executor.grantRole(role, address(0xF00D));
    }
}
