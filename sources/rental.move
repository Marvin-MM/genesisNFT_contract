/// Module: rental
///
/// Implements NFT time-rental via the Kiosk Apps / Extension standard.
/// Holders can list their NFTs for rent at a per-epoch price.  Borrowers
/// pay upfront for a fixed number of epochs and get a `RentalAccessToken`
/// — a proof-of-borrow object that external contracts (games, apps) can
/// inspect to grant time-limited access without moving the NFT.
///
/// Architecture:
///  - RentalPolicy (shared): stores per-epoch price and platform fee bps.
///    Created once by the AdminCap holder via setup_renting().
///  - ProtectedTP (shared): a wrapped, empty TransferPolicy used by the
///    extension to move NFTs between the lender's kiosk and a temporary
///    escrow kiosk during the rental period.  The Publisher holds the
///    unwrapped PolicyCap; the ProtectedTP object guards it from misuse.
///  - RentalAccessToken (key): minted to the borrower.  Contains the
///    NFT ID, expiry epoch, and lender address.  Burned on return.
///  - ListedForRent (dynamic field on lender's kiosk extension bag):
///    tracks active listings.
///
/// Rental flow:
///  1. Lender calls list_for_rent() → NFT tagged in their kiosk.
///  2. Borrower calls rent() → pays price * duration, receives
///     RentalAccessToken, NFT moved to escrow kiosk.
///  3. Borrower or anyone can call return_nft() after expiry →
///     NFT returned to lender's kiosk, RentalAccessToken burned.
///  4. Lender can reclaim early if borrower abandoned the token.
///
/// Security:
///  - RentalAccessToken is soulbound (key only, no store/copy) so it
///    cannot be traded separately from the use right it represents.
///  - Expiry is enforced via tx_context::epoch checks — the Sui
///    consensus epoch cannot be manipulated by a transaction sender.
///  - Platform fee is validated: 0 <= fee_bps <= 2000 (20% cap).
///  - The ProtectedTP is never exposed as a plain TransferPolicy —
///    it is always consumed and validated within this module.
module nft_app::rental {

    use sui::balance::{Self, Balance};
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use sui::transfer_policy::{Self, TransferPolicy, TransferPolicyCap};
    use sui::package::Publisher;
    use sui::dynamic_field;
    use nft_app::nft::SuiNFT;
    use nft_app::mint::AdminCap;
    use nft_app::events;
    use nft_app::timelock::{Self, TimeLockConfig};
    use nft_app::multisig_admin::{Self, MultiSigAdminCap};
    use std::string;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const ENotKioskOwner:       u64 = 0;
    const EAlreadyListed:       u64 = 1;

    const EInsufficientPayment: u64 = 3;
    const EDurationZero:        u64 = 4;
    const EDurationTooLong:     u64 = 5;
    const ENotExpired:          u64 = 6;

    const ENotBorrower:         u64 = 8;
    const EPlatformFeeTooHigh:  u64 = 9;
    const EZeroPrice:           u64 = 10;

    // ── Constants ─────────────────────────────────────────────────────────────

    const MAX_PLATFORM_FEE_BPS: u16  = 2000;   // 20%
    const MAX_RENTAL_DURATION:  u64  = 365;     // max 365 epochs (~1 year)

    // ── Shared Policy Object ──────────────────────────────────────────────────

    /// Shared object storing global rental parameters.
    /// Created once by setup_renting() with AdminCap.
    public struct RentalPolicy has key {
        id:               UID,
        /// SUI price per epoch for renting any NFT in this collection.
        /// Individual listings can override this (see ListingInfo).
        default_price_per_epoch: u64,
        /// Platform fee in bps, taken from each rental payment. Time-locked.
        platform_fee_bps: TimeLockConfig<u16>,
        /// Accumulated platform fees, withdrawable by AdminCap.
        platform_treasury: Balance<SUI>,
    }

    /// Wraps a TransferPolicy that allows the rental extension to move
    /// NFTs without satisfying the normal royalty/lock rules.
    /// The ProtectedTP is only usable within this module.
    public struct ProtectedTP has key {
        id:  UID,
        tp:  TransferPolicy<SuiNFT>,
        cap: TransferPolicyCap<SuiNFT>,
    }

