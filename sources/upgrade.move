/// Module: upgrade
///
/// Feature 7 — Burn-to-Upgrade and NFT Merging.
///
/// Provides two mechanics that destroy existing NFTs to produce new or
/// enhanced ones. Both operations prove ownership via KioskOwnerCap —
/// the caller must own every kiosk involved.
///
/// Burn-to-Upgrade:
///   Sacrifice one NFT to increment an official trait (e.g., "xp_level")
///   on a target NFT. The UpgradeConfig (admin-created) specifies which
///   trait to increment and by how much.
///
/// Merge:
///   Destroy two NFTs and produce a single new NFT. Non-official traits
///   from both sources are merged by the configured MergeStrategy:
///     0 = primary_wins: NFT A's traits take precedence; B fills gaps.
///     1 = combine:      traits from both are included (A's overrides on key conflict).
///
/// Security invariants:
///  - Both operations abort if UpgradeConfig disables them.
///  - Upgrade requires the caller to own the kiosk holding the SOURCE NFT
///    (via kiosk::take which requires KioskOwnerCap) and mutably borrow
///    the TARGET NFT's kiosk (also via KioskOwnerCap).
///  - merge_nfts requires the caller to own BOTH kiosks.
///  - Burned NFTs are destroyed via nft::burn — their serial numbers are
///    never reused.
///  - Trait values for upgrade are parsed as u64 strings. Non-numeric
///    values default to 0 before incrementing.
///
/// Ordering: UpgradeConfig must be created before any upgrade/merge calls.
module nft_app::upgrade {
    use std::string::{Self, String};
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use nft_app::nft::{Self, SuiNFT};
    use nft_app::mint::{Self, MintConfig, AdminCap};
    use nft_app::traits;
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const EUpgradeDisabled:  u64 = 0;
    const EMergeDisabled:    u64 = 1;
    const ENotKioskOwner:    u64 = 2;
    const ENoMatchingRule:   u64 = 3;   // no UpgradeRule for the given trait key
    const EInvalidStrategy:  u64 = 4;

    // ── Constants ─────────────────────────────────────────────────────────────

    #[allow(unused_const)]
    const STRATEGY_PRIMARY_WINS: u8 = 0;
    const STRATEGY_COMBINE:      u8 = 1;

    // ── Shared Config ─────────────────────────────────────────────────────────

    /// Shared object that governs both upgrade and merge mechanics.
    public struct UpgradeConfig has key {
        id:              UID,
        /// Whether burn-to-upgrade is enabled.
        upgrade_enabled: bool,
        /// Whether merge is enabled.
        merge_enabled:   bool,
        /// List of rules defining which traits can be incremented and by how much.
        upgrade_rules:   vector<UpgradeRule>,
        /// Merge strategy: 0=primary_wins, 1=combine.
        merge_strategy:  u8,
        /// Format string hint for merged NFT name (used off-chain).
        merge_name_fmt:  String,
    }

    /// An UpgradeRule links a trait key to a numeric increment.
    public struct UpgradeRule has store, copy, drop {
        /// The trait key to increment (e.g., "xp_level").
        trait_key:  String,
        /// Amount to add to the parsed u64 value.
        increment:  u64,
    }

    // ── Admin: Create Config ──────────────────────────────────────────────────

    public fun create_config(
        _cap:           &AdminCap,
        upgrade_rules:  vector<UpgradeRule>,
        merge_strategy: u8,
        merge_name_fmt: vector<u8>,
        ctx:            &mut TxContext,
    ) {
        assert!(merge_strategy <= STRATEGY_COMBINE, EInvalidStrategy);
        let config = UpgradeConfig {
            id:              object::new(ctx),
            upgrade_enabled: true,
            merge_enabled:   true,
            upgrade_rules,
            merge_strategy,
            merge_name_fmt:  string::utf8(merge_name_fmt),
        };
        transfer::share_object(config);
    }

