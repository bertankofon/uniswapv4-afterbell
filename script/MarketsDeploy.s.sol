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

/// @notice Deploys the public testnet demo: four tokenized-stock markets (TSLA, NVDA, AAPL, AMZN) against one test
/// USDC, each with its own oracle, Afterbell hook, timelocked curator and seeded vault, plus one shared swap router.
/// The tokens are test tokens anyone can mint; the oracles are fed real prices and the real New York session by
/// `script/relay.py`. Writes `deployments/<chainId>.json` in the multi-market format the app reads.
///
///   FOUNDRY_PROFILE=deploy forge script script/MarketsDeploy.s.sol --rpc-url https://sepolia.unichain.org \
///     --account <keystore> --sender <address> --broadcast --gas-estimate-multiplier 200 --slow
///
/// Opening prices (in cents) can be set with PRICE_TSLA, PRICE_NVDA, PRICE_AAPL and PRICE_AMZN.
contract MarketsDeploy is DeployAfterbell {
    struct Market {
        string symbol;
        string name;
        address stock;
        address oracle;
        address hook;
        address shares;
        address lens;
        address curator;
        uint256 startPrice;
    }

    /// Each vault opens with this much of each side, valued at the opening price.
    uint256 constant SEED_USD = 200_000;

    function run() external override returns (Deployment memory d) {
        address venue = msg.sender;
        vm.startBroadcast();

        address manager = poolManagerFor(block.chainid);
        if (manager == address(0)) manager = address(new PoolManager(venue));
        MockERC20 usd = new MockERC20("Test USDC", "USDC", 6);
        PoolSwapTest router = new PoolSwapTest(IPoolManager(manager));
        usd.mint(venue, 100_000_000e6);
        usd.approve(address(router), type(uint256).max);

        string[4] memory symbols = ["TSLA", "NVDA", "AAPL", "AMZN"];
        string[4] memory names = ["Tesla (test)", "NVIDIA (test)", "Apple (test)", "Amazon (test)"];
        uint256[4] memory cents = [
            vm.envOr("PRICE_TSLA", uint256(42_476)),
            vm.envOr("PRICE_NVDA", uint256(15_057)),
            vm.envOr("PRICE_AAPL", uint256(34_685)),
            vm.envOr("PRICE_AMZN", uint256(25_878))
        ];
        Market[4] memory markets;
        for (uint256 i; i < 4; i++) {
            markets[i] = _market(symbols[i], names[i], cents[i] * 1e16, IPoolManager(manager), usd, router, venue);
            d = _last;
        }

        vm.stopBroadcast();
        _write(manager, address(usd), address(router), markets);
        for (uint256 i; i < 4; i++) {
            console.log(markets[i].symbol, markets[i].hook);
        }
    }

    Deployment internal _last;

    function _market(
        string memory symbol,
        string memory name,
        uint256 price,
        IPoolManager manager,
        MockERC20 usd,
        PoolSwapTest router,
        address venue
    ) internal returns (Market memory m) {
        m.symbol = symbol;
        m.name = name;
        m.startPrice = price;
        MockERC20 stock = new MockERC20(name, symbol, 18);
        m.stock = address(stock);
        MockMarketOracle oracle = new MockMarketOracle();
        // Reports stay usable for a day, matching the hook's staleness window: a stalled relayer should not halt the
        // pool after an hour (Data Streams reports carry their own expiry; this mock's default is one hour).
        oracle.setValidFor(1 days);
        oracle.push(MarketStatus.REGULAR, price, 10);
        m.oracle = address(oracle);
        _last = deploy(
            Params({
                manager: manager,
                stock: m.stock,
                quote: address(usd),
                oracle: m.oracle,
                tickSpacing: 60,
                startPrice: price,
                venue: venue,
                create2Deployer: CREATE2_FACTORY
            })
        );
        AfterbellHook hook = _last.hook;
        m.hook = address(hook);
        m.shares = address(hook.shares());
        m.lens = address(_last.lens);
        m.curator = _setUp(hook, venue);
        _seed(hook, stock, usd, router, venue, price);
    }

    /// Testnet timing, a 10% performance fee (venue cap 20%), and the strategy handed to a timelocked curator.
    function _setUp(AfterbellHook hook, address venue) internal returns (address) {
        // The relayer pushes a report every few minutes; a day of slack covers a stalled scheduler. Visitors come and
        // go, so allow a long silence before a quiet pool counts as reopening.
        hook.setTiming(30 minutes, 1 days, 100, 8 days);
        hook.setPerformanceFeeCap(200_000);
        hook.setPerformanceFee(100_000);
        AfterbellCurator curator = new AfterbellCurator(hook, venue, venue, 1 hours);
        hook.setCurator(address(curator));
        return address(curator);
    }

    /// Seeds the vault with SEED_USD of stock and SEED_USD of USDC at the opening price.
    function _seed(AfterbellHook hook, MockERC20 stock, MockERC20 usd, PoolSwapTest router, address venue, uint256 price)
        internal
    {
        uint256 stockAmount = SEED_USD * 1e36 / price;
        stock.mint(venue, stockAmount * 10);
        stock.approve(address(hook), type(uint256).max);
        stock.approve(address(router), type(uint256).max);
        usd.approve(address(hook), type(uint256).max);
        bool stockIs0 = address(stock) < address(usd);
        hook.depositInitial(stockIs0 ? stockAmount : SEED_USD * 1e6, stockIs0 ? SEED_USD * 1e6 : stockAmount, venue);
    }

    function poolManagerFor(uint256 chainId) public pure returns (address) {
        if (chainId == 1301) return 0x00B036B58a818B1BC34d502D3fE730Db729e62AC; // Unichain Sepolia
        if (chainId == 84532) return 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408; // Base Sepolia
        if (chainId == 11155111) return 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543; // Sepolia
        if (chainId == 421614) return 0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317; // Arbitrum Sepolia
        return address(0);
    }

    function _q(string memory k, address v) internal pure returns (string memory) {
        return string.concat('"', k, '": "', vm.toString(v), '"');
    }

    function _write(address manager, address usd, address router, Market[4] memory markets) internal {
        string memory list;
        for (uint256 i; i < 4; i++) {
            Market memory m = markets[i];
            list = string.concat(
                list,
                i == 0 ? "" : ",\n",
                '    { "symbol": "', m.symbol, '", "name": "', m.name, '", ',
                _q("stock", m.stock), ", ", _q("oracle", m.oracle), ", ", _q("hook", m.hook), ", "
            );
            list = string.concat(list, _q("shares", m.shares), ", ", _q("lens", m.lens), ", ", _q("curator", m.curator), " }");
        }
        string memory json = string.concat(
            "{\n",
            '  "chainId": ', vm.toString(block.chainid), ",\n  ",
            _q("poolManager", manager), ",\n  ", _q("usd", usd), ",\n  ", _q("router", router), ",\n",
            '  "markets": [\n', list, "\n  ]\n}\n"
        );
        vm.writeFile(string.concat("deployments/", vm.toString(block.chainid), ".json"), json);
    }
}
