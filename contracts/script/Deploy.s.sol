// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Script} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";

import {BoxTokenRegistry} from "../src/BoxTokenRegistry.sol";
import {TokenPricer} from "../src/TokenPricer.sol";
import {RolePriceSource} from "../src/RolePriceSource.sol";
import {MysteryBox} from "../src/MysteryBox.sol";
import {RedBox} from "../src/RedBox.sol";
import {BlueBox} from "../src/BlueBox.sol";
import {GreenBox} from "../src/GreenBox.sol";
import {WhiteBox} from "../src/WhiteBox.sol";
import {OrangeBox} from "../src/OrangeBox.sol";
import {YellowBox} from "../src/YellowBox.sol";
import {PinkBox} from "../src/PinkBox.sol";
import {PurpleBox} from "../src/PurpleBox.sol";
import {RainbowBox} from "../src/RainbowBox.sol";
import {BlackBox} from "../src/BlackBox.sol";
import {CheckeredBox} from "../src/CheckeredBox.sol";
import {SilverBox} from "../src/SilverBox.sol";
import {GoldBox} from "../src/GoldBox.sol";
import {DiamondBox} from "../src/DiamondBox.sol";
import {RussianFlagBox} from "../src/RussianFlagBox.sol";
import {CoinGatchaBox} from "../src/CoinGatchaBox.sol";
import {ReferralToken} from "../src/ReferralToken.sol";
import {ReferralRegistry} from "../src/ReferralRegistry.sol";

import {MainnetBoxExecutor} from "../mainnet-executor/src/MainnetBoxExecutor.sol";

/// @title Deploy.s.sol — phreaking.fun Sepolia deployment (OBS-129 Phase 2)
/// @notice Deploys the full box fleet + referral system with bounded-launch wiring:
///          - ADMIN must be the address that signs this script's broadcast transactions (the deployer EOA);
///            it receives constructor admin roles and performs all setup calls.
///          - MULTISIG is the final DEFAULT_ADMIN_ROLE holder (2-of-3 recommended per deployment package):
///            every contract's admin role is transferred to it at the end, then the EOA renounces.
///          - GUARDIAN (on-call guardian multisig) gets one-tx pause on every pausable contract immediately.
///          - KEEPER_A / KEEPER_B are the two independent oracle quote keepers (one per price source).
///          - EXECUTOR receives the box executor role on all 17 variants in this broadcast. Without it a fresh
///            deployment reverts on every deposit ("<Box>: executor not set"), so it is a REQUIRED env value.
    ///          - Caps applied from CFO-signed env values (USD 1e8); if unset they are left at 0 (= unlimited) and
    ///            MUST be set before launch — logged loudly below.
    ///          - Chain-id guard (OBS-320): on any chain other than Sepolia (11155111) the deploy HARD-FAILS if
    ///            any of VAR_CAP_USD / TX_CAP_USD / WALLET_CAP_USD is unset. On-chain a cap of 0 means UNLIMITED
    ///            (MysteryBoxBase._checkDepositCaps skips zero caps), so an unset cap on mainnet would deploy an
    ///            unbounded fleet. Sepolia keeps the warn-but-proceed behaviour for test deploys.