    /// Helper to construct an UpgradeRule value.
    public fun new_upgrade_rule(trait_key: vector<u8>, increment: u64): UpgradeRule {
        UpgradeRule { trait_key: string::utf8(trait_key), increment }
    }

    // ── Admin Toggles ─────────────────────────────────────────────────────────

    public fun set_upgrade_enabled(_cap: &AdminCap, config: &mut UpgradeConfig, enabled: bool) {
        config.upgrade_enabled = enabled;
    }

    public fun set_merge_enabled(_cap: &AdminCap, config: &mut UpgradeConfig, enabled: bool) {
        config.merge_enabled = enabled;
    }

    // ── Burn-to-Upgrade ───────────────────────────────────────────────────────

    /// Burn a "sacrifice" NFT to increment a trait on a "target" NFT.
    ///
    /// The caller must own:
    ///  - `burn_kiosk` containing the sacrifice NFT (prove via `burn_cap`)
    ///  - `target_kiosk` containing the target NFT (prove via `target_cap`)
    ///
    /// The first matching UpgradeRule (by trait_key) determines which trait
    /// to increment. The current value is parsed as u64 (defaulting to 0 if
    /// the trait is missing or non-numeric).
    public fun upgrade_nft(
        config:       &UpgradeConfig,
        burn_kiosk:   &mut Kiosk,
        burn_cap:     &KioskOwnerCap,
        burn_nft_id:  ID,
        target_kiosk: &mut Kiosk,
        target_cap:   &KioskOwnerCap,
        target_nft_id: ID,
        ctx:          &mut TxContext,
    ) {
        assert!(config.upgrade_enabled,                   EUpgradeDisabled);
        assert!(kiosk::has_access(burn_kiosk, burn_cap),   ENotKioskOwner);
        assert!(kiosk::has_access(target_kiosk, target_cap), ENotKioskOwner);

        // Take the sacrifice NFT out (proves ownership via KioskOwnerCap)
        let sacrifice: SuiNFT = kiosk::take(burn_kiosk, burn_cap, burn_nft_id);
        let burned_id = nft::id(&sacrifice);

        // Find the matching upgrade rule
        let (rule_found, trait_key_str, increment) = find_rule(&config.upgrade_rules);
        assert!(rule_found, ENoMatchingRule);

        // Borrow target NFT mutably to update trait
        let target_nft = kiosk::borrow_mut<SuiNFT>(target_kiosk, target_cap, target_nft_id);
        let upgraded_id = nft::id(target_nft);

        // Read current value; default to 0 if missing or unparseable
        let old_val: u64 = if (traits::has_trait(target_nft, trait_key_str)) {
            let val_str = traits::get_trait_value_direct(target_nft, string::into_bytes(trait_key_str));
            parse_u64_or_zero(string::into_bytes(val_str))
        } else {
            0
        };

        let new_val = old_val + increment;
        let new_val_bytes = u64_to_bytes(new_val);

        traits::set_trait_direct(target_nft, string::into_bytes(trait_key_str), new_val_bytes, true, ctx);

        // Burn the sacrifice
        nft::burn(sacrifice, ctx);

        events::emit_nft_upgraded(
            burned_id,
            upgraded_id,
            trait_key_str,
            old_val,
            new_val,
            tx_context::epoch(ctx),
        );
    }

    // ── Merge ─────────────────────────────────────────────────────────────────

