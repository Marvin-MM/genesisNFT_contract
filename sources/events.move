/// Module: events
///
/// Central registry of every on-chain event emitted by nft_app.
/// All other modules import from here so that off-chain indexers
/// only need to subscribe to a single, stable set of event types.
///
/// Design principles:
///  - Events are copy + drop only (never key/store) — they are
///    ephemeral log entries, not storable objects.
///  - Every event carries an `nft_id: address` (the UID-to-address
///    representation) so indexers can join events by asset.
///  - Fields are named in snake_case per Sui Move conventions.
module nft_app::events {
    use std::string::String;

    // ── Mint ─────────────────────────────────────────────────────────────────

    /// Emitted once per successful mint.
    /// `fee_paid` is the exact amount of MIST transferred to the treasury.
    public struct NFTMinted has copy, drop {
        nft_id:          address,
        collection_id:   address,   // ID of the MintConfig shared object
        name:            String,
        creator:         address,
        fee_paid:        u64,       // in MIST
        epoch:           u64,
        supply_after:    u64,       // minted_count after this mint
    }

    // ── Burn ─────────────────────────────────────────────────────────────────

    /// Emitted when an NFT is permanently destroyed.
    public struct NFTBurned has copy, drop {
        nft_id:  address,
        owner:   address,
        epoch:   u64,
    }

    // ── Traits ───────────────────────────────────────────────────────────────

    /// Emitted when a new trait key/value pair is attached.
    public struct TraitAdded has copy, drop {
        nft_id:      address,
        trait_key:   String,
        trait_value: String,
        added_by:    address,
    }

    /// Emitted when an existing trait value is changed.
    public struct TraitUpdated has copy, drop {
        nft_id:        address,
        trait_key:     String,
        old_value:     String,
        new_value:     String,
        updated_by:    address,
    }

    /// Emitted when a trait is removed from an NFT.
    public struct TraitRemoved has copy, drop {
        nft_id:    address,
        trait_key: String,
        removed_by: address,
    }

    // ── Admin / Config ────────────────────────────────────────────────────────

    /// Emitted whenever the mint fee is updated by an admin.
    public struct MintFeeUpdated has copy, drop {
        collection_id: address,
        old_fee:       u64,
        new_fee:       u64,
        updated_by:    address,
    }

    /// Emitted when the collection is paused or unpaused.
    public struct CollectionPauseToggled has copy, drop {
        collection_id: address,
        is_paused:     bool,
        toggled_by:    address,
    }

    /// Emitted when treasury funds are withdrawn by admin.
    public struct TreasuryWithdrawn has copy, drop {
        collection_id: address,
        amount:        u64,         // in MIST
        recipient:     address,
        epoch:         u64,
    }

    // ── Royalty ───────────────────────────────────────────────────────────────

    /// Emitted when the royalty basis points are changed.
    public struct RoyaltyBpsUpdated has copy, drop {
        collection_id: address,
        old_bps:       u16,
        new_bps:       u16,
        updated_by:    address,
    }

    /// Emitted when a royalty payment is confirmed through TransferPolicy.
    /// This is fired from within the royalty rule's `pay` function.
    public struct RoyaltyPaid has copy, drop {
        nft_id:      address,
        sale_price:  u64,   // in MIST
        royalty_fee: u64,   // in MIST (calculated amount)
        payer:       address,
        epoch:       u64,
    }

    /// Emitted for each recipient in a royalty split payment (Feature 5).
    public struct RoyaltySplitPaid has copy, drop {
        nft_id:      address,
        recipient:   address,
        amount_mist: u64,
        epoch:       u64,
    }

    // ── Rental ────────────────────────────────────────────────────────────────

    /// Emitted when a rental listing is created.
    public struct NFTListedForRent has copy, drop {
        nft_id:          address,
        lender:          address,
        price_per_epoch: u64,   // MIST per epoch
        max_duration:    u64,   // max epochs
        epoch:           u64,
    }

    /// Emitted when someone borrows an NFT.
    public struct NFTRented has copy, drop {
        nft_id:       address,
        lender:       address,
        borrower:     address,
        start_epoch:  u64,
        end_epoch:    u64,
        total_paid:   u64,   // MIST
    }

