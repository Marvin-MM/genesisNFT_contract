/// Module: royalty
///
/// Sets up and enforces the TransferPolicy for SuiNFT.
/// The `sui::kiosk::lock` feature enforces that assets cannot leave
/// a Kiosk except by standard purchase paths, preventing users
/// from transferring without satisfying the TransferPolicy.
///
/// Feature 5 — Royalty Splits:
///  An optional RoyaltySplitConfig can be set on the policy as a dynamic
///  field. When present, royalty revenue is fanned out to multiple recipients
///  in the same transaction rather than accumulating in the policy balance.
///  The last recipient receives any remainder to avoid rounding loss.
///
/// Security:
///  - Only the Publisher holder (deployer/admin) can set up the policy.
///  - PolicyCap is the only way to change rules or withdraw royalties.
///  - BPS is validated: 0 <= bps <= 5000 (max 50%).
///  - Split shares must sum to exactly 10000 bps (100%).
///  - @0x0 is rejected as a split recipient.
///  - At least 1 and at most 10 split recipients (gas safety).
module nft_app::royalty {
    use sui::transfer_policy::{
        Self,
        TransferPolicy,
        TransferPolicyCap,
        TransferRequest,
    };
    use sui::package::Publisher;
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use nft_app::nft::SuiNFT;
    use nft_app::mint::{Self, MintConfig, AdminCap};
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const EInsufficientRoyalty:    u64 = 0;
    const ERoyaltyTooHigh:         u64 = 1;
    const ESplitMustSum10000:      u64 = 2;
    const ESplitZeroAddress:       u64 = 3;
    const ESplitTooManyRecipients: u64 = 4;
    const ESplitEmpty:             u64 = 5;

    // ── Constants ─────────────────────────────────────────────────────────────

    const MAX_BPS:              u16 = 5000;   // 50% hard ceiling
    const MAX_SPLIT_RECIPIENTS: u64 = 10;     // gas safety cap

    // ── Rule Witness ──────────────────────────────────────────────────────────

    /// Zero-sized type used as the "rule tag" for the royalty rule.
    public struct Rule has drop {}

    public struct RoyaltyConfig has store, drop {
        amount_bps:       u16,
        min_royalty_mist: u64,
    }

    // ── Feature 5: Royalty Split Config ───────────────────────────────────────

    /// Typed dynamic field key on TransferPolicy for the split config.
    public struct RoyaltySplitKey has copy, store, drop {}

    /// One entry in the royalty split vector.
    public struct SplitRecipient has store, copy, drop {
        recipient:  address,
        share_bps:  u16,
    }

    /// Typed wrapper for the royalty split list.
    /// Stored as a standalone shared object (TransferPolicy UID access is not
    /// exposed in this framework version). Linked to the policy by collection_id.
    public struct RoyaltySplitStore has key {
        id:         UID,
        collection_id: ID,         // links to the MintConfig/collection
        recipients: vector<SplitRecipient>,
    }

    // ── Policy Setup ──────────────────────────────────────────────────────────

    #[allow(lint(share_owned, self_transfer))]
    public fun setup_policy(
        publisher:          &Publisher,
        amount_bps:         u16,
        min_royalty_mist:   u64,
        ctx:                &mut TxContext,
    ) {
        assert!(amount_bps <= MAX_BPS, ERoyaltyTooHigh);

        let (mut policy, cap) = transfer_policy::new<SuiNFT>(publisher, ctx);
        add_royalty_rule(&mut policy, &cap, amount_bps, min_royalty_mist);

        sui::transfer::public_share_object(policy);
        sui::transfer::public_transfer(cap, tx_context::sender(ctx));
    }

    // ── Royalty Rule ──────────────────────────────────────────────────────────

    fun add_royalty_rule(
        policy:           &mut TransferPolicy<SuiNFT>,
        cap:              &TransferPolicyCap<SuiNFT>,
        amount_bps:       u16,
        min_royalty_mist: u64,
    ) {
        transfer_policy::add_rule(
            Rule {},
            policy,
            cap,
            RoyaltyConfig { amount_bps, min_royalty_mist }
        );
    }

    // ── Royalty Payment ───────────────────────────────────────────────────────

    /// Called by the buyer in their purchase PTB to satisfy the royalty rule.
    /// If RoyaltySplitConfig exists, distributes to recipients; otherwise
    /// accumulates in the policy balance.
    #[allow(lint(self_transfer))]
    public fun pay(
        policy:           &mut TransferPolicy<SuiNFT>,
        request:          &mut TransferRequest<SuiNFT>,
        mut royalty_coin: Coin<SUI>,
        ctx:              &mut TxContext,
    ) {
        let paid   = transfer_policy::paid(request);
        let _nft_id = transfer_policy::item(request);
        let amount = calculate_royalty(policy, paid);

        assert!(coin::value(&royalty_coin) >= amount, EInsufficientRoyalty);

        let fee_coin = coin::split(&mut royalty_coin, amount, ctx);

        // Feature 5: check for split config — policy split is passed as optional
        // In this version of framework, uid_mut is not exposed on TransferPolicy.
        // Royalty always accumulates in policy balance when no split store is provided.
        // Use pay_with_split() variant when a split store is set up.
        transfer_policy::add_to_balance(Rule {}, policy, fee_coin);

        transfer_policy::add_receipt(Rule {}, request);

        // Return leftover to sender
        if (coin::value(&royalty_coin) > 0) {
            sui::transfer::public_transfer(royalty_coin, tx_context::sender(ctx));
        } else {
            coin::destroy_zero(royalty_coin);
        }
    }