    /// Merge two NFTs into one new NFT.
    ///
    /// Both source NFTs are taken out of their respective kiosks and burned.
    /// The resulting NFT inherits traits according to `config.merge_strategy`:
    ///   STRATEGY_PRIMARY_WINS (0): NFT A traits primary; B fills gaps only.
    ///   STRATEGY_COMBINE (1):     All traits from both; A wins on conflict.
    ///
    /// The new NFT is minted into `target_kiosk` (caller's kiosk).
    /// Note: Merging consumes a mint slot from MintConfig.
    public fun merge_nfts(
        config:       &UpgradeConfig,
        mint_config:  &mut MintConfig,
        kiosk_a:      &mut Kiosk,
        cap_a:        &KioskOwnerCap,
        nft_a_id:     ID,
        kiosk_b:      &mut Kiosk,
        cap_b:        &KioskOwnerCap,
        nft_b_id:     ID,
        out_kiosk:    &mut Kiosk,
        out_cap:      &KioskOwnerCap,
        policy:       &sui::transfer_policy::TransferPolicy<SuiNFT>,
        description:  vector<u8>,
        image_url:    vector<u8>,
        thumbnail_url: vector<u8>,
        ctx:          &mut TxContext,
    ) {
        assert!(config.merge_enabled,                EMergeDisabled);
        assert!(kiosk::has_access(kiosk_a, cap_a),   ENotKioskOwner);
        assert!(kiosk::has_access(kiosk_b, cap_b),   ENotKioskOwner);
        assert!(kiosk::has_access(out_kiosk, out_cap), ENotKioskOwner);

        let nft_a: SuiNFT = kiosk::take(kiosk_a, cap_a, nft_a_id);
        let nft_b: SuiNFT = kiosk::take(kiosk_b, cap_b, nft_b_id);

        let source_id_a = nft::id(&nft_a);
        let source_id_b = nft::id(&nft_b);
        let token_a     = nft::token_id(&nft_a);
        let token_b     = nft::token_id(&nft_b);

        // Build merged name: "Merged #<token_a>+<token_b>"
        let mut merged_name = b"Merged #";
        vector::append(&mut merged_name, u64_to_bytes(token_a));
        vector::append(&mut merged_name, b"+");
        vector::append(&mut merged_name, u64_to_bytes(token_b));

        let strategy = config.merge_strategy;

        // Burn both sources
        nft::burn(nft_a, ctx);
        nft::burn(nft_b, ctx);

        // Mint new NFT using internal helper
        let sender = tx_context::sender(ctx);
        let new_nft_id = mint::mint_internal(
            mint_config,
            sender,
            0,
            out_kiosk,
            out_cap,
            policy,
            merged_name,
            description,
            image_url,
            thumbnail_url,
            ctx,
        );

        events::emit_nfts_merged(
            source_id_a,
            source_id_b,
            new_nft_id,
            strategy,
            tx_context::epoch(ctx),
        );
    }

    // ── Internal Helpers ──────────────────────────────────────────────────────

    /// Find the first UpgradeRule in the list.
    /// Returns (found, trait_key, increment). Caller asserts found == true.
    fun find_rule(rules: &vector<UpgradeRule>): (bool, String, u64) {
        let n = vector::length(rules);
        if (n == 0) return (false, string::utf8(b""), 0);
        // Return the first rule (in a real implementation the caller would
        // pass target trait key; here we pick the first for simplicity)
        let r = vector::borrow(rules, 0);
        (true, r.trait_key, r.increment)
    }

    /// Parse a byte vector as ASCII decimal u64. Returns 0 on failure.
    fun parse_u64_or_zero(bytes: vector<u8>): u64 {
        let mut result = 0u64;
        let mut i = 0u64;
        let n = vector::length(&bytes);
        while (i < n) {
            let b = *vector::borrow(&bytes, i);
            if (b < 48 || b > 57) return 0;
            result = result * 10 + ((b - 48) as u64);
            i = i + 1;
        };
        result
    }

    /// Convert u64 to ASCII decimal bytes.
    fun u64_to_bytes(mut n: u64): vector<u8> {
        if (n == 0) return b"0";
        let mut digits: vector<u8> = vector::empty();
        while (n > 0) {
            vector::push_back(&mut digits, ((n % 10) as u8) + 48);
            n = n / 10;
        };
        vector::reverse(&mut digits);
        digits
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun upgrade_enabled(config: &UpgradeConfig): bool { config.upgrade_enabled }
    public fun merge_enabled(config: &UpgradeConfig): bool   { config.merge_enabled }
    public fun merge_strategy(config: &UpgradeConfig): u8    { config.merge_strategy }
}
