// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "obs/interfaces/IERC20.sol";

/// @title IWETH — canonical wrapped-native surface used by MainnetBoxExecutor's native path
/// @notice Native deposits are wrapped exactly once, inside the atomic `execute` call, so the executor
///         holds WETH only for the duration of the call and never between transactions.
interface IWETH is IERC20 {
    /// @notice Wrap the attached native value into WETH credited to the caller.
    function deposit() external payable;

    /// @notice Unwrap `amount` WETH back into native value sent to the caller.
    function withdraw(uint256 amount) external;
}
