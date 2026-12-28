// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {MerkleFixture} from "./MerkleFixture.sol";

uint256 constant UNLOCK = 1798668000;
uint256 constant EXPIRY = 1798754400;
address constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

contract DropHandler is MerkleFixture {
    struct Participant {
        address user;
        uint256 balance;
    }

    struct Entry {
        uint256 index;
        address claimant;
        bytes32 leaf;
        uint256 timestamp;
    }

    TimeLockMerkleDropH05 private immutable drop;
    Participant[] private accounts;
    Entry[] private entries;
    uint256 public deposited;
    uint256 public swept;
    bytes4 public unexpectedOutcome;

    constructor(TimeLockMerkleDropH05 vault) {
        drop = vault;
        address[3] memory users = [makeAddr("donor"), makeAddr("participant"), OWNER];
        for (uint256 i; i < users.length; ++i) {
            vm.deal(users[i], 100 ether);
            accounts.push(Participant(users[i], 100 ether));
        }

        // Revisit indices often, including adjacent bits on both sides of a word boundary.
        uint256[7] memory indices = [uint256(0), 1, 254, 255, 256, type(uint256).max - 1, type(uint256).max];
        for (uint256 i; i < indices.length; ++i) {
            entries.push(Entry(indices[i], address(0), bytes32(0), 0));
        }
    }

    function expectedAccounts() external view returns (Participant[] memory) {
        return accounts;
    }

    function expectedEntries() external view returns (Entry[] memory) {
        return entries;
    }

    // Visit both ends and the interior of the window before crossing expiry. Never rewind.
    function advanceTime(uint256 seed) external {
        uint256 t = block.timestamp;
        if (t < UNLOCK) vm.warp(UNLOCK);
        else if (t == UNLOCK) vm.warp(bound(seed, UNLOCK + 1, EXPIRY - 2));
        else if (t < EXPIRY - 1) vm.warp(EXPIRY - 1);
        else if (t == EXPIRY - 1) vm.warp(EXPIRY);
        else vm.warp(t + bound(seed, 1, 1 days));
    }

    function deposit(uint256 actorSeed, uint256 amount) external {
        Participant storage actor = accounts[actorSeed % accounts.length];
        amount = bound(amount, 0, actor.balance);
        if (_call(actor.user, amount, "", bytes4(0))) {
            actor.balance -= amount;
            deposited += amount;
        }
    }

    // Half the claims are genuine; the rest have one defect each.
    function claim(uint256 actorSeed, uint256 indexSeed, uint256 leafSeed, uint256 kind) external {
        address caller = accounts[actorSeed % accounts.length].user;
        Entry storage entry = entries[indexSeed % entries.length];
        uint256 n = leafSeed % LEAVES;
        bytes32 leaf = _leaf(n);
        bytes32[] memory proof = _proof(n);
        kind %= 6;
        bool valid = kind > 2;
        if (kind == 0) {
            leaf = _treeRoot();
            proof = new bytes32[](0);
        } else if (kind == 1) {
            leaf = _leaf((n + 1) % LEAVES);
        } else if (kind == 2) {
            proof[proof.length - 1] ^= bytes32(uint256(1));
        }
        bytes memory data = abi.encodeCall(drop.claim, (entry.index, leaf, proof));

        bytes4 expectedError;
        if (block.timestamp < UNLOCK) expectedError = TimeLockMerkleDropH05.NotYetUnlocked.selector;
        else if (block.timestamp >= EXPIRY) expectedError = TimeLockMerkleDropH05.DropExpired.selector;
        else if (entry.claimant != address(0)) expectedError = TimeLockMerkleDropH05.AlreadyClaimed.selector;
        else if (!valid) expectedError = TimeLockMerkleDropH05.InvalidProof.selector;

        if (_call(caller, 0, data, expectedError)) {
            entry.claimant = caller;
            entry.leaf = leaf;
            entry.timestamp = block.timestamp;
        }
    }

    function sweep(uint256 recipientSeed) external {
        Participant storage recipient = accounts[recipientSeed % accounts.length];
        bytes memory data = abi.encodeCall(drop.sweepAfterExpiry, (payable(recipient.user)));
        bytes4 expectedError = block.timestamp < EXPIRY ? TimeLockMerkleDropH05.SweepBeforeExpiry.selector : bytes4(0);
        if (_call(OWNER, 0, data, expectedError)) {
            // Derive the entire expected payout from the history of deposits.
            recipient.balance += deposited - swept;
            swept = deposited;
        }
    }

    function attemptFailedSweep(uint256 seed, bool asOwner) external {
        address caller = accounts[seed % 2].user;
        address payable to = payable(caller);
        bytes4 expectedError = TimeLockMerkleDropH05.NotOwner.selector;
        if (asOwner) {
            caller = OWNER;
            // This handler has no payable receive or fallback.
            to = payable(address(this));
            expectedError = block.timestamp < EXPIRY
                ? TimeLockMerkleDropH05.SweepBeforeExpiry.selector
                : TimeLockMerkleDropH05.SweepFailed.selector;
        }
        _call(caller, 0, abi.encodeCall(drop.sweepAfterExpiry, (to)), expectedError);
    }

    // Foundry may discard reverting handler calls. Keep mismatches in state for the invariant
    // and only advance the model on an expected success.
    function _call(address caller, uint256 value, bytes memory data, bytes4 expectedError) private returns (bool) {
        vm.prank(caller);
        (bool ok, bytes memory result) = address(drop).call{value: value}(data);
        if (expectedError == bytes4(0)) {
            if (ok && result.length == 0) return true;
        } else if (!ok && result.length == 4 && bytes4(result) == expectedError) {
            return false;
        }
        unexpectedOutcome = msg.sig;
        return false;
    }
}