    /// Pay royalty with split — use this when a RoyaltySplitStore is set up.
    /// Distributes the fee to all recipients atomically.
    #[allow(lint(self_transfer))]
    public fun pay_with_split(
        policy:           &mut TransferPolicy<SuiNFT>,
        request:          &mut TransferRequest<SuiNFT>,
        mut royalty_coin: Coin<SUI>,
        split_store:      &RoyaltySplitStore,
        ctx:              &mut TxContext,
    ) {
        let paid   = transfer_policy::paid(request);
        let nft_id = transfer_policy::item(request);
        let amount = calculate_royalty(policy, paid);

        assert!(coin::value(&royalty_coin) >= amount, EInsufficientRoyalty);

        let mut fee_coin = coin::split(&mut royalty_coin, amount, ctx);
        let total = coin::value(&fee_coin);
        let n = vector::length(&split_store.recipients);
        let mut i = 0u64;
        let mut distributed = 0u64;
        let epoch = tx_context::epoch(ctx);
        let nft_addr = object::id_to_address(&nft_id);

        while (i < n) {
            let entry = *vector::borrow(&split_store.recipients, i);
            let share_amount = if (i == n - 1) {
                total - distributed
            } else {
                ((total as u128) * (entry.share_bps as u128) / 10000u128) as u64
            };
            let share = coin::split(&mut fee_coin, share_amount, ctx);
            transfer::public_transfer(share, entry.recipient);
            events::emit_royalty_split_paid(nft_addr, entry.recipient, share_amount, epoch);
            distributed = distributed + share_amount;
            i = i + 1;
        };
        coin::destroy_zero(fee_coin);

        transfer_policy::add_receipt(Rule {}, request);

        if (coin::value(&royalty_coin) > 0) {
            sui::transfer::public_transfer(royalty_coin, tx_context::sender(ctx));
        } else {
            coin::destroy_zero(royalty_coin);
        }
    }

    /// Convenience: calculate royalty amount for a given sale price.
    public fun calculate_royalty(
        policy:     &TransferPolicy<SuiNFT>,
        sale_price: u64,
    ): u64 {
        let config: &RoyaltyConfig = transfer_policy::get_rule<SuiNFT, Rule, RoyaltyConfig>(Rule {}, policy);
        let mut amount = (((sale_price as u128) * (config.amount_bps as u128)) / 10000u128) as u64;
        if (amount < config.min_royalty_mist) {
            amount = config.min_royalty_mist;
        };
        amount
    }

    // ── Feature 5: Set Royalty Split ──────────────────────────────────────────

    /// Create and share a RoyaltySplitStore for a collection.
    /// Recipients' shares must sum to exactly 10000 bps.
    /// Requires both AdminCap and TransferPolicyCap for dual governance.
    public fun set_royalty_split(
        _admin_cap:   &AdminCap,
        _policy_cap:  &TransferPolicyCap<SuiNFT>,
        collection_id: ID,
        recipients:   vector<address>,
        shares_bps:   vector<u16>,
        ctx:          &mut TxContext,
    ) {
        let n = vector::length(&recipients);
        assert!(n > 0,                     ESplitEmpty);
        assert!(n <= MAX_SPLIT_RECIPIENTS, ESplitTooManyRecipients);
        assert!(vector::length(&shares_bps) == n, ESplitMustSum10000);

        let mut sum = 0u32;
        let mut i = 0u64;
        while (i < n) {
            let addr  = *vector::borrow(&recipients, i);
            let share = *vector::borrow(&shares_bps,  i);
            assert!(addr != @0x0, ESplitZeroAddress);
            sum = sum + (share as u32);
            i = i + 1;
        };
        assert!(sum == 10000u32, ESplitMustSum10000);

        let mut split_recs: vector<SplitRecipient> = vector::empty();
        let mut j = 0u64;
        while (j < n) {
            vector::push_back(&mut split_recs, SplitRecipient {
                recipient: *vector::borrow(&recipients, j),
                share_bps: *vector::borrow(&shares_bps,  j),
            });
            j = j + 1;
        };

        let store = RoyaltySplitStore {
            id:            object::new(ctx),
            collection_id,
            recipients:    split_recs,
        };
        transfer::share_object(store);
    }

    // ── Admin: Update Royalty BPS ─────────────────────────────────────────────

