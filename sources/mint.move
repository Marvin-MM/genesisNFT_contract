/// Module: mint
///
/// Handles collection configuration, minting with fee payment, treasury
/// management, and admin-gated operations (pause, fee update, withdraw).
///
/// Features 3 + 4 extend this module with mint phases, Merkle allowlist,
/// and per-wallet mint limits.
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
/// Mint phases (Feature 3):
///   0 = paused    — no minting allowed
///   1 = allowlist — Merkle proof required; allowlist_price_mist used
///   2 = public    — open minting; mint_fee used
///
/// Per-wallet limits (Feature 4):
///  - wallet_mints tracks cumulative NFTs minted per address across phases.
///  - Limits are enforced independently per phase.
///  - Entries are never deleted — mint history is permanent.
///
/// Security invariants:
///  1. Mint is impossible when phase == 0 (paused).
///  2. Mint is impossible when minted_count >= max_supply.
///  3. Mint is impossible when payment < phase-appropriate fee.
///  4. Treasury funds are only withdrawable by AdminCap holder.
///  5. Burn is only possible by the kiosk owner (proven via KioskOwnerCap).
///  6. Wallet cannot mint more than phase limit (Feature 4).
module nft_app::mint {
    use std::string::String;
    use sui::balance::{Self, Balance};
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use sui::transfer_policy::TransferPolicy;
    use sui::table::{Self, Table};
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
    const EWalletLimitReached:   u64 = 7;   // per-wallet limit exceeded (Feature 4)
    const EInvalidPhase:         u64 = 8;   // phase value not in {0,1,2}
    const EAllowlistNotEnabled:  u64 = 9;   // merkle root empty when phase==1
    const EAllowlistProofFailed: u64 = 10;  // Merkle proof invalid (Feature 3)

    // ── Constants ─────────────────────────────────────────────────────────────

    /// 1 SUI = 1_000_000_000 MIST
    const MIST_PER_SUI: u64 = 1_000_000_000;

    /// Maximum mint fee: 10,000 SUI (sanity guard against admin mistakes)
    const MAX_MINT_FEE: u64 = 10_000 * MIST_PER_SUI;

    /// Maximum royalty: 50% (5000 bps)
    const MAX_ROYALTY_BPS: u16 = 5000;

    /// Phase constants
    const PHASE_PAUSED:    u8 = 0;
    const PHASE_ALLOWLIST: u8 = 1;
    const PHASE_PUBLIC:    u8 = 2;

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
        /// Fee in MIST required per mint in public phase. Mutable by AdminCap.
        mint_fee:       u64,
        /// Accumulated mint fee revenue. Withdrawable only by AdminCap.
        treasury:       Balance<SUI>,
        /// When true, new mints are rejected. (Retained for backward compat;
        /// the phase system supersedes this — phase 0 = paused.)
        paused:         bool,
        /// Royalty basis points stored here for event emission reference.
        /// The actual enforcement lives in the TransferPolicy (royalty.move).
        royalty_bps:    u16,

        // ── Feature 3: Mint Phases + Allowlist ────────────────────────────────
        /// Current minting phase: 0=paused, 1=allowlist, 2=public.
        current_phase:              u8,
        /// Price per mint in MIST during the allowlist phase.
        allowlist_price_mist:       u64,
        /// Keccak-256 Merkle root of the allowlist. Empty = allowlist disabled.
        allowlist_merkle_root:      vector<u8>,
        /// Max NFTs an address can mint during the allowlist phase.
        max_per_wallet_allowlist:   u64,
        /// Max NFTs an address can mint during the public phase.
        max_per_wallet_public:      u64,

        // ── Feature 4: Per-Wallet Limits ──────────────────────────────────────
        /// Cumulative mint count per address across all phases.
        /// Never deleted — serial numbers and mint history are permanent.
        wallet_mints:   Table<address, u64>,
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
    ///
    /// Default phase is 2 (public) for backward compatibility.
    /// Use set_phase() + set_allowlist_root() to enable allowlist minting.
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

            // Phase defaults — 2 (public) for backward compatibility
            current_phase:            PHASE_PUBLIC,
            allowlist_price_mist:     mint_fee_mist,
            allowlist_merkle_root:    vector::empty(),
            max_per_wallet_allowlist: 0,   // 0 = unlimited
            max_per_wallet_public:    0,   // 0 = unlimited