    /// Emitted when a rental is returned / reclaimed.
    public struct NFTRentalEnded has copy, drop {
        nft_id:   address,
        lender:   address,
        borrower: address,
        epoch:    u64,
    }

    // ── Feature 1: Commit-Reveal ──────────────────────────────────────────────

    /// Emitted when a user commits to mint (Phase 1 of commit-reveal).
    public struct MintCommitted has copy, drop {
        commitment_id: address,   // ID of the MintCommitment object
        committer:     address,
        epoch:         u64,
    }

    /// Emitted when a commit is revealed and the NFT is minted (Phase 2).
    public struct MintRevealed has copy, drop {
        nft_id:        address,
        token_id:      u64,
        committer:     address,
        random_seed:   u256,
        epoch:         u64,
    }

    // ── Feature 2: Dutch Auction ──────────────────────────────────────────────

    /// Emitted when a new Dutch auction is created by admin.
    public struct AuctionCreated has copy, drop {
        auction_id:       address,
        start_price_mist: u64,
        floor_price_mist: u64,
        start_epoch:      u64,
        decay_epochs:     u64,
        units_available:  u64,
    }

    /// Emitted when an NFT is minted via a Dutch auction.
    public struct AuctionMint has copy, drop {
        auction_id:      address,
        nft_id:          address,
        price_paid:      u64,   // MIST
        units_sold_after: u64,
        epoch:           u64,
    }

    /// Emitted when all units in a Dutch auction are sold.
    public struct AuctionSettled has copy, drop {
        auction_id:   address,
        final_price:  u64,    // price at which the last unit was sold
        total_raised: u64,    // total MIST raised
        epoch:        u64,
    }

    // ── Feature 3: Mint Phases ─────────────────────────────────────────────────

    /// Emitted when the mint phase changes.
    public struct PhaseChanged has copy, drop {
        collection_id: address,
        old_phase:     u8,
        new_phase:     u8,
        changed_by:    address,
        epoch:         u64,
    }

    /// Emitted when the allowlist Merkle root is updated.
    public struct AllowlistRootSet has copy, drop {
        collection_id: address,
        updated_by:    address,
        epoch:         u64,
    }

    // ── Feature 6: On-Chain Storage ───────────────────────────────────────────

    /// Emitted when the storage strategy for an NFT is changed.
    public struct StorageSet has copy, drop {
        nft_id:       address,
        storage_type: u8,    // 0=URL, 1=SVG, 2=Walrus
        epoch:        u64,
    }

    // ── Feature 7: Upgrade / Merge ────────────────────────────────────────────

    /// Emitted when an NFT's trait is upgraded by burning a sacrifice.
    public struct NFTUpgraded has copy, drop {
        burned_nft_id:    address,
        upgraded_nft_id:  address,
        trait_key:        String,
        old_value:        u64,
        new_value:        u64,
        epoch:            u64,
    }

    /// Emitted when two NFTs are merged into one new NFT.
    public struct NFTsMerged has copy, drop {
        source_nft_a:   address,
        source_nft_b:   address,
        new_nft_id:     address,
        merge_strategy: u8,   // 0=primary_wins, 1=combine
        epoch:          u64,
    }

    // ── Feature 8: Staking ────────────────────────────────────────────────────

    /// Emitted when an NFT is staked.
    public struct NFTStaked has copy, drop {
        nft_id:       address,
        staker:       address,
        stake_epoch:  u64,
    }

    /// Emitted when a staked NFT is unstaked.
    public struct NFTUnstaked has copy, drop {
        nft_id:       address,
        staker:       address,
        epochs_staked: u64,
        epoch:        u64,
    }

    /// Emitted when staking rewards are claimed.
    public struct RewardsClaimed has copy, drop {
        nft_id:        address,
        staker:        address,
        amount_claimed: u64,
        epoch:         u64,
    }

    /// Emitted when the staking reward rate is updated by admin.
    public struct RewardRateUpdated has copy, drop {
        pool_id:   address,
        old_rate:  u64,
        new_rate:  u64,
        epoch:     u64,
    }

