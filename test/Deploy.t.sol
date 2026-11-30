// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolIdLibrary, PoolId} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";

import {DeployAfterbell} from "../script/DeployAfterbell.s.sol";
import {AfterbellHook} from "../src/AfterbellHook.sol";
import {Session} from "../src/libraries/SessionLib.sol";
import {OraclePriceLib} from "../src/libraries/OraclePriceLib.sol";

/// @notice Runs the deployment script's logic against a local PoolManager.
contract DeployTest is Test, Deployers {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    function test_deployScript() public {
        deployFreshManager();
        MockERC20 stock = new MockERC20("Tokenized Stock", "xSTK", 18);
        MockERC20 usd = new MockERC20("USD Coin", "USDC", 6);

        DeployAfterbell script = new DeployAfterbell();
        DeployAfterbell.Deployment memory d = script.deploy(
            DeployAfterbell.Params({
                manager: manager,
                stock: address(stock),
                quote: address(usd),
                oracle: address(0),
                tickSpacing: 60,
                startPrice: 200e18,
                venue: address(script),
                create2Deployer: address(script)
            })
        );

        AfterbellHook hook = d.hook;
        assertEq(
            uint160(address(hook)) & Hooks.ALL_HOOK_MASK,
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                    | Hooks.BEFORE_SWAP_FLAG
            ),
            "mined address carries exactly the hook's flags"
        );
        assertTrue(hook.isBound());
        assertEq(hook.effectiveParams(Session.REGULAR).fee, 3000);
        assertTrue(hook.isAllowedLP(address(script)));

        (uint160 sqrtP,,,) = manager.getSlot0(d.key.toId());
        uint160 expected = OraclePriceLib.toSqrtPriceX96(
            200e18,
            address(stock) < address(usd),
            address(stock) < address(usd) ? 18 : 6,
            address(stock) < address(usd) ? 6 : 18
        );
        assertEq(sqrtP, expected, "pool starts at the oracle price");
    }
}