/// @dev    Run: forge script script/Deploy.s.sol --rpc-url <sepolia-rpc> --broadcast --private-key $DEPLOY_KEY
///         Required env: ADMIN (signer address == deployer key's address), MULTISIG, GUARDIAN, EXECUTOR, KEEPER_A, KEEPER_B.
///         Optional env: VAR_CAP_USD / TX_CAP_USD / WALLET_CAP_USD (USD 1e8 integers),
///                       REFERRAL_MAX_SUPPLY, ETH_PRICE_USD.
///
///         EXECUTOR trust model (see src/interfaces/IBoxExecutor.sol and docs/SEPOLIA-ATTACK-SIM.md):
///          - The executor is a TRUSTED off-chain actor. It is invoked last in each deposit's CEI sequence and
///            receives the user's deposit (native via `execute{value: amount}`, ERC20 via the exact per-deposit
///            allowance the box sets immediately before the call and resets to zero immediately after).
///          - It MUST pull the ERC20 allowance and settle to `user` atomically, returning the non-zero output
///            token address; every variant reverts on a zero output so a silent no-op cannot strand funds.
///          - It is NOT a fund custodian: it never holds balances between transactions and grants no roles.
///          - Rotating it later is a single multisig `setExecutor` call on each box (DEFAULT_ADMIN_ROLE).
///
///         N-2 custody note: the deployer EOA holds KEEPER_ROLE on both sources and DEFAULT_ADMIN_ROLE on the
///         sources and the pricer only DURING this broadcast; all five grants are revoked/renounced in it and
///         the renouncements are asserted on-chain below. Ongoing quotes require the two named keepers
///         (KEEPER_A / KEEPER_B keys — custody recorded by name only, never key material).
///
///         OBS-539: production reads these values from the process environment in `run()`. Tests MUST use
///         `runWithConfig` with an explicit struct instead of `vm.setEnv`, because `vm.setEnv` mutates a
///         process-global map shared across parallel forge-test threads (cross-suite races).
///
///         OBS-670/735 mainnet executor: on mainnet (chainId 1) with `EXECUTOR` unset, `_deploy`
///         constructs the ownerless, non-custodial `MainnetBoxExecutor` inline — immediately after the 17
///         box constructors, so it can bind the immutable box allowlist — and wires it to all 17 boxes.
///         The existing `EXECUTOR`-env path is unchanged for Sepolia/local. The inline executor's
///         `DEFAULT_ADMIN_ROLE` is handed to MULTISIG alongside the fleet's. Router/WETH/routes are read
///         from the `EXECUTOR_ROUTER` / `EXECUTOR_WETH` / `EXECUTOR_ROUTE_*` env values.
struct ExecutorRouteConfig {
    uint8 boxIndex;        // 0..16, matching the 17-box constructor order below.
    address tokenIn;       // address(0) = native (path must start with WETH).
    bytes path;            // packed DEX path.
    address tokenOut;      // must equal the last 20 bytes of `path`.
    uint16 outputValueBps; // expected output value as bps of the deposit USD value.
    uint16 slippageBps;    // tolerance below the oracle-expected output.
}

struct DeployConfig {
    address admin;             // signer of this broadcast == deployer EOA.
    address multisig;          // final DEFAULT_ADMIN_ROLE holder (2-of-3).
    address guardian;          // on-call emergency pause role.
    address executor;          // trusted off-chain settlement actor (see NatSpec above).
    address keeperA;           // oracle quote keeper for price source A.
    address keeperB;           // oracle quote keeper for price source B.
    uint256 varCapUsd;         // total-value-at-risk cap (USD 1e8); 0 = unset (unlimited) — see OBS-320 guard.
    uint256 txCapUsd;          // per-transaction cap (USD 1e8); 0 = unset.
    uint256 walletCapUsd;      // per-wallet cap (USD 1e8); 0 = unset.
    uint256 referralMaxSupply; // ReferralToken exposure cap; 0 = default (10_000 ether).
    uint256 ethPriceUsd;       // native ETH USD seed at 1e8; 0 = leave unseeded (keepers quote before launch).
    // ---- OBS-670/735 mainnet executor (used only when EXECUTOR is unset on chainId 1) ----
    address executorRouter;          // immutable DEX router; required for an inline executor.
    address executorWeth;            // immutable canonical WETH; required for an inline executor.
    uint16 minOutputValueBps;        // immutable route floor; required for an inline executor.
    ExecutorRouteConfig[] executorRoutes; // immutable per-(box, tokenIn) route table.
}

