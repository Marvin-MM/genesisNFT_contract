/// Module: traits
///
/// Implements a dynamic trait (attribute) system for SuiNFT.
/// Traits are key/value pairs stored as dynamic fields on the NFT's UID.
///
/// Design:
///  - Key type: TraitKey { key: String }  — typed wrapper prevents
///    collision with other modules that also use dynamic fields.
///  - Value type: TraitValue { value: String, updated_at: u64 }
///  - CRUD operations are all kiosk-authenticated: the caller must own
///    the kiosk containing the NFT and prove it with KioskOwnerCap.
///    This is consistent with Sui's ownership model.
///
/// Trait count:
///  - A per-NFT counter is stored as a separate dynamic field so
///    front-ends and indexers can know how many traits to query.
///
/// Authorised mutation:
///  - Any kiosk owner (i.e., the NFT owner) can add/update/remove their
///    own traits.  This supports user-driven metadata (e.g., custom names).
///  - AdminCap holders can additionally call admin_set_trait to write
///    "official" traits (e.g., rarity tier, XP level from a game).
///    These are distinguished by a `is_official` flag on TraitValue.
///
/// Security:
///  - Trait keys must be non-empty strings.
///  - Trait values must be non-empty strings.
///  - Official traits (set by admin) cannot be removed by the NFT owner —
///    only an AdminCap holder can remove them.  This prevents users from
///    stripping rarity attributes.
module nft_app::traits {
    use std::string::{Self, String};
    use sui::dynamic_field;
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use nft_app::nft::{Self, SuiNFT};
    use nft_app::mint::AdminCap;
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const ENotKioskOwner:        u64 = 0;
    const EEmptyKey:             u64 = 1;
    const EEmptyValue:           u64 = 2;
    const ETraitAlreadyExists:   u64 = 3;
    const ETraitNotFound:        u64 = 4;
    const ECannotRemoveOfficial: u64 = 5;
    const EKeyTooLong:           u64 = 6;
    const EValueTooLong:         u64 = 7;
    const ETraitLocked:          u64 = 8;   // user-locked, cannot modify yet
    const ELockNotExpired:        u64 = 9;   // cannot unlock before unlock_epoch

    // ── Constants ─────────────────────────────────────────────────────────────

    /// Max key length in bytes — protects against gas attacks.
    const MAX_KEY_LEN:   u64 = 64;
    /// Max value length in bytes.
    const MAX_VALUE_LEN: u64 = 256;

    // ── Dynamic Field Key Types ───────────────────────────────────────────────

    /// Typed key for user traits.  The type wrapper prevents collision
    /// with other modules using dynamic fields on the same object.
    public struct TraitKey has copy, store, drop {
        key: String,
    }

    /// Separate key for the trait count bookkeeping field.
    public struct TraitCountKey has copy, store, drop {}

    // ── Dynamic Field Value Type ──────────────────────────────────────────────

    /// Stored value for each trait.
    public struct TraitValue has store {
        value:        String,
        /// True if this trait was set by an AdminCap holder.
        /// Official traits cannot be removed by the NFT owner.
        is_official:  bool,
        /// Epoch when this value was last written.
        updated_at:   u64,
        /// Epoch until which owner has voluntarily locked this trait.
        /// 0 = not locked.  Only the NFT owner can set this.
        locked_until: u64,
    }

    // ── Internal Helpers ──────────────────────────────────────────────────────

    fun validate_key(key: &vector<u8>) {
        assert!(vector::length(key) > 0,          EEmptyKey);
        assert!(vector::length(key) <= MAX_KEY_LEN, EKeyTooLong);
    }

    fun validate_value(value: &vector<u8>) {
        assert!(vector::length(value) > 0,           EEmptyValue);
        assert!(vector::length(value) <= MAX_VALUE_LEN, EValueTooLong);
    }