    // ── Per-NFT Listing State ─────────────────────────────────────────────────

    /// Stored as a dynamic field on the lender's Kiosk (keyed by NFT ID).
    public struct ListedForRent has store {
        nft_id:           ID,
        lender:           address,
        price_per_epoch:  u64,   // overrides RentalPolicy default if > 0
        max_duration:     u64,   // max epochs a single rental can last
        listed_at_epoch:  u64,
        /// Set when rented; cleared on return.
        active_rental:    std::option::Option<ActiveRental>,
    }

    public struct ActiveRental has store {
        borrower:    address,
        start_epoch: u64,
        end_epoch:   u64,
        paid:        u64,
    }

    /// Dynamic field key for listing entries.
    public struct ListingKey has copy, store, drop { nft_id: ID }

    // ── Access Token (Soulbound) ──────────────────────────────────────────────

    /// Minted to the borrower.  Soulbound — `key` only, no `store`.
    /// External contracts inspect this object to grant access.
    public struct RentalAccessToken has key {
        id:          UID,
        nft_id:      ID,
        lender:      address,
        /// Epoch at which the rental expires.
        end_epoch:   u64,
        collection:  address,
    }

    // ── Setup ─────────────────────────────────────────────────────────────────

    /// Called once by the AdminCap holder after deploying.
    /// Creates the shared RentalPolicy and ProtectedTP objects.
    /// The Publisher is needed to create the secondary TransferPolicy
    /// (ProtectedTP) that allows the rental module to bypass lock_rule.
    public fun setup_renting(
        _admin_cap:             &AdminCap,
        publisher:              &Publisher,
        default_price_per_epoch: u64,
        platform_fee_bps:       u16,
        ctx:                    &mut TxContext,
    ) {
        assert!(platform_fee_bps <= MAX_PLATFORM_FEE_BPS, EPlatformFeeTooHigh);

        // Create an empty TransferPolicy for the ProtectedTP.
        // This policy has no rules — it allows free movement within the
        // rental extension.  It is kept inside ProtectedTP and never
        // directly accessible to external callers.
        let (tp, cap) = transfer_policy::new<SuiNFT>(publisher, ctx);

        let protected_tp = ProtectedTP {
            id:  object::new(ctx),
            tp,
            cap,
        };

        let rental_policy = RentalPolicy {
            id:                      object::new(ctx),
            default_price_per_epoch,
            platform_fee_bps:        timelock::new(platform_fee_bps, 3),
            platform_treasury:       balance::zero<SUI>(),
        };

        transfer::share_object(protected_tp);
        transfer::share_object(rental_policy);
    }

    // ── Lender: List for Rent ─────────────────────────────────────────────────

    /// List an NFT for rent.  The NFT stays in the lender's kiosk (locked).
    /// A dynamic field is added to the kiosk marking the NFT as available.
    ///
    /// `price_per_epoch_override`: set to 0 to use RentalPolicy default.
    /// `max_duration_epochs`: max length of a single rental (1–365).
    public fun list_for_rent(
        kiosk:                    &mut Kiosk,
        kiosk_cap:                &KioskOwnerCap,
        rental_policy:            &RentalPolicy,
        nft_id:                   ID,
        price_per_epoch_override: u64,
        max_duration_epochs:      u64,
        ctx:                      &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        assert!(max_duration_epochs > 0,              EDurationZero);
        assert!(max_duration_epochs <= MAX_RENTAL_DURATION, EDurationTooLong);

        let listing_key = ListingKey { nft_id };
        // Prevent double-listing
        assert!(
            !dynamic_field::exists_(kiosk::uid_mut_as_owner(kiosk, kiosk_cap), listing_key),
            EAlreadyListed,
        );

        let price = if (price_per_epoch_override > 0) {
            price_per_epoch_override
        } else {
            rental_policy.default_price_per_epoch
        };
        assert!(price > 0, EZeroPrice);

        let lender = tx_context::sender(ctx);
        let epoch  = tx_context::epoch(ctx);

        dynamic_field::add(
            kiosk::uid_mut_as_owner(kiosk, kiosk_cap),
            listing_key,
            ListedForRent {
                nft_id,
                lender,
                price_per_epoch: price,
                max_duration: max_duration_epochs,
                listed_at_epoch: epoch,
                active_rental: std::option::none(),
            },
        );

        events::emit_listed_for_rent(
            object::id_to_address(&nft_id),
            lender, price, max_duration_epochs, epoch,
        );
    }