    public struct PoolStatusChanged has copy, drop {
        pool_id:   address,
        is_active: bool,
        epoch:     u64,
    }

    // ── Marketplace ───────────────────────────────────────────────────────────

    /// Emitted when a user lists an NFT for sale.
    public struct NFTListedForSale has copy, drop {
        nft_id:           address,
        seller:           address,
        price_mist:       u64,
        expires_at_epoch: u64,
        epoch:            u64,
    }

    /// Emitted when a seller cancels their marketplace listing.
    public struct NFTListingCancelled has copy, drop {
        nft_id:     address,
        seller:     address,
        epoch:      u64,
    }

    /// Emitted when an NFT is purchased from the marketplace.
    public struct NFTPurchased has copy, drop {
        nft_id:           address,
        seller:           address,
        buyer:            address,
        price_mist:       u64,
        platform_fee:     u64,
        epoch:            u64,
    }

    /// Emitted when the admin withdraws accumulated platform fees.
    public struct MarketplaceFeesWithdrawn has copy, drop {
        marketplace_id: address,
        amount:         u64,
        recipient:      address,
        epoch:          u64,
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Constructor helpers — called by the other modules, not directly by users.
    // Using friend functions keeps emission logic centralised and testable.
    // ─────────────────────────────────────────────────────────────────────────

    public(package) fun emit_minted(
        nft_id: address, collection_id: address, name: String,
        creator: address, fee_paid: u64, epoch: u64, supply_after: u64,
    ) {
        sui::event::emit(NFTMinted { nft_id, collection_id, name, creator,
            fee_paid, epoch, supply_after });
    }

    public(package) fun emit_burned(nft_id: address, owner: address, epoch: u64) {
        sui::event::emit(NFTBurned { nft_id, owner, epoch });
    }

    public(package) fun emit_trait_added(
        nft_id: address, trait_key: String, trait_value: String, added_by: address,
    ) {
        sui::event::emit(TraitAdded { nft_id, trait_key, trait_value, added_by });
    }

    public(package) fun emit_trait_updated(
        nft_id: address, trait_key: String, old_value: String,
        new_value: String, updated_by: address,
    ) {
        sui::event::emit(TraitUpdated { nft_id, trait_key, old_value, new_value, updated_by });
    }

    public(package) fun emit_trait_removed(
        nft_id: address, trait_key: String, removed_by: address,
    ) {
        sui::event::emit(TraitRemoved { nft_id, trait_key, removed_by });
    }

    public(package) fun emit_mint_fee_updated(
        collection_id: address, old_fee: u64, new_fee: u64, updated_by: address,
    ) {
        sui::event::emit(MintFeeUpdated { collection_id, old_fee, new_fee, updated_by });
    }

    public(package) fun emit_pause_toggled(
        collection_id: address, is_paused: bool, toggled_by: address,
    ) {
        sui::event::emit(CollectionPauseToggled { collection_id, is_paused, toggled_by });
    }

    public(package) fun emit_treasury_withdrawn(
        collection_id: address, amount: u64, recipient: address, epoch: u64,
    ) {
        sui::event::emit(TreasuryWithdrawn { collection_id, amount, recipient, epoch });
    }

    public(package) fun emit_royalty_bps_updated(
        collection_id: address, old_bps: u16, new_bps: u16, updated_by: address,
    ) {
        sui::event::emit(RoyaltyBpsUpdated { collection_id, old_bps, new_bps, updated_by });
    }

    public(package) fun emit_royalty_paid(
        nft_id: address, sale_price: u64, royalty_fee: u64, payer: address, epoch: u64,
    ) {
        sui::event::emit(RoyaltyPaid { nft_id, sale_price, royalty_fee, payer, epoch });
    }

    public(package) fun emit_royalty_split_paid(
        nft_id: address, recipient: address, amount_mist: u64, epoch: u64,
    ) {
        sui::event::emit(RoyaltySplitPaid { nft_id, recipient, amount_mist, epoch });
    }

    public(package) fun emit_listed_for_rent(
        nft_id: address, lender: address, price_per_epoch: u64,
        max_duration: u64, epoch: u64,
    ) {
        sui::event::emit(NFTListedForRent { nft_id, lender, price_per_epoch, max_duration, epoch });
    }

