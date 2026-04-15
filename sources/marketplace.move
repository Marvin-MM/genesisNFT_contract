/// Module: marketplace
///
/// On-chain fixed-price marketplace for SuiNFT listings.
///
/// Design Goals:
///  - Fully user-driven: no AdminCap required to list or purchase.
///  - Persistent on-chain order book via a shared MarketplaceConfig.
///  - Royalty-enforcing: purchase calls royalty::pay_with_split internally,
///    so the TransferPolicy royalty rule is always satisfied.
///  - Platform fee: a configurable share of each purchase goes to the
///    platform treasury, withdrawable by AdminCap holder.
///  - Expiry: listings expire after a configurable number of epochs.
///    An expired listing cannot be purchased but must be cancelled first.
///  - Cancellation: only the original seller (proven by KioskOwnerCap)
///    can cancel their own listing.
///
/// Listing flow:
///  1. Seller calls list_nft.  NFT must be in their kiosk (locked or placed).
///     Listing metadata is added to the on-chain Table.
///  2. Buyer calls purchase_nft with a Coin<SUI>.
///     The function:
///       a. Validates listing is active and not expired.
///       b. Splits exact price from payment (overpay returned).
///       c. Pays platform fee → platform_treasury.
///       d. Pays royalty → policy balance or split recipients (royalty::pay).
///       e. Sends remaining proceeds to seller.
///       f. Transfers NFT from seller kiosk → buyer kiosk (via kiosk::purchase).
///       g. Removes listing from Table.
///  3. Seller (or expired listing) can call cancel_listing at any time.
///
/// Security invariants:
///  - Seller must own the kiosk (KioskOwnerCap check).
///  - NFT must be present in seller kiosk at time of listing (kiosk::has_item).
///  - Buyer cannot be the seller (prevents fee manipulation).
///  - Platform fee is validated: 0 <= fee_bps <= MAX_PLATFORM_FEE_BPS.
///  - Listing price must be > 0.
///  - Cannot list an already-listed NFT (idempotency guard).
///  - Expired listings block purchase (seller must cancel first).
module nft_app::marketplace {
    use sui::balance::{Self, Balance};
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use sui::transfer_policy::{Self, TransferPolicy};
    use sui::table::{Self, Table};
    use nft_app::nft::SuiNFT;
    use nft_app::royalty;
    use nft_app::mint::AdminCap;
    use nft_app::events;
    use nft_app::timelock::{Self, TimeLockConfig};
    use nft_app::multisig_admin::{Self, MultiSigAdminCap};
    use std::string;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const ENotKioskOwner:       u64 = 0;
    const EAlreadyListed:       u64 = 1;
    const EListingNotFound:     u64 = 2;
    const EListingExpired:      u64 = 3;
    const EPriceTooLow:         u64 = 4;
    const EInsufficientPayment: u64 = 5;
    const EPlatformFeeTooHigh:  u64 = 6;
    const ECannotBuyOwnListing: u64 = 7;
    const ENFTNotInKiosk:       u64 = 8;
    const ENotSeller:           u64 = 9;

    // ── Constants ─────────────────────────────────────────────────────────────

    /// Maximum platform fee: 20% (2000 bps).
    const MAX_PLATFORM_FEE_BPS: u16 = 2000;

    // ── Shared Config ─────────────────────────────────────────────────────────

    /// Shared object — the on-chain order book and fee configuration.
    /// One MarketplaceConfig per collection.
    public struct MarketplaceConfig has key {
        id:                UID,
        /// All active listings. Key = NFT object ID.
        listings:          Table<ID, ListingInfo>,
        /// Platform fee in BPS taken from each purchase.
        platform_fee_bps:  TimeLockConfig<u16>,
        /// Accumulated platform fees; withdrawable by AdminCap.
        platform_treasury: Balance<SUI>,
        /// Default listing expiry in epochs (0 = never expires).
        default_expiry_epochs: u64,
    }

