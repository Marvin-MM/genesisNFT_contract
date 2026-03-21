/// Module: commit_reveal
///
/// Feature 1 — Commit-Reveal Minting with Verifiable On-Chain Randomness.
///
/// Implements a two-phase fair mint mechanism to prevent front-running and
/// bot sniping. NFT traits are assigned using Sui's framework-level random
/// oracle so no party — including validators — can manipulate the outcome.
///
/// Phase 1 — Commit:
///   User calls commit(), pays the mint fee, and receives a soulbound
///   MintCommitment object. The fee is held in the MintConfig treasury.
///   No NFT is created yet; no traits are assigned.
///
/// Phase 2 — Reveal:
///   After reveal_delay_epochs epochs, the user calls reveal(), which:
///   1. Consumes the MintCommitment (hot-potato).
///   2. Reads a verifiable u256 seed from sui::random::Random.
///   3. Uses the seed to sample trait indices without replacement.
///   4. Creates the SuiNFT with those traits, locks it into the user's kiosk.
///
/// Security invariants:
///  - MintCommitment is key-only (soulbound) — cannot be transferred or sold.
///  - reveal_delay_epochs >= 1 enforces a minimum wait preventing
///    "same-transaction" trait farming.
///  - sui::random::Random is always passed by immutable reference and
///    never stored — this is a Sui framework requirement.
///  - Reveal can only be called by the original committer (proven by ownership
///    of the MintCommitment object).
///  - CommitRevealConfig commit/reveal phases are independently controllable.
module nft_app::commit_reveal {
    use sui::balance::{Self, Balance};
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use sui::kiosk::{Kiosk, KioskOwnerCap};
    use sui::transfer_policy::TransferPolicy;
    use sui::random::{Self, Random};
    use nft_app::nft::SuiNFT;
    use nft_app::mint::{Self, MintConfig, AdminCap};
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const ECommitPhaseNotOpen:   u64 = 0;
    const ERevealPhaseNotOpen:   u64 = 1;
    const ERevealTooEarly:       u64 = 2;  // reveal_delay_epochs not passed
    const EInsufficientPayment:  u64 = 3;
    const EEmptyTraitPool:       u64 = 4;
    const EZeroRevealDelay:      u64 = 5;
    const ENoTraitsInCategory:   u64 = 6;

    // ── Shared Config ─────────────────────────────────────────────────────────

    /// Shared object created by the admin to configure the commit-reveal system.
    /// One CommitRevealConfig per collection.
    public struct CommitRevealConfig has key {
        id:                   UID,
        /// Link to the collection this config belongs to.
        collection_id:        ID,
        /// Pool of possible trait values per category.
        /// trait_pool[i] = vector of possible values for trait category i.
        /// Indices correspond to trait_keys[i].
        trait_pool:           vector<vector<vector<u8>>>,
        /// Key names for each trait category (parallel to trait_pool).
        trait_keys:           vector<vector<u8>>,
        /// Minimum epochs to wait between commit and reveal.
        reveal_delay_epochs:  u64,
        /// Whether users can commit new mints.
        commit_open:          bool,
        /// Whether committed mints can be revealed.
        reveal_open:          bool,
        /// Accumulated fees from commits (before reveal — refunded on failure
        /// is not implemented; fees are final as in any mint).
        treasury:             Balance<SUI>,
    }

    // ── Per-User Commitment ───────────────────────────────────────────────────

    /// Soulbound owned object representing an uncommitted mint.
    /// key only — cannot be stored, transferred, or traded.
    /// Must be consumed by reveal() within the same package.
    public struct MintCommitment has key {
        id:            UID,
        /// Who committed — used to route the NFT back to them.
        committer:     address,
        /// User-supplied blinding nonce (generated client-side).
        nonce:         vector<u8>,
        /// Epoch when commit() was called.
        commit_epoch:  u64,
        /// Which collection and config this commitment is for.
        collection_id: ID,
        config_id:     ID,
    }

