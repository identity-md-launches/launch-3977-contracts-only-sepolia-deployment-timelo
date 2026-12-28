# TimeLockMerkleDropH05

Hour 05 of 24 in cee.wtf's Secret Santa (#simsanta) hourly Time-Lock Merkle Drop:
**Hour 05 — The Derangement Pact: Nobody Draws Their Own Name**.

One application contract, `src/TimeLockMerkleDropH05.sol`, intended for Sepolia
(chain ID **11155111**). It is a non-token claim registry with optional native ETH
custody. It has no token minting, protocol token, claim payment, fee, pause,
upgrade, proxy, initializer, mutable root, or mutable schedule.

## Deployment parameters

| Parameter | Fixed value |
| --- | --- |
| Contract | `TimeLockMerkleDropH05` |
| Constructor arguments | None |
| Deployment ETH value | 0; constructor is nonpayable |
| `symbol()` | `TLMD05` |
| `totalSupply()` | Always `0` |
| `DROP_HOUR` | `5` |
| `UNLOCK_AT` | `1798668000` — 2026-12-30 22:00:00 UTC |
| `EXPIRES_AT` | `1798754400` — 2026-12-31 22:00:00 UTC |
| Duration | Exactly 86,400 seconds |
| `MERKLE_ROOT` | `0x4126935badce0a784f04cd2a52070af5867710b98f1c608be0638bd2559db1e4` |
| `owner()` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` |

The owner is the launch owner supplied in the assignment, baked into the
contract to satisfy zero constructor arguments and factory deployment. It is
independent of `msg.sender` and `tx.origin`. There are no ownership transfer or
renunciation functions. The owner cannot alter claims, claim eligibility,
the schedule or the root. Its only privilege is the post-expiry ETH sweep.

The constructor has no timestamp check and deploys before, during or after the
window, including on an otherwise empty chain. Deployment after expiry does not
reopen claims. Chain selection is the deployment operator's responsibility;
there is no chain-ID restriction in the constructor.

## Claim semantics and assumptions

`isWindowOpen()` is true exactly on `[UNLOCK_AT, EXPIRES_AT)`. Transactions are
judged by their inclusion block's timestamp, not their submission time. Validators
control inclusion and have some influence over timestamps, so avoid submitting
at the final second.

`claim(index, leaf, proof)` checks, in order:

1. Before unlock: `NotYetUnlocked()`.
2. At or after expiry: `DropExpired()`.
3. Already recorded index: `AlreadyClaimed()`.
4. Failed OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`: `InvalidProof()`.

On success it sets a bit in a packed bitmap (256 indices per word), records
`msg.sender`, the supplied leaf and `uint64(block.timestamp)`, then emits
`DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant,
bytes32 leaf, uint64 claimedAt)`. The successful window is far below the uint64
timestamp limit. All uint256 indices, including zero and the maximum value, work.
There is no external call or value transfer in a claim. Sending ETH with a claim
reverts.

`claimRecord(index)` returns `(address claimant, bytes32 leaf, uint64 claimedAt)`;
an unused index returns all zeros. `isClaimed(index)` is the authoritative duplicate
check. Records remain available after expiry and after any sweep.
`verifyLeaf(leaf, proof)` is a timeless view of sorted-pair Merkle membership;
it does not check window or claimed status. The proof is leaf-to-root, with each
sibling pair sorted as OpenZeppelin specifies.

**This API verifies opaque bytes32 values; it does not enforce participant
identity, index-to-leaf binding, leaf uniqueness, or the derangement rule.**
The same valid leaf/proof may be recorded at multiple unused indices by any
caller. Someone seeing a pending claim can submit the same index first and be
recorded as claimant. Also, OpenZeppelin accepts `leaf = MERKLE_ROOT` with an
empty proof: that is sufficient to claim any unused index during the window.
This behavior follows directly from the required verification API and is covered
by tests. Do not treat these records as authenticated assignments, one-person
claims, or entitlement to money or tokens.

No participant dataset, leaf encoding, or nonempty valid proof was supplied.
The tests use the root/empty-proof case for valid claims without substituting
the root or mocking cryptography; they also test invalid leaves and nonempty
invalid proofs. They do not establish that an external Secret Santa dataset
matches this root. The organizer must validate and distribute that dataset and
enforce the assignment rules outside this contract. Enforcing participant/index
binding on chain would require a separately approved API and leaf-format change.

