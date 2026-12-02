// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";

import {AfterbellFixture} from "./utils/AfterbellFixture.sol";
import {MarketStatus} from "../src/interfaces/IAfterbellOracle.sol";

/// @notice Gas of the main paths, for the README. Run with -vv to print. Numbers include the test router's overhead.
contract GasTest is AfterbellFixture {
    function setUp() public override {
        super.setUp();
        _seed();
        vm.roll(vm.getBlockNumber() + 1);
        _sellStock(_buyStock(1_000e6)); // warm up
        vm.roll(vm.getBlockNumber() + 1);
    }

    function test_gas() public {
        uint256 g = gasleft();
        _buyStock(10_000e6);
        console.log("swap, no rebalance:     ", g - gasleft());

        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.REGULAR, 205e18);
        g = gasleft();
        _buyStock(10_000e6);
        console.log("swap with rebalance:    ", g - gasleft());

        vm.roll(vm.getBlockNumber() + 1);
        _push(MarketStatus.REGULAR, 210e18);
        g = gasleft();
        hook.poke();
        console.log("poke with rebalance:    ", g - gasleft());

        uint256 shares = lpToken.totalSupply() / 10;
        vm.prank(bob);
        g = gasleft();
        hook.deposit(shares, type(uint256).max, type(uint256).max, bob);
        console.log("deposit:                ", g - gasleft());

        vm.prank(bob);
        g = gasleft();
        hook.withdraw(shares, 0, 0, bob);
        console.log("withdraw:               ", g - gasleft());
    }
}
