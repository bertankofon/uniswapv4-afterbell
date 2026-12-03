// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {DeployAfterbell} from "./DeployAfterbell.s.sol";
import {AfterbellHook} from "../src/AfterbellHook.sol";
import {AfterbellCurator} from "../src/AfterbellCurator.sol";
import {MockMarketOracle} from "../src/mocks/MockMarketOracle.sol";
import {MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";

/// @notice Deploys a complete, self-contained Afterbell demo: test stock and USD tokens, a mock v11 oracle, the hook
/// and its pool, a timelocked curator with a 10% performance fee, a swap router, and a seeded vault. Writes every
/// address to `deployments/<chainId>.json` for `script/Afterbell.s.sol` and the dashboard in `app/`.
///
/// Local (anvil, deploys its own PoolManager):
///   anvil --code-size-limit 40000
///   FOUNDRY_PROFILE=deploy forge script script/DemoDeploy.s.sol --rpc-url http://127.0.0.1:8545 \
///     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 --broadcast
///
/// Testnet (uses Uniswap's PoolManager; known for Unichain Sepolia, Base Sepolia, Sepolia, Arbitrum Sepolia):
///   FOUNDRY_PROFILE=deploy forge script script/DemoDeploy.s.sol --rpc-url $RPC_URL --account <keystore> --broadcast
contract DemoDeploy is DeployAfterbell {
    uint256 constant START_PRICE = 200e18;

    struct Demo {
        address manager;
        address stock;
        address usd;
        address oracle;
        address hook;
        address shares;
        address lens;
        address curator;
        address router;
    }

    function run() external override returns (Deployment memory d) {
        (, d) = deployDemo(msg.sender, CREATE2_FACTORY, true);
    }

    /// @param venue The account sending the transactions (the venue, first curator and seeding LP).
    /// @param create2Deployer CREATE2 factory when broadcasting, the calling contract in tests.
    /// @param broadcast Send transactions (false when a test calls this directly).
    function deployDemo(address venue, address create2Deployer, bool broadcast)
        public
        returns (Demo memory demo, Deployment memory d)
    {
        if (broadcast) vm.startBroadcast();

        // 1. PoolManager: Uniswap's own on testnets, a fresh one on a local chain.
        address manager = poolManagerFor(block.chainid);
        if (manager == address(0)) manager = address(new PoolManager(venue));
        demo.manager = manager;

        // 2. Test tokens: a tokenized stock (18 decimals) and a USD stablecoin (6 decimals). Anyone can mint them.
        MockERC20 stock = new MockERC20("Afterbell Demo Stock", "xDEMO", 18);
        MockERC20 usd = new MockERC20("Afterbell Demo USD", "dUSD", 6);
        demo.stock = address(stock);
        demo.usd = address(usd);

        // 3. Mock v11 oracle, hook at a mined address, lens, default per-session settings, pool at the oracle price.
        MockMarketOracle oracle = new MockMarketOracle();
        oracle.push(MarketStatus.REGULAR, START_PRICE, 10);
        demo.oracle = address(oracle);
        d = deploy(
            Params({
                manager: IPoolManager(manager),
                stock: address(stock),
                quote: address(usd),
                oracle: address(oracle),
                tickSpacing: 60,
                startPrice: START_PRICE,
                venue: venue,
                create2Deployer: create2Deployer
            })
        );
        demo.hook = address(d.hook);
        demo.shares = address(d.hook.shares());
        demo.lens = address(d.lens);

        // On a public testnet nobody publishes reports between visits, so the demo pool would read as halted ten minutes
        // after deploy. There the venue allows week-old reports instead (and a longer silence before a reopen).
        if (block.chainid != 31337) d.hook.setTiming(30 minutes, 7 days, 100, 8 days);

        demo.curator = _curate(d.hook, venue);
        demo.router = _seedVault(d.hook, IPoolManager(manager), stock, usd, venue);

        if (broadcast) {
            vm.stopBroadcast();
            _write(demo);
        }
        _log(demo);
    }

    /// A 10% performance fee (venue cap 20%), then the strategy goes to a timelocked curator.
    function _curate(AfterbellHook hook, address venue) internal returns (address) {
        hook.setPerformanceFeeCap(200_000);
        hook.setPerformanceFee(100_000);
        AfterbellCurator curator = new AfterbellCurator(hook, venue, venue, 1 hours);
        hook.setCurator(address(curator));
        return address(curator);
    }

    /// A swap router, and the vault seeded with 1,000 shares of stock and $200,000.
    function _seedVault(AfterbellHook hook, IPoolManager manager, MockERC20 stock, MockERC20 usd, address venue)
        internal
        returns (address)
    {
        PoolSwapTest router = new PoolSwapTest(manager);
        stock.mint(venue, 1_000_000e18);
        usd.mint(venue, 1_000_000_000e6);
        stock.approve(address(hook), type(uint256).max);
        usd.approve(address(hook), type(uint256).max);
        stock.approve(address(router), type(uint256).max);
        usd.approve(address(router), type(uint256).max);
        bool stockIs0 = address(stock) < address(usd);
        hook.depositInitial(stockIs0 ? 1000e18 : 200_000e6, stockIs0 ? 200_000e6 : 1000e18, venue);
        return address(router);
    }

    /// Uniswap v4 PoolManager deployments (developers.uniswap.org/contracts/v4/deployments). Zero: deploy one.
    function poolManagerFor(uint256 chainId) public pure returns (address) {
        if (chainId == 1301) return 0x00B036B58a818B1BC34d502D3fE730Db729e62AC; // Unichain Sepolia
        if (chainId == 84532) return 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408; // Base Sepolia
        if (chainId == 11155111) return 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543; // Sepolia
        if (chainId == 421614) return 0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317; // Arbitrum Sepolia
        return address(0);
    }

    function _write(Demo memory demo) internal {
        string memory k = "demo";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeAddress(k, "poolManager", demo.manager);
        vm.serializeAddress(k, "stock", demo.stock);
        vm.serializeAddress(k, "usd", demo.usd);
        vm.serializeAddress(k, "oracle", demo.oracle);
        vm.serializeAddress(k, "hook", demo.hook);
        vm.serializeAddress(k, "shares", demo.shares);
        vm.serializeAddress(k, "lens", demo.lens);
        vm.serializeAddress(k, "curator", demo.curator);
        string memory json = vm.serializeAddress(k, "router", demo.router);
        vm.writeJson(json, string.concat("deployments/", vm.toString(block.chainid), ".json"));
    }

    function _log(Demo memory demo) internal pure {
        console.log("PoolManager:", demo.manager);
        console.log("Stock:      ", demo.stock);
        console.log("USD:        ", demo.usd);
        console.log("Oracle:     ", demo.oracle);
        console.log("Hook:       ", demo.hook);
        console.log("Shares:     ", demo.shares);
        console.log("Lens:       ", demo.lens);
        console.log("Curator:    ", demo.curator);
        console.log("Router:     ", demo.router);
    }
}