## Optional ETH and owner responsibilities

The payable `receive()` accepts voluntary native ETH at any time. Claims never
distribute it, and no participant acquires an ETH withdrawal entitlement. Do not
send ERC-20s or NFTs: the contract has no token rescue path.

Only the fixed owner may call `sweepAfterExpiry(address payable to)`, strictly
when `block.timestamp >= EXPIRES_AT`. The full native balance is sent using
`call`, under OpenZeppelin's storage-based `ReentrancyGuard`.

- Non-owner: `NotOwner()`; premature sweep: `SweepBeforeExpiry()`.
- Zero address and the vault itself are rejected with `InvalidRecipient()`.
- A rejecting receiver causes `SweepFailed()` and rolls the transaction back;
  funds remain available for a retry to another receiver.
- Successful sweeps emit `SweptAfterExpiry(to, amount)`, including zero-balance
  sweeps. ETH received after expiry may be swept again.

The owner is trusted to choose and verify the sweep recipient. Losing control of
the fixed owner makes native ETH recovery unavailable. There is no emergency
withdrawal before expiry and no administrative recovery of erroneous claims.

## Build and test offline

Foundry is required. The Solidity source uses `^0.8.24`; `foundry.toml` pins
**solc 0.8.26**, matching the supplied deployment probes. Optimizer: 200 runs;
EVM target: Paris; `bytecode_hash = "none"`. All Solidity dependencies are
vendored as ordinary source files. With the pinned compiler installed, no
network, FFI, filesystem cheatcode permissions or environment-based configuration
is needed to build or run the tests.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x551735ae4879675d33297a1120180f3ac19bfc09fd2b17eb95710b14ca235aaa forge test -vv
forge fmt --check
```

Fuzz tests run 512 cases per property. The suite tests window boundaries,
timestamp-independent deployment, factory-independent ownership, event and
record contents, validation order, invalid proofs, duplicate claims, bitmap
word boundaries and maximum indices, leaf reuse, ETH conservation, all sweep
gates, failed-send recovery and reentrancy by an authorized owner receiver.
Deployment tests also rehearse zero-argument CREATE2 deployment, EIP-170 size,
and the supplied deployment floor's forbidden-opcode scan.

The application's `claimRecord` and `isClaimed` state is isolated per deployment;
tests need no shared state or external RPC and may run in parallel. There is no
deployment script that loads a wallet, broadcasts or needs a secret.

## After launch

The deployment service handles deployment and records the confirmed address.
No transaction has been broadcast by this project. The deployment manifest is
produced in the later manifest step; this repository intentionally supplies none.

The operator must:

1. Obtain independent adversarial review before accepting funds; these tests are
   not a security audit.
2. Deploy only `TimeLockMerkleDropH05` to Sepolia with no arguments and zero ETH,
   using the committed Foundry settings. No initializer or post-deployment
   settings are required.
3. Verify the deployed source/bytecode and read back owner, root, hour, schedule,
   symbol and supply. Publish the confirmed address through the launch handoff.
4. Validate the external dataset against the root, distribute proof material,
   and explain the public, unbound claim semantics before directing participants
   to submit claims. The contract alone does not implement a Secret Santa draw.
5. Secure control of the fixed owner. If ETH is ever received, the owner chooses
   an appropriate payable recipient and calls `sweepAfterExpiry` at or after
   2026-12-31 22:00:00 UTC. No timer or keeper runs inside the contract.

## Vendored dependencies

- OpenZeppelin Contracts **v5.0.2**: unmodified `MerkleProof.sol` and
  `ReentrancyGuard.sol` from the `OpenZeppelin/openzeppelin-contracts` tag,
  under `lib/openzeppelin-contracts/`. MIT license is included. All used library
  functions are internal; there are no external library linking addresses.
- forge-std **v1.9.7**: `src/` from the `foundry-rs/forge-std` tag, under
  `lib/forge-std/`. MIT and Apache-2.0 licenses are included. Test dependency only.

No git submodules, generated compiler binaries, or runtime package downloads
are needed. Project code is MIT licensed; third-party licenses are retained.