    public(package) fun emit_rented(
        nft_id: address, lender: address, borrower: address,
        start_epoch: u64, end_epoch: u64, total_paid: u64,
    ) {
        sui::event::emit(NFTRented { nft_id, lender, borrower, start_epoch, end_epoch, total_paid });
    }

    public(package) fun emit_rental_ended(
        nft_id: address, lender: address, borrower: address, epoch: u64,
    ) {
        sui::event::emit(NFTRentalEnded { nft_id, lender, borrower, epoch });
    }

    // ── Feature 1: Commit-Reveal emitters ────────────────────────────────────

    public(package) fun emit_mint_committed(
        commitment_id: address, committer: address, epoch: u64,
    ) {
        sui::event::emit(MintCommitted { commitment_id, committer, epoch });
    }

    public(package) fun emit_mint_revealed(
        nft_id: address, token_id: u64, committer: address, random_seed: u256, epoch: u64,
    ) {
        sui::event::emit(MintRevealed { nft_id, token_id, committer, random_seed, epoch });
    }

    // ── Feature 2: Dutch Auction emitters ─────────────────────────────────────

    public(package) fun emit_auction_created(
        auction_id: address, start_price_mist: u64, floor_price_mist: u64,
        start_epoch: u64, decay_epochs: u64, units_available: u64,
    ) {
        sui::event::emit(AuctionCreated {
            auction_id, start_price_mist, floor_price_mist,
            start_epoch, decay_epochs, units_available,
        });
    }

    public(package) fun emit_auction_mint(
        auction_id: address, nft_id: address, price_paid: u64, units_sold_after: u64, epoch: u64,
    ) {
        sui::event::emit(AuctionMint { auction_id, nft_id, price_paid, units_sold_after, epoch });
    }

    public(package) fun emit_auction_settled(
        auction_id: address, final_price: u64, total_raised: u64, epoch: u64,
    ) {
        sui::event::emit(AuctionSettled { auction_id, final_price, total_raised, epoch });
    }

    // ── Feature 3: Phase emitters ─────────────────────────────────────────────

    public(package) fun emit_phase_changed(
        collection_id: address, old_phase: u8, new_phase: u8, changed_by: address, epoch: u64,
    ) {
        sui::event::emit(PhaseChanged { collection_id, old_phase, new_phase, changed_by, epoch });
    }

    public(package) fun emit_allowlist_root_set(
        collection_id: address, updated_by: address, epoch: u64,
    ) {
        sui::event::emit(AllowlistRootSet { collection_id, updated_by, epoch });
    }

    // ── Feature 6: Storage emitter ─────────────────────────────────────────────

    public(package) fun emit_storage_set(nft_id: address, storage_type: u8, epoch: u64) {
        sui::event::emit(StorageSet { nft_id, storage_type, epoch });
    }

    // ── Feature 7: Upgrade / Merge emitters ───────────────────────────────────

    public(package) fun emit_nft_upgraded(
        burned_nft_id: address, upgraded_nft_id: address, trait_key: String,
        old_value: u64, new_value: u64, epoch: u64,
    ) {
        sui::event::emit(NFTUpgraded {
            burned_nft_id, upgraded_nft_id, trait_key, old_value, new_value, epoch,
        });
    }

    public(package) fun emit_nfts_merged(
        source_nft_a: address, source_nft_b: address,
        new_nft_id: address, merge_strategy: u8, epoch: u64,
    ) {
        sui::event::emit(NFTsMerged { source_nft_a, source_nft_b, new_nft_id, merge_strategy, epoch });
    }

    // ── Feature 8: Staking emitters ───────────────────────────────────────────

    public(package) fun emit_nft_staked(nft_id: address, staker: address, stake_epoch: u64) {
        sui::event::emit(NFTStaked { nft_id, staker, stake_epoch });
    }

    public(package) fun emit_nft_unstaked(
        nft_id: address, staker: address, epochs_staked: u64, epoch: u64,
    ) {
        sui::event::emit(NFTUnstaked { nft_id, staker, epochs_staked, epoch });
    }

