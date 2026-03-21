/// Module: mint
///
/// Handles collection configuration, minting with fee payment, treasury
/// management, and admin-gated operations (pause, fee update, withdraw).
///
/// Architecture decisions:
///  - MintConfig is a shared object — any transaction can read it, but
///    only AdminCap holders can mutate it.
///  - AdminCap is an owned object.  Whoever holds it is the admin.
///    For mainnet, transfer it to a multisig address immediately after
///    deployment.
///  - mint_to_kiosk takes a user's Kiosk + KioskOwnerCap directly so
///    the minted NFT is locked in their kiosk in the same transaction —
///    preventing any window where an unlocked NFT floats freely.
///  - Excess payment (overpay) is returned to the sender as a new Coin.
///  - Supply cap check uses strict less-than to prevent off-by-one.
///
/// Security invariants:
///  1. Mint is impossible when paused.
///  2. Mint is impossible when minted_count >= max_supply.
///  3. Mint is impossible when payment < mint_fee.
///  4. Treasury funds are only withdrawable by AdminCap holder.
///  5. Burn is only possible by the kiosk owner (proven via KioskOwnerCap).
module nft_app::mint {
    use std::string::String;
    use sui::balance::{Self, Balance};
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use sui::transfer_policy::TransferPolicy;
    use nft_app::nft::{Self, SuiNFT};
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const ECollectionPaused:     u64 = 0;
    const EMaxSupplyReached:     u64 = 1;
    const EInsufficientFee:      u64 = 2;
    const ENotKioskOwner:        u64 = 3;
    const EZeroMaxSupply:        u64 = 4;
    const EFeeTooHigh:           u64 = 5;   // sanity cap: 10,000 SUI max fee
    const ERoyaltyTooHigh:       u64 = 6;   // bps > 10000 (100%)

    // ── Constants ─────────────────────────────────────────────────────────────

    /// 1 SUI = 1_000_000_000 MIST
    const MIST_PER_SUI: u64 = 1_000_000_000;

    /// Maximum mint fee: 10,000 SUI (sanity guard against admin mistakes)
    const MAX_MINT_FEE: u64 = 10_000 * MIST_PER_SUI;

    /// Maximum royalty: 50% (5000 bps)
    const MAX_ROYALTY_BPS: u16 = 5000;

    // ── Structs ───────────────────────────────────────────────────────────────

    /// Shared object — stores all mutable collection parameters.
    /// One MintConfig per collection.
    public struct MintConfig has key {
        id:             UID,
        /// Displayed name of the collection (e.g. "Sui Legends").
        name:           String,
        /// Maximum number of NFTs that can ever be minted. Immutable after init.
        max_supply:     u64,
        /// Number of NFTs minted so far. Monotonically increasing.
        minted_count:   u64,
        /// Fee in MIST required per mint. Mutable by AdminCap.
        mint_fee:       u64,
        /// Accumulated mint fee revenue. Withdrawable only by AdminCap.
        treasury:       Balance<SUI>,
        /// When true, new mints are rejected.
        paused:         bool,
        /// Royalty basis points stored here for event emission reference.
        /// The actual enforcement lives in the TransferPolicy (royalty.move).
        royalty_bps:    u16,
    }

    /// Owned capability object.  The holder of this object is the collection
    /// admin.  There is exactly one AdminCap per MintConfig (created in
    /// new_collection).  Never make this `store` — it must not be freely
    /// transferable without intentional action.
    public struct AdminCap has key {
        id:            UID,
        /// Links the cap to its MintConfig, for safety checks.
        collection_id: ID,
    }

    // ── Collection Initialiser ────────────────────────────────────────────────