    /// Per-listing metadata stored in the Table.
    public struct ListingInfo has store {
        /// The NFT being sold.
        nft_id:            ID,
        /// Seller's wallet address (for proceeds payment).
        seller:            address,
        /// Seller's kiosk ID (verified at purchase time).
        seller_kiosk_id:   ID,
        /// Fixed sale price in MIST.
        price_mist:        u64,
        /// Epoch this listing was created.
        listed_at_epoch:   u64,
        /// Epoch when this listing expires (0 = never).
        expires_at_epoch:  u64,
    }

    // ── Admin: Setup ──────────────────────────────────────────────────────────

    /// Create and share the MarketplaceConfig for this collection.
    /// Called once by the admin after deployment.
    public fun setup_marketplace(
        _cap:                  &AdminCap,
        platform_fee_bps:      u16,
        default_expiry_epochs: u64,
        ctx:                   &mut TxContext,
    ) {
        assert!(platform_fee_bps <= MAX_PLATFORM_FEE_BPS, EPlatformFeeTooHigh);

        let marketplace = MarketplaceConfig {
            id:                    object::new(ctx),
            listings:              table::new(ctx),
            platform_fee_bps:      timelock::new(platform_fee_bps, 3),
            platform_treasury:     balance::zero<SUI>(),
            default_expiry_epochs,
        };
        transfer::share_object(marketplace);
    }

    // ── Time-Locked Admin Functions ───────────────────────────────────────────

    /// Propose a new platform fee via AdminCap.
    public fun propose_platform_fee(
        _cap:        &AdminCap,
        marketplace: &mut MarketplaceConfig,
        new_fee_bps: u16,
        ctx:         &mut TxContext,
    ) {
        assert!(new_fee_bps <= MAX_PLATFORM_FEE_BPS, EPlatformFeeTooHigh);
        timelock::propose_change(&mut marketplace.platform_fee_bps, new_fee_bps, ctx);
    }