    public(package) fun emit_rewards_claimed(
        nft_id: address, staker: address, amount_claimed: u64, epoch: u64,
    ) {
        sui::event::emit(RewardsClaimed { nft_id, staker, amount_claimed, epoch });
    }

    public(package) fun emit_reward_rate_updated(
        pool_id: address, old_rate: u64, new_rate: u64, epoch: u64,
    ) {
        sui::event::emit(RewardRateUpdated { pool_id, old_rate, new_rate, epoch });
    }

    public(package) fun emit_pool_status_changed(
        pool_id: address, is_active: bool, epoch: u64,
    ) {
        sui::event::emit(PoolStatusChanged { pool_id, is_active, epoch });
    }

    // ── Marketplace emitters ──────────────────────────────────────────────

    public(package) fun emit_nft_listed_for_sale(
        nft_id: address, seller: address, price_mist: u64,
        expires_at_epoch: u64, epoch: u64,
    ) {
        sui::event::emit(NFTListedForSale { nft_id, seller, price_mist, expires_at_epoch, epoch });
    }

    public(package) fun emit_nft_listing_cancelled(
        nft_id: address, seller: address, epoch: u64,
    ) {
        sui::event::emit(NFTListingCancelled { nft_id, seller, epoch });
    }

    public(package) fun emit_nft_purchased(
        nft_id: address, seller: address, buyer: address,
        price_mist: u64, platform_fee: u64, epoch: u64,
    ) {
        sui::event::emit(NFTPurchased { nft_id, seller, buyer, price_mist, platform_fee, epoch });
    }

    public(package) fun emit_marketplace_fees_withdrawn(
        marketplace_id: address, amount: u64, recipient: address, epoch: u64,
    ) {
        sui::event::emit(MarketplaceFeesWithdrawn { marketplace_id, amount, recipient, epoch });
    }

    // ── Phase 2: Governance — MultiSig Events ─────────────────────────────────

    /// Emitted when a signer creates a new governance proposal.
    public struct MultiSigProposalCreated has copy, drop {
        proposal_id: address,
        proposer:    address,
        epoch:       u64,
    }

    /// Emitted when a signer casts or retracts a vote.
    public struct MultiSigVotedOn has copy, drop {
        proposal_id: address,
        voter:       address,
        approved:    bool,
        vote_count:  u64,
        epoch:       u64,
    }

    /// Emitted when a proposal reaches threshold and is executed.
    public struct MultiSigProposalExecuted has copy, drop {
        proposal_id: address,
        executor:    address,
        epoch:       u64,
    }

    public(package) fun emit_multisig_proposal_created(
        proposal_id: address, proposer: address, epoch: u64,
    ) {
        sui::event::emit(MultiSigProposalCreated { proposal_id, proposer, epoch });
    }

    public(package) fun emit_multisig_voted(
        proposal_id: address, voter: address,
        approved: bool, vote_count: u64, epoch: u64,
    ) {
        sui::event::emit(MultiSigVotedOn { proposal_id, voter, approved, vote_count, epoch });
    }

    public(package) fun emit_multisig_executed(
        proposal_id: address, executor: address, epoch: u64,
    ) {
        sui::event::emit(MultiSigProposalExecuted { proposal_id, executor, epoch });
    }

    // ── Phase 2: Governance — TimeLock Events ─────────────────────────────────

    /// Emitted when admin proposes a parameter change (starts the lock timer).
    public struct ParameterChangeProposed has copy, drop {
        /// ID of the config object being changed (e.g. MintConfig, StakingPool).
        object_id:        address,
        /// Human-readable parameter label (e.g. "mint_fee", "reward_rate").
        param_name:       String,
        execute_after_epoch: u64,
        proposed_by:      address,
        epoch:            u64,
    }

    /// Emitted when the time-lock expires and the change takes effect.
    public struct ParameterChangeExecuted has copy, drop {
        object_id:    address,
        param_name:   String,
        executed_by:  address,
        epoch:        u64,
    }

    /// Emitted when a pending change is cancelled before execution.
    public struct ParameterChangeCanceled has copy, drop {
        object_id:    address,
        param_name:   String,
        canceled_by:  address,
        epoch:        u64,
    }