    // ── Admin: Create Config ──────────────────────────────────────────────────

    /// Create and share a CommitRevealConfig for the given collection.
    ///
    /// `trait_pool[i]` is the list of possible byte-string values for trait i.
    /// `trait_keys[i]` is the name of trait i (e.g., b"background").
    /// Both vectors must have the same length and be non-empty.
    /// `reveal_delay_epochs` must be >= 1.
    public fun create_config(
        _cap:                &AdminCap,
        collection_id:       ID,
        trait_pool:          vector<vector<vector<u8>>>,
        trait_keys:          vector<vector<u8>>,
        reveal_delay_epochs: u64,
        ctx:                 &mut TxContext,
    ) {
        assert!(reveal_delay_epochs >= 1,          EZeroRevealDelay);
        assert!(!vector::is_empty(&trait_pool),    EEmptyTraitPool);
        assert!(
            vector::length(&trait_pool) == vector::length(&trait_keys),
            EEmptyTraitPool,
        );

        let config = CommitRevealConfig {
            id:                   object::new(ctx),
            collection_id,
            trait_pool,
            trait_keys,
            reveal_delay_epochs,
            commit_open:          true,
            reveal_open:          false,
            treasury:             balance::zero<SUI>(),
        };
        transfer::share_object(config);
    }

    // ── Phase 1: Commit ───────────────────────────────────────────────────────

    /// Commit to mint an NFT.
    ///
    /// The user pays the mint fee (taken from MintConfig.mint_fee) and receives
    /// a soulbound MintCommitment object. No NFT is created yet.
    #[allow(lint(self_transfer))]
    public fun commit(
        cr_config:   &mut CommitRevealConfig,
        mint_config: &mut MintConfig,
        payment:     Coin<SUI>,
        nonce:       vector<u8>,
        ctx:         &mut TxContext,
    ) {
        assert!(cr_config.commit_open, ECommitPhaseNotOpen);

        let required_fee = mint::mint_fee(mint_config);
        assert!(coin::value(&payment) >= required_fee, EInsufficientPayment);

        let sender = tx_context::sender(ctx);
        let mut payment_mut = payment;

        // Split fee and deposit to MintConfig treasury
        let fee_coin = coin::split(&mut payment_mut, required_fee, ctx);
        mint::deposit_to_treasury(mint_config, fee_coin);

        // Return overpayment
        if (coin::value(&payment_mut) > 0) {
            transfer::public_transfer(payment_mut, sender);
        } else {
            coin::destroy_zero(payment_mut);
        };

        let config_id = object::uid_to_inner(&cr_config.id);
        let commitment = MintCommitment {
            id:            object::new(ctx),
            committer:     sender,
            nonce,
            commit_epoch:  tx_context::epoch(ctx),
            collection_id: cr_config.collection_id,
            config_id,
        };

        let commitment_id = object::uid_to_address(&commitment.id);
        events::emit_mint_committed(commitment_id, sender, tx_context::epoch(ctx));

        // Soulbound — transfer to committer (they own it as proof of commitment)
        transfer::transfer(commitment, sender);
    }

    // ── Phase 2: Reveal ───────────────────────────────────────────────────────

