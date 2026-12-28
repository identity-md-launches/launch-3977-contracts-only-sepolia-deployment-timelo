// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";

/// @dev Local factory rehearsal: no arguments, no initialization call and no deployment value.
contract LocalDeploymentFactory {
    function deploy(bytes32 salt) external returns (TimeLockMerkleDropH05) {
        return new TimeLockMerkleDropH05{salt: salt}();
    }
}

contract DeploymentTest is Test {
    function testFactoryDeploymentWithNoArgumentsHasLaunchOwner() public {
        LocalDeploymentFactory factory = new LocalDeploymentFactory();
        TimeLockMerkleDropH05 drop = factory.deploy(keccak256("H05 deployment rehearsal"));
        assertEq(drop.owner(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
        assertNotEq(drop.owner(), address(factory));
        assertNotEq(drop.owner(), address(this));
        assertEq(address(drop).balance, 0);
        assertLe(type(TimeLockMerkleDropH05).creationCode.length, 49_152);
    }

    /// @dev Same conservative reachable-opcode walk used by the supplied deployment floor.
    function testApplicationRuntimeHasNoEscapeOpcodesAndFitsEIP170() public {
        TimeLockMerkleDropH05 drop = new TimeLockMerkleDropH05();
        bytes memory code = address(drop).code;
        assertGt(code.length, 0);
        assertLe(code.length, 24_576);
        bool reachable = true;
        for (uint256 i; i < code.length; ++i) {
            uint8 op = uint8(code[i]);
            if (op == 0x5b) reachable = true;
            if (op >= 0x60 && op <= 0x7f) {
                i += op - 0x5f;
                continue;
            }
            if (reachable) assertTrue(op != 0xf4 && op != 0xf2 && op != 0xff, "forbidden opcode");
            if (op == 0x00 || op == 0x56 || op == 0xf3 || op == 0xfd || op == 0xfe || op == 0xff) {
                reachable = false;
            }
        }
    }
}
