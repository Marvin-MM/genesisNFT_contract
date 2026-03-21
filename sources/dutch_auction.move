/// Module: dutch_auction
///
/// Feature 2 — Dutch Auction Minting.
///
/// Provides a price-discovery minting mechanism where the price decays
/// linearly from start_price to floor_price over decay_epochs epochs.
/// Multiple independent auctions can be run concurrently (e.g., one for
/// an allowlist phase at a different curve, one for public).
///
/// The current price is a pure function of on-chain state — no oracle needed.
/// TypeScript clients can call devInspect on current_price() before minting.
///
/// Security invariants:
///  - floor_price > 0 to prevent free minting.
///  - floor_price < start_price (otherwise the auction is pointless).
///  - units_available checked against MintConfig capacity at creation.
///  - When settled (units_sold == units_available), further mints abort.
///  - Price cannot go below floor_price (linear decay is clamped).
///  - Overpayment is always returned to sender atomically.
///  - Revenue routes to MintConfig.treasury (not the auction object).
module nft_app::dutch_auction {
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use sui::kiosk::{Kiosk, KioskOwnerCap};
    use sui::transfer_policy::TransferPolicy;
    use nft_app::nft::SuiNFT;
    use nft_app::mint::{Self, MintConfig, AdminCap};
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const EAuctionSettled:      u64 = 0;  // all units sold
    const EInsufficientPayment: u64 = 1;
    const EInvalidPrice:        u64 = 2;  // floor >= start, or floor == 0
    const EZeroDecayEpochs:     u64 = 3;
    const EZeroUnits:           u64 = 4;
    const EUnitsExceedSupply:   u64 = 5;  // auction units > remaining supply

    // ── Shared Auction Object ─────────────────────────────────────────────────

    /// Shared object representing one Dutch auction instance.
    /// Multiple auctions can coexist — each mints from the same MintConfig
    /// supply pool.
    public struct DutchAuction has key {
        id:                UID,
        /// ID of the MintConfig this auction draws from.
        collection_id:     ID,
        /// Opening price in MIST.
        start_price_mist:  u64,
        /// Price floor in MIST — the auction never goes below this.
        floor_price_mist:  u64,
        /// Epoch at which the auction started.
        start_epoch:       u64,
        /// Number of epochs over which price decays from start to floor.
        decay_epochs:      u64,
        /// Total units available through this auction.
        units_available:   u64,
        /// Monotonically increasing counter of units sold.
        units_sold:        u64,
        /// True once all units are sold.
        settled:           bool,
        /// Total MIST collected by this auction (informational).
        total_raised:      u64,
    }

    // ── Admin: Create Auction ─────────────────────────────────────────────────

    /// Create and share a new DutchAuction.
    ///
    /// `units` must not exceed MintConfig's remaining supply (max_supply - minted_count).
    /// Multiple auctions can be created; their units are drawn from the same pool
    /// so the admin must ensure sum of auction units <= remaining supply.
    public fun create_auction(
        _cap:              &AdminCap,
        config:            &MintConfig,
        start_price_mist:  u64,
        floor_price_mist:  u64,
        decay_epochs:      u64,
        units:             u64,
        ctx:               &mut TxContext,
    ) {
        assert!(floor_price_mist > 0,                           EInvalidPrice);
        assert!(start_price_mist > floor_price_mist,            EInvalidPrice);
        assert!(decay_epochs > 0,                               EZeroDecayEpochs);
        assert!(units > 0,                                      EZeroUnits);
        assert!(
            units <= mint::max_supply(config) - mint::minted_count(config),
            EUnitsExceedSupply,
        );

        let start_epoch = tx_context::epoch(ctx);
        let auction_id_addr: address;

        let auction = DutchAuction {
            id:               object::new(ctx),
            collection_id:    object::id(config),
            start_price_mist,
            floor_price_mist,
            start_epoch,
            decay_epochs,
            units_available:  units,
            units_sold:       0,
            settled:          false,
            total_raised:     0,
        };

        auction_id_addr = object::uid_to_address(&auction.id);
        events::emit_auction_created(
            auction_id_addr,
            start_price_mist,
            floor_price_mist,
            start_epoch,
            decay_epochs,
            units,
        );

        transfer::share_object(auction);
    }

