// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";

/// @dev No leaf of the production tree was supplied, so successful claims need a root whose leaves
///      are known. The vault's own runtime is kept and only its 32-byte root constant is replaced.
abstract contract MerkleFixture is Test {
    // Unbalanced on purpose: root = H(H(leaf 0, leaf 1), leaf 2), so proofs have two lengths.
    uint256 internal constant LEAVES = 3;

    function _leaf(uint256 n) internal pure returns (bytes32) {
        return keccak256(abi.encode("TLMD05 fixture leaf", n));
    }

    function _proof(uint256 n) internal pure returns (bytes32[] memory proof) {
        if (n == 2) {
            proof = new bytes32[](1);
            proof[0] = _hashPair(_leaf(0), _leaf(1));
        } else {
            proof = new bytes32[](2);
            proof[0] = _leaf(1 - n);
            proof[1] = _leaf(2);
        }
    }

    function _treeRoot() internal pure returns (bytes32) {
        return _hashPair(_hashPair(_leaf(0), _leaf(1)), _leaf(2));
    }

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// @dev Etching over the deployed address keeps the storage its constructor wrote.
    function _deployWithRoot(bytes32 newRoot) internal returns (TimeLockMerkleDropH05 vault) {
        vault = new TimeLockMerkleDropH05();
        bytes32 oldRoot = vault.MERKLE_ROOT();
        bytes memory code = address(vault).code;
        for (uint256 i = 32; i <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(code, i))
            }
            // The compiler may inline the constant or keep it in a data section after the code.
            if (word == oldRoot) {
                assembly ("memory-safe") {
                    mstore(add(code, i), newRoot)
                }
            }
        }
        vm.etch(address(vault), code);
        assertEq(vault.MERKLE_ROOT(), newRoot, "root constant not replaced");
    }
}
