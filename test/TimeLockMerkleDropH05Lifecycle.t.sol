// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {MerkleFixture} from "./MerkleFixture.sol";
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

contract TimeLockMerkleDropH05LifecycleTest is MerkleFixture, WalletGas {
    uint256 private constant UNLOCK = 1798668000;
    uint256 private constant EXPIRY = UNLOCK + 1 days;

    TimeLockMerkleDropH05 private drop;
    address private owner;
    address payable private user;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event SweptAfterExpiry(address indexed to, uint256 amount);

    function setUp() public {
        vm.warp(UNLOCK - 1);
        drop = _deployWithRoot(_treeRoot());
        owner = drop.owner();
        user = payable(makeAddr("claimant"));
    }

    function _deposit(uint256 amount) private {
        vm.deal(user, amount);
        vm.prank(user);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }

    function testClaimAndSweepHandoffAcrossTheWholeWindow() public {
        _deposit(1 wei);
        bytes32 leaf = _leaf(0);
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(255, leaf, proof);

        vm.warp(UNLOCK);
        assertSameAtWalletGas(user, address(drop), abi.encodeCall(drop.claim, (255, leaf, proof)));
        vm.prank(user);
        drop.claim(255, leaf, proof);

        vm.warp(EXPIRY - 1);
        vm.startPrank(owner);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(255, leaf, proof);
        drop.claim(256, _leaf(2), _proof(2));
        vm.expectRevert(TimeLockMerkleDropH05.SweepBeforeExpiry.selector);
        drop.sweepAfterExpiry(user);
        vm.stopPrank();
        assertEq(address(drop).balance, 1 wei);

        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(257, leaf, proof);
        // An intermediate caller cannot sweep on the strength of the owner's tx.origin.
        vm.prank(user, owner);
        vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
        drop.sweepAfterExpiry(user);
        assertSameAtWalletGas(owner, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (user)));
        vm.prank(owner);
        drop.sweepAfterExpiry(user);
        assertEq(user.balance, 1 wei);
        assertEq(address(drop).balance, 0);
        _assertClaim(255, user, leaf, UNLOCK);
        _assertClaim(256, owner, _leaf(2), EXPIRY - 1);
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
        drop.claim(0, _leaf(2), _proof(2));
        _assertClaim(0, user, _leaf(2), UNLOCK);
    }

    /// @dev Any leaf and any list of siblings define a tree, so each run has a genuine proof of a
    ///      fuzzed length. One flipped bit in the leaf or a sibling must be refused without using up
    ///      the index, and the genuine claim must then record and emit the caller's own leaf.
    function testFuzzAlteredProofIsRefusedAndGenuineClaimSucceeds(
        uint256 index,
        bytes32 leaf,
        bytes32[] memory proof,
        uint256 position,
        uint8 bit
    ) public {
        bytes32 root = leaf;
        for (uint256 i; i < proof.length; ++i) {
            root = _hashPair(root, proof[i]);
        }
        drop = _deployWithRoot(root);
        vm.warp(UNLOCK);
        assertTrue(drop.verifyLeaf(leaf, proof));

        if (proof.length == 0) {
            // Here the leaf is the root itself, which anyone can read from the contract.
            _expectInvalidProof(index, leaf, proof);
            return;
        }

        bytes32 flip = bytes32(uint256(1) << bit);
        assertFalse(drop.verifyLeaf(leaf ^ flip, proof));
        _expectInvalidProof(index, leaf ^ flip, proof);
        position = bound(position, 0, proof.length - 1);
        proof[position] ^= flip;
        assertFalse(drop.verifyLeaf(leaf, proof));
        _expectInvalidProof(index, leaf, proof);
        proof[position] ^= flip;

        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(5, index, user, leaf, uint64(UNLOCK));
        vm.prank(user);
        drop.claim(index, leaf, proof);
        _assertClaim(index, user, leaf, UNLOCK);
        vm.warp(EXPIRY);
        assertTrue(drop.verifyLeaf(leaf, proof));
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
        drop.claim(index, _leaf(0), _proof(0));
        uint256 bits = uint256(1) << (index % 256);
        assertEq(uint256(vm.load(address(drop), slot)), bits);
        vm.prank(owner);
        drop.claim(sameWord, _leaf(1), _proof(1));
        bits |= uint256(1) << (sameWord % 256);
        assertEq(uint256(vm.load(address(drop), slot)), bits);
        assertFalse(drop.isClaimed(neighbor));
        vm.prank(user);
        drop.claim(neighbor, _leaf(2), _proof(2));
        assertEq(uint256(vm.load(address(drop), slot)), bits);
        _assertClaim(index, user, _leaf(0), UNLOCK);
        _assertClaim(sameWord, owner, _leaf(1), UNLOCK);
        _assertClaim(neighbor, user, _leaf(2), UNLOCK);
    }

    function testFuzzLateDeploymentCannotReopenOnUint64Wrap(uint256 seed) public {
        // The low 64 bits alone look like an in-window timestamp.
        vm.warp((uint256(1) << 64) + bound(seed, UNLOCK, EXPIRY - 1));
        TimeLockMerkleDropH05 late = _deployWithRoot(_treeRoot());
        assertFalse(late.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        late.claim(0, _leaf(0), _proof(0));
        assertFalse(late.isClaimed(0));
        vm.deal(address(late), 1 wei);
        vm.prank(owner);
        late.sweepAfterExpiry(user);
        assertEq(user.balance, 1 wei);
    }

    function _expectInvalidProof(uint256 index, bytes32 leaf, bytes32[] memory proof) private {
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
        (address claimant,,) = drop.claimRecord(index);
        assertEq(claimant, address(0));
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
