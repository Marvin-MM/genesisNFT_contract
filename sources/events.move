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
}