contract DeployPhreaking is Script {
    /// @notice Known Polygon Sepolia tokens from src/constants/currencies.ts — registered on-chain here so the
    ///         registry has correct decimals before pool configuration. Pool membership itself is an admin
    ///         decision post-deploy (per-box spec); this script deliberately does not assume it.
    address constant SEPOLIA_USDC_E = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238; // 6 decimals (verified live)
    address constant SEPOLIA_WETH   = 0x7b79995e5f793A07Bc00c21412e50Ecae098E7f9; // 18 decimals
    address constant SEPOLIA_LINK   = 0x779877A7B0D9E8603169DdbD7836e478b4624789; // 18 decimals

    bytes32 constant DEFAULT_ADMIN_ROLE = 0x0000000000000000000000000000000000000000000000000000000000000000;

    /// @notice Production entrypoint. Reads every parameter from the process environment and deploys.
    function run() external {
        Vm vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
        _deploy(DeployConfig({
            admin: vm.envAddress("ADMIN"),
            multisig: vm.envAddress("MULTISIG"),
            guardian: vm.envAddress("GUARDIAN"),
            // Optional: on mainnet an unset EXECUTOR triggers the inline MainnetBoxExecutor deployment.
            executor: vm.envOr("EXECUTOR", address(0)),
            keeperA: vm.envAddress("KEEPER_A"),
            keeperB: vm.envAddress("KEEPER_B"),
            varCapUsd: _optionalEnvUint(vm, "VAR_CAP_USD"),
            txCapUsd: _optionalEnvUint(vm, "TX_CAP_USD"),
            walletCapUsd: _optionalEnvUint(vm, "WALLET_CAP_USD"),
            referralMaxSupply: _optionalEnvUint(vm, "REFERRAL_MAX_SUPPLY"),
            ethPriceUsd: _optionalEnvUint(vm, "ETH_PRICE_USD"),
            executorRouter: vm.envOr("EXECUTOR_ROUTER", address(0)),
            executorWeth: vm.envOr("EXECUTOR_WETH", address(0)),
            minOutputValueBps: uint16(vm.envOr("EXECUTOR_MIN_OUTPUT_VALUE_BPS", uint256(0))),
            executorRoutes: readExecutorRoutesFromEnv(vm)
        }));
    }

    /// @notice Explicit-parameter entrypoint for the deploy-script tests (OBS-539). Runs the exact same deploy
    ///         logic as `run()` without touching the process environment, so parallel suites cannot race on a
    ///         shared `vm.setEnv` map. Not used by `forge script` (which invokes `run()`).
    function runWithConfig(DeployConfig calldata config) external {
        _deploy(config);
    }

    /// @dev Shared deploy body. Production `run()` and the test-only `runWithConfig` both funnel through here.
    function _deploy(DeployConfig memory config) internal {
        address admin    = config.admin;    // signer of this broadcast == deployer EOA.
        address multisig = config.multisig; // final DEFAULT_ADMIN_ROLE holder (2-of-3).
        address guardian = config.guardian; // on-call emergency pause role.
        address executor = config.executor; // trusted off-chain settlement actor (see NatSpec above).
        require(admin != multisig, "DeployPhreaking: ADMIN and MULTISIG must differ");
        // The executor is resolved after the 17 boxes exist. An explicit EXECUTOR is always accepted; when
        // it is unset, mainnet deploys the OBS-670 MainnetBoxExecutor inline (it binds the immutable box
        // allowlist). Off-mainnet an explicit EXECUTOR is still required.
        bool inlineExecutor = executor == address(0);
        if (inlineExecutor) {
            require(block.chainid == 1, "DeployPhreaking: EXECUTOR must be set off-mainnet");
        } else {
            require(executor != admin && executor != multisig && executor != guardian, "DeployPhreaking: EXECUTOR must be a distinct contract");
        }

        uint256 varCap = config.varCapUsd;
        uint256 txCap  = config.txCapUsd;
        uint256 walCap = config.walletCapUsd;

        // ---- OBS-320 chain-id guard: never deploy an unbounded fleet off-Sepolia -------------------
        // A cap of 0 means UNLIMITED on-chain (MysteryBoxBase._checkDepositCaps skips zero caps), so a
        // non-Sepolia (e.g. mainnet) deploy with any cap unset would ship an unbounded fleet. Sepolia
        // (11155111) keeps the warn-but-proceed behaviour below for test deployments.
        uint256 chainId = block.chainid;
        bool onSepolia = chainId == 11155111;
        require(
            onSepolia || (varCap != 0 && txCap != 0 && walCap != 0),
            "DEPLOY ABORT: non-Sepolia deploy with cap(s) unset - cap 0 = UNLIMITED on-chain; set VAR_CAP_USD / TX_CAP_USD / WALLET_CAP_USD"
        );

        console.log("=== phreaking.fun deployment (OBS-129) ===");
        console.log("chainId:  ", chainId);
        console.log("admin:    ", admin);
        console.log("multisig: ", multisig);
        console.log("guardian: ", guardian);
        console.log("executor: ", executor); // 0 => inline MainnetBoxExecutor on mainnet (OBS-670/735)
        if (inlineExecutor) {
            console.log("EXECUTOR unset: deploying MainnetBoxExecutor inline after the 17 boxes.");
        }
        if (varCap == 0 || txCap == 0 || walCap == 0) {
            console.log("WARNING: one or more caps unset - contracts deploy with cap = 0 (unlimited). Set them before launch.");
        } else {
            console.log("caps (USD 1e8) - totalVaR:", varCap);
            console.log("caps (USD 1e8) - perTx:", txCap);
            console.log("caps (USD 1e8) - perWallet:", walCap);
        }

        vm.startBroadcast(); // every call below is replayed as a signed transaction from `admin`.

        // ---- core infrastructure ----------------------------------------------------
        BoxTokenRegistry registry = new BoxTokenRegistry(admin);
        console.log("BoxTokenRegistry: ", address(registry));

        // Two sources, two keepers. A quote is accepted only when both agree within 1%.
        // KEEPER_A and KEEPER_B must be different operators (or one later swapped for a Chainlink adapter).
        address keeperA = config.keeperA;
        address keeperB = config.keeperB;
        require(keeperA != keeperB, "DeployPhreaking: keepers must differ");
        RolePriceSource primary = new RolePriceSource(admin);
        RolePriceSource secondary = new RolePriceSource(admin);
        TokenPricer pricer = new TokenPricer(admin, primary, secondary);
        primary.grantRole(primary.KEEPER_ROLE(), keeperA);
        secondary.grantRole(secondary.KEEPER_ROLE(), keeperB);
        // Temporary, so the deployer can seed the launch quote on both sources in this broadcast.
        // Revoked before admin handoff. Ongoing quotes require the two keepers independently.
        primary.grantRole(primary.KEEPER_ROLE(), admin);
        secondary.grantRole(secondary.KEEPER_ROLE(), admin);
        console.log("TokenPricer:      ", address(pricer));
        console.log("PriceSource A:    ", address(primary));
        console.log("PriceSource B:    ", address(secondary));

        // ---- 17 box variants ---------------------------------------------------------
        MysteryBox mystery   = new MysteryBox(registry, pricer, admin);
        RedBox red           = new RedBox(registry, pricer, admin);
        BlueBox blue         = new BlueBox(registry, pricer, admin);
        GreenBox green       = new GreenBox(registry, pricer, admin);
        WhiteBox white       = new WhiteBox(registry, pricer, admin);
        OrangeBox orange     = new OrangeBox(registry, pricer, admin);
        YellowBox yellow     = new YellowBox(registry, pricer, admin);
        PinkBox pink         = new PinkBox(registry, pricer, admin);
        PurpleBox purple     = new PurpleBox(registry, pricer, admin);
        RainbowBox rainbow   = new RainbowBox(registry, pricer, admin);
        BlackBox black       = new BlackBox(registry, pricer, admin);
        CheckeredBox check   = new CheckeredBox(registry, pricer, admin);
        SilverBox silver     = new SilverBox(registry, pricer, admin);
        GoldBox gold         = new GoldBox(registry, pricer, admin);
        DiamondBox diamond   = new DiamondBox(registry, pricer, admin);
        RussianFlagBox rf    = new RussianFlagBox(registry, pricer, admin);
        CoinGatchaBox cg     = new CoinGatchaBox(registry, pricer, admin);

        console.log("MysteryBox:       ", address(mystery));
        console.log("RedBox:           ", address(red));
        console.log("BlueBox:          ", address(blue));
        console.log("GreenBox:         ", address(green));
        console.log("WhiteBox:         ", address(white));
        console.log("OrangeBox:        ", address(orange));
        console.log("YellowBox:        ", address(yellow));
        console.log("PinkBox:          ", address(pink));
        console.log("PurpleBox:        ", address(purple));
        console.log("RainbowBox:       ", address(rainbow));
        console.log("BlackBox:         ", address(black));
        console.log("CheckeredBox:     ", address(check));
        console.log("SilverBox:        ", address(silver));
        console.log("GoldBox:          ", address(gold));
        console.log("DiamondBox:       ", address(diamond));
        console.log("RussianFlagBox:   ", address(rf));
        console.log("CoinGatchaBox:    ", address(cg));

        // ---- OBS-670/735 mainnet executor --------------------------------------------------------------
        // The executor binds an immutable box allowlist, so it is deployed here — after the 17 boxes and
        // before the `setExecutor` block. On mainnet with EXECUTOR unset, this constructs the ownerless,
        // non-custodial MainnetBoxExecutor inline; on every other chain the explicit EXECUTOR is used.
        address[] memory boxList = new address[](17);
        boxList[0] = address(mystery);
        boxList[1] = address(red);
        boxList[2] = address(blue);
        boxList[3] = address(green);
        boxList[4] = address(white);
        boxList[5] = address(orange);
        boxList[6] = address(yellow);
        boxList[7] = address(pink);
        boxList[8] = address(purple);
        boxList[9] = address(rainbow);
        boxList[10] = address(black);
        boxList[11] = address(check);
        boxList[12] = address(silver);
        boxList[13] = address(gold);
        boxList[14] = address(diamond);
        boxList[15] = address(rf);
        boxList[16] = address(cg);
        if (inlineExecutor) {
            executor = _deployMainnetExecutorInline(config, admin, guardian, pricer, boxList);
            console.log("MainnetBoxExecutor (inline): ", executor);
        }

        // ---- referral system ----------------------------------------------------------
        uint256 maxSupply = config.referralMaxSupply;
        if (maxSupply == 0) maxSupply = 10_000 ether; // default program exposure cap; overridable.
        ReferralToken referralToken = new ReferralToken(admin, maxSupply);
        console.log("ReferralToken:    ", address(referralToken));
        console.log("ReferralToken maxSupply:", maxSupply);

        ReferralRegistry referralRegistry = new ReferralRegistry(referralToken, admin);
        console.log("ReferralRegistry: ", address(referralRegistry));

        // Minting is granted exactly once to the registry (no other privileged surface).
        bytes32 minterRole = keccak256("MINTER"); // ReferralToken.MINTER_ROLE (not externally visible).
        referralToken.grantRole(minterRole, address(referralRegistry));

        // ---- bounded-launch wiring -----------------------------------------------------
        // One-tx guardian pause on every pausable contract.
        mystery.grantRole(mystery.GUARDIAN_ROLE(), guardian);
        red.grantRole(red.GUARDIAN_ROLE(), guardian);
        blue.grantRole(blue.GUARDIAN_ROLE(), guardian);
        green.grantRole(green.GUARDIAN_ROLE(), guardian);
        white.grantRole(white.GUARDIAN_ROLE(), guardian);
        orange.grantRole(orange.GUARDIAN_ROLE(), guardian);
        yellow.grantRole(yellow.GUARDIAN_ROLE(), guardian);
        pink.grantRole(pink.GUARDIAN_ROLE(), guardian);
        purple.grantRole(purple.GUARDIAN_ROLE(), guardian);
        rainbow.grantRole(rainbow.GUARDIAN_ROLE(), guardian);
        black.grantRole(black.GUARDIAN_ROLE(), guardian);
        check.grantRole(check.GUARDIAN_ROLE(), guardian);
        silver.grantRole(silver.GUARDIAN_ROLE(), guardian);
        gold.grantRole(gold.GUARDIAN_ROLE(), guardian);
        diamond.grantRole(diamond.GUARDIAN_ROLE(), guardian);
        rf.grantRole(rf.GUARDIAN_ROLE(), guardian);
        cg.grantRole(cg.GUARDIAN_ROLE(), guardian);
        referralRegistry.grantRole(referralRegistry.GUARDIAN_ROLE(), guardian);

        // Box executor wiring: every variant reverts on deposit until an executor is set. Set it here (while the
        // deployer still holds DEFAULT_ADMIN_ROLE) so a freshly deployed fleet is deposit-ready. EXECUTOR is a
        // distinct contract that forwards/settles atomically and accepts native value on `execute` (see NatSpec).
        mystery.setExecutor(executor);
        red.setExecutor(executor);
        blue.setExecutor(executor);
        green.setExecutor(executor);
        white.setExecutor(executor);
        orange.setExecutor(executor);
        yellow.setExecutor(executor);
        pink.setExecutor(executor);
        purple.setExecutor(executor);
        rainbow.setExecutor(executor);
        black.setExecutor(executor);
        check.setExecutor(executor);
        silver.setExecutor(executor);
        gold.setExecutor(executor);
        diamond.setExecutor(executor);
        rf.setExecutor(executor);
        cg.setExecutor(executor);
        console.log("executor wired on all 17 boxes:", executor);

        // Caps at deploy time (CFO-signed values; 0 = skip, must be set before launch).
        if (varCap != 0 || txCap != 0 || walCap != 0) {
            mystery.setTotalValueAtRiskCap(varCap); mystery.setPerTransactionCap(txCap);   mystery.setPerWalletCap(walCap);
            red.setTotalValueAtRiskCap(varCap);     red.setPerTransactionCap(txCap);         red.setPerWalletCap(walCap);
            blue.setTotalValueAtRiskCap(varCap);    blue.setPerTransactionCap(txCap);        blue.setPerWalletCap(walCap);
            green.setTotalValueAtRiskCap(varCap);   green.setPerTransactionCap(txCap);       green.setPerWalletCap(walCap);
            white.setTotalValueAtRiskCap(varCap);   white.setPerTransactionCap(txCap);       white.setPerWalletCap(walCap);
            orange.setTotalValueAtRiskCap(varCap);  orange.setPerTransactionCap(txCap);      orange.setPerWalletCap(walCap);
            yellow.setTotalValueAtRiskCap(varCap);  yellow.setPerTransactionCap(txCap);      yellow.setPerWalletCap(walCap);
            pink.setTotalValueAtRiskCap(varCap);    pink.setPerTransactionCap(txCap);        pink.setPerWalletCap(walCap);
            purple.setTotalValueAtRiskCap(varCap);  purple.setPerTransactionCap(txCap);      purple.setPerWalletCap(walCap);
            rainbow.setTotalValueAtRiskCap(varCap); rainbow.setPerTransactionCap(txCap);     rainbow.setPerWalletCap(walCap);
            black.setTotalValueAtRiskCap(varCap);   black.setPerTransactionCap(txCap);       black.setPerWalletCap(walCap);
            check.setTotalValueAtRiskCap(varCap);   check.setPerTransactionCap(txCap);       check.setPerWalletCap(walCap);
            silver.setTotalValueAtRiskCap(varCap);  silver.setPerTransactionCap(txCap);      silver.setPerWalletCap(walCap);
            gold.setTotalValueAtRiskCap(varCap);    gold.setPerTransactionCap(txCap);        gold.setPerWalletCap(walCap);
            diamond.setTotalValueAtRiskCap(varCap); diamond.setPerTransactionCap(txCap);     diamond.setPerWalletCap(walCap);
            rf.setTotalValueAtRiskCap(varCap);      rf.setPerTransactionCap(txCap);          rf.setPerWalletCap(walCap);
            cg.setTotalValueAtRiskCap(varCap);      cg.setPerTransactionCap(txCap);          cg.setPerWalletCap(walCap);
        }
        // ---- token registry seed (known Sepolia tokens; decimals only, pools are admin config) ----
        registry.registerToken(SEPOLIA_USDC_E, 6);
        registry.registerToken(SEPOLIA_WETH,   18);
        registry.registerToken(SEPOLIA_LINK,   18);

        // Native Ether (zero-address convention; OBS-128 H-1 donation-path support). Optional USD seed at
        // deploy time — both keepers must refresh it within the 1h freshness heartbeat.
        registry.registerToken(address(0), 18);
        uint256 ethPriceSeed = config.ethPriceUsd; // whole-ETH USD at 1e8
        if (ethPriceSeed != 0) {
            primary.setQuote(address(0), ethPriceSeed, 18);
            secondary.setQuote(address(0), ethPriceSeed, 18);
            console.log("native Ether seeded at USD:", ethPriceSeed);
        } else {
            console.log("NOTE: native Ether price not seeded - both keepers must quote before launch.");
        }
        primary.revokeRole(primary.KEEPER_ROLE(), admin);
        secondary.revokeRole(secondary.KEEPER_ROLE(), admin);


        // ---- hand every DEFAULT_ADMIN_ROLE to the multisig; EOA renounces all ----------
        // Source admin transfers BEFORE the pricer handoff (granting needs admin rights).
        primary.grantRole(primary.DEFAULT_ADMIN_ROLE(), multisig);
        secondary.grantRole(secondary.DEFAULT_ADMIN_ROLE(), multisig);
        primary.renounceRole(primary.DEFAULT_ADMIN_ROLE(), admin);
        secondary.renounceRole(secondary.DEFAULT_ADMIN_ROLE(), admin);
        registry.grantRole(DEFAULT_ADMIN_ROLE, multisig);            registry.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        pricer.grantRole(DEFAULT_ADMIN_ROLE, multisig);              pricer.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        mystery.grantRole(DEFAULT_ADMIN_ROLE, multisig);             mystery.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        red.grantRole(DEFAULT_ADMIN_ROLE, multisig);                 red.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        blue.grantRole(DEFAULT_ADMIN_ROLE, multisig);                blue.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        green.grantRole(DEFAULT_ADMIN_ROLE, multisig);               green.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        white.grantRole(DEFAULT_ADMIN_ROLE, multisig);               white.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        orange.grantRole(DEFAULT_ADMIN_ROLE, multisig);              orange.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        yellow.grantRole(DEFAULT_ADMIN_ROLE, multisig);              yellow.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        pink.grantRole(DEFAULT_ADMIN_ROLE, multisig);                pink.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        purple.grantRole(DEFAULT_ADMIN_ROLE, multisig);              purple.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        rainbow.grantRole(DEFAULT_ADMIN_ROLE, multisig);             rainbow.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        black.grantRole(DEFAULT_ADMIN_ROLE, multisig);               black.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        check.grantRole(DEFAULT_ADMIN_ROLE, multisig);               check.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        silver.grantRole(DEFAULT_ADMIN_ROLE, multisig);              silver.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        gold.grantRole(DEFAULT_ADMIN_ROLE, multisig);                gold.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        diamond.grantRole(DEFAULT_ADMIN_ROLE, multisig);             diamond.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        rf.grantRole(DEFAULT_ADMIN_ROLE, multisig);                  rf.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        cg.grantRole(DEFAULT_ADMIN_ROLE, multisig);                  cg.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        referralToken.grantRole(DEFAULT_ADMIN_ROLE, multisig);       referralToken.renounceRole(DEFAULT_ADMIN_ROLE, admin);
        referralRegistry.grantRole(DEFAULT_ADMIN_ROLE, multisig);    referralRegistry.renounceRole(DEFAULT_ADMIN_ROLE, admin);

        // OBS-670/735: the inline MainnetBoxExecutor's admin role is handed to MULTISIG too. The only
        // privileged surface it controls is the pause-only GUARDIAN_ROLE; it can move no user funds.
        if (inlineExecutor) {
            MainnetBoxExecutor(executor).grantRole(DEFAULT_ADMIN_ROLE, multisig);
            MainnetBoxExecutor(executor).renounceRole(DEFAULT_ADMIN_ROLE, admin);
        }

        vm.stopBroadcast();

        // ---- N-2: assert the deployer EOA's renouncements on-chain (views, no broadcast needed) ----------
        require(!primary.hasRole(primary.KEEPER_ROLE(), admin), "N-2: deployer still keeps KEEPER_ROLE on source A");
        require(!secondary.hasRole(secondary.KEEPER_ROLE(), admin), "N-2: deployer still keeps KEEPER_ROLE on source B");
        require(!primary.hasRole(DEFAULT_ADMIN_ROLE, admin), "N-2: deployer still admin on source A");
        require(!secondary.hasRole(DEFAULT_ADMIN_ROLE, admin), "N-2: deployer still admin on source B");
        require(!pricer.hasRole(DEFAULT_ADMIN_ROLE, admin), "N-2: deployer still admin on pricer");
        require(primary.hasRole(primary.KEEPER_ROLE(), keeperA), "N-2: keeper A missing KEEPER_ROLE");
        require(secondary.hasRole(secondary.KEEPER_ROLE(), keeperB), "N-2: keeper B missing KEEPER_ROLE");
        require(pricer.hasRole(DEFAULT_ADMIN_ROLE, multisig), "N-2: multisig missing pricer admin");
        console.log("N-2 asserted on-chain: deployer holds no KEEPER_ROLE and no DEFAULT_ADMIN_ROLE on sources/pricer.");

        console.log("=== deployment complete: DEFAULT_ADMIN_ROLE held only by the multisig ===");
        console.log("Next steps (multisig): set per-box pool membership + executor address + price feeds.");
        console.log("Keeper custody (N-2, names only): KEEPER_A and KEEPER_B are distinct keys, held apart from the");
        console.log("deployer key (secret names recorded in the deployment package); rotate/destroy per runbook after broadcast.");
    }

    /// @dev Deploy the OBS-670 MainnetBoxExecutor inline, binding the freshly constructed box allowlist.
    ///      The route table is keyed by box index (0..16) so the operator never has to predict CREATE
    ///      addresses. Every route is validated by the executor constructor (D-2) — a bad route reverts
    ///      the whole broadcast, and there is no post-deploy fix path by design.
    function _deployMainnetExecutorInline(
        DeployConfig memory config,
        address admin,
        address guardian,
        TokenPricer pricer,
        address[] memory boxList
    ) internal returns (address) {
        require(config.executorRouter != address(0), "DeployPhreaking: EXECUTOR_ROUTER unset for inline executor");
        require(config.executorWeth != address(0), "DeployPhreaking: EXECUTOR_WETH unset for inline executor");
        require(config.minOutputValueBps != 0, "DeployPhreaking: EXECUTOR_MIN_OUTPUT_VALUE_BPS unset");
        require(boxList.length == 17, "DeployPhreaking: expected 17 boxes");

        MainnetBoxExecutor.RouteConfig[] memory routes =
            new MainnetBoxExecutor.RouteConfig[](config.executorRoutes.length);
        for (uint256 i = 0; i < config.executorRoutes.length; i++) {
            ExecutorRouteConfig memory t = config.executorRoutes[i];
            require(t.boxIndex < 17, "DeployPhreaking: executor route box index out of range");
            routes[i] = MainnetBoxExecutor.RouteConfig({
                box: boxList[t.boxIndex],
                tokenIn: t.tokenIn,
                path: t.path,
                tokenOut: t.tokenOut,
                outputValueBps: t.outputValueBps,
                slippageBps: t.slippageBps
            });
        }

        MainnetBoxExecutor ex = new MainnetBoxExecutor(
            admin, guardian, config.executorRouter, address(pricer), config.executorWeth, config.minOutputValueBps, boxList, routes
        );
        return address(ex);
    }

    /// @dev Reads an optional uint env var; defaults to 0 when unset.
    function _optionalEnvUint(Vm vm, string memory name) internal view returns (uint256 value) {
        value = vm.envOr(name, uint256(0));
    }
}