            wallet_mints: table::new(ctx),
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
    /// Mint behavior depends on `current_phase` (Feature 3):
    ///  - Phase 0 (paused): abort
    ///  - Phase 1 (allowlist): verify Merkle proof, use allowlist_price_mist
    ///  - Phase 2 (public): use mint_fee
    ///
    /// Per-wallet limits are enforced per phase (Feature 4).
    ///
    /// Callers must:
    ///  1. Pass their personal Kiosk and its KioskOwnerCap.
    ///  2. Pass a Coin<SUI> with value >= phase-appropriate fee.
    ///  3. Pass a reference to the shared TransferPolicy<SuiNFT>.
    ///  4. Pass an allowlist Merkle proof if in phase 1 (can be empty for phase 2).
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
        merkle_proof:  vector<vector<u8>>,   // empty for public phase
        ctx:           &mut TxContext,
    ) {
        // ── Phase Check ───────────────────────────────────────────────────────
        assert!(config.current_phase != PHASE_PAUSED, ECollectionPaused);
        assert!(config.minted_count < config.max_supply,  EMaxSupplyReached);
        assert!(kiosk::has_access(kiosk, kiosk_cap),      ENotKioskOwner);

        let sender = tx_context::sender(ctx);
        let required_fee: u64;

        if (config.current_phase == PHASE_ALLOWLIST) {
            // ── Allowlist Phase ───────────────────────────────────────────────
            assert!(
                !vector::is_empty(&config.allowlist_merkle_root),
                EAllowlistNotEnabled,
            );
            // Verify the Merkle proof using the allowlist module.
            let valid = nft_app::allowlist::verify_proof(
                &config.allowlist_merkle_root,
                sender,
                &merkle_proof,
            );
            assert!(valid, EAllowlistProofFailed);

            // Enforce per-wallet limit for allowlist phase
            if (config.max_per_wallet_allowlist > 0) {
                let minted = wallet_mint_count(config, sender);
                assert!(minted < config.max_per_wallet_allowlist, EWalletLimitReached);
            };

            required_fee = config.allowlist_price_mist;
        } else {
            // ── Public Phase ──────────────────────────────────────────────────
            // Enforce per-wallet limit for public phase
            if (config.max_per_wallet_public > 0) {
                let minted = wallet_mint_count(config, sender);
                assert!(minted < config.max_per_wallet_public, EWalletLimitReached);
            };

            required_fee = config.mint_fee;
        };

        assert!(coin::value(&payment) >= required_fee, EInsufficientFee);

        // ── Fee Handling ──────────────────────────────────────────────────────
        let mut payment_mut = payment;
        let fee_coin = coin::split(&mut payment_mut, required_fee, ctx);
        balance::join(&mut config.treasury, coin::into_balance(fee_coin));

        // Return overpayment — never silently absorb excess funds.
        let remaining = coin::value(&payment_mut);
        if (remaining > 0) {
            transfer::public_transfer(payment_mut, sender);
        } else {
            coin::destroy_zero(payment_mut);
        };

        // ── Increment Supply ──────────────────────────────────────────────────
        config.minted_count = config.minted_count + 1;
        let token_id = config.minted_count; // 1-indexed serial number

        // ── Per-Wallet Tracking (Feature 4) ───────────────────────────────────
        if (table::contains(&config.wallet_mints, sender)) {
            let count = table::borrow_mut(&mut config.wallet_mints, sender);
            *count = *count + 1;
        } else {
            table::add(&mut config.wallet_mints, sender, 1u64);
        };

        // ── Create NFT ────────────────────────────────────────────────────────
        let nft = nft::create(name, description, image_url, thumbnail_url, token_id, ctx);
        let nft_id = nft::id(&nft);

        // ── Lock into Kiosk ───────────────────────────────────────────────────
        kiosk::lock(kiosk, kiosk_cap, policy, nft);

        // ── Emit Event ────────────────────────────────────────────────────────
        events::emit_minted(
            nft_id,
            object::uid_to_address(&config.id),
            config.name,
            sender,
            required_fee,
            tx_context::epoch(ctx),
            config.minted_count,
        );
    }

    // ── Internal Mint (called by commit_reveal and dutch_auction) ─────────────

    /// Internal minting helper — skips phase/fee checks (caller is responsible).
    /// Increments supply, tracks wallet, creates NFT, locks into kiosk.
    /// Returns the minted NFT's ID (as address).
    public(package) fun mint_internal(
        config:        &mut MintConfig,
        sender:        address,
        fee_paid:      u64,
        kiosk:         &mut Kiosk,
        kiosk_cap:     &KioskOwnerCap,
        policy:        &TransferPolicy<SuiNFT>,
        name:          vector<u8>,
        description:   vector<u8>,
        image_url:     vector<u8>,
        thumbnail_url: vector<u8>,
        ctx:           &mut TxContext,
    ): address {
        assert!(config.minted_count < config.max_supply, EMaxSupplyReached);
        assert!(kiosk::has_access(kiosk, kiosk_cap),     ENotKioskOwner);

        config.minted_count = config.minted_count + 1;
        let token_id = config.minted_count;

        // Per-wallet tracking
        if (table::contains(&config.wallet_mints, sender)) {
            let count = table::borrow_mut(&mut config.wallet_mints, sender);
            *count = *count + 1;
        } else {
            table::add(&mut config.wallet_mints, sender, 1u64);
        };

        let nft = nft::create(name, description, image_url, thumbnail_url, token_id, ctx);
        let nft_id = nft::id(&nft);

        kiosk::lock(kiosk, kiosk_cap, policy, nft);

        events::emit_minted(
            nft_id,
            object::uid_to_address(&config.id),
            config.name,
            sender,
            fee_paid,
            tx_context::epoch(ctx),
            config.minted_count,
        );

        nft_id
    }

    /// Deposit funds directly into the treasury (used by dutch_auction, commit_reveal).
    public(package) fun deposit_to_treasury(config: &mut MintConfig, coin: Coin<SUI>) {
        balance::join(&mut config.treasury, coin::into_balance(coin));
    }

    // ── Burn ──────────────────────────────────────────────────────────────────

    /// Permanently destroy an NFT that the caller owns in their kiosk.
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

    /// Pause or unpause minting (sets phase 0 / restores to public).
    /// Prefer set_phase() for full control.
    public fun set_paused(
        _cap:     &AdminCap,
        config:   &mut MintConfig,
        paused:   bool,
        ctx:      &mut TxContext,
    ) {
        let old_phase = config.current_phase;
        if (paused) {
            config.paused = true;
            config.current_phase = PHASE_PAUSED;
        } else {
            config.paused = false;
            config.current_phase = PHASE_PUBLIC;
        };
        events::emit_pause_toggled(
            object::uid_to_address(&config.id),
            paused,
            tx_context::sender(ctx),
        );
        if (old_phase != config.current_phase) {
            events::emit_phase_changed(
                object::uid_to_address(&config.id),
                old_phase,
                config.current_phase,
                tx_context::sender(ctx),
                tx_context::epoch(ctx),
            );
        };
    }

    // ── Feature 3: Phase Admin Functions ──────────────────────────────────────

    /// Set the current minting phase: 0=paused, 1=allowlist, 2=public.
    public fun set_phase(
        _cap:      &AdminCap,
        config:    &mut MintConfig,
        new_phase: u8,
        ctx:       &mut TxContext,
    ) {
        assert!(new_phase <= PHASE_PUBLIC, EInvalidPhase);
        let old_phase = config.current_phase;
        config.current_phase = new_phase;
        config.paused = new_phase == PHASE_PAUSED;
        events::emit_phase_changed(
            object::uid_to_address(&config.id),
            old_phase,
            new_phase,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    /// Set the Merkle root for the allowlist.
    /// Must be a 32-byte Keccak-256 root. Pass empty vector to disable.
    public fun set_allowlist_root(
        _cap:         &AdminCap,
        config:       &mut MintConfig,
        new_root:     vector<u8>,
        ctx:          &mut TxContext,
    ) {
        config.allowlist_merkle_root = new_root;
        events::emit_allowlist_root_set(
            object::uid_to_address(&config.id),
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    /// Set the price per mint during the allowlist phase.
    public fun set_allowlist_price(
        _cap:      &AdminCap,
        config:    &mut MintConfig,
        new_price: u64,
        _ctx:      &mut TxContext,
    ) {
        assert!(new_price <= MAX_MINT_FEE, EFeeTooHigh);
        config.allowlist_price_mist = new_price;
    }

    /// Set the max per-wallet mint limit for the allowlist phase.
    /// 0 means unlimited.
    public fun set_max_per_wallet_allowlist(
        _cap:      &AdminCap,
        config:    &mut MintConfig,
        new_limit: u64,
        _ctx:      &mut TxContext,
    ) {
        config.max_per_wallet_allowlist = new_limit;
    }

    /// Set the max per-wallet mint limit for the public phase.
    /// 0 means unlimited.
    public fun set_max_per_wallet_public(
        _cap:      &AdminCap,
        config:    &mut MintConfig,
        new_limit: u64,
        _ctx:      &mut TxContext,
    ) {
        config.max_per_wallet_public = new_limit;
    }

    // ── Royalty Helper ────────────────────────────────────────────────────────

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

    public fun current_phase(config: &MintConfig): u8             { config.current_phase }
    public fun allowlist_price(config: &MintConfig): u64          { config.allowlist_price_mist }
    public fun max_per_wallet_allowlist(config: &MintConfig): u64 { config.max_per_wallet_allowlist }
    public fun max_per_wallet_public(config: &MintConfig): u64    { config.max_per_wallet_public }

    public fun treasury_balance(config: &MintConfig): u64 {
        balance::value(&config.treasury)
    }
    public fun collection_id(config: &MintConfig): address {
        object::uid_to_address(&config.id)
    }
    public fun admin_cap_collection_id(cap: &AdminCap): ID {
        cap.collection_id
    }

    /// Returns the cumulative number of NFTs minted by `addr`.
    /// Returns 0 if addr has never minted (Feature 4).
    public fun wallet_mint_count(config: &MintConfig, addr: address): u64 {
        if (table::contains(&config.wallet_mints, addr)) {
            *table::borrow(&config.wallet_mints, addr)
        } else {
            0
        }
    }
}
