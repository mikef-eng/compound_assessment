// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {LendingMarket} from "../src/LendingMarket.sol";
import {TransparentUpgradeableProxy} from "../src/TransparentUpgradeableProxy.sol";

/**
 * @notice Points an already-deployed market proxy at a freshly deployed `LendingMarket`
 *         implementation. Storage is untouched — only the EIP-1967 implementation slot changes —
 *         so this is safe iff the new implementation's layout is an append-only extension of the
 *         layout the proxy was initialized under (see README / `LendingMarketUpgrade` test).
 *
 * Usage (example):
 *   PROXY=0x... ADMIN_KEY=0x... forge script script/Upgrade.s.sol:Upgrade --broadcast
 *
 * Or pass the proxy as a constructor-style env and let the broadcaster be `--private-key`.
 */
contract Upgrade is Script {
    function run() external {
        address proxy = vm.envAddress("PROXY");

        vm.startBroadcast();

        LendingMarket newImpl = new LendingMarket();
        TransparentUpgradeableProxy(payable(proxy)).upgradeTo(address(newImpl));

        vm.stopBroadcast();

        console2.log("proxy", proxy);
        console2.log("new implementation", address(newImpl));
        console2.log("proxy.implementation()", TransparentUpgradeableProxy(payable(proxy)).implementation());
    }
}
