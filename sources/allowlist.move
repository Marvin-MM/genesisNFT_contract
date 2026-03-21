/// Module: allowlist
///
/// Pure-computation Merkle proof verification for the allowlist minting phase.
///
/// Implements the OpenZeppelin-compatible binary Merkle tree verification:
///  - Leaves are keccak256(address_bytes)
///  - At each level, the pair is sorted lexicographically before hashing
///    so that tree construction is deterministic regardless of insertion order.
///  - The root is compared to the one stored in MintConfig.
///
/// Security invariants:
///  - This module contains no state and makes no transfers.
///  - It is called exclusively by mint.move's mint_to_kiosk function.
///  - A valid proof produces the correct root — forging requires a
///    second pre-image attack on keccak256 (computationally infeasible).
///  - An empty proof with an empty root returns true (allowlist disabled
///    guard is upstream in mint.move — not here).
module nft_app::allowlist {
    use sui::hash;

    // ── Proof Verification ────────────────────────────────────────────────────

    /// Verify a Merkle proof for `addr` against `root`.
    ///
    /// `proof` is a vector of sibling hashes from leaf to root, as generated
    /// by the OpenZeppelin MerkleTree.js library or equivalent.
    ///
    /// Returns true if the proof is valid (computed root == stored root).
    /// Returns false otherwise — abort is done upstream by the caller.
    public(package) fun verify_proof(
        root:  &vector<u8>,
        addr:  address,
        proof: &vector<vector<u8>>,
    ): bool {
        // Derive leaf: keccak256(address_bytes)
        let addr_bytes = sui::address::to_bytes(addr);
        let mut computed = hash::keccak256(&addr_bytes);

        let len = vector::length(proof);
        let mut i = 0u64;
        while (i < len) {
            let sibling = vector::borrow(proof, i);
            computed = hash_pair(computed, *sibling);
            i = i + 1;
        };

        computed == *root
    }

    /// Hash two 32-byte nodes together, sorting them first to match OZ standard.
    fun hash_pair(a: vector<u8>, b: vector<u8>): vector<u8> {
        let (left, right) = if (lex_lt(&a, &b)) {
            (a, b)
        } else {
            (b, a)
        };

        // Concatenate left || right then keccak256
        let mut combined = left;
        vector::append(&mut combined, right);
        hash::keccak256(&combined)
    }

    /// Lexicographic less-than comparison for two byte vectors.
    fun lex_lt(a: &vector<u8>, b: &vector<u8>): bool {
        let la = vector::length(a);
        let lb = vector::length(b);
        let min_len = if (la < lb) { la } else { lb };
        let mut i = 0u64;
        while (i < min_len) {
            let ai = *vector::borrow(a, i);
            let bi = *vector::borrow(b, i);
            if (ai < bi) return true;
            if (ai > bi) return false;
            i = i + 1;
        };
        la < lb
    }
}
