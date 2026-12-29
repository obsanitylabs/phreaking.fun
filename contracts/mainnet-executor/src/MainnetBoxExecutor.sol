// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20, SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IBoxExecutor} from "obs/interfaces/IBoxExecutor.sol";
import {ITokenPricer} from "obs/interfaces/ITokenPricer.sol";
import {IMainnetSwapRouter} from "./interfaces/IMainnetSwapRouter.sol";
import {IWETH} from "./interfaces/IWETH.sol";

using SafeERC20 for IERC20;

/// @title MainnetBoxExecutor — ownerless, non-custodial mainnet box-settlement executor (OBS-670)
/// @notice Settles every box deposit by paying the depositor **atomically** through an immutable DEX
///         router. It holds **no deposit-attributable balance** at the end of every successful call,
///         authenticates its caller as a configured box, and exposes **no admin fund-movement path**.
///
///         Design (OBS-670 `executor-design`, rev 2 — Chief Auditor PASS-WITH-CHANGES on OBS-734):
///          - Every `execute` swaps `tokenIn` for the route's `tokenOut` and delivers the output
///            **directly to `user`** inside the same call; the call reverts unless the bound is met.
///          - Post-conditions are snapshot-**deltas**, not absolute-zero checks. Pre-existing third-party
///            forced dust on `tokenIn`, native, or WETH therefore cannot brick an immutable route (D-1).
///            Dust forced *during* a call is only reachable from a contract on the immutable router path
///            and remains a fail-closed revert; it cannot move deposit principal.
///          - Caller authentication is `require(msg.sender == boxType)` **plus** an immutable `isBox`
///            allowlist, so no caller can make the executor pull from a different box.
///          - There is deliberately **no** bare `receive()`/`fallback()` and no native-donation surface.
///            Native arrives only as `msg.value` on the payable `execute`. This is a disclosed deviation
///            from the frozen `IBoxExecutor` NatSpec hint (`receive()`/payable fallback): a bare
///            `receive()` would create the permissionless donation/griefing surface (OBS-620 F4) this
///            design removes.
///          - Privileged surface is **pause-only**: a `GUARDIAN_ROLE` can pause in one tx and queue an
///            unpause that anyone can release after `UNPAUSE_DELAY`; the multisig `DEFAULT_ADMIN_ROLE`
///            manages the guardian role. Router, pricer, WETH, the box allowlist and the per-(box,
///            tokenIn) route table are **constructor-immutable** — there is no setter.
///          - No `owner`, no `sweep`/`rescue`/`recover`, no `transferOwnership`/`renounceOwnership`, no
///            `delegatecall`, no proxy/upgrade path. No role can move user funds.
/// @dev    The contract is non-upgradeable by design; rotation is re-deploy + one multisig `setExecutor`
///         per box on the fleet. Trust assumptions (disclosed): the DEX router is an immutable canonical
///         address; the `pricer` is the fleet's existing two-source `TokenPricer`; the box computes
///         `valueUsd1e8` from that pricer. An **inflated** `priceOf(tokenOut)` lowers `minOut` toward zero
///         and can allow under-bound extraction by a sandwich/backrun of the executor's own swap; this is
///         the D-3 MEV/oracle-inflation surface that the OBS-670 §8 delta audit must assess. Immutable
///         per-route `outputValueBps`/`slippageBps` and the `TokenPricer` two-source agreement are the
///         stated mitigation.
contract MainnetBoxExecutor is IBoxExecutor, AccessControl, Pausable, ReentrancyGuard {
    /// @notice One-time pause authority. Holds no fund-movement power.
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN");
    /// @notice Timelock between a queued unpause and its permissionless release.
    uint256 public constant UNPAUSE_DELAY = 24 hours;
    /// @notice Basis-point denominator.
    uint256 public constant BPS = 10_000;

    /// @notice Immutable per-(box, tokenIn) settlement route.
    /// @param path           Packed DEX path: tokenIn (20) | fee (3) | ... | tokenOut (20).
    /// @param tokenOut       Output token, required to equal the last 20 bytes of `path`.
    /// @param outputValueBps Expected output value as bps of the deposit's USD value (10_000 = parity).
    /// @param slippageBps    Tolerance below the oracle-expected output. The constructor rejects 10_000
    ///                       (which would disable the bound); the OBS-670 design recommends an operational
    ///                       ceiling of <= 200 bps.
    struct Route {
        bytes path;
        address tokenOut;
        uint16 outputValueBps;
        uint16 slippageBps;
    }

    /// @notice Constructor-only route descriptor (adds the box and input token the route is keyed on).
    struct RouteConfig {
        address box;
        address tokenIn;
        bytes path;
        address tokenOut;
        uint16 outputValueBps;
        uint16 slippageBps;
    }

    /// @notice Immutable DEX router (canonical, allowlisted).
    address public immutable router;
    /// @notice Immutable two-source USD pricer (the fleet's existing trust root).
    address public immutable pricer;
    /// @notice Immutable canonical WETH used to wrap incoming native value.
    address public immutable weth;
    /// @notice Immutable deployment-config floor for every route's `outputValueBps`.
    uint16 public immutable minOutputValueBps;

    /// @notice Immutable box allowlist. A box is identified by `msg.sender`.
    mapping(address box => bool) public isBox;
    /// @notice Immutable per-(box, tokenIn) route table.
    mapping(address box => mapping(address tokenIn => Route)) private _route;

    /// @dev Timestamp an unpause was queued (0 = not queued).
    uint256 private _unpauseQueuedAt;

    event Settled(
        address indexed user,
        address indexed boxType,
        address indexed tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    );
    event UnpauseQueued(uint256 releaseAt);
    event UnpauseReleased(uint256 queuedAt);

    error CallerNotBox();
    error UnknownBox();
    error ZeroUser();
    error ZeroAmount();
    error ZeroAddress();
    error NoRoute();
    error InvalidRoute();
    error WrongNativeValue();
    error UnexpectedNativeValue();
    error DepositResidual();
    error NativeResidual();
    error WethResidual();
    error AlreadyQueued();
    error NothingQueued();
    error TimelockNotElapsed();

    /// @param admin               Initial `DEFAULT_ADMIN_ROLE` holder (fleet multisig).
    /// @param guardian            Initial `GUARDIAN_ROLE` holder (on-call guardian multisig).
    /// @param router_             Immutable canonical DEX router.
    /// @param pricer_             Immutable fleet `TokenPricer`.
    /// @param weth_               Immutable canonical WETH.
    /// @param minOutputValueBps_  Immutable floor every route's `outputValueBps` must meet (> 0, <= 10_000).
    /// @param boxes               Immutable box allowlist (every address gets `isBox == true`).
    /// @param routes              Immutable route table. Each route is validated per OBS-670 D-2.
    constructor(
        address admin,
        address guardian,
        address router_,
        address pricer_,
        address weth_,
        uint16 minOutputValueBps_,
        address[] memory boxes,
        RouteConfig[] memory routes
    ) {
        if (
            admin == address(0) || guardian == address(0) || router_ == address(0) || pricer_ == address(0)
                || weth_ == address(0)
        ) revert ZeroAddress();
        if (minOutputValueBps_ == 0 || minOutputValueBps_ > BPS) revert InvalidRoute();

        router = router_;
        pricer = pricer_;
        weth = weth_;
        minOutputValueBps = minOutputValueBps_;

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, guardian);
        _setRoleAdmin(GUARDIAN_ROLE, DEFAULT_ADMIN_ROLE);

        for (uint256 i = 0; i < boxes.length; i++) {
            address box = boxes[i];
            if (box == address(0)) revert ZeroAddress();
            isBox[box] = true;
        }

        for (uint256 i = 0; i < routes.length; i++) {
            RouteConfig memory rc = routes[i];

            // D-2 constructor route validation: a bad route can only be rejected at deploy time (routes
            // are immutable), so these checks are mandatory rather than advisory.
            if (!isBox[rc.box]) revert UnknownBox();
            if (rc.tokenOut == address(0)) revert ZeroAddress();
            if (rc.outputValueBps == 0 || rc.outputValueBps < minOutputValueBps_) revert InvalidRoute();
            if (rc.slippageBps == BPS) revert InvalidRoute();
            if (rc.path.length < 20) revert InvalidRoute();
            if (_last20(rc.path) != rc.tokenOut) revert InvalidRoute();
            if (_route[rc.box][rc.tokenIn].tokenOut != address(0)) revert InvalidRoute();

            _route[rc.box][rc.tokenIn] = Route({
                path: rc.path, tokenOut: rc.tokenOut, outputValueBps: rc.outputValueBps, slippageBps: rc.slippageBps
            });
        }
    }

    // ---- pause / unpause (pause-only privileged surface; mirrors the fleet) -------------------

    /// @notice Pause all new settlements in one tx. Callable by any guardian. Moves no funds.
    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    /// @notice Queue an unpause that becomes effective `UNPAUSE_DELAY` later. Guardian only, while paused.
    /// @dev    Scoping the queue to an active pause keeps the timelock anchored to that pause (a later
    ///         emergency pause invalidates a stale queued release). Mirrors `MysteryBoxBase`.
    function queueUnpause() external onlyRole(GUARDIAN_ROLE) whenPaused {
        if (_unpauseQueuedAt != 0) revert AlreadyQueued();
        _unpauseQueuedAt = block.timestamp;
        emit UnpauseQueued(block.timestamp + UNPAUSE_DELAY);
    }

    /// @notice Release a queued unpause after the delay. Permissionless by design.
    function releaseUnpause() external {
        if (_unpauseQueuedAt == 0) revert NothingQueued();
        if (block.timestamp < _unpauseQueuedAt + UNPAUSE_DELAY) revert TimelockNotElapsed();
        uint256 queuedAt = _unpauseQueuedAt;
        _unpauseQueuedAt = 0; // effects before interaction (CEI)
        _unpause();
        emit UnpauseReleased(queuedAt);
    }

    /// @notice Timestamp at which a queued unpause may be released (0 when nothing is queued).
    function unpauseReleaseAt() external view returns (uint256) {
        return _unpauseQueuedAt == 0 ? 0 : _unpauseQueuedAt + UNPAUSE_DELAY;
    }

    // ---- immutable route read surface (no setter) --------------------------------------------

    /// @notice The immutable route configured for `(box, tokenIn)`. Zero `tokenOut` means "no route".
    function routeOf(address box, address tokenIn) external view returns (Route memory) {
        return _route[box][tokenIn];
    }

    // ---- the only value-bearing entrypoint ---------------------------------------------------

    /// @inheritdoc IBoxExecutor
    /// @dev CEI ordering: all checks and the on-chain bound are computed before any external call. The
    ///      swap output is delivered directly to `user` by the immutable router (`recipient == user`), so
    ///      no code path pays the executor, an admin, a role holder, or any address other than `user`.
    function execute(address user, address boxType, address tokenIn, uint256 amount, uint256 valueUsd1e8)
        external
        payable
        override
        nonReentrant
        whenNotPaused
        returns (address tokenOut)
    {
        if (msg.sender != boxType) revert CallerNotBox();
        if (!isBox[msg.sender]) revert UnknownBox();
        if (user == address(0)) revert ZeroUser();
        if (amount == 0) revert ZeroAmount();
        if (valueUsd1e8 == 0) revert ZeroAmount(); // a zero bound would disable the slippage guard

        Route storage r = _route[msg.sender][tokenIn];
        if (r.tokenOut == address(0)) revert NoRoute();

        uint256 minOut = _minOut(r.tokenOut, r.outputValueBps, r.slippageBps, valueUsd1e8);

        uint256 amountOut;
        if (tokenIn == address(0)) {
            // ---- native path: wrap exactly once, swap, and require no deposit-attributable residual ----
            if (msg.value != amount) revert WrongNativeValue();
            uint256 balBefore = address(this).balance; // snapshot at entry (already includes msg.value)
            uint256 wethBefore = IERC20(weth).balanceOf(address(this)); // D-1 delta, not absolute zero
            IWETH(weth).deposit{value: amount}();
            IERC20(weth).forceApprove(router, amount);
            amountOut = IMainnetSwapRouter(router)
                .exactInput(
                    IMainnetSwapRouter.ExactInputParams({
                        path: r.path, recipient: user, amountIn: amount, amountOutMinimum: minOut
                    })
                );
            IERC20(weth).forceApprove(router, 0);
            // Delta checks are intentionally exact: any deposit-attributable residual (or dust forced
            // during the call) must revert fail-closed.
            // forge-lint: disable-next-line(incorrect-strict-equality)
            if (address(this).balance != balBefore - amount) revert NativeResidual();
            // forge-lint: disable-next-line(incorrect-strict-equality)
            if (IERC20(weth).balanceOf(address(this)) != wethBefore) revert WethResidual();
        } else {
            // ---- ERC-20 path: pull the box's one-shot allowance, swap, and require a zero delta ----
            if (msg.value != 0) revert UnexpectedNativeValue();
            uint256 balBefore = IERC20(tokenIn).balanceOf(address(this)); // snapshot before the pull (D-1)
            IERC20(tokenIn).safeTransferFrom(boxType, address(this), amount);
            IERC20(tokenIn).forceApprove(router, amount);
            amountOut = IMainnetSwapRouter(router)
                .exactInput(
                    IMainnetSwapRouter.ExactInputParams({
                        path: r.path, recipient: user, amountIn: amount, amountOutMinimum: minOut
                    })
                );
            IERC20(tokenIn).forceApprove(router, 0);
            // Exact delta: the executor must return to its pre-pull snapshot (D-1). Pre-existing forced
            // dust is included in `balBefore`, so it cannot brick the route.
            // forge-lint: disable-next-line(incorrect-strict-equality)
            if (IERC20(tokenIn).balanceOf(address(this)) != balBefore) revert DepositResidual();
        }

        tokenOut = r.tokenOut; // always non-zero: constructor rejects a zero-output route (closes F3)
        emit Settled(user, boxType, tokenIn, tokenOut, amount, amountOut);
    }

    // ---- internal helpers --------------------------------------------------------------------

    /// @dev On-chain slippage bound (OBS-670 §4). Reverts fail-closed when the pricer is stale/unknown/
    ///      divergent for `tokenOut` (`TokenPricer.priceOf` reverts). Direction (D-3): a suppressed
    ///      `priceOut1e8` raises `minOut` (safe); an inflated one lowers it toward zero (MEV surface).
    function _minOut(address tokenOut, uint16 outputValueBps, uint16 slippageBps, uint256 valueUsd1e8)
        internal
        view
        returns (uint256 minOut)
    {
        (uint256 priceOut1e8, uint8 decOut) = ITokenPricer(pricer).priceOf(tokenOut);
        uint256 expectedOut = valueUsd1e8 * outputValueBps * (10 ** uint256(decOut)) / (BPS * priceOut1e8);
        // forge-lint: disable-next-line(divide-before-multiply)
        minOut = expectedOut * (BPS - slippageBps) / BPS;
    }

    /// @dev Extract the last 20 bytes of a packed path and return them as an address. The path length is
    ///      checked by the caller (`>= 20`). `mload` reads 32 bytes starting at the last 20; the token
    ///      address occupies the high 20 bytes of that word, so shift right by 12 bytes (96 bits).
    function _last20(bytes memory path) internal pure returns (address token) {
        uint256 word;
        assembly {
            word := mload(add(add(path, 0x20), sub(mload(path), 20)))
        }
        // Casting the high 20 bytes of the word is safe: the caller requires `path.length >= 20`.
        // forge-lint: disable-next-line(unsafe-typecast)
        token = address(uint160(word >> 96));
    }
}
