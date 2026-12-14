// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";

/// @notice Testnet-only deployment script for SICEscrowV04 (Base Sepolia 84532 or local Anvil 31337).
/// @dev Refuses Base mainnet (8453) because SICEscrowV04 is an unaudited draft prototype.
contract DeployV04BaseSepolia is Script {
    uint256 internal constant BASE_SEPOLIA = 84532;
    uint256 internal constant ANVIL = 31337;

    function run() external {
        require(
            block.chainid == BASE_SEPOLIA || block.chainid == ANVIL,
            "DeployV04BaseSepolia: testnet/local only (84532 or 31337)"
        );

        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        address treasury = vm.envOr("FEE_RECIPIENT", deployer);
        address arbiter = vm.envOr("ARBITER", deployer);
        address existingUsdc = vm.envOr("USDC_ADDRESS", address(0));

        vm.startBroadcast(deployerKey);

        address usdcAddr = existingUsdc;
        if (usdcAddr == address(0)) {
            MockUSDC mockUsdc = new MockUSDC();
            usdcAddr = address(mockUsdc);
        }

        SICEscrowV04 escrow = new SICEscrowV04(usdcAddr, treasury, arbiter, 50, 3 days, false);

        vm.stopBroadcast();

        console2.log("CHAIN_ID", block.chainid);
        console2.log("USDC", usdcAddr);
        console2.log("ESCROW_V04", address(escrow));
        console2.log("FEE_RECIPIENT", treasury);
        console2.log("ARBITER", arbiter);
    }
}
