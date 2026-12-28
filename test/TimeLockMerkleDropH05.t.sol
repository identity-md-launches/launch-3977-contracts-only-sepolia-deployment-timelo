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
    /// @dev The contract exactly as built: production runtime, production root.
    TimeLockMerkleDropH05 private drop;
    /// @dev The same runtime with only the 32-byte MERKLE_ROOT constant replaced by TEST_ROOT (see
    ///      _deployWithRoot). No leaf or proof for the production root was supplied, and since an empty
    ///      proof is never a claim, a successful claim can only be exercised against a tree whose
    ///      leaves are known. Nothing is mocked: time checks, bitmap, records and OpenZeppelin
    ///      verification are the deployed code.
    TimeLockMerkleDropH05 private fixture;

    uint256 private constant UNLOCK = 1798668000;
    uint256 private constant EXPIRY = 1798754400;
    bytes32 private constant ROOT = 0x4126935badce0a784f04cd2a52070af5867710b98f1c608be0638bd2559db1e4;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    // Four opaque test leaves in a balanced sorted-pair tree: root = H(H(L0, L1), H(L2, L3)).
    bytes32 private constant LEAF0 = keccak256("TLMD05 test leaf 0");
    bytes32 private constant LEAF1 = keccak256("TLMD05 test leaf 1");
    bytes32 private constant LEAF2 = keccak256("TLMD05 test leaf 2");
    bytes32 private constant LEAF3 = keccak256("TLMD05 test leaf 3");
    bytes32 private node01;
    bytes32 private node23;
    bytes32 private testRoot;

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
        node01 = _hashPair(LEAF0, LEAF1);
        node23 = _hashPair(LEAF2, LEAF3);
        testRoot = _hashPair(node01, node23);
        vm.warp(UNLOCK - 100);
        drop = new TimeLockMerkleDropH05();
        fixture = _deployWithRoot(testRoot);
    }

    /// @dev OpenZeppelin's commutative pair hash: keccak256 of the two words in ascending order.
    function _hashPair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// @dev Deploys the real contract, then rewrites every PUSH32 of the production root in its
    ///      runtime to `newRoot`. Etching over the deployed address keeps constructor-written storage.
    function _deployWithRoot(bytes32 newRoot) private returns (TimeLockMerkleDropH05 patched) {
        patched = new TimeLockMerkleDropH05();
        bytes memory code = address(patched).code;
        uint256 replaced;
        for (uint256 i = 1; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == ROOT) {
                assertEq(uint8(code[i - 1]), 0x7f, "root is not a PUSH32 operand");
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), newRoot)
                }
                ++replaced;
                i += 31;
            }
        }
        assertGt(replaced, 0, "root constant not found in runtime");
        vm.etch(address(patched), code);
        assertEq(patched.MERKLE_ROOT(), newRoot);
    }

    function _leaf(uint256 n) private pure returns (bytes32) {
        if (n == 0) return LEAF0;
        if (n == 1) return LEAF1;
        if (n == 2) return LEAF2;
        return LEAF3;
    }

    /// @dev Leaf-to-root proof of test leaf `n`: its sibling leaf, then the other pair's node.
    function _proof(uint256 n) private view returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        proof[0] = _leaf(n ^ 1);
        proof[1] = n < 2 ? node23 : node01;
    }

    function _claimLeaf(uint256 index, address caller, uint256 n) private {
        vm.prank(caller);
        fixture.claim(index, _leaf(n), _proof(n));
    }

    function _claim(uint256 index, address caller) private {
        _claimLeaf(index, caller, 0);
    }

    function _assertRecordOf(
        TimeLockMerkleDropH05 target,
        uint256 index,
        address caller,
        bytes32 expectedLeaf,
        uint64 timestamp
    ) private view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, caller);
        assertEq(leaf, expectedLeaf);
        assertEq(claimedAt, timestamp);
        assertTrue(target.isClaimed(index));
    }

    function _assertRecord(uint256 index, address caller, uint64 timestamp) private view {
        _assertRecordOf(fixture, index, caller, LEAF0, timestamp);
    }

    function _assertUnclaimedOn(TimeLockMerkleDropH05 target, uint256 index) private view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
        assertFalse(target.isClaimed(index));
    }

    function _assertUnclaimed(uint256 index) private view {
        _assertUnclaimedOn(drop, index);
        _assertUnclaimedOn(fixture, index);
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

    /// @dev The fixture is the production runtime: same length, and every differing byte lies in a
    ///      32-byte window that held the production root and now holds the test root.
    function testFixtureDiffersFromProductionOnlyInRootConstant() public view {
        bytes memory production = address(drop).code;
        bytes memory patched = address(fixture).code;
        assertEq(production.length, patched.length);
        uint256 windows;
        for (uint256 i; i < production.length; ++i) {
            if (production[i] == patched[i]) continue;
            bytes32 was;
            bytes32 isNow;
            assembly ("memory-safe") {
                was := mload(add(add(production, 32), i))
                isNow := mload(add(add(patched, 32), i))
            }
            // The first differing byte of a window is at or after the window's start; realign to it.
            uint256 start = i;
            while (was != ROOT && start > 0 && i - start < 31) {
                --start;
                assembly ("memory-safe") {
                    was := mload(add(add(production, 32), start))
                    isNow := mload(add(add(patched, 32), start))
                }
            }
            assertEq(was, ROOT, "difference outside a root constant");
            assertEq(isNow, testRoot, "root constant not replaced by the test root");
            ++windows;
            i = start + 31;
        }
        assertGt(windows, 0);
        assertEq(fixture.MERKLE_ROOT(), testRoot);
        assertEq(fixture.owner(), OWNER);
        assertEq(fixture.UNLOCK_AT(), UNLOCK);
        assertEq(fixture.EXPIRES_AT(), EXPIRY);
        assertEq(fixture.DROP_HOUR(), 5);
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
        fixture.claim(5, LEAF0, _proof(0));
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(5, ROOT, new bytes32[](0));
        _assertUnclaimed(5);
    }

    function testValidClaimAtUnlockEmitsExactEventAndRecord() public {
        vm.warp(UNLOCK);
        vm.expectEmit(true, true, true, true, address(fixture));
        emit DropClaimed(5, 5, alice, LEAF0, uint64(UNLOCK));
        _claim(5, alice);
        _assertRecord(5, alice, uint64(UNLOCK));
    }

    function testValidClaimLastSecondBeforeExpiry() public {
        vm.warp(EXPIRY - 1);
        vm.expectEmit(true, true, true, true, address(fixture));
        emit DropClaimed(5, 255, bob, LEAF0, uint64(EXPIRY - 1));
        _claim(255, bob);
        _assertRecord(255, bob, uint64(EXPIRY - 1));
    }

    function testRevertsAtExpiry() public {
        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        fixture.claim(5, LEAF0, _proof(0));
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(5, ROOT, new bytes32[](0));
        _assertUnclaimed(5);
    }

    function testFuzzClaimBeforeUnlock(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, 0, UNLOCK - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        fixture.claim(index, LEAF0, _proof(0));
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnclaimed(index);
    }

    function testFuzzClaimAtOrAfterExpiry(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, EXPIRY, type(uint256).max);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        fixture.claim(index, LEAF0, _proof(0));
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnclaimed(index);
    }

    function testFuzzValidClaimInWindow(uint256 timestamp, uint256 index, address claimant, uint8 leafNo) public {
        vm.assume(claimant != address(0));
        timestamp = bound(timestamp, UNLOCK, EXPIRY - 1);
        uint256 n = leafNo % 4;
        vm.warp(timestamp);
        vm.expectEmit(true, true, true, true, address(fixture));
        emit DropClaimed(5, index, claimant, _leaf(n), uint64(timestamp));
        _claimLeaf(index, claimant, n);
        _assertRecordOf(fixture, index, claimant, _leaf(n), uint64(timestamp));
        assertEq(fixture.totalSupply(), 0);
    }

    /// @dev A fresh tree per run: both leaves claim with a one-sibling proof, and neither the root
    ///      with an empty proof nor a leaf with the wrong sibling does.
    function testFuzzTwoLeafTreeClaims(bytes32 leafA, bytes32 leafB, bytes32 wrong, uint256 index, uint256 timestamp)
        public
    {
        vm.assume(index != type(uint256).max);
        vm.assume(wrong != leafB);
        bytes32 root = _hashPair(leafA, leafB);
        timestamp = bound(timestamp, UNLOCK, EXPIRY - 1);
        TimeLockMerkleDropH05 two = _deployWithRoot(root);
        vm.warp(timestamp);

        bytes32[] memory proof = new bytes32[](1);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        two.claim(index, root, new bytes32[](0));
        proof[0] = wrong;
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        two.claim(index, leafA, proof);
        _assertUnclaimedOn(two, index);

        proof[0] = leafB;
        assertTrue(two.verifyLeaf(leafA, proof));
        vm.prank(alice);
        two.claim(index, leafA, proof);
        proof[0] = leafA;
        vm.prank(bob);
        two.claim(index + 1, leafB, proof);
        _assertRecordOf(two, index, alice, leafA, uint64(timestamp));
        _assertRecordOf(two, index + 1, bob, leafB, uint64(timestamp));
    }

    /// @dev The reopened defect: the public root is not a leaf, on the production contract, for the
    ///      whole window, for any caller and any index.
    function testProductionRootWithEmptyProofIsNotAClaim() public {
        uint256[3] memory times = [UNLOCK, UNLOCK + 43200, EXPIRY - 1];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.recordLogs();
            vm.prank(alice);
            vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
            drop.claim(i, ROOT, new bytes32[](0));
            assertEq(vm.getRecordedLogs().length, 0);
            _assertUnclaimedOn(drop, i);
        }
    }

    function testFuzzRootWithEmptyProofNeverClaims(uint256 index, address caller, uint256 timestamp) public {
        timestamp = bound(timestamp, UNLOCK, EXPIRY - 1);
        vm.warp(timestamp);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fixture.claim(index, testRoot, new bytes32[](0));
        _assertUnclaimed(index);
    }

    /// @dev An outsider cannot occupy a run of indices; the genuine holders then claim them.
    function testOutsiderCannotOccupyIndicesWithTheRoot() public {
        vm.warp(UNLOCK);
        address outsider = makeAddr("outsider");
        uint256 taken;
        for (uint256 i; i < 64; ++i) {
            vm.prank(outsider);
            try fixture.claim(i, testRoot, new bytes32[](0)) {
                ++taken;
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), TimeLockMerkleDropH05.InvalidProof.selector);
            }
        }
        assertEq(taken, 0);
        for (uint256 n; n < 4; ++n) {
            _claimLeaf(n, alice, n);
            _assertRecordOf(fixture, n, alice, _leaf(n), uint64(UNLOCK));
        }
    }

    function testDuplicateCannotOverwriteOriginalClaim() public {
        vm.warp(UNLOCK);
        _claim(10, alice);
        vm.warp(EXPIRY - 1);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        fixture.claim(10, LEAF0, _proof(0));
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        fixture.claim(10, LEAF1, _proof(1));
        _assertRecord(10, alice, uint64(UNLOCK));
    }

    function testValidationOrderTimeThenDuplicateThenProof() public {
        vm.warp(UNLOCK);
        _claim(0, alice);

        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        fixture.claim(0, bytes32(0), new bytes32[](0));

        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        fixture.claim(0, bytes32(0), new bytes32[](0));

        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        fixture.claim(0, bytes32(0), new bytes32[](0));
        _assertRecord(0, alice, uint64(UNLOCK));
    }

    function testInvalidProofDoesNotConsumeIndexOrEmitClaim() public {
        vm.warp(UNLOCK);
        bytes32[] memory wrong = _proof(1);
        vm.recordLogs();
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fixture.claim(7, LEAF0, wrong);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fixture.claim(7, bytes32(0), new bytes32[](0));
        assertEq(vm.getRecordedLogs().length, 0);
        _assertUnclaimed(7);
        _claim(7, alice);
        _assertRecord(7, alice, uint64(UNLOCK));
    }

    function testFuzzEmptyProofNeverClaims(bytes32 leaf, uint256 index) public {
        vm.warp(UNLOCK);
        assertEq(drop.verifyLeaf(leaf, new bytes32[](0)), leaf == ROOT);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(index, leaf, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fixture.claim(index, leaf, new bytes32[](0));
        _assertUnclaimed(index);
    }

    function testFuzzWrongLeafOrSiblingRejected(bytes32 leaf, bytes32 sibling, uint256 index, uint8 leafNo) public {
        uint256 n = leafNo % 4;
        vm.warp(UNLOCK);
        bytes32[] memory proof = _proof(n);
        if (leaf != _leaf(n)) {
            assertFalse(fixture.verifyLeaf(leaf, proof));
            vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
            fixture.claim(index, leaf, proof);
        }
        if (sibling != proof[0]) {
            proof[0] = sibling;
            assertFalse(fixture.verifyLeaf(_leaf(n), proof));
            vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
            fixture.claim(index, _leaf(n), proof);
        }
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
        // A proof truncated to its first sibling, and one with a trailing extra word, both fail.
        bytes32[] memory short = new bytes32[](1);
        short[0] = LEAF1;
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fixture.claim(4, LEAF0, short);
        bytes32[] memory long = new bytes32[](3);
        long[0] = LEAF1;
        long[1] = node23;
        long[2] = bytes32(0);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fixture.claim(4, LEAF0, long);
        _assertUnclaimed(4);
    }

    /// @dev verifyLeaf is exactly MerkleProof.verify, as specified: it ignores window and claim
    ///      status, and it still reports the root as its own leaf for an empty proof. Only claim()
    ///      refuses that input.
    function testVerificationIndependentOfWindowAndClaimedStatus() public {
        assertTrue(fixture.verifyLeaf(LEAF0, _proof(0)));
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.warp(UNLOCK);
        _claim(0, alice);
        assertTrue(fixture.verifyLeaf(LEAF0, _proof(0)));
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(0, ROOT, new bytes32[](0));
        vm.warp(EXPIRY);
        assertTrue(fixture.verifyLeaf(LEAF0, _proof(0)));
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
        _claimLeaf(first, alice, 0);
        _assertUnclaimed(second);
        vm.warp(UNLOCK + 1);
        _claimLeaf(second, bob, 3);
        _assertRecordOf(fixture, first, alice, LEAF0, uint64(UNLOCK));
        _assertRecordOf(fixture, second, bob, LEAF3, uint64(UNLOCK + 1));
    }

    /// @dev Documented limitation of the specified opaque-leaf API, unchanged by this revision: a
    ///      leaf is not bound to an index or a caller and is not consumed by a claim.
    function testOpaqueLeafCanBeReusedAtDifferentIndicesByDifferentCallers() public {
        vm.warp(UNLOCK);
        _claim(0, alice);
        _claim(1, bob);
        _assertRecord(0, alice, uint64(UNLOCK));
        _assertRecord(1, bob, uint64(UNLOCK));
    }

    /// @dev Documented limitation of the same API: an interior node is a valid opaque value when
    ///      presented with its own non-empty proof. Only the root, whose proof is empty, is refused.
    function testOpaqueInteriorNodeWithItsProofIsAccepted() public {
        vm.warp(UNLOCK);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = node23;
        vm.prank(bob);
        fixture.claim(9, node01, proof);
        _assertRecordOf(fixture, 9, bob, node01, uint64(UNLOCK));
    }

    function testReceiveETHAndClaimsDoNotSpendIt() public {
        vm.deal(alice, 3 ether);
        vm.prank(alice);
        (bool success,) = address(drop).call{value: 3 ether}("");
        assertTrue(success);
        assertEq(address(drop).balance, 3 ether);
        vm.deal(address(fixture), 3 ether);
        vm.warp(UNLOCK);
        _claim(0, alice);
        assertEq(address(drop).balance, 3 ether);
        assertEq(address(fixture).balance, 3 ether);
        assertEq(alice.balance, 0);
        assertEq(drop.totalSupply(), 0);
    }

    function testClaimRejectsETH() public {
        vm.warp(UNLOCK);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool success,) =
            address(fixture).call{value: 1 ether}(abi.encodeCall(TimeLockMerkleDropH05.claim, (0, LEAF0, _proof(0))));
        assertFalse(success);
        _assertUnclaimed(0);
        assertEq(address(fixture).balance, 0);
        // The same call without value is a claim, so the rejection above is the nonpayable check.
        _claim(0, alice);
        _assertRecord(0, alice, uint64(UNLOCK));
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
        vm.deal(address(fixture), 1 ether);
        vm.prank(OWNER);
        fixture.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 ether);
        _assertRecord(0, alice, uint64(UNLOCK));
        assertEq(fixture.totalSupply(), 0);
    }
}