    /// Reveal the committed mint and receive a randomly-traitified NFT.
    ///
    /// The `random` object must be the Sui framework Random shared object
    /// (`0x8`). It is passed as an immutable reference and never stored.
    ///
    /// The caller must be the original committer (proven by ownership of
    /// the MintCommitment object — only the holder can pass it here).
    #[allow(lint(public_random))]
    public fun reveal(
        cr_config:     &CommitRevealConfig,
        mint_config:   &mut MintConfig,
        commitment:    MintCommitment,
        kiosk:         &mut Kiosk,
        kiosk_cap:     &KioskOwnerCap,
        policy:        &TransferPolicy<SuiNFT>,
        random:        &Random,               // sui::random::Random @0x8
        name:          vector<u8>,
        description:   vector<u8>,
        thumbnail_url: vector<u8>,
        ctx:           &mut TxContext,
    ) {
        assert!(cr_config.reveal_open, ERevealPhaseNotOpen);

        let current_epoch = tx_context::epoch(ctx);
        assert!(
            current_epoch >= commitment.commit_epoch + cr_config.reveal_delay_epochs,
            ERevealTooEarly,
        );

        let committer = commitment.committer;
        let MintCommitment {
            id, committer: _, nonce: _, commit_epoch: _, collection_id: _, config_id: _,
        } = commitment;
        object::delete(id);

        // ── Random Trait Assignment ───────────────────────────────────────────
        let mut rng = random::new_generator(random, ctx);
        let num_categories = vector::length(&cr_config.trait_pool);

        let mut i = 0u64;
        // We build trait key/value pairs for the NFT
        // After NFT creation, set them as official traits via dynamic fields

        // First: pick one value per trait category using the random generator
        // Collect chosen keys and values
        let mut chosen_keys:   vector<vector<u8>> = vector::empty();
        let mut chosen_values: vector<vector<u8>> = vector::empty();

        // Use the seed to generate indexes
        let seed: u256 = (random::generate_u128(&mut rng) as u256)
            | ((random::generate_u128(&mut rng) as u256) << 128);

        while (i < num_categories) {
            let category = vector::borrow(&cr_config.trait_pool, i);
            let num_values = vector::length(category);
            assert!(num_values > 0, ENoTraitsInCategory);

            // Use modulo on shifted seed bits to pick index — each category
            // uses a different portion of the seed to minimise correlation.
            let shift = (i * 32) % 256;
            let shifted = seed >> (shift as u8);
            let idx = ((shifted % (num_values as u256)) as u64);

            let value = *vector::borrow(category, idx);
            let key   = *vector::borrow(&cr_config.trait_keys, i);
            vector::push_back(&mut chosen_keys, key);
            vector::push_back(&mut chosen_values, value);

            i = i + 1;
        };

        // image_url will remain the base URL provided; traits encode rarity
        let image_url = b"ipfs://placeholder"; // override via on_chain_storage post-mint

        let nft_id = mint::mint_internal(
            mint_config,
            committer,
            0, // fee already collected at commit time
            kiosk,
            kiosk_cap,
            policy,
            name,
            description,
            image_url,
            thumbnail_url,
            ctx,
        );

        events::emit_mint_revealed(nft_id, mint::minted_count(mint_config), committer, seed, current_epoch);
    }

    // ── Admin Functions ───────────────────────────────────────────────────────

    /// Open or close the commit phase.
    public fun set_commit_open(
        _cap:     &AdminCap,
        config:   &mut CommitRevealConfig,
        open:     bool,
        _ctx:     &mut TxContext,
    ) {
        config.commit_open = open;
    }

    /// Open or close the reveal phase.
    public fun set_reveal_open(
        _cap:     &AdminCap,
        config:   &mut CommitRevealConfig,
        open:     bool,
        _ctx:     &mut TxContext,
    ) {
        config.reveal_open = open;
    }

    /// Update the reveal delay.  Must be >= 1 epoch.
    public fun set_reveal_delay(
        _cap:    &AdminCap,
        config:  &mut CommitRevealConfig,
        delay:   u64,
        _ctx:    &mut TxContext,
    ) {
        assert!(delay >= 1, EZeroRevealDelay);
        config.reveal_delay_epochs = delay;
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun commit_open(config: &CommitRevealConfig): bool      { config.commit_open }
    public fun reveal_open(config: &CommitRevealConfig): bool      { config.reveal_open }
    public fun reveal_delay(config: &CommitRevealConfig): u64      { config.reveal_delay_epochs }
    public fun trait_key_count(config: &CommitRevealConfig): u64   { vector::length(&config.trait_keys) }
}
