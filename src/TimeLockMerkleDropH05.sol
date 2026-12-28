// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title Hour 05 — The Derangement Pact: Nobody Draws Their Own Name
/// @notice A non-token, time-limited registry of opaque Merkle claims for cee.wtf / #simsanta.
/// @dev Leaves are supplied verbatim: neither index nor msg.sender is bound to a leaf by this API.
///      A claim needs a proof with at least one sibling, so MERKLE_ROOT itself is never a claimable leaf.
///      Ownership is fixed to the launch owner, independently of the deploying factory.
contract TimeLockMerkleDropH05 is ReentrancyGuard {
    uint8 public constant DROP_HOUR = 5;
    uint256 public constant UNLOCK_AT = 1798668000;
    uint256 public constant EXPIRES_AT = 1798754400;
    bytes32 public constant MERKLE_ROOT = 0x4126935badce0a784f04cd2a52070af5867710b98f1c608be0638bd2559db1e4;
    address public constant owner = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    mapping(uint256 word => uint256 bits) private _claimedBitmap;
    mapping(uint256 index => ClaimRecord record) private _claimRecords;

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotOwner();
    error SweepBeforeExpiry();
    error InvalidRecipient();
    error SweepFailed();

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @dev No timestamp checks or outside calls; deployment is valid before, during and after the window.
    constructor() {}

    /// @notice Accept optional native ETH; claims neither require nor distribute ETH.
    receive() external payable {}

    function symbol() external pure returns (string memory) {
        return "TLMD05";
    }

    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        return _claimedBitmap[index >> 8] & (uint256(1) << (index & 255)) != 0;
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _claimRecords[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Verify an opaque leaf using OpenZeppelin's sorted-pair Merkle proof convention.
    /// @dev This view is independent of claim status and of the claim window. It is exactly
    ///      MerkleProof.verify, so it returns true for (MERKLE_ROOT, empty proof); claim() rejects that input.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice Record msg.sender's claim at an unused index during the fixed window.
    /// @dev Validation order is time, duplicate index, then proof. No fees, minting or external calls.
    ///      An empty proof is always InvalidProof: MerkleProof.verify would otherwise accept the public
    ///      MERKLE_ROOT as its own leaf, letting a caller with no tree data take any index. A derangement
    ///      has at least two participants, so every genuine leaf has at least one sibling in its proof.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        if (proof.length == 0 || !MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        _claimedBitmap[index >> 8] |= uint256(1) << (index & 255);
        // The successful-claim window bounds the timestamp well below uint64's maximum.
        uint64 claimedAt = uint64(block.timestamp);
        _claimRecords[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice The fixed owner may sweep the entire optional native ETH balance from expiry onward.
    /// @dev A rejecting recipient reverts the entire sweep, leaving funds available for another attempt.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != owner) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert SweepBeforeExpiry();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        (bool success,) = to.call{value: amount}("");
        if (!success) revert SweepFailed();
        emit SweptAfterExpiry(to, amount);
    }
}