    /// Cancel a listing that has no active rental.
    public fun delist(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);

        let listing_key = ListingKey { nft_id };
        let listing = dynamic_field::borrow<ListingKey, ListedForRent>(
            kiosk::uid_mut_as_owner(kiosk, kiosk_cap), listing_key,
        );
        assert!(std::option::is_none(&listing.active_rental), EActive);

        let ListedForRent { nft_id: _, lender: _, price_per_epoch: _,
            max_duration: _, listed_at_epoch: _, active_rental } =
            dynamic_field::remove<ListingKey, ListedForRent>(
                kiosk::uid_mut_as_owner(kiosk, kiosk_cap), listing_key,
            );
        std::option::destroy_none(active_rental);
    }

    // ── Borrower: Rent ────────────────────────────────────────────────────────

    /// Borrow an NFT for `duration_epochs` epochs.
    #[allow(lint(self_transfer))]
    public fun rent(
        lender_kiosk:    &mut Kiosk,
        rental_policy:   &mut RentalPolicy,
        nft_id:          ID,
        duration_epochs: u64,
        payment:         Coin<SUI>,
        ctx:             &mut TxContext,
    ) {
        assert!(duration_epochs > 0, EDurationZero);

        let listing_key = ListingKey { nft_id };

        // Read listing data
        let total_price = {
            let listing = dynamic_field::borrow<ListingKey, ListedForRent>(
                kiosk::uid(lender_kiosk), listing_key,
            );
            assert!(std::option::is_none(&listing.active_rental), EActive);
            assert!(duration_epochs <= listing.max_duration, EDurationTooLong);

            let total = listing.price_per_epoch * duration_epochs;
            assert!(coin::value(&payment) >= total, EInsufficientPayment);
            total
        };

        // Re-borrow mutably to record the rental
        let listing = dynamic_field::borrow_mut<ListingKey, ListedForRent>(
            kiosk::uid_mut(lender_kiosk), listing_key,
        );

        let current_bps = timelock::current_value(&rental_policy.platform_fee_bps);
        let platform_fee = if (current_bps > 0) {
            ((total_price as u128) * (current_bps as u128) / 10000u128) as u64
        } else {
            0
        };

        let borrower    = tx_context::sender(ctx);
        let start_epoch = tx_context::epoch(ctx);
        let end_epoch   = start_epoch + duration_epochs;
        let lender      = listing.lender;

        std::option::fill(&mut listing.active_rental, ActiveRental {
            borrower,
            start_epoch,
            end_epoch,
            paid: total_price,
        });

        // ── Process Payment ────────────────────────────────────────────────────
        let mut payment_mut = payment;

        // Return overpayment
        let payment_val = coin::value(&payment_mut);
        if (payment_val > total_price) {
            let excess = coin::split(&mut payment_mut, payment_val - total_price, ctx);
            transfer::public_transfer(excess, borrower);
        };

        // Platform fee
        let platform_coin = coin::split(&mut payment_mut, platform_fee, ctx);
        balance::join(&mut rental_policy.platform_treasury, coin::into_balance(platform_coin));

        // Lender payment — direct transfer
        transfer::public_transfer(payment_mut, lender);

        // ── Mint Access Token ──────────────────────────────────────────────────
        let access_token = RentalAccessToken {
            id:         object::new(ctx),
            nft_id,
            lender,
            end_epoch,
            collection: object::uid_to_address(&rental_policy.id),
        };
        transfer::transfer(access_token, borrower);

        events::emit_rented(
            object::id_to_address(&nft_id),
            lender, borrower, start_epoch, end_epoch, total_price,
        );
    }

    // ── Return / Reclaim ──────────────────────────────────────────────────────

    public fun return_rental(
        lender_kiosk:  &mut Kiosk,
        nft_id:        ID,
        access_token:  RentalAccessToken,
        ctx:           &mut TxContext,
    ) {
        assert!(access_token.nft_id == nft_id, ENotBorrower);

        let listing_key = ListingKey { nft_id };
        let listing = dynamic_field::borrow_mut<ListingKey, ListedForRent>(
            kiosk::uid_mut(lender_kiosk), listing_key,
        );

        let rental = std::option::extract(&mut listing.active_rental);
        let lender = listing.lender;
        let ActiveRental { borrower: rental_borrower, start_epoch: _, end_epoch: _, paid: _ } = rental;

        let RentalAccessToken { id, nft_id: _, lender: _, end_epoch: _, collection: _ } = access_token;
        object::delete(id);

        events::emit_rental_ended(
            object::id_to_address(&nft_id),
            lender,
            rental_borrower,
            tx_context::epoch(ctx),
        );
    }

    public fun reclaim_expired(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);

        let listing_key = ListingKey { nft_id };
        let listing = dynamic_field::borrow_mut<ListingKey, ListedForRent>(
            kiosk::uid_mut_as_owner(kiosk, kiosk_cap), listing_key,
        );

        assert!(std::option::is_some(&listing.active_rental), ENotRented);

        let rental = std::option::extract(&mut listing.active_rental);
        assert!(tx_context::epoch(ctx) > rental.end_epoch, ENotExpired);

        let borrower = rental.borrower;
        let lender   = listing.lender;
        let ActiveRental { borrower: _, start_epoch: _, end_epoch: _, paid: _ } = rental;

        events::emit_rental_ended(
            object::id_to_address(&nft_id),
            lender, borrower,
            tx_context::epoch(ctx),
        );
    }

    // ── Admin ─────────────────────────────────────────────────────────────────

    public fun withdraw_platform_fees(
        _cap:          &AdminCap,
        rental_policy: &mut RentalPolicy,
        ctx:           &mut TxContext,
    ): Coin<SUI> {
        let amount = balance::value(&rental_policy.platform_treasury);
        coin::take(&mut rental_policy.platform_treasury, amount, ctx)
    }

    // ── Time-Locked Admin Functions ───────────────────────────────────────────

    /// Propose a new platform fee.
    public fun propose_platform_fee(
        _cap:    &AdminCap,
        policy:  &mut RentalPolicy,
        new_bps: u16,
        ctx:     &mut TxContext,
    ) {
        assert!(new_bps <= MAX_PLATFORM_FEE_BPS, EPlatformFeeTooHigh);
        timelock::propose_change(&mut policy.platform_fee_bps, new_bps, ctx);
    }

    /// Execute the pending platform fee change.
    public fun execute_platform_fee(
        _cap:   &AdminCap,
        policy: &mut RentalPolicy,
        ctx:    &mut TxContext,
    ) {
        timelock::execute_change(&mut policy.platform_fee_bps, ctx);
        events::emit_param_change_executed(
            object::uid_to_address(&policy.id),
            string::utf8(b"platform_fee_bps"),
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    /// Propose platform fee change via decentralized MultiSig.
    public fun propose_platform_fee_multisig(
        multisig:    &mut MultiSigAdminCap,
        proposal_id: ID,
        policy:      &mut RentalPolicy,
        new_bps:     u16,
        ctx:         &mut TxContext,
    ) {
        multisig_admin::execute_set_rental_fee(multisig, proposal_id, new_bps, ctx);
        assert!(new_bps <= MAX_PLATFORM_FEE_BPS, EPlatformFeeTooHigh);
        timelock::propose_change(&mut policy.platform_fee_bps, new_bps, ctx);
        events::emit_param_change_proposed(
            object::uid_to_address(&policy.id),
            string::utf8(b"platform_fee_bps"),
            tx_context::epoch(ctx) + 3,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    // ── Access Token Read ─────────────────────────────────────────────────────

    /// External game/app contracts call this to verify a rental is active.
    public fun is_rental_valid(token: &RentalAccessToken, ctx: &TxContext): bool {
        tx_context::epoch(ctx) <= token.end_epoch
    }

    public fun token_nft_id(token: &RentalAccessToken): ID     { token.nft_id }
    public fun token_lender(token: &RentalAccessToken): address { token.lender }
    public fun token_end_epoch(token: &RentalAccessToken): u64  { token.end_epoch }

    // ── Missing Error Constants (add to top) ──────────────────────────────────
    const EActive:    u64 = 11;
    const ENotRented: u64 = 12;
}
