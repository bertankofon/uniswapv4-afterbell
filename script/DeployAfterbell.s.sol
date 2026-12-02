// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {HookMiner} from "v4-periphery/src/utils/HookMiner.sol";

import {AfterbellHook} from "../src/AfterbellHook.sol";
import {AfterbellConfig} from "../src/AfterbellConfig.sol";
import {AfterbellLens} from "../src/AfterbellLens.sol";
import {IAfterbellOracle, MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";
import {MockMarketOracle} from "../src/mocks/MockMarketOracle.sol";
import {Session} from "../src/libraries/SessionLib.sol";
import {OraclePriceLib} from "../src/libraries/OraclePriceLib.sol";

/// @notice Deploys an Afterbell pool: mock oracle (unless one is given), hook at a mined address, lens, a default
/// per-session configuration, and the pool itself at the oracle price.
///
/// Required env: POOL_MANAGER, STOCK_TOKEN, QUOTE_TOKEN. Optional: ORACLE (else a MockMarketOracle is deployed and
/// seeded with START_PRICE, default 200e18), TICK_SPACING (default 60).
///
///   FOUNDRY_PROFILE=deploy forge script script/DeployAfterbell.s.sol --rpc-url $RPC_URL --broadcast
///
/// The deploy profile compiles through via-IR; the hook does not fit under 24 KB otherwise.
contract DeployAfterbell is Script {
    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG
    );

    struct Deployment {
        AfterbellHook hook;
        AfterbellLens lens;
        IAfterbellOracle oracle;
        PoolKey key;
    }

    struct Params {
        IPoolManager manager;
        address stock;
        address quote;
        address oracle; // zero: deploy a MockMarketOracle
        int24 tickSpacing;
        uint256 startPrice; // 18 decimals, quote per stock
        address venue; // must be the account sending the transactions
        address create2Deployer; // CREATE2 factory when broadcasting, the calling contract in tests
    }

    function run() external virtual returns (Deployment memory d) {
        Params memory p = Params({
            manager: IPoolManager(vm.envAddress("POOL_MANAGER")),
            stock: vm.envAddress("STOCK_TOKEN"),
            quote: vm.envAddress("QUOTE_TOKEN"),
            oracle: vm.envOr("ORACLE", address(0)),
            tickSpacing: int24(int256(vm.envOr("TICK_SPACING", uint256(60)))),
            startPrice: vm.envOr("START_PRICE", uint256(200e18)),
            venue: msg.sender,
            create2Deployer: CREATE2_FACTORY
        });

        vm.startBroadcast();
        d = deploy(p);
        vm.stopBroadcast();

        console.log("AfterbellHook:", address(d.hook));
        console.log("AfterbellLens:", address(d.lens));
        console.log("Oracle:       ", address(d.oracle));
    }

    function deploy(Params memory p) public returns (Deployment memory d) {
        if (p.oracle == address(0)) {
            MockMarketOracle mock = new MockMarketOracle();
            mock.push(MarketStatus.REGULAR, p.startPrice, 10);
            p.oracle = address(mock);
        }
        d.oracle = IAfterbellOracle(p.oracle);

        bytes memory args = abi.encode(p.manager, d.oracle, p.stock, p.venue);
        (address expected, bytes32 salt) =
            HookMiner.find(p.create2Deployer, FLAGS, type(AfterbellHook).creationCode, args);
        if (p.create2Deployer != CREATE2_FACTORY) {
            d.hook = new AfterbellHook{salt: salt}(p.manager, d.oracle, p.stock, p.venue);
        } else {
            // Through the deterministic deployment proxy explicitly (calldata: salt ++ initcode), so the address is
            // the mined one whatever the tool's CREATE2 routing does.
            (bool ok,) = p.create2Deployer.call(abi.encodePacked(salt, type(AfterbellHook).creationCode, args));
            require(ok, "CREATE2 deployment failed");
            d.hook = AfterbellHook(expected);
        }
        require(address(d.hook).code.length > 0 && address(d.hook) == expected, "hook address mismatch");
        d.lens = new AfterbellLens();

        configure(d.hook, p.tickSpacing);
        d.key = _initPool(p, d.hook);
    }

    function _initPool(Params memory p, AfterbellHook hook) internal returns (PoolKey memory key) {
        bool stockIs0 = p.stock < p.quote;
        (Currency c0, Currency c1) = stockIs0
            ? (Currency.wrap(p.stock), Currency.wrap(p.quote))
            : (Currency.wrap(p.quote), Currency.wrap(p.stock));
        key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, p.tickSpacing, IHooks(address(hook)));
        uint160 sqrtPrice = OraclePriceLib.toSqrtPriceX96(
            p.startPrice, stockIs0, _decimals(Currency.unwrap(c0)), _decimals(Currency.unwrap(c1))
        );
        p.manager.initialize(key, sqrtPrice);
    }

    /// Default strategy: the same per-session settings the tests and the week replay use.
    function configure(AfterbellHook hook, int24 spacing) public {
        _session(hook, Session.REGULAR, 3000, 600, 120, spacing);
        _session(hook, Session.EXTENDED, 5000, 1000, 200, spacing);
        _session(hook, Session.OVERNIGHT, 8000, 1500, 300, spacing);
        _session(hook, Session.CLOSED, 15000, 3000, 600, spacing);
        _session(hook, Session.REOPEN, 30000, 2000, 400, spacing);
        hook.setAllowedLP(hook.venue(), true);
    }

    function _session(AfterbellHook hook, Session s, uint24 fee, int24 halfWidth, int24 drift, int24 spacing) internal {
        hook.setBounds(
            s,
            AfterbellConfig.SessionBounds({
                allowed: true, minFee: 100, maxFee: 50_000, minHalfWidth: spacing, maxHalfWidth: 6000
            })
        );
        hook.setSessionParams(
            s, AfterbellConfig.SessionParams({enabled: true, fee: fee, halfWidth: halfWidth, driftTicks: drift})
        );
    }

    function _decimals(address token) internal view returns (uint8) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("decimals()"));
        require(ok, "decimals");
        return abi.decode(data, (uint8));
    }
}
