// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IMainnetSwapRouter — minimal immutable DEX-router surface used by MainnetBoxExecutor
/// @notice The executor approves `amountIn` of the path's input token to this router and calls
///         `exactInput`, which must pull that exact amount from the caller and deliver at least
///         `amountOutMinimum` of the path's output token to `recipient`. The executor never trusts the
///         router to pick the recipient; the executor sets `recipient` to the depositor.
/// @dev    Deliberately minimal and local (no new external dependency). Mirrors the Uniswap-V3
///         `exactInput` shape without a `deadline` field, matching the approved OBS-670 design §3.3.
///         A production deployment wires this to the canonical, allowlisted router address.
interface IMainnetSwapRouter {
    /// @param path             Packed path: tokenIn (20) | fee (3) | tokenOut (20), optionally multi-hop.
    /// @param recipient        Address that receives the swap output (always the depositor).
    /// @param amountIn         Exact input amount to pull from the caller.
    /// @param amountOutMinimum Minimum acceptable output; the router MUST revert below this bound.
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    /// @notice Execute an exact-input swap. Reverts when the delivered output is below `amountOutMinimum`.
    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}