/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 64
contract TimeLockMerkleDropH05InvariantTest is MerkleFixture {
    TimeLockMerkleDropH05 private drop;
    DropHandler private handler;

    function setUp() public {
        vm.warp(UNLOCK - 1);
        drop = _deployWithRoot(_treeRoot());
        handler = new DropHandler(drop);
        targetContract(address(handler));
    }

    function invariant_callsRespectTheScheduleAndOwner() public view {
        assertEq(handler.unexpectedOutcome(), bytes4(0), "unexpected result from handler action");
        assertEq(drop.owner(), OWNER);
        assertEq(drop.isWindowOpen(), block.timestamp >= UNLOCK && block.timestamp < EXPIRY);
        if (block.timestamp < EXPIRY) assertEq(handler.swept(), 0);
    }

    function invariant_depositsAndPayoutsBalanceForEveryParticipant() public view {
        assertEq(address(drop).balance + handler.swept(), handler.deposited(), "unaccounted vault ETH");
        DropHandler.Participant[] memory accounts = handler.expectedAccounts();
        for (uint256 i; i < accounts.length; ++i) {
            assertEq(accounts[i].user.balance, accounts[i].balance, "wrong account balance");
        }
    }

    function invariant_onlyFirstValidClaimPersistsAtEachIndex() public view {
        assertEq(drop.totalSupply(), 0);
        DropHandler.Entry[] memory entries = handler.expectedEntries();
        for (uint256 i; i < entries.length; ++i) {
            DropHandler.Entry memory entry = entries[i];
            bool claimed = entry.claimant != address(0);
            assertEq(drop.isClaimed(entry.index), claimed, "bitmap mismatch");
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(entry.index);
            assertEq(claimant, entry.claimant, "claimant mismatch");
            assertEq(leaf, entry.leaf, "leaf mismatch");
            assertEq(claimedAt, entry.timestamp, "timestamp mismatch");
        }
    }

    // Even a sequence ending in a failed transfer must allow a full payout to a willing recipient.
    function afterInvariant() public {
        if (vm.getBlockTimestamp() < EXPIRY) vm.warp(EXPIRY);
        handler.sweep(0);
        assertEq(address(drop).balance, 0, "ETH left after final sweep");
        invariant_callsRespectTheScheduleAndOwner();
        invariant_depositsAndPayoutsBalanceForEveryParticipant();
        invariant_onlyFirstValidClaimPersistsAtEachIndex();
    }
}