/// @dev Reads the inline executor route table from `EXECUTOR_ROUTE_COUNT` + `EXECUTOR_ROUTE_<i>_*` env
///      values. Empty when `EXECUTOR_ROUTE_COUNT` is unset. Kept env-based (never `vm.setEnv`) so the
///      parallel-test determinism guarantee of OBS-539 is preserved. File-level so the OBS-670 standalone
///      `DeployMainnetExecutor.s.sol` can reuse it.
function readExecutorRoutesFromEnv(Vm vm) view returns (ExecutorRouteConfig[] memory routes) {
    uint256 count = vm.envOr("EXECUTOR_ROUTE_COUNT", uint256(0));
    routes = new ExecutorRouteConfig[](count);
    for (uint256 i = 0; i < count; i++) {
        string memory prefix = string.concat("EXECUTOR_ROUTE_", vm.toString(i), "_");
        routes[i] = ExecutorRouteConfig({
            boxIndex: uint8(vm.envUint(string.concat(prefix, "BOX_INDEX"))),
            tokenIn: vm.envAddress(string.concat(prefix, "TOKEN_IN")),
            path: vm.envBytes(string.concat(prefix, "PATH")),
            tokenOut: vm.envAddress(string.concat(prefix, "TOKEN_OUT")),
            outputValueBps: uint16(vm.envUint(string.concat(prefix, "OUTPUT_VALUE_BPS"))),
            slippageBps: uint16(vm.envUint(string.concat(prefix, "SLIPPAGE_BPS")))
        });
    }
}