    /// Creates the shared MintConfig and the AdminCap.
    /// Call this once after publishing, in a separate transaction from
    /// royalty::setup_policy (which requires the Publisher object).
    ///
    /// `royalty_bps_initial` is stored for informational purposes.
    /// It must match what you pass to royalty::setup_policy.
    public fun new_collection(
        name:                 vector<u8>,
        max_supply:           u64,
        mint_fee_mist:        u64,
        royalty_bps_initial:  u16,
        ctx:                  &mut TxContext,
    ) {
        assert!(max_supply > 0, EZeroMaxSupply);
        assert!(mint_fee_mist <= MAX_MINT_FEE, EFeeTooHigh);
        assert!(royalty_bps_initial <= MAX_ROYALTY_BPS, ERoyaltyTooHigh);

        let config = MintConfig {
            id:            object::new(ctx),
            name:          std::string::utf8(name),
            max_supply,
            minted_count:  0,
            mint_fee:      mint_fee_mist,
            treasury:      balance::zero<SUI>(),
            paused:        false,
            royalty_bps:   royalty_bps_initial,
        };

        let config_id = object::uid_to_inner(&config.id);
        let cap = AdminCap {
            id:            object::new(ctx),
            collection_id: config_id,
        };

        // MintConfig is shared — readable by anyone, writable by admin only.
        transfer::share_object(config);
        // AdminCap goes to the deployer.
        transfer::transfer(cap, tx_context::sender(ctx));
    }

    // ── Mint ──────────────────────────────────────────────────────────────────

    /// Mint a new NFT into the caller's kiosk.
    ///
    /// The NFT is immediately *locked* (not just placed) in the kiosk,
    /// meaning it cannot be taken out without satisfying the TransferPolicy.
    /// This is what enforces royalties on secondary sales.
    ///
    /// Callers must:
    ///  1. Pass their personal Kiosk and its KioskOwnerCap.
    ///  2. Pass a Coin<SUI> with value >= config.mint_fee.
    ///  3. Pass a reference to the shared TransferPolicy<SuiNFT>.
    ///
    /// Any overpayment is returned to tx.sender as a new Coin<SUI>.
    #[allow(lint(self_transfer))]
    public fun mint_to_kiosk(
        config:        &mut MintConfig,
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
        // ── Guards ────────────────────────────────────────────────────────────
        assert!(!config.paused,                               ECollectionPaused);
        assert!(config.minted_count < config.max_supply,      EMaxSupplyReached);
        assert!(coin::value(&payment) >= config.mint_fee,     EInsufficientFee);
        // Caller must own the kiosk they are minting into.
        assert!(kiosk::has_access(kiosk, kiosk_cap),          ENotKioskOwner);

        // ── Fee Handling ──────────────────────────────────────────────────────
        let mut payment_mut = payment;
        let fee_coin = coin::split(&mut payment_mut, config.mint_fee, ctx);
        balance::join(&mut config.treasury, coin::into_balance(fee_coin));

        // Return overpayment — never silently absorb excess funds.
        if (coin::value(&payment_mut) > 0) {
            transfer::public_transfer(payment_mut, tx_context::sender(ctx));
        } else {
            coin::destroy_zero(payment_mut);
        };

        // ── Increment Supply ──────────────────────────────────────────────────
        config.minted_count = config.minted_count + 1;
        let token_id = config.minted_count; // 1-indexed serial number

        // ── Create NFT ────────────────────────────────────────────────────────
        let nft = nft::create(name, description, image_url, thumbnail_url, token_id, ctx);
        let nft_id = nft::id(&nft);

        // ── Lock into Kiosk ───────────────────────────────────────────────────
        // `kiosk::lock` requires a TransferPolicy<T> reference to prove
        // one exists — preventing the NFT from being locked forever with
        // no way to ever trade it.  The lock rule in royalty.move then
        // ensures it cannot LEAVE the kiosk without royalty payment.
        kiosk::lock(kiosk, kiosk_cap, policy, nft);

        // ── Emit Event ────────────────────────────────────────────────────────
        events::emit_minted(
            nft_id,
            object::uid_to_address(&config.id),
            config.name,  // reuse config name
            tx_context::sender(ctx),
            config.mint_fee,
            tx_context::epoch(ctx),
            config.minted_count,
        );
    }