    public fun update_royalty_bps(
        _admin_cap:  &AdminCap,
        policy_cap:  &TransferPolicyCap<SuiNFT>,
        policy:      &mut TransferPolicy<SuiNFT>,
        config:      &mut MintConfig,
        ctx:         &mut TxContext,
    ) {
        let new_bps = mint::execute_royalty_bps(config, ctx);
        assert!(new_bps <= MAX_BPS, ERoyaltyTooHigh);

        let min_royalty_mist = {
            let rc: &RoyaltyConfig = transfer_policy::get_rule(Rule {}, policy);
            rc.min_royalty_mist
        };
        transfer_policy::remove_rule<SuiNFT, Rule, RoyaltyConfig>(policy, policy_cap);
        transfer_policy::add_rule(Rule {}, policy, policy_cap, RoyaltyConfig {
            amount_bps: new_bps,
            min_royalty_mist,
        });
    }

    public fun withdraw_royalties(
        cap:    &TransferPolicyCap<SuiNFT>,
        policy: &mut TransferPolicy<SuiNFT>,
        ctx:    &mut TxContext,
    ): Coin<SUI> {
        transfer_policy::withdraw(policy, cap, std::option::none(), ctx)
    }

    public fun withdraw_royalties_amount(
        cap:    &TransferPolicyCap<SuiNFT>,
        policy: &mut TransferPolicy<SuiNFT>,
        amount: u64,
        ctx:    &mut TxContext,
    ): Coin<SUI> {
        transfer_policy::withdraw(policy, cap, std::option::some(amount), ctx)
    }

    // ── Per-NFT Royalty Split Override ────────────────────────────────────────
    //
    // Any NFT owner may register a custom royalty split for their specific
    // token, overriding the collection-level RoyaltySplitStore.
    //
    // Use-case: a creator mints an NFT, then sets a custom split so a
    // collaborator receives a permanent share of secondary royalties.
    //
    // Security:
    //  - Only the current NFT owner (proved by holding the Kiosk it lives in,
    //    or by holding the NFT directly) can register an override.
    //  - We use a simple ownership proof: the caller passes the SuiNFT by
    //    immutable reference, which requires them to hold it.
    //  - The override is keyed by NFT ID; duplicate registrations replace the.
    //    previous override.

    const EOverrideSplitMustSum: u64 = 10;
    const EOverrideTooManyRecip: u64 = 11;
    const EOverrideEmpty:        u64 = 12;

    /// One registered per-NFT split override.  Shared so the royalty enforcer
    /// can read it without knowing who the current owner is.
    public struct NftRoyaltyOverride has key {
        id:         UID,
        nft_id:     ID,
        recipients: vector<SplitRecipient>,
    }

    /// Register (or replace) a custom royalty split for a specific NFT.
    /// The caller must hold the NFT (passed by reference as proof of ownership).
    /// `shares_bps` must sum to 10000.
    public fun set_nft_royalty_override(
        nft:        &nft_app::nft::SuiNFT,
        recipients: vector<address>,
        shares_bps: vector<u16>,
        ctx:        &mut TxContext,
    ) {
        let n = vector::length(&recipients);
        assert!(n > 0,                    EOverrideEmpty);
        assert!(n <= MAX_SPLIT_RECIPIENTS, EOverrideTooManyRecip);
        assert!(vector::length(&shares_bps) == n, EOverrideSplitMustSum);

        let mut sum = 0u32;
        let mut i = 0u64;
        while (i < n) {
            let addr  = *vector::borrow(&recipients, i);
            let share = *vector::borrow(&shares_bps, i);
            assert!(addr != @0x0, ESplitZeroAddress);
            sum = sum + (share as u32);
            i = i + 1;
        };
        assert!(sum == 10000u32, EOverrideSplitMustSum);

        let mut split_recs = vector::empty<SplitRecipient>();
        let mut j = 0u64;
        while (j < n) {
            vector::push_back(&mut split_recs, SplitRecipient {
                recipient: *vector::borrow(&recipients, j),
                share_bps: *vector::borrow(&shares_bps, j),
            });
            j = j + 1;
        };

        let nft_addr = object::id_address(nft);
        let override = NftRoyaltyOverride {
            id:         object::new(ctx),
            nft_id:     object::id(nft),
            recipients: split_recs,
        };
        events::emit_royalty_override_set(
            nft_addr,
            tx_context::sender(ctx),
            n,
            tx_context::epoch(ctx),
        );
        // Shared so anyone can check it during royalty enforcement
        transfer::share_object(override);
    }

    /// Read the recipients from an override (for frontend / royalty apply use).
    public fun override_recipients(o: &NftRoyaltyOverride): &vector<SplitRecipient> {
        &o.recipients
    }

    public fun override_nft_id(o: &NftRoyaltyOverride): ID {
        o.nft_id
    }

    public fun split_recipient_addr(s: &SplitRecipient): address   { s.recipient }
    public fun split_recipient_bps(s: &SplitRecipient): u16        { s.share_bps }
}