    // ── Price Calculation ─────────────────────────────────────────────────────

    /// Calculate the current price for this auction.
    ///
    /// Price decays linearly from start_price to floor_price over decay_epochs.
    /// After decay_epochs have passed, price stays at floor_price.
    /// This function is `public` so TypeScript clients can call devInspect.
    public fun current_price(auction: &DutchAuction, ctx: &TxContext): u64 {
        let now = tx_context::epoch(ctx);
        if (now <= auction.start_epoch) return auction.start_price_mist;

        let elapsed = now - auction.start_epoch;
        if (elapsed >= auction.decay_epochs) return auction.floor_price_mist;

        // Linear interpolation using u128 to avoid overflow:
        // price = start - (start - floor) * elapsed / decay_epochs
        let start  = auction.start_price_mist as u128;
        let floor  = auction.floor_price_mist  as u128;
        let range  = start - floor;
        let decay  = auction.decay_epochs       as u128;
        let elap   = elapsed                    as u128;

        let discount = (range * elap) / decay;
        (start - discount) as u64
    }

    // ── Mint via Auction ──────────────────────────────────────────────────────

    /// Mint an NFT at the current Dutch auction price.
    ///
    /// Revenue is routed to MintConfig.treasury (not held in auction object).
    /// Overpayment is returned to sender atomically.
    /// When units are exhausted the auction is marked settled and further
    /// mints abort with EAuctionSettled.
    #[allow(lint(self_transfer))]
    public fun mint_via_auction(
        auction:       &mut DutchAuction,
        mint_config:   &mut MintConfig,
        payment:       Coin<SUI>,
        kiosk:         &mut Kiosk,
        kiosk_cap:     &KioskOwnerCap,
        policy:        &TransferPolicy<SuiNFT>,
        name:          vector<u8>,
        description:   vector<u8>,
        image_url:     vector<u8>,
        thumbnail_url: vector<u8>,
        ctx:           &mut TxContext,
    ) {
        assert!(!auction.settled, EAuctionSettled);

        let price = current_price(auction, ctx);
        assert!(coin::value(&payment) >= price, EInsufficientPayment);

        let sender = tx_context::sender(ctx);
        let mut payment_mut = payment;

        // Split exact price, route to MintConfig treasury
        let price_coin = coin::split(&mut payment_mut, price, ctx);
        mint::deposit_to_treasury(mint_config, price_coin);

        // Return overpayment
        if (coin::value(&payment_mut) > 0) {
            transfer::public_transfer(payment_mut, sender);
        } else {
            coin::destroy_zero(payment_mut);
        };

        // Mint the NFT using the internal helper
        let nft_id = mint::mint_internal(
            mint_config,
            sender,
            price,
            kiosk,
            kiosk_cap,
            policy,
            name,
            description,
            image_url,
            thumbnail_url,
            ctx,
        );

        auction.units_sold   = auction.units_sold + 1;
        auction.total_raised = auction.total_raised + price;

        let auction_id = object::uid_to_address(&auction.id);

        events::emit_auction_mint(
            auction_id,
            nft_id,
            price,
            auction.units_sold,
            tx_context::epoch(ctx),
        );

        // Check if auction is now fully sold
        if (auction.units_sold >= auction.units_available) {
            auction.settled = true;
            events::emit_auction_settled(
                auction_id,
                price,
                auction.total_raised,
                tx_context::epoch(ctx),
            );
        };
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun is_settled(auction: &DutchAuction): bool        { auction.settled }
    public fun units_sold(auction: &DutchAuction): u64         { auction.units_sold }
    public fun units_available(auction: &DutchAuction): u64    { auction.units_available }
    public fun total_raised(auction: &DutchAuction): u64       { auction.total_raised }
    public fun start_price(auction: &DutchAuction): u64        { auction.start_price_mist }
    public fun floor_price(auction: &DutchAuction): u64        { auction.floor_price_mist }
}