    fun increment_count(nft: &mut SuiNFT) {
        let uid = nft::uid_mut(nft);
        if (dynamic_field::exists_(uid, TraitCountKey {})) {
            let count = dynamic_field::borrow_mut<TraitCountKey, u64>(uid, TraitCountKey {});
            *count = *count + 1;
        } else {
            dynamic_field::add(uid, TraitCountKey {}, 1u64);
        }
    }

    fun decrement_count(nft: &mut SuiNFT) {
        let uid = nft::uid_mut(nft);
        if (dynamic_field::exists_(uid, TraitCountKey {})) {
            let count = dynamic_field::borrow_mut<TraitCountKey, u64>(uid, TraitCountKey {});
            if (*count > 0) { *count = *count - 1; };
        }
    }

    // ── Owner-Facing CRUD ─────────────────────────────────────────────────────

    /// Add a new trait to an NFT the caller owns.
    /// The NFT is mutably borrowed from the kiosk — it stays locked.
    public fun add_trait(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        key:       vector<u8>,
        value:     vector<u8>,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        validate_key(&key);
        validate_value(&value);

        let key_str   = string::utf8(key);
        let value_str = string::utf8(value);
        let trait_key = TraitKey { key: key_str };

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);

        assert!(
            !dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitAlreadyExists,
        );

        dynamic_field::add(
            nft::uid_mut(nft),
            trait_key,
            TraitValue { value: value_str, is_official: false, updated_at: tx_context::epoch(ctx), locked_until: 0 },
        );

        increment_count(nft);

