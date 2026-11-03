// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Script} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";

import {MainnetBoxExecutor} from "../mainnet-executor/src/MainnetBoxExecutor.sol";
import {DeployPhreaking, DeployConfig, ExecutorRouteConfig, readExecutorRoutesFromEnv} from "./Deploy.s.sol";

/// @title DeployMainnetExecutor.s.sol — OBS-670/735 executor deploy + fleet wiring (Sepolia/local only)
/// @notice Deploys the ownerless, non-custodial `MainnetBoxExecutor`, then runs the real `Deploy.s.sol` in the
///         same forge-script broadcast with the fleet's executor forced to that fresh executor. This is the
///         Sepolia rehearsal for the mainnet executor. On mainnet itself, `Deploy.s.sol` deploys the executor
///         inline (it must bind the freshly constructed box allowlist); this script is deliberately
///         chain-guarded away from mainnet because the fleet it wires is reconstructed in the same run.
/// @dev    MIRROR of `DeployTestnetSettlingExecutor.s.sol`, but for the no-custody OBS-670 executor. It never
///         calls `vm.setEnv` (OBS-539: the process-global env map is shared by parallel forge-test threads).
///
///         The executor's immutable box allowlist and route table are read from the environment:
///           EXECUTOR_ROUTER, EXECUTOR_WETH, EXECUTOR_PRICER, EXECUTOR_MIN_OUTPUT_VALUE_BPS,
///           EXECUTOR_BOX_COUNT + EXECUTOR_BOX_<i>, and EXECUTOR_ROUTE_COUNT + EXECUTOR_ROUTE_<i>_*
///         (`BOX_INDEX`, `TOKEN_IN`, `PATH`, `TOKEN_OUT`, `OUTPUT_VALUE_BPS`, `SLIPPAGE_BPS`).
///         The route `BOX_INDEX` is 0..16 in the fleet's constructor order; `Deploy.s.sol` maps it onto the
///         box it deploys, so the route-to-box mapping does not depend on predicting CREATE addresses.
///         The box allowlist addresses are different: the operator must supply `EXECUTOR_BOX_<i>` values
///         that match the boxes which will exist in this run (the rehearsal reconstructs the fleet here).
///
///         ADMIN must be the deploy key's address. The real script requires ADMIN != MULTISIG and
///         KEEPER_A != KEEPER_B. The fleet's final DEFAULT_ADMIN_ROLE handoff to MULTISIG is unchanged; the
///         executor's DEFAULT_ADMIN_ROLE is handed to ADMIN by its constructor and must be rotated to the
///         multisig by the operator (one `grantRole` + `renounceRole`) after this run.
///
///         Run (Sepolia):
///           ADMIN=... MULTISIG=... GUARDIAN=... KEEPER_A=... KEEPER_B=... \
///           EXECUTOR_ROUTER=... EXECUTOR_WETH=... EXECUTOR_PRICER=... EXECUTOR_MIN_OUTPUT_VALUE_BPS=5000 \
///           EXECUTOR_BOX_COUNT=17 EXECUTOR_BOX_0=... ... \
///           EXECUTOR_ROUTE_COUNT=1 EXECUTOR_ROUTE_0_BOX_INDEX=0 EXECUTOR_ROUTE_0_TOKEN_IN=... \
///           EXECUTOR_ROUTE_0_PATH=0x... EXECUTOR_ROUTE_0_TOKEN_OUT=... \
///           EXECUTOR_ROUTE_0_OUTPUT_VALUE_BPS=10000 EXECUTOR_ROUTE_0_SLIPPAGE_BPS=100 \
///           forge script script/DeployMainnetExecutor.s.sol \
///             --rpc-url $SEPOLIA_RPC_URL --broadcast \
///             --disable-block-gas-limit --disable-code-size-limit --private-key $DEPLOY_KEY
contract DeployMainnetExecutor is Script {
    uint256 internal constant SEPOLIA_CHAIN_ID = 11155111;
    uint256 internal constant ANVIL_CHAIN_ID = 31337;
    uint256 internal constant LOCAL_CHAIN_ID = 1337;

    /// @notice The executor deployed by the most recent deploy (also the value forced into the fleet config).
    MainnetBoxExecutor public executor;

    function run() external returns (MainnetBoxExecutor deployedExecutor) {
        Vm vm = _vm();
        _guardChain();

        DeployConfig memory config = DeployConfig({
            admin: vm.envAddress("ADMIN"),
            multisig: vm.envAddress("MULTISIG"),
            guardian: vm.envAddress("GUARDIAN"),
            executor: address(0), // overridden below with the freshly deployed executor
            keeperA: vm.envAddress("KEEPER_A"),
            keeperB: vm.envAddress("KEEPER_B"),
            varCapUsd: vm.envOr("VAR_CAP_USD", uint256(0)),
            txCapUsd: vm.envOr("TX_CAP_USD", uint256(0)),
            walletCapUsd: vm.envOr("WALLET_CAP_USD", uint256(0)),
            referralMaxSupply: vm.envOr("REFERRAL_MAX_SUPPLY", uint256(0)),
            ethPriceUsd: vm.envOr("ETH_PRICE_USD", uint256(0)),
            executorRouter: address(0),
            executorWeth: address(0),
            minOutputValueBps: 0,
            executorRoutes: new ExecutorRouteConfig[](0)
        });

        deployedExecutor = _deployWithConfig(vm, config);
    }

    /// @notice Explicit-parameter entrypoint for deploy-script tests (touches no process environment).
    function runWithConfig(DeployConfig calldata configIn)
        external
        returns (MainnetBoxExecutor deployedExecutor)
    {
        _guardChain();
        DeployConfig memory config = configIn;
        deployedExecutor = _deployWithConfig(_vm(), config);
    }

    function _deployWithConfig(Vm vm, DeployConfig memory config)
        internal
        returns (MainnetBoxExecutor deployedExecutor)
    {
        _guardChain();

        address admin = config.admin;
        require(admin != address(0), "DeployMainnetExecutor: ADMIN unset");
        require(config.multisig != address(0), "DeployMainnetExecutor: MULTISIG unset");
        require(config.guardian != address(0), "DeployMainnetExecutor: GUARDIAN unset");
        require(config.keeperA != address(0), "DeployMainnetExecutor: KEEPER_A unset");
        require(config.keeperB != address(0), "DeployMainnetExecutor: KEEPER_B unset");
        require(admin != config.multisig, "DeployMainnetExecutor: ADMIN and MULTISIG must differ");
        require(config.keeperA != config.keeperB, "DeployMainnetExecutor: keepers must differ");

        address router = vm.envOr("EXECUTOR_ROUTER", address(0));
        address weth = vm.envOr("EXECUTOR_WETH", address(0));
        address pricer = vm.envOr("EXECUTOR_PRICER", address(0));
        uint16 minOutputValueBps = uint16(vm.envOr("EXECUTOR_MIN_OUTPUT_VALUE_BPS", uint256(0)));
        require(router != address(0), "DeployMainnetExecutor: EXECUTOR_ROUTER unset");
        require(weth != address(0), "DeployMainnetExecutor: EXECUTOR_WETH unset");
        require(pricer != address(0), "DeployMainnetExecutor: EXECUTOR_PRICER unset");
        require(minOutputValueBps != 0, "DeployMainnetExecutor: EXECUTOR_MIN_OUTPUT_VALUE_BPS unset");

        address[] memory boxes = _readBoxesFromEnv(vm);
        require(boxes.length != 0, "DeployMainnetExecutor: EXECUTOR_BOX_COUNT unset");
        ExecutorRouteConfig[] memory routeTemplates = readExecutorRoutesFromEnv(vm);

        MainnetBoxExecutor.RouteConfig[] memory routes = new MainnetBoxExecutor.RouteConfig[](routeTemplates.length);
        for (uint256 i = 0; i < routeTemplates.length; i++) {
            ExecutorRouteConfig memory t = routeTemplates[i];
            require(t.boxIndex < boxes.length, "DeployMainnetExecutor: route box index out of range");
            routes[i] = MainnetBoxExecutor.RouteConfig({
                box: boxes[t.boxIndex],
                tokenIn: t.tokenIn,
                path: t.path,
                tokenOut: t.tokenOut,
                outputValueBps: t.outputValueBps,
                slippageBps: t.slippageBps
            });
        }

        console.log("=== OBS-670 mainnet executor deployment (Sepolia rehearsal) ===");
        console.log("chainId:          ", block.chainid);
        console.log("admin:            ", admin);
        console.log("multisig:         ", config.multisig);
        console.log("guardian:         ", config.guardian);
        console.log("router:           ", router);
        console.log("pricer:           ", pricer);
        console.log("weth:             ", weth);
        console.log("minOutputValueBps:", minOutputValueBps);
        console.log("boxes:            ", boxes.length);
        console.log("routes:           ", routes.length);

        vm.startBroadcast();
        deployedExecutor = new MainnetBoxExecutor(
            admin, config.guardian, router, pricer, weth, minOutputValueBps, boxes, routes
        );
        vm.stopBroadcast();

        require(address(deployedExecutor) != address(0), "DeployMainnetExecutor: executor not deployed");
        require(deployedExecutor.hasRole(deployedExecutor.DEFAULT_ADMIN_ROLE(), admin), "DeployMainnetExecutor: admin not set");
        console.log("MainnetBoxExecutor: ", address(deployedExecutor));
        console.log("NOTE: rotate the executor DEFAULT_ADMIN_ROLE to MULTISIG (grantRole + renounceRole) next.");

        // Force the fleet to use the executor this script just deployed. The operator cannot override it, and
        // the fleet's final DEFAULT_ADMIN_ROLE handoff stays MULTISIG.
        executor = deployedExecutor;
        config.executor = address(deployedExecutor);
        // The inline fields are irrelevant on the explicit path; clear them so the intent is unambiguous.
        config.executorRouter = address(0);
        config.executorWeth = address(0);
        config.minOutputValueBps = 0;
        config.executorRoutes = new ExecutorRouteConfig[](0);
        new DeployPhreaking().runWithConfig(config);
    }

    /// @dev Accidental-mainnet guard. On mainnet the executor is deployed inline by `Deploy.s.sol` so it can
    ///      bind the freshly constructed box allowlist; this rehearsal script reconstructs the fleet itself.
    function _guardChain() internal view {
        uint256 chainId = block.chainid;
        require(
            chainId == SEPOLIA_CHAIN_ID || chainId == ANVIL_CHAIN_ID || chainId == LOCAL_CHAIN_ID,
            "DeployMainnetExecutor: testnet/local chains only"
        );
    }

    /// @dev Reads the immutable box allowlist from `EXECUTOR_BOX_COUNT` + `EXECUTOR_BOX_<i>`.
    function _readBoxesFromEnv(Vm vm) internal view returns (address[] memory boxes) {
        uint256 count = vm.envOr("EXECUTOR_BOX_COUNT", uint256(0));
        boxes = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            boxes[i] = vm.envAddress(string.concat("EXECUTOR_BOX_", vm.toString(i)));
        }
    }

    function _vm() internal pure returns (Vm) {
        return Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    }
}