    public(package) fun emit_param_change_proposed(
        object_id: address, param_name: String,
        execute_after_epoch: u64, proposed_by: address, epoch: u64,
    ) {
        sui::event::emit(ParameterChangeProposed {
            object_id, param_name, execute_after_epoch, proposed_by, epoch,
        });
    }

    public(package) fun emit_param_change_executed(
        object_id: address, param_name: String, executed_by: address, epoch: u64,
    ) {
        sui::event::emit(ParameterChangeExecuted { object_id, param_name, executed_by, epoch });
    }

    public(package) fun emit_param_change_canceled(
        object_id: address, param_name: String, canceled_by: address, epoch: u64,
    ) {
        sui::event::emit(ParameterChangeCanceled { object_id, param_name, canceled_by, epoch });
    }

    // ── Phase 2: Royalty Override Event ───────────────────────────────────────

    /// Emitted when an NFT owner registers a custom royalty split.
    public struct RoyaltySplitOverrideSet has copy, drop {
        nft_id:            address,
        owner:             address,
        num_recipients:    u64,
        epoch:             u64,
    }

    public(package) fun emit_royalty_override_set(
        nft_id: address, owner: address, num_recipients: u64, epoch: u64,
    ) {
        sui::event::emit(RoyaltySplitOverrideSet { nft_id, owner, num_recipients, epoch });
    }

    // ── Phase 2: User Dutch Auction Events ────────────────────────────────────

    /// Emitted when a user creates a secondary-market Dutch auction.
    public struct UserAuctionCreated has copy, drop {
        auction_id:       address,
        seller:           address,
        nft_id:           address,
        start_price_mist: u64,
        floor_price_mist: u64,
        decay_epochs:     u64,
        epoch:            u64,
    }

    /// Emitted when a buyer purchases from a user auction.
    public struct UserAuctionSold has copy, drop {
        auction_id:  address,
        buyer:       address,
        price_paid:  u64,
        epoch:       u64,
    }

    /// Emitted when a seller cancels their user auction.
    public struct UserAuctionCanceled has copy, drop {
        auction_id: address,
        seller:     address,
        epoch:      u64,
    }

    public(package) fun emit_user_auction_created(
        auction_id: address, seller: address, nft_id: address,
        start_price_mist: u64, floor_price_mist: u64, decay_epochs: u64, epoch: u64,
    ) {
        sui::event::emit(UserAuctionCreated {
            auction_id, seller, nft_id, start_price_mist, floor_price_mist, decay_epochs, epoch,
        });
    }

    public(package) fun emit_user_auction_sold(
        auction_id: address, buyer: address, price_paid: u64, epoch: u64,
    ) {
        sui::event::emit(UserAuctionSold { auction_id, buyer, price_paid, epoch });
    }

    public(package) fun emit_user_auction_canceled(
        auction_id: address, seller: address, epoch: u64,
    ) {
        sui::event::emit(UserAuctionCanceled { auction_id, seller, epoch });
    }

    // ── Phase 3: Trait Locking Events ─────────────────────────────────────────

    /// Emitted when a user locks one of their own traits.
    public struct TraitLocked has copy, drop {
        nft_id:      address,
        trait_key:   String,
        locked_by:   address,
        unlock_after_epoch: u64,
        epoch:       u64,
    }

    /// Emitted when a user unlocks a previously locked trait.
    public struct TraitUnlocked has copy, drop {
        nft_id:    address,
        trait_key: String,
        unlocked_by: address,
        epoch:     u64,
    }

    public(package) fun emit_trait_locked(
        nft_id: address, trait_key: String,
        locked_by: address, unlock_after_epoch: u64, epoch: u64,
    ) {
        sui::event::emit(TraitLocked { nft_id, trait_key, locked_by, unlock_after_epoch, epoch });
    }

    public(package) fun emit_trait_unlocked(
        nft_id: address, trait_key: String, unlocked_by: address, epoch: u64,
    ) {
        sui::event::emit(TraitUnlocked { nft_id, trait_key, unlocked_by, epoch });
    }
}
