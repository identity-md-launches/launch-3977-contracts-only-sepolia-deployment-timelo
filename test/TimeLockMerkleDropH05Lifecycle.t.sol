// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {WalletGas} from "./WalletGas.sol";

/// @dev Make the transfer observable in the wallet-gas comparison. Return one wei
/// during the callback to distinguish the amount sent from the vault's net outflow.
contract SweepReceiver {
    uint256 public received;

    event Received(address indexed sender, uint256 amount);

    receive() external payable {
        received += msg.value;
        (bool ok,) = msg.sender.call{value: 1 wei}("");
        require(ok, "return deposit failed");
        emit Received(msg.sender, msg.value);
    }
}

contract TimeLockMerkleDropH05LifecycleTest is WalletGas {
    uint256 private constant UNLOCK = 1798668000;
    uint256 private constant EXPIRY = UNLOCK + 1 days;

    TimeLockMerkleDropH05 private drop;
    address private owner;
    address payable private user;
    bytes32 private root;

    event SweptAfterExpiry(address indexed to, uint256 amount);

    function setUp() public {
        vm.warp(UNLOCK - 1);
        drop = new TimeLockMerkleDropH05();
        owner = drop.owner();
        user = payable(makeAddr("claimant"));
        root = drop.MERKLE_ROOT();
    }

    function _deposit(uint256 amount) private {
        vm.deal(user, amount);
        vm.prank(user);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }

    function testClaimAndSweepHandoffAcrossTheWholeWindow() public {
        _deposit(1 wei);
        // The fixed tree has no supplied participant paths. OpenZeppelin verifies
        // the root itself with zero siblings, without changing the deployed code.
        bytes32[] memory proof = new bytes32[](0);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(255, root, proof);

        vm.warp(UNLOCK);
        assertSameAtWalletGas(user, address(drop), abi.encodeCall(drop.claim, (255, root, proof)));
        vm.prank(user);
        drop.claim(255, root, proof);

        vm.warp(EXPIRY - 1);
        vm.startPrank(owner);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(255, root, proof);
        drop.claim(256, root, proof);
        vm.expectRevert(TimeLockMerkleDropH05.SweepBeforeExpiry.selector);
        drop.sweepAfterExpiry(user);
        vm.stopPrank();
        assertEq(address(drop).balance, 1 wei);

        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(257, root, proof);
        // An intermediate caller cannot sweep on the strength of the owner's tx.origin.
        vm.prank(user, owner);
        vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
        drop.sweepAfterExpiry(user);
        assertSameAtWalletGas(owner, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (user)));
        vm.prank(owner);
        drop.sweepAfterExpiry(user);
        assertEq(user.balance, 1 wei);
        assertEq(address(drop).balance, 0);
        _assertClaim(255, user, root, UNLOCK);
        _assertClaim(256, owner, root, EXPIRY - 1);
        assertFalse(drop.isClaimed(257));
    }

    function testWalletGasSweepToContractAndResweepReturnedWei() public {
        SweepReceiver receiver = new SweepReceiver();
        address payable to = payable(address(receiver));
        _deposit(2 ether);
        vm.warp(EXPIRY);
        assertSameAtWalletGas(owner, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (to)));

        vm.expectEmit(true, false, false, true, to);
        emit SweepReceiver.Received(address(drop), 2 ether);
        vm.expectEmit(true, false, false, true, address(drop));
        emit SweptAfterExpiry(to, 2 ether);
        vm.prank(owner);
        drop.sweepAfterExpiry(to);
        assertEq(receiver.received(), 2 ether);
        assertEq(to.balance, 2 ether - 1 wei);
        assertEq(address(drop).balance, 1 wei);

        vm.prank(owner);
        drop.sweepAfterExpiry(user);
        assertEq(address(drop).balance, 0);
        assertEq(user.balance, 1 wei);
    }

    function testOwnerCannotPauseMintOrTransferOwnership() public {
        vm.warp(UNLOCK);
        vm.startPrank(owner);
        (bool paused,) = address(drop).call(abi.encodeWithSignature("pause()"));
        (bool minted,) = address(drop).call(abi.encodeWithSignature("mint(address,uint256)", user, 1));
        (bool transferred,) = address(drop).call(abi.encodeWithSignature("transferOwnership(address)", user));
        vm.stopPrank();
        assertFalse(paused);
        assertFalse(minted);
        assertFalse(transferred);
        assertEq(drop.owner(), owner);
        assertEq(drop.totalSupply(), 0);
        vm.prank(user);
        drop.claim(0, root, new bytes32[](0));
        _assertClaim(0, user, root, UNLOCK);
    }

    function testFuzzClaimMatchesOpenZeppelinAndInvalidProofCanBeRetried(
        uint256 index,
        bytes32 leaf,
        bytes32[] calldata proof,
        bool useRoot
    ) public {
        if (useRoot) leaf = root;
        bool valid = MerkleProof.verifyCalldata(proof, root, leaf);
        assertEq(drop.verifyLeaf(leaf, proof), valid);
        vm.warp(UNLOCK);
        if (!valid) {
            vm.prank(owner);
            vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
            drop.claim(index, leaf, proof);
            assertFalse(drop.isClaimed(index));
            vm.prank(user);
            drop.claim(index, root, new bytes32[](0));
            _assertClaim(index, user, root, UNLOCK);
        } else {
            vm.prank(user);
            drop.claim(index, leaf, proof);
            _assertClaim(index, user, leaf, UNLOCK);
        }
        vm.warp(EXPIRY);
        assertEq(drop.verifyLeaf(leaf, proof), valid);
    }

    function testFuzzClaimsPackIntoOneWordWithoutAliasingItsNeighbor(uint256 index, uint8 mask) public {
        uint256 sameWord = index ^ bound(mask, 1, 255);
        uint256 neighbor = index ^ 256;
        vm.warp(UNLOCK);

        // Discover the word through the getter, independent of inherited storage slots.
        vm.record();
        assertFalse(drop.isClaimed(index));
        (bytes32[] memory reads,) = vm.accesses(address(drop));
        assertEq(reads.length, 1);
        bytes32 slot = reads[0];

        vm.prank(user);
        drop.claim(index, root, new bytes32[](0));
        uint256 bits = uint256(1) << (index % 256);
        assertEq(uint256(vm.load(address(drop), slot)), bits);
        vm.prank(owner);
        drop.claim(sameWord, root, new bytes32[](0));
        bits |= uint256(1) << (sameWord % 256);
        assertEq(uint256(vm.load(address(drop), slot)), bits);
        assertFalse(drop.isClaimed(neighbor));
        vm.prank(user);
        drop.claim(neighbor, root, new bytes32[](0));
        assertEq(uint256(vm.load(address(drop), slot)), bits);
        _assertClaim(index, user, root, UNLOCK);
        _assertClaim(sameWord, owner, root, UNLOCK);
        _assertClaim(neighbor, user, root, UNLOCK);
    }

    function testFuzzLateDeploymentCannotReopenOnUint64Wrap(uint256 seed) public {
        // The low 64 bits alone look like an in-window timestamp.
        vm.warp((uint256(1) << 64) + bound(seed, UNLOCK, EXPIRY - 1));
        TimeLockMerkleDropH05 late = new TimeLockMerkleDropH05();
        assertFalse(late.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        late.claim(0, root, new bytes32[](0));
        assertFalse(late.isClaimed(0));
        vm.deal(address(late), 1 wei);
        vm.prank(owner);
        late.sweepAfterExpiry(user);
        assertEq(user.balance, 1 wei);
    }

    function _assertClaim(uint256 index, address expectedUser, bytes32 expectedLeaf, uint256 expectedTime)
        private
        view
    {
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, expectedUser);
        assertEq(leaf, expectedLeaf);
        assertEq(claimedAt, expectedTime);
    }
}
