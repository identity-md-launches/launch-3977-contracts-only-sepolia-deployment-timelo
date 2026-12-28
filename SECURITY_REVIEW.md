# Local security review

This is an implementation review, not an independent audit. Separate review is
an operational requirement before release with funds. Slither and Mythril were
not run.

## Trust and eligibility limitations

The specified opaque-leaf API proves a Merkle path, not an identity or index
relationship. Concrete examples are covered in
`testOpaqueLeafCanBeReusedAtDifferentIndicesByDifferentCallers` and
`testOpaqueInteriorNodeWithItsProofIsAccepted`. Once a claim is broadcast, its
leaf and proof are public: an index may be taken first by another caller, and a
revealed leaf or interior node can be recorded at other unused indices.
This is significant if claim records are interpreted as authenticated gifts.
The implementation preserves the requested API; the organizer must not make
that interpretation. No self-assignment constraint or participant dataset was
provided or encoded. See the README for operational consequences.

## Authorization and custody

The only privileged action is the post-expiry native ETH sweep. The baked-in
launch owner is independent of the creator/factory, cannot be changed, and has
no control over claim records or configuration. All failed sweep paths preserve
the balance. No token logic, fees, approvals, proxy, initializer, delegatecall,
callcode, selfdestruct or external constructor dependencies are present.

`claim` makes no external call. The only application external call is the native
ETH send in `sweepAfterExpiry`. Its return value is checked, and the entire sweep
is guarded by OpenZeppelin `ReentrancyGuard`. The authorized-owner receiver test
recursively calls sweep from the actual fixed owner address and confirms the
guard's specific error, rather than merely exercising an unauthorized callback.
Rejecting-receiver tests confirm a subsequent successful retry.

## Time, state and value checks

Boundary tests establish the inclusive opening and exclusive closing, plus
sweeping at the exact expiry. Fuzz tests cover arbitrary deployment timestamps,
pre/post-window rejection and successful in-window records. Validation order
is explicitly tested, including duplicate indices combined with invalid proofs
or closed windows. The uint64 cast is safe because successful timestamps must
be below the fixed expiry. There is no time arithmetic in the constructor.

Indices at 255/256, 511/512 and uint256 max exercise bitmap isolation. Independent
indices retain their own claimant and timestamp. Reverted proof checks leave no
records or events. Sweeps cannot mutate historical records. Balance tests show
claims do not distribute ETH, unauthorized and premature sweeps cannot move it,
and successful sweeps transfer the complete native balance.

The fixed root's off-chain dataset and nonempty valid paths could not be
validated from the supplied material. Tests do not invent or reconstruct them;
successful claims run on the production runtime with only the root constant
swapped for a known test tree, and a test proves that is the only difference.
Blockchain inclusion delays and timestamp influence remain inherent to the
specified block-timestamp window. A deployment after expiry succeeds but is
permanently closed to claims.

Foundry's build lint may flag timestamp comparisons, the bounded uint64 cast,
event ordering, and the guarded native call. The timestamp comparisons are the
requested window, the cast is bounded by expiry, claims have no external calls,
and the sweep's guard is verified with an authorized reentrant receiver.

## Revision after independent review

**Fixed — the public root was a valid claim.** `MerkleProof.verify` returns the
leaf unchanged for an empty proof, so `claim(i, MERKLE_ROOT, [])` succeeded for
any caller and any index: an address with no tree data could occupy every index
for the whole window. `claim` now reverts `InvalidProof()` whenever the proof is
empty, before verification. ABI, errors and check order are unchanged. The
reviewer's proof passes, and with the fix removed six suite tests fail
(`testProductionRootWithEmptyProofIsNotAClaim`,
`testFuzzRootWithEmptyProofNeverClaims`, `testFuzzEmptyProofNeverClaims`,
`testOutsiderCannotOccupyIndicesWithTheRoot`, `testFuzzTwoLeafTreeClaims`,
`testVerificationIndependentOfWindowAndClaimedStatus`). This relies on the tree
having at least two leaves. `verifyLeaf` is left as the specified pure
`MerkleProof.verify` and still returns `true` for `(MERKLE_ROOT, [])`.

**Open, by design of the requested API — leaf not bound to index or caller.**
The report reproduces: after one genuine claim, its leaf and proof can be
replayed at other unused indices or front-run at its own index. The suggested
no-ABI-change mitigation, a used-leaf set reverting `AlreadyClaimed`, was built
and tested in scratch and rejected: each proof publishes the sibling leaf, so an
observer could spend that leaf once at any index and its holder was then refused
at all 300 indices tried, with no way to clear it; on the delivered code the
same holder still records their leaf at their own or another index. It also adds
a revert the brief does not specify (a valid proof at an unclaimed index) and
does not stop front-running. The complete fix, requiring
`leaf == hash(index, msg.sender)`, needs the organizer's leaf encoding, which
was not supplied and cannot be guessed against an immutable root. It remains a
documented limitation and a decision for the requester.
