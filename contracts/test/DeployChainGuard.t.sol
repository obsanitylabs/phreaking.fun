// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DeployPhreaking, DeployConfig, ExecutorRouteConfig} from "../script/Deploy.s.sol";
import {MainnetBoxExecutor} from "../mainnet-executor/src/MainnetBoxExecutor.sol";

/// @notice OBS-320: the deploy script must hard-fail on any non-Sepolia chain (e.g. mainnet, chainId 1)
///         when any of VAR_CAP_USD / TX_CAP_USD / WALLET_CAP_USD is unset, because a cap of 0 means
///         UNLIMITED on-chain (MysteryBoxBase._checkDepositCaps skips zero caps) and an unset cap would
///         deploy an unbounded fleet. Sepolia (11155111) keeps warn-but-proceed for test deployments.
///
///         OBS-539: these tests drive the deploy through `runWithConfig` with an explicit struct rather than
///         `vm.setEnv`, because `vm.setEnv` mutates a process-global map that parallel forge-test threads
///         share — the source of the cross-suite non-determinism.
contract DeployChainGuardTest is Test {
    uint256 constant SEPOLIA_CHAIN_ID = 11155111;
    uint256 constant MAINNET_CHAIN_ID = 1;
    string constant GUARD_REVERT =
        "DEPLOY ABORT: non-Sepolia deploy with cap(s) unset - cap 0 = UNLIMITED on-chain; set VAR_CAP_USD / TX_CAP_USD / WALLET_CAP_USD";

    address executor = makeAddr("executor");

    /// @dev Common deploy config; caps default to 0 (unset) and are overridden per test.
    function _config() internal returns (DeployConfig memory cfg) {
        cfg.admin = DEFAULT_SENDER;
        cfg.multisig = makeAddr("multisig");
        cfg.guardian = makeAddr("guardian");
        cfg.executor = executor;
        cfg.keeperA = makeAddr("keeperA");
        cfg.keeperB = makeAddr("keeperB");
    }

    function _countExecutorWired(Vm.Log[] memory logs) internal view returns (uint256 wired) {
        bytes32 executorChanged = keccak256("ExecutorChanged(address)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == executorChanged) {
                wired++;
                assertEq(address(uint160(uint256(logs[i].topics[1]))), executor, "wrong executor wired");
            }
        }
    }

    function test_RevertWhen_MainnetChainIdAndAllCapsUnset() public {
        DeployConfig memory cfg = _config();
        cfg.varCapUsd = 0;
        cfg.txCapUsd = 0;
        cfg.walletCapUsd = 0;
        vm.chainId(MAINNET_CHAIN_ID);
        DeployPhreaking dp = new DeployPhreaking();
        vm.expectRevert(bytes(GUARD_REVERT));
        dp.runWithConfig(cfg);
    }

    function test_RevertWhen_MainnetChainIdAndOneCapUnset() public {
        DeployConfig memory cfg = _config();
        cfg.varCapUsd = 100000000000; // 1000 USD at 1e8
        cfg.txCapUsd = 100000000; // 1 USD at 1e8
        cfg.walletCapUsd = 0; // unset -> unlimited -> abort
        vm.chainId(MAINNET_CHAIN_ID);
        DeployPhreaking dp = new DeployPhreaking();
        vm.expectRevert(bytes(GUARD_REVERT));
        dp.runWithConfig(cfg);
    }

    function test_SucceedsOnMainnet_WhenAllCapsSet() public {
        DeployConfig memory cfg = _config();
        cfg.varCapUsd = 100000000000;
        cfg.txCapUsd = 100000000;
        cfg.walletCapUsd = 10000000000;
        vm.chainId(MAINNET_CHAIN_ID);
        vm.recordLogs();
        new DeployPhreaking().runWithConfig(cfg);
        assertEq(_countExecutorWired(vm.getRecordedLogs()), 17, "executor must be set on all 17 boxes");
    }

    function test_SucceedsOnSepolia_WithCapsUnset_WarnButProceed() public {
        DeployConfig memory cfg = _config();
        cfg.varCapUsd = 0;
        cfg.txCapUsd = 0;
        cfg.walletCapUsd = 0;
        vm.chainId(SEPOLIA_CHAIN_ID);
        vm.recordLogs();
        new DeployPhreaking().runWithConfig(cfg);
        assertEq(_countExecutorWired(vm.getRecordedLogs()), 17, "executor must be set on all 17 boxes");
    }

    /// @notice OBS-670/735: with EXECUTOR unset on mainnet, `Deploy.s.sol` deploys the MainnetBoxExecutor
    ///         inline after the 17 box constructors and wires it to all 17 boxes.
    function test_SucceedsOnMainnet_InlineExecutorWhenExecutorUnset() public {
        DeployConfig memory cfg = _config();
        cfg.executor = address(0); // trigger the inline path
        cfg.varCapUsd = 100000000000;
        cfg.txCapUsd = 100000000;
        cfg.walletCapUsd = 10000000000;
        cfg.executorRouter = makeAddr("router");
        cfg.executorWeth = makeAddr("weth");
        cfg.minOutputValueBps = 5_000;

        address tokenIn = makeAddr("tokenIn");
        address tokenOut = makeAddr("tokenOut");
        ExecutorRouteConfig[] memory routes = new ExecutorRouteConfig[](1);
        routes[0] = ExecutorRouteConfig({
            boxIndex: 0,
            tokenIn: tokenIn,
            path: abi.encodePacked(tokenIn, uint24(3_000), tokenOut),
            tokenOut: tokenOut,
            outputValueBps: 10_000,
            slippageBps: 100
        });
        cfg.executorRoutes = routes;

        vm.chainId(MAINNET_CHAIN_ID);
        vm.recordLogs();
        new DeployPhreaking().runWithConfig(cfg);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 executorChanged = keccak256("ExecutorChanged(address)");
        address wired;
        uint256 wiredCount;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != executorChanged) continue;
            wired = address(uint160(uint256(logs[i].topics[1])));
            wiredCount++;
        }
        assertEq(wiredCount, 17, "inline executor must be wired on all 17 boxes");
        assertEq(MainnetBoxExecutor(wired).minOutputValueBps(), 5_000, "inline executor config mismatch");
        assertTrue(
            MainnetBoxExecutor(wired).hasRole(MainnetBoxExecutor(wired).GUARDIAN_ROLE(), cfg.guardian),
            "inline executor guardian not set"
        );
        assertTrue(
            MainnetBoxExecutor(wired).hasRole(MainnetBoxExecutor(wired).DEFAULT_ADMIN_ROLE(), cfg.multisig),
            "inline executor admin not handed to multisig"
        );
    }
}