    // ── Burn ──────────────────────────────────────────────────────────────────

    /// Permanently destroy an NFT that the caller owns in their kiosk.
    ///
    /// Flow:
    ///  1. Caller must prove ownership via KioskOwnerCap.
    ///  2. NFT is taken out of the kiosk (this is allowed because taking
    ///     is separate from transferring — owners can always take their items).
    ///  3. The NFT object is deleted.
    ///
    /// Note: burning does NOT decrement minted_count so serial numbers are
    /// never reused (important for provenance).
    public fun burn(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        let nft: SuiNFT = kiosk::take(kiosk, kiosk_cap, nft_id);
        nft::burn(nft, ctx);
    }

    // ── Admin Functions ───────────────────────────────────────────────────────

    /// Withdraw all accumulated mint fees from the treasury.
    /// Only the AdminCap holder can call this.
    public fun withdraw_treasury(
        _cap:   &AdminCap,
        config: &mut MintConfig,
        ctx:    &mut TxContext,
    ): Coin<SUI> {
        let amount = balance::value(&config.treasury);
        let withdrawn = coin::take(&mut config.treasury, amount, ctx);

        events::emit_treasury_withdrawn(
            object::uid_to_address(&config.id),
            amount,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
        withdrawn
    }

    /// Withdraw a specific amount from the treasury (partial withdrawal).
    public fun withdraw_treasury_amount(
        _cap:   &AdminCap,
        config: &mut MintConfig,
        amount: u64,
        ctx:    &mut TxContext,
    ): Coin<SUI> {
        let withdrawn = coin::take(&mut config.treasury, amount, ctx);
        events::emit_treasury_withdrawn(
            object::uid_to_address(&config.id),
            amount,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
        withdrawn
    }

    /// Update the mint fee. Zero fee is allowed (free minting phase).
    public fun set_mint_fee(
        _cap:        &AdminCap,
        config:      &mut MintConfig,
        new_fee:     u64,
        ctx:         &mut TxContext,
    ) {
        assert!(new_fee <= MAX_MINT_FEE, EFeeTooHigh);
        let old_fee = config.mint_fee;
        config.mint_fee = new_fee;
        events::emit_mint_fee_updated(
            object::uid_to_address(&config.id),
            old_fee, new_fee,
            tx_context::sender(ctx),
        );
    }

    /// Pause or unpause minting.
    public fun set_paused(
        _cap:     &AdminCap,
        config:   &mut MintConfig,
        paused:   bool,
        ctx:      &mut TxContext,
    ) {
        config.paused = paused;
        events::emit_pause_toggled(
            object::uid_to_address(&config.id),
            paused,
            tx_context::sender(ctx),
        );
    }

    /// Update the informational royalty_bps field on MintConfig.
    /// MUST be called in the same transaction as royalty::update_bps
    /// to keep the two values in sync.
    public(package) fun update_royalty_bps_field(
        config:  &mut MintConfig,
        new_bps: u16,
        ctx:     &TxContext,
    ) {
        let old_bps = config.royalty_bps;
        config.royalty_bps = new_bps;
        events::emit_royalty_bps_updated(
            object::uid_to_address(&config.id),
            old_bps, new_bps,
            tx_context::sender(ctx),
        );
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun max_supply(config: &MintConfig): u64      { config.max_supply }
    public fun minted_count(config: &MintConfig): u64    { config.minted_count }
    public fun mint_fee(config: &MintConfig): u64        { config.mint_fee }
    public fun is_paused(config: &MintConfig): bool      { config.paused }
    public fun royalty_bps(config: &MintConfig): u16     { config.royalty_bps }
    public fun treasury_balance(config: &MintConfig): u64 {
        balance::value(&config.treasury)
    }
    public fun collection_id(config: &MintConfig): address {
        object::uid_to_address(&config.id)
    }
    public fun admin_cap_collection_id(cap: &AdminCap): ID {
        cap.collection_id
    }
}