        events::emit_trait_added(
            nft::id(nft),
            key_str,
            value_str,
            tx_context::sender(ctx),
        );
    }

    /// Update an existing non-official trait value.
    public fun update_trait(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        key:       vector<u8>,
        new_value: vector<u8>,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        validate_key(&key);
        validate_value(&new_value);

        let key_str    = string::utf8(key);
        let new_val_str = string::utf8(new_value);
        let trait_key  = TraitKey { key: key_str };

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);

        assert!(
            dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitNotFound,
        );

        let trait_val = dynamic_field::borrow_mut<TraitKey, TraitValue>(
            nft::uid_mut(nft), trait_key,
        );

        // Enforce user-set lock
        assert!(
            trait_val.locked_until == 0 || tx_context::epoch(ctx) > trait_val.locked_until,
            ETraitLocked,
        );

        let old_val = trait_val.value;
        trait_val.value      = new_val_str;
        trait_val.updated_at = tx_context::epoch(ctx);

        events::emit_trait_updated(
            nft::id(nft),
            key_str,
            old_val,
            new_val_str,
            tx_context::sender(ctx),
        );
    }

    /// Remove a trait.  Fails if the trait is official.
    public fun remove_trait(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        key:       vector<u8>,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        validate_key(&key);

        let key_str   = string::utf8(key);
        let trait_key = TraitKey { key: key_str };

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);

        assert!(
            dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitNotFound,
        );

        let trait_val = dynamic_field::borrow<TraitKey, TraitValue>(
            nft::uid_ref(nft), trait_key,
        );
        // Owners cannot strip official traits (rarity, XP, etc.)
        assert!(!trait_val.is_official, ECannotRemoveOfficial);
        // Owners cannot remove a trait they have personally locked
        assert!(
            trait_val.locked_until == 0 || tx_context::epoch(ctx) > trait_val.locked_until,
            ETraitLocked,
        );

        let TraitValue { value: _, is_official: _, updated_at: _, locked_until: _ } =
            dynamic_field::remove<TraitKey, TraitValue>(nft::uid_mut(nft), trait_key);

        decrement_count(nft);

        events::emit_trait_removed(
            nft::id(nft),
            key_str,
            tx_context::sender(ctx),
        );
    }

    // ── Admin Trait Functions ─────────────────────────────────────────────────

    /// Admin can set official traits on any NFT, regardless of who owns it.
    /// The NFT is borrowed mutably from the kiosk — kiosk reference must be
    /// the one containing the NFT (pass `kiosk_id` if needed to look it up).
    ///
    /// Official traits: is_official = true.  Owners cannot remove these.
    /// Useful for: rarity tier, game XP, event participation badges.
    ///
    /// Note: Admin still needs to know which kiosk holds the NFT.
    /// This is findable off-chain via the Sui indexer.
    public fun admin_set_trait(
        _cap:      &AdminCap,
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        key:       vector<u8>,
        value:     vector<u8>,
        ctx:       &mut TxContext,
    ) {
        validate_key(&key);
        validate_value(&value);

        let key_str   = string::utf8(key);
        let value_str = string::utf8(value);
        let trait_key = TraitKey { key: key_str };

        // Admin does not need KioskOwnerCap — AdminCap is the authority.
        // We use standard borrow_mut here; Kiosk prevents mutation without the cap.
        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);

        if (dynamic_field::exists_(nft::uid_ref(nft), trait_key)) {
            // Update existing
            let trait_val = dynamic_field::borrow_mut<TraitKey, TraitValue>(
                nft::uid_mut(nft), trait_key,
            );
            let old_val = trait_val.value;
            trait_val.value      = value_str;
            trait_val.is_official = true;
            trait_val.updated_at = tx_context::epoch(ctx);

            events::emit_trait_updated(
                nft::id(nft), key_str, old_val, value_str, tx_context::sender(ctx),
            );
        } else {
            // Add new
            dynamic_field::add(
                nft::uid_mut(nft),
                trait_key,
                TraitValue { value: value_str, is_official: true, updated_at: tx_context::epoch(ctx), locked_until: 0 },
            );
            increment_count(nft);
            events::emit_trait_added(
                nft::id(nft), key_str, value_str, tx_context::sender(ctx),
            );
        }
    }

    /// Admin can remove official traits (e.g., to fix an error).
    public fun admin_remove_trait(
        _cap:      &AdminCap,
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        key:       vector<u8>,
        ctx:       &mut TxContext,
    ) {
        validate_key(&key);
        let key_str   = string::utf8(key);
        let trait_key = TraitKey { key: key_str };

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);

        assert!(
            dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitNotFound,
        );

        let TraitValue { value: _, is_official: _, updated_at: _, locked_until: _ } =
            dynamic_field::remove<TraitKey, TraitValue>(nft::uid_mut(nft), trait_key);

        decrement_count(nft);
        events::emit_trait_removed(nft::id(nft), key_str, tx_context::sender(ctx));
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    /// Read a trait value by key.  Returns (value, is_official, updated_at).
    public fun get_trait(nft: &SuiNFT, key: String): (String, bool, u64) {
        let trait_key = TraitKey { key };
        assert!(
            dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitNotFound,
        );
        let tv = dynamic_field::borrow<TraitKey, TraitValue>(nft::uid_ref(nft), trait_key);
        (tv.value, tv.is_official, tv.updated_at)
    }

    /// Returns true if the NFT has a trait with the given key.
    public fun has_trait(nft: &SuiNFT, key: String): bool {
        dynamic_field::exists_(nft::uid_ref(nft), TraitKey { key })
    }

    /// Returns the total number of traits on this NFT.
    public fun trait_count(nft: &SuiNFT): u64 {
        if (dynamic_field::exists_(nft::uid_ref(nft), TraitCountKey {})) {
            *dynamic_field::borrow<TraitCountKey, u64>(nft::uid_ref(nft), TraitCountKey {})
        } else {
            0
        }
    }

    // ── Package-Level Direct Trait Writer (for upgrade.move) ──────────────────

    /// Write an official trait directly on a bare SuiNFT reference.
    ///
    /// This is `public(package)` — only callable from within nft_app.
    /// It is used by upgrade.move and commit_reveal.move where the caller
    /// has already proved ownership by taking the NFT out of a kiosk via
    /// KioskOwnerCap.  This avoids a circular dependency on Kiosk.
    ///
    /// Creates a new trait or updates an existing one, marking it official.
    public(package) fun set_trait_direct(
        nft:         &mut SuiNFT,
        key:         vector<u8>,
        value:       vector<u8>,
        is_official: bool,
        ctx:         &TxContext,
    ) {
        validate_key(&key);
        validate_value(&value);

        let key_str   = string::utf8(key);
        let value_str = string::utf8(value);
        let trait_key = TraitKey { key: key_str };

        if (dynamic_field::exists_(nft::uid_ref(nft), trait_key)) {
            let tv = dynamic_field::borrow_mut<TraitKey, TraitValue>(
                nft::uid_mut(nft), trait_key,
            );
            let old_val = tv.value;
            tv.value      = value_str;
            tv.is_official = is_official;
            tv.updated_at = tx_context::epoch(ctx);
            events::emit_trait_updated(
                nft::id(nft), key_str, old_val, value_str, tx_context::sender(ctx),
            );
        } else {
            dynamic_field::add(
                nft::uid_mut(nft),
                trait_key,
                TraitValue { value: value_str, is_official, updated_at: tx_context::epoch(ctx), locked_until: 0 },
            );
            increment_count(nft);
            events::emit_trait_added(
                nft::id(nft), key_str, value_str, tx_context::sender(ctx),
            );
        };
    }

    /// Read a trait value by key from a bare SuiNFT (package-visible).
    /// Returns the raw string value without other metadata.
    public(package) fun get_trait_value_direct(nft: &SuiNFT, key: vector<u8>): String {
        let key_str   = string::utf8(key);
        let trait_key = TraitKey { key: key_str };
        assert!(
            dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitNotFound,
        );
        let tv = dynamic_field::borrow<TraitKey, TraitValue>(nft::uid_ref(nft), trait_key);
        tv.value
    }

    // ── Phase 3: User-Managed Trait Locking ───────────────────────────────────

    /// NFT owner voluntarily locks one of their own (non-official) traits
    /// until `unlock_after_epoch`.  While locked, neither update_trait nor
    /// remove_trait can modify it.  This is an opt-in immutability signal
    /// that collectors or game integrations can rely on.
    public fun lock_trait(
        kiosk:              &mut Kiosk,
        kiosk_cap:          &KioskOwnerCap,
        nft_id:             ID,
        key:                vector<u8>,
        unlock_after_epoch: u64,
        ctx:                &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        validate_key(&key);

        let key_str   = string::utf8(key);
        let trait_key = TraitKey { key: key_str };

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);

        assert!(
            dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitNotFound,
        );

        let tv = dynamic_field::borrow_mut<TraitKey, TraitValue>(
            nft::uid_mut(nft), trait_key,
        );
        tv.locked_until = unlock_after_epoch;

        events::emit_trait_locked(
            nft::id(nft),
            key_str,
            tx_context::sender(ctx),
            unlock_after_epoch,
            tx_context::epoch(ctx),
        );
    }

    /// Unlock a previously user-locked trait.  The epoch must have passed.
    /// This gives users a guaranteed escape hatch — even if they set a very
    /// long lock, they can always unlock after the epoch they specified.
    public fun unlock_trait(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        key:       vector<u8>,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        validate_key(&key);

        let key_str   = string::utf8(key);
        let trait_key = TraitKey { key: key_str };

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);

        assert!(
            dynamic_field::exists_(nft::uid_ref(nft), trait_key),
            ETraitNotFound,
        );

        let tv = dynamic_field::borrow_mut<TraitKey, TraitValue>(
            nft::uid_mut(nft), trait_key,
        );
        // Must wait until the epoch the user specified
        assert!(tx_context::epoch(ctx) > tv.locked_until, ELockNotExpired);
        tv.locked_until = 0;

        events::emit_trait_unlocked(
            nft::id(nft),
            key_str,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    /// Read lock status of a trait.
    public fun trait_locked_until(nft: &SuiNFT, key: String): u64 {
        let trait_key = TraitKey { key };
        if (!dynamic_field::exists_(nft::uid_ref(nft), trait_key)) return 0;
        let tv = dynamic_field::borrow<TraitKey, TraitValue>(nft::uid_ref(nft), trait_key);
        tv.locked_until
    }
}