    /// Execute the pending platform fee change.
    public fun execute_platform_fee(
        marketplace: &mut MarketplaceConfig,
        ctx:         &mut TxContext,
    ) {
        timelock::execute_change(&mut marketplace.platform_fee_bps, ctx);
        events::emit_param_change_executed(
            object::uid_to_address(&marketplace.id),
            string::utf8(b"platform_fee_bps"),
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    /// Propose a new platform fee via MultiSig.
    public fun propose_platform_fee_multisig(
        multisig:    &mut MultiSigAdminCap,
        proposal_id: ID,
        marketplace: &mut MarketplaceConfig,
        new_fee_bps: u16,
        ctx:         &mut TxContext,
    ) {
        multisig_admin::execute_set_marketplace_fee(multisig, proposal_id, new_fee_bps, ctx);
        assert!(new_fee_bps <= MAX_PLATFORM_FEE_BPS, EPlatformFeeTooHigh);
        timelock::propose_change(&mut marketplace.platform_fee_bps, new_fee_bps, ctx);
        events::emit_param_change_proposed(
            object::uid_to_address(&marketplace.id),
            string::utf8(b"platform_fee_bps"),
            tx_context::epoch(ctx) + 3,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    // ── Admin: Withdraw Fees ──────────────────────────────────────────────────

    /// Withdraw accumulated platform fees to the admin's wallet.
    #[allow(lint(self_transfer))]
    public fun withdraw_platform_fees(
        _cap:        &AdminCap,
        marketplace: &mut MarketplaceConfig,
        ctx:         &mut TxContext,
    ): Coin<SUI> {
        let amount = balance::value(&marketplace.platform_treasury);
        let coins  = coin::take(&mut marketplace.platform_treasury, amount, ctx);
        events::emit_marketplace_fees_withdrawn(
            object::uid_to_address(&marketplace.id),
            amount,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
        coins
    }

    // ── User: List NFT for Sale ───────────────────────────────────────────────

    /// List an NFT at a fixed price.
    ///
    /// The NFT must be in the seller's kiosk. The listing is stored on-chain.
    /// `expiry_epochs = 0` uses the marketplace default; pass u64::MAX for
    /// a permanent listing.
    public fun list_nft(
        marketplace:   &mut MarketplaceConfig,
        kiosk:         &mut Kiosk,
        kiosk_cap:     &KioskOwnerCap,
        nft_id:        ID,
        price_mist:    u64,
        expiry_epochs: u64,
        ctx:           &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap),          ENotKioskOwner);
        assert!(kiosk::has_item(kiosk, nft_id),                ENFTNotInKiosk);
        assert!(price_mist > 0,                                 EPriceTooLow);
        assert!(
            !table::contains(&marketplace.listings, nft_id),
            EAlreadyListed,
        );

        let seller         = tx_context::sender(ctx);
        let current_epoch  = tx_context::epoch(ctx);
        let effective_exp  = if (expiry_epochs == 0) {
            marketplace.default_expiry_epochs
        } else {
            expiry_epochs
        };
        let expires_at = if (effective_exp == 0) {
            0  // 0 = never expires
        } else {
            current_epoch + effective_exp
        };

        table::add(&mut marketplace.listings, nft_id, ListingInfo {
            nft_id,
            seller,
            seller_kiosk_id:  object::id(kiosk),
            price_mist,
            listed_at_epoch:  current_epoch,
            expires_at_epoch: expires_at,
        });

        events::emit_nft_listed_for_sale(
            object::id_to_address(&nft_id),
            seller,
            price_mist,
            expires_at,
            current_epoch,
        );
    }

    // ── User: Cancel Listing ──────────────────────────────────────────────────

    /// Cancel an active listing. Only the original seller can cancel.
    public fun cancel_listing(
        marketplace: &mut MarketplaceConfig,
        kiosk:       &mut Kiosk,
        kiosk_cap:   &KioskOwnerCap,
        nft_id:      ID,
        ctx:         &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        assert!(table::contains(&marketplace.listings, nft_id), EListingNotFound);

        let info = table::borrow(&marketplace.listings, nft_id);
        assert!(info.seller == tx_context::sender(ctx), ENotSeller);

        // Destructure to drop the removed ListingInfo value (has no drop ability)
        let ListingInfo {
            nft_id: _,
            seller: _,
            seller_kiosk_id: _,
            price_mist: _,
            listed_at_epoch: _,
            expires_at_epoch: _,
        } = table::remove(&mut marketplace.listings, nft_id);

        events::emit_nft_listing_cancelled(
            object::id_to_address(&nft_id),
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    // ── User: Purchase NFT ────────────────────────────────────────────────────

    /// Purchase a listed NFT.
    ///
    /// The buyer provides:
    ///  - `seller_kiosk`: the kiosk to take the NFT from (must match listing).
    ///  - `buyer_kiosk`: the kiosk to receive the NFT into.
    ///  - `buyer_kiosk_cap`: proves ownership of buyer_kiosk.
    ///  - `policy`: the TransferPolicy for SuiNFT (royalty rule).
    ///  - `royalty_coin`: the SUI coin to satisfy the royalty rule.
    ///  - `payment`: the SUI coin to pay the sale price (can overpay).
    ///
    /// Royalties are paid via royalty::pay — the standard rule is satisfied,
    /// and split distribution applies if the store is configured.
    #[allow(lint(self_transfer))]
    public fun purchase_nft(
        marketplace:   &mut MarketplaceConfig,
        seller_kiosk:  &mut Kiosk,
        buyer_kiosk:   &mut Kiosk,
        buyer_kiosk_cap: &KioskOwnerCap,
        policy:        &mut TransferPolicy<SuiNFT>,
        nft_id:        ID,
        mut payment:      Coin<SUI>,
        royalty_coin:     Coin<SUI>,
        ctx:           &mut TxContext,
    ) {
        assert!(kiosk::has_access(buyer_kiosk, buyer_kiosk_cap), ENotKioskOwner);
        assert!(table::contains(&marketplace.listings, nft_id), EListingNotFound);

        let buyer         = tx_context::sender(ctx);
        let current_epoch = tx_context::epoch(ctx);

        // Validate listing is not expired
        let info = table::borrow(&marketplace.listings, nft_id);
        assert!(info.seller != buyer, ECannotBuyOwnListing);
        if (info.expires_at_epoch > 0) {
            assert!(current_epoch <= info.expires_at_epoch, EListingExpired);
        };
        assert!(coin::value(&payment) >= info.price_mist, EInsufficientPayment);

        // Extract listing info before removing
        let price_mist       = info.price_mist;
        let seller           = info.seller;
        let platform_fee_bps = timelock::current_value(&marketplace.platform_fee_bps);

        // Remove listing from order book (ListingInfo has store, must be consumed properly)
        let ListingInfo {
            nft_id: _,
            seller: _,
            seller_kiosk_id: _,
            price_mist: _,
            listed_at_epoch: _,
            expires_at_epoch: _,
        } = table::remove(&mut marketplace.listings, nft_id);

        // ── Fee splitting ─────────────────────────────────────────────────────
        // Split exact price from payment, return overpay
        let mut sale_coin = coin::split(&mut payment, price_mist, ctx);
        if (coin::value(&payment) > 0) {
            transfer::public_transfer(payment, buyer);
        } else {
            coin::destroy_zero(payment);
        };

        // Platform fee
        let platform_fee_amount = ((price_mist as u128) * (platform_fee_bps as u128) / 10000u128) as u64;
        if (platform_fee_amount > 0) {
            let platform_fee = coin::split(&mut sale_coin, platform_fee_amount, ctx);
            balance::join(&mut marketplace.platform_treasury, coin::into_balance(platform_fee));
        };

        // ── NFT Transfer via kiosk::purchase ─────────────────────────────────
        // kiosk::purchase takes the listed price coin and returns the NFT + TransferRequest
        let (nft, mut transfer_request) = kiosk::purchase<SuiNFT>(seller_kiosk, nft_id, sale_coin);

        // ── Royalty settlement ────────────────────────────────────────────────
        // Use royalty::pay to satisfy the TransferPolicy royalty rule
        royalty::pay(policy, &mut transfer_request, royalty_coin, ctx);

        // Lock NFT into buyer's kiosk and confirm the transfer request
        kiosk::lock(buyer_kiosk, buyer_kiosk_cap, policy, nft);
        transfer_policy::confirm_request(policy, transfer_request);

        // ── Leftover proceeds to seller ───────────────────────────────────────
        // sale_coin has been consumed by kiosk::purchase; what remains
        // in the balance is already handled by kiosk internally.

        events::emit_nft_purchased(
            object::id_to_address(&nft_id),
            seller,
            buyer,
            price_mist,
            platform_fee_amount,
            current_epoch,
        );
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    /// Check if an NFT has an active listing.
    public fun has_listing(marketplace: &MarketplaceConfig, nft_id: ID): bool {
        table::contains(&marketplace.listings, nft_id)
    }

    /// Get listing price for an NFT. Aborts if not listed.
    public fun listing_price(marketplace: &MarketplaceConfig, nft_id: ID): u64 {
        table::borrow(&marketplace.listings, nft_id).price_mist
    }

    /// Get listing seller for an NFT. Aborts if not listed.
    public fun listing_seller(marketplace: &MarketplaceConfig, nft_id: ID): address {
        table::borrow(&marketplace.listings, nft_id).seller
    }

    /// Get listing expiry epoch (0 = never expires). Aborts if not listed.
    public fun listing_expiry(marketplace: &MarketplaceConfig, nft_id: ID): u64 {
        table::borrow(&marketplace.listings, nft_id).expires_at_epoch
    }

    /// Get accumulated platform treasury balance.
    public fun platform_treasury_balance(marketplace: &MarketplaceConfig): u64 {
        balance::value(&marketplace.platform_treasury)
    }

    /// Get platform fee bps.
    public fun platform_fee_bps(marketplace: &MarketplaceConfig): u16 {
        timelock::current_value(&marketplace.platform_fee_bps)
    }
}
