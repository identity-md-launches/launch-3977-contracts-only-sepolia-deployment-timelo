// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";

contract RejectingReceiver {
    receive() external payable {
        revert("recipient rejects ETH");
    }
}

/// @dev Etched at the fixed owner in one test, so a recursive sweep passes the owner check.
contract ReenteringOwner {
    TimeLockMerkleDropH05 private immutable _drop;
    bool public attempted;
    bool public reentrySucceeded;
    bytes4 public rejection;

    constructor(TimeLockMerkleDropH05 drop_) {
        _drop = drop_;
    }

    function sweep() external {
        _drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        attempted = true;
        bytes memory result;
        (reentrySucceeded, result) =
            address(_drop).call(abi.encodeCall(TimeLockMerkleDropH05.sweepAfterExpiry, (payable(address(this)))));
        if (result.length >= 4) rejection = bytes4(result);
    }
}

contract TimeLockMerkleDropH05Test is Test {
    TimeLockMerkleDropH05 private drop;

    uint256 private constant UNLOCK = 1798668000;
    uint256 private constant EXPIRY = 1798754400;
    bytes32 private constant ROOT = 0x4126935badce0a784f04cd2a52070af5867710b98f1c608be0638bd2559db1e4;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    address private alice;
    address private bob;
    address payable private recipient;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event SweptAfterExpiry(address indexed to, uint256 amount);

    function setUp() public {
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        recipient = payable(makeAddr("recipient"));
        vm.warp(UNLOCK - 100);
        drop = new TimeLockMerkleDropH05();
    }

    // No production leaf/proof dataset was supplied. OpenZeppelin correctly accepts the root
    // itself with an empty proof. These success cases exercise that exact public API behavior,
    // rather than replacing the immutable root, mocking verification, or inventing production data.
    function _claim(uint256 index, address caller) private {
        vm.prank(caller);
        drop.claim(index, ROOT, new bytes32[](0));
    }

    function _assertRecord(uint256 index, address caller, uint64 timestamp) private view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, caller);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, timestamp);
        assertTrue(drop.isClaimed(index));
    }

    function _assertUnclaimed(uint256 index) private view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
        assertFalse(drop.isClaimed(index));
    }

    function testMetadataAndFixedConfiguration() public view {
        assertEq(drop.symbol(), "TLMD05");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.DROP_HOUR(), 5);
        assertEq(drop.UNLOCK_AT(), UNLOCK);
        assertEq(drop.EXPIRES_AT(), EXPIRY);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86400);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.owner(), OWNER);
        assertNotEq(drop.owner(), address(this));
        _assertUnclaimed(0);
        _assertUnclaimed(type(uint256).max);
    }

    function testFuzzConstructorNeverDependsOnTimestampOrDeployer(uint256 timestamp, address deployer) public {
        vm.warp(timestamp);
        vm.prank(deployer);
        TimeLockMerkleDropH05 deployed = new TimeLockMerkleDropH05();
        assertGt(address(deployed).code.length, 0);
        assertEq(deployed.owner(), OWNER);
        assertEq(deployed.MERKLE_ROOT(), ROOT);
    }

    function testConstructorAtTimeBoundaries() public {
        uint256[6] memory times = [uint256(0), UNLOCK - 1, UNLOCK, EXPIRY - 1, EXPIRY, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            TimeLockMerkleDropH05 deployed = new TimeLockMerkleDropH05();
            assertEq(deployed.owner(), OWNER);
            assertGt(address(deployed).code.length, 0);
        }
    }

    function testWindowBoundaries() public {
        vm.warp(UNLOCK - 1);
        assertFalse(drop.isWindowOpen());
        vm.warp(UNLOCK);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRY - 1);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRY);
        assertFalse(drop.isWindowOpen());
    }

    function testFuzzWindowView(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(drop.isWindowOpen(), timestamp >= UNLOCK && timestamp < EXPIRY);
    }

    function testRevertsOneSecondBeforeUnlock() public {
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(5, ROOT, new bytes32[](0));
        _assertUnclaimed(5);
    }

    function testValidClaimAtUnlockEmitsExactEventAndRecord() public {
        vm.warp(UNLOCK);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(5, 5, alice, ROOT, uint64(UNLOCK));
        _claim(5, alice);
        _assertRecord(5, alice, uint64(UNLOCK));
    }

    function testValidClaimLastSecondBeforeExpiry() public {
        vm.warp(EXPIRY - 1);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(5, 255, bob, ROOT, uint64(EXPIRY - 1));
        _claim(255, bob);
        _assertRecord(255, bob, uint64(EXPIRY - 1));
    }

    function testRevertsAtExpiry() public {
        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(5, ROOT, new bytes32[](0));
        _assertUnclaimed(5);
    }

    function testFuzzClaimBeforeUnlock(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, 0, UNLOCK - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnclaimed(index);
    }

    function testFuzzClaimAtOrAfterExpiry(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, EXPIRY, type(uint256).max);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnclaimed(index);
    }

    function testFuzzValidClaimInWindow(uint256 timestamp, uint256 index, address claimant) public {
        vm.assume(claimant != address(0));
        timestamp = bound(timestamp, UNLOCK, EXPIRY - 1);
        vm.warp(timestamp);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(5, index, claimant, ROOT, uint64(timestamp));
        _claim(index, claimant);
        _assertRecord(index, claimant, uint64(timestamp));
        assertEq(drop.totalSupply(), 0);
    }

    function testDuplicateCannotOverwriteOriginalClaim() public {
        vm.warp(UNLOCK);
        _claim(10, alice);
        vm.warp(EXPIRY - 1);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(10, ROOT, new bytes32[](0));
        _assertRecord(10, alice, uint64(UNLOCK));
    }

    function testValidationOrderTimeThenDuplicateThenProof() public {
        vm.warp(UNLOCK);
        _claim(0, alice);

        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(0, bytes32(0), new bytes32[](0));

        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), new bytes32[](0));

        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(0, bytes32(0), new bytes32[](0));
        _assertRecord(0, alice, uint64(UNLOCK));
    }

    function testInvalidProofDoesNotConsumeIndexOrEmitClaim() public {
        vm.warp(UNLOCK);
        vm.recordLogs();
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(7, bytes32(0), new bytes32[](0));
        assertEq(vm.getRecordedLogs().length, 0);
        _assertUnclaimed(7);
        _claim(7, alice);
        _assertRecord(7, alice, uint64(UNLOCK));
    }

    function testFuzzInvalidEmptyProofLeavesStateUnchanged(bytes32 leaf, uint256 index) public {
        vm.assume(leaf != ROOT);
        vm.warp(UNLOCK);
        assertFalse(drop.verifyLeaf(leaf, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(index, leaf, new bytes32[](0));
        _assertUnclaimed(index);
    }

    function testNonemptyInvalidProofRejected() public {
        bytes32[] memory proof = new bytes32[](2);
        proof[0] = bytes32(uint256(1));
        proof[1] = bytes32(uint256(2));
        assertFalse(drop.verifyLeaf(ROOT, proof));
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(4, ROOT, proof);
        _assertUnclaimed(4);
    }

    function testVerificationIndependentOfWindowAndClaimedStatus() public {
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.warp(UNLOCK);
        _claim(0, alice);
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.warp(EXPIRY);
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        _assertRecord(0, alice, uint64(UNLOCK));
    }

    function testBitmapWordBoundariesAndMaximumIndex() public {
        vm.warp(UNLOCK);
        uint256[9] memory indices = [uint256(0), 1, 254, 255, 256, 257, 511, 512, type(uint256).max];
        for (uint256 i; i < indices.length; ++i) {
            _assertUnclaimed(indices[i]);
            _claim(indices[i], alice);
            for (uint256 j; j <= i; ++j) {
                _assertRecord(indices[j], alice, uint64(UNLOCK));
            }
        }
        _assertUnclaimed(2);
        _assertUnclaimed(253);
        _assertUnclaimed(258);
        _assertUnclaimed(510);
        _assertUnclaimed(513);
        _assertUnclaimed(type(uint256).max - 1);
    }

    function testFuzzDistinctIndicesRemainIndependent(uint256 first, uint256 second) public {
        vm.assume(first != second);
        vm.warp(UNLOCK);
        _claim(first, alice);
        _assertUnclaimed(second);
        vm.warp(UNLOCK + 1);
        _claim(second, bob);
        _assertRecord(first, alice, uint64(UNLOCK));
        _assertRecord(second, bob, uint64(UNLOCK + 1));
    }

    function testOpaqueLeafCanBeReusedAtDifferentIndicesByDifferentCallers() public {
        vm.warp(UNLOCK);
        _claim(0, alice);
        _claim(1, bob);
        _assertRecord(0, alice, uint64(UNLOCK));
        _assertRecord(1, bob, uint64(UNLOCK));
    }

    function testReceiveETHAndClaimsDoNotSpendIt() public {
        vm.deal(alice, 3 ether);
        vm.prank(alice);
        (bool success,) = address(drop).call{value: 3 ether}("");
        assertTrue(success);
        assertEq(address(drop).balance, 3 ether);
        vm.warp(UNLOCK);
        _claim(0, alice);
        assertEq(address(drop).balance, 3 ether);
        assertEq(alice.balance, 0);
        assertEq(drop.totalSupply(), 0);
    }

    function testClaimRejectsETH() public {
        vm.warp(UNLOCK);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool success,) =
            address(drop).call{value: 1 ether}(abi.encodeCall(TimeLockMerkleDropH05.claim, (0, ROOT, new bytes32[](0))));
        assertFalse(success);
        _assertUnclaimed(0);
        assertEq(address(drop).balance, 0);
    }

    function testFuzzSweepForbiddenBeforeExpiry(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, 0, EXPIRY - 1);
        vm.deal(address(drop), amount);
        vm.warp(timestamp);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.SweepBeforeExpiry.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, amount);
    }

    function testSweepForbiddenLastSecond() public {
        vm.warp(EXPIRY - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.SweepBeforeExpiry.selector);
        drop.sweepAfterExpiry(recipient);
    }

    function testFuzzOnlyOwnerCanSweep(address caller, uint96 amount) public {
        vm.assume(caller != OWNER);
        vm.warp(EXPIRY);
        vm.deal(address(drop), amount);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, amount);
    }

    function testSweepAtExactExpirySendsEntireBalanceAndEmitsEvent() public {
        vm.warp(EXPIRY);
        vm.deal(address(drop), 5 ether);
        vm.expectEmit(true, false, false, true, address(drop));
        emit SweptAfterExpiry(recipient, 5 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 5 ether);
    }

    function testFuzzSweepAfterExpiryConservesETH(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, EXPIRY, type(uint256).max);
        vm.warp(timestamp);
        vm.deal(address(drop), amount);
        uint256 beforeBalance = recipient.balance;
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance - beforeBalance, amount);
    }

    function testSweepEmptyBalanceAndLaterDeposits() public {
        vm.warp(EXPIRY);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 0);
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        (bool success,) = address(drop).call{value: 2 ether}("");
        assertTrue(success);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 2 ether);
        assertEq(address(drop).balance, 0);
    }

    function testSweepRejectsZeroAndSelfRecipients() public {
        vm.warp(EXPIRY);
        vm.deal(address(drop), 1 ether);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        assertEq(address(drop).balance, 1 ether);
    }

    function testRejectingRecipientPreservesFundsAndAllowsRetry() public {
        RejectingReceiver rejecting = new RejectingReceiver();
        vm.warp(EXPIRY);
        vm.deal(address(drop), 1 ether);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(rejecting)));
        assertEq(address(drop).balance, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 1 ether);
    }

    function testAuthorizedReentrantSweepIsBlockedByGuard() public {
        ReenteringOwner implementation = new ReenteringOwner(drop);
        vm.etch(OWNER, address(implementation).code);
        ReenteringOwner reentrantOwner = ReenteringOwner(payable(OWNER));
        vm.warp(EXPIRY);
        vm.deal(address(drop), 1 ether);
        uint256 beforeBalance = OWNER.balance;
        reentrantOwner.sweep();
        assertTrue(reentrantOwner.attempted());
        assertFalse(reentrantOwner.reentrySucceeded());
        assertEq(reentrantOwner.rejection(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance - beforeBalance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testSweepDoesNotModifyHistoricalClaims() public {
        vm.warp(UNLOCK);
        _claim(0, alice);
        vm.warp(EXPIRY);
        vm.deal(address(drop), 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        _assertRecord(0, alice, uint64(UNLOCK));
        assertEq(drop.totalSupply(), 0);
    }
}
